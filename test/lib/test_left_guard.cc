/*
 * Flare
 * --------------
 * Copyright (C) 2008-2014 GREE, Inc.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 */
/**
 *  test_left_guard.cc
 *
 *  Old master continuation, stage 1 (design 4.1, 4.2, 4.2.1a): the pure parts of INV-LG.
 *    - the copy state record (copy_state.h): round trip, digest over every item, unknown forms;
 *    - the LEFT_FENCE marker (left_fence_marker.h): the text, the crc, torn / edited / unreadable files,
 *      the durable write;
 *    - left_guard::classify(): the full matrix of evidence (marker x record x detail key x emptiness),
 *      with the invariant that nothing that says "old master" ever classifies as ok;
 *    - left_guard::refuse(): what each state refuses at each check point, R-NR2 (fence_started / fenced /
 *      hold refuse the same things whatever clock, generation or order is claimed).
 */
#include <cppcutter.h>

#include <left_guard.h>
#include <left_fence_marker.h>
#include <copy_state.h>
#include <copy_switch_fs.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace lg = gree::flare::left_guard;
namespace lf = gree::flare::left_fence;
namespace cs = gree::flare::copy_state;

namespace test_left_guard
{
	const char dir[] = "tmp_left_guard_marker";

	void setup()
	{
		cut_remove_path(dir, NULL);
		mkdir(dir, 0700);
		copy_fs::clear_read_faults_for_test();
		lf::set_write_fault_for_test(0, -1);
	}

	void teardown()
	{
		copy_fs::clear_read_faults_for_test();
		lf::set_write_fault_for_test(0, -1);
		cut_remove_path(dir, NULL);
	}

	// ---- the copy state record ------------------------------------------------------------------------------

	cs::record rec() {
		cs::record r;
		r.copy_id = "uuid-a:2";
		r.kind = "serving";
		r.epoch = "E1";
		r.gen = 3;
		r.hid = "";
		r.seq_before = 1000;
		r.n_ops = 2;
		return r;
	}

	void test_copy_state_round_trips_and_names_no_window_when_there_is_none()
	{
		cs::record r = rec();
		const string line = cs::serialize(r);
		const string head = "v1 uuid-a:2 serving E1 3 - 1000 2 ";
		cppcut_assert_equal(head, line.substr(0, head.size()));
		cs::record back;
		string why;
		cppcut_assert_equal(true, cs::parse(line, back, why));
		cppcut_assert_equal(r.copy_id, back.copy_id);
		cppcut_assert_equal(string(""), back.hid);
		cppcut_assert_equal(r.seq_before, back.seq_before);
		r.kind = "left_pending";
		r.hid = "p0-a1-9";
		cppcut_assert_equal(true, cs::parse(cs::serialize(r), back, why));
		cppcut_assert_equal(string("p0-a1-9"), back.hid);
		cppcut_assert_equal(true, cs::is_left_kind(back.kind));
		cppcut_assert_equal(false, cs::is_left_kind("serving"));
		// an empty epoch is "-" on disk and empty again
		r = rec();
		r.epoch = "";
		cppcut_assert_equal(true, cs::parse(cs::serialize(r), back, why));
		cppcut_assert_equal(string(""), back.epoch);
	}

	void test_copy_state_digest_covers_every_item()
	{
		const cs::record base = rec();
		const string line = cs::serialize(base);
		vector<cs::record> v;
		{ cs::record r = base; r.copy_id = "uuid-b:2"; v.push_back(r); }
		{ cs::record r = base; r.kind = "replica"; v.push_back(r); }
		{ cs::record r = base; r.epoch = "E2"; v.push_back(r); }
		{ cs::record r = base; r.gen++; v.push_back(r); }
		{ cs::record r = base; r.hid = "h"; v.push_back(r); }
		{ cs::record r = base; r.seq_before++; v.push_back(r); }
		{ cs::record r = base; r.n_ops++; v.push_back(r); }
		for (size_t i = 0; i < v.size(); i++) {
			// the stored digest of the base record on the changed items
			string text = cs::serialize(v[i]);
			text = text.substr(0, text.rfind(' ') + 1) + line.substr(line.rfind(' ') + 1);
			cs::record out;
			string why;
			cppcut_assert_equal(false, cs::parse(text, out, why));
			cppcut_assert_equal(string("digest_mismatch"), why);
		}
	}

	void test_copy_state_refuses_unknown_forms()
	{
		cs::record out;
		string why;
		const string good = cs::serialize(rec());
		cppcut_assert_equal(false, cs::parse("", out, why));
		cppcut_assert_equal(false, cs::parse(good + " x", out, why));
		cppcut_assert_equal(false, cs::parse(good.substr(0, good.size() - 1), out, why));	// short digest -> mismatch
		string v2 = good;
		v2[1] = '2';
		cppcut_assert_equal(false, cs::parse(v2, out, why));
		cppcut_assert_equal(string("unknown_version"), why);
		cs::record k = rec();
		k.kind = "master";
		cppcut_assert_equal(false, cs::parse(cs::serialize(k), out, why));
		cppcut_assert_equal(string("unknown_kind"), why);
		cppcut_assert_equal(false, cs::parse("v1 a serving - x - 1 1 abc", out, why));
	}

	// ---- the marker ------------------------------------------------------------------------------------------

	lf::marker mk(const string& state) {
		lf::marker m;
		m.state = state;
		m.hid = "p0-a1-9";
		m.partition = 0;
		m.gen = 5;
		m.leader_epoch = 7;
		m.map_version = 12;
		m.from_epoch = "E1";
		m.last_lsn = state == "pending" ? 0 : 4242;
		m.copy_id = "uuid-a:2";
		m.master_id = "mid-a";
		m.incarnation = "inc-a";
		m.succ_master_id = "mid-a";
		m.succ_incarnation = "inc-s";
		m.succ_copy_id = "uuid-s:5";
		return m;
	}

	void test_the_marker_round_trips_in_every_state()
	{
		const char* states[] = { "pending", "fenced", "hold:no_grant", "hold:chain_broken" };
		for (size_t i = 0; i < 4; i++) {
			const lf::marker m = mk(states[i]);
			lf::marker back;
			string why;
			cppcut_assert_equal(true, lf::parse(lf::serialize(m), back, why));
			cppcut_assert_equal(m.state, back.state);
			cppcut_assert_equal(m.last_lsn, back.last_lsn);
			cppcut_assert_equal(m.succ_copy_id, back.succ_copy_id);
			cppcut_assert_equal(lf::serialize(m), lf::serialize(back));
		}
	}

	void test_any_change_to_the_marker_text_is_invalid()
	{
		const string good = lf::serialize(mk("fenced"));
		lf::marker m;
		string why;
		cppcut_assert_equal(true, lf::parse(good, m, why));
		// every single byte flipped (except the final newline): never accepted
		for (size_t i = 0; i + 1 < good.size(); i++) {
			string t = good;
			t[i] = static_cast<char>(t[i] ^ 0x01);
			cppcut_assert_equal(false, lf::parse(t, m, why));
		}
		// every truncation that loses a byte of the body or of the crc: never accepted (a torn write). Losing only the
		// final line end is the same file (the reader strips line ends)
		for (size_t n = 0; n + 1 < good.size(); n++) {
			cppcut_assert_equal(false, lf::parse(good.substr(0, n), m, why));
		}
		cppcut_assert_equal(false, lf::parse(good + "extra 1\n", m, why));
		// a well-formed body with a state that does not exist, with its own correct crc
		lf::marker bad = mk("fenced");
		bad.state = "unfenced";
		cppcut_assert_equal(false, lf::parse(lf::serialize(bad), m, why));
		bad = mk("fenced");
		bad.hid = "";
		cppcut_assert_equal(false, lf::parse(lf::serialize(bad), m, why));
		bad = mk("fenced");
		bad.version = 2;
		cppcut_assert_equal(false, lf::parse(lf::serialize(bad), m, why));
		cppcut_assert_equal(string("unknown version"), why);
	}

	void test_the_marker_file_is_absent_valid_invalid_or_unreadable()
	{
		lf::marker m;
		string why;
		cppcut_assert_equal(static_cast<int>(lf::absent), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(0, lf::write(dir, mk("pending")));
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(string("pending"), m.state);
		// a state change replaces the file as a whole
		cppcut_assert_equal(0, lf::write(dir, mk("fenced")));
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(string("fenced"), m.state);
		cppcut_assert_equal(static_cast<uint64_t>(4242), m.last_lsn);
		// no temporary file is left behind
		struct stat sb;
		cppcut_assert_equal(true, stat((string(dir) + "/LEFT_FENCE.tmp").c_str(), &sb) != 0);
		// a torn file
		cppcut_assert_equal(0, copy_fs::write_file_durable(dir, "LEFT_FENCE", "v 1\nstate fen"));
		cppcut_assert_equal(static_cast<int>(lf::invalid), static_cast<int>(lf::read(dir, m, why)));
		// an I/O error on read
		cppcut_assert_equal(0, lf::write(dir, mk("fenced")));
		copy_fs::set_read_fault_for_test("LEFT_FENCE", EIO);
		cppcut_assert_equal(static_cast<int>(lf::unreadable), static_cast<int>(lf::read(dir, m, why)));
		copy_fs::clear_read_faults_for_test();
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		// removal is idempotent
		cppcut_assert_equal(0, lf::remove(dir));
		cppcut_assert_equal(0, lf::remove(dir));
		cppcut_assert_equal(static_cast<int>(lf::absent), static_cast<int>(lf::read(dir, m, why)));
	}

	void test_a_failed_marker_write_leaves_the_previous_file_whole()
	{
		cppcut_assert_equal(0, lf::write(dir, mk("pending")));
		lf::set_write_fault_for_test(EIO, 0);
		cppcut_assert_equal(-1, lf::write(dir, mk("fenced")));
		lf::marker m;
		string why;
		cppcut_assert_equal(static_cast<int>(lf::valid), static_cast<int>(lf::read(dir, m, why)));
		cppcut_assert_equal(string("pending"), m.state);
		lf::set_write_fault_for_test(0, -1);
	}

	// ---- classify(): the whole matrix ---------------------------------------------------------------------------

	struct row {
		lg::marker_in m;
		lg::record_in r;
		lg::pending_in p;
		bool db_empty;
		bool copy_id_file;
	};

	lg::marker_in marker_of(const string& which) {
		lg::marker_in m;
		if (which == "absent") return m;
		if (which == "invalid") { m.st = lg::ev_invalid; return m; }
		if (which == "unreadable") { m.st = lg::ev_unreadable; return m; }
		m.st = lg::ev_valid;
		m.state = which;			// pending | fenced | hold:x
		m.hid = "h1";
		m.copy_id = "c1";
		m.epoch = "E1";
		return m;
	}

	lg::record_in record_of(const string& which) {
		lg::record_in r;
		if (which == "absent") return r;
		if (which == "invalid") { r.st = lg::ev_invalid; return r; }
		if (which == "unreadable") { r.st = lg::ev_unreadable; return r; }
		r.st = lg::ev_valid;
		r.kind = which;				// replica | serving | left_pending
		r.copy_id = "c1";
		r.epoch = "E1";
		r.hid = which == "left_pending" ? "h1" : "";
		return r;
	}

	lg::pending_in pending_of(const string& which) {
		lg::pending_in p;
		if (which == "absent") return p;
		if (which == "unreadable") { p.st = lg::ev_unreadable; return p; }
		if (which == "invalid") { p.st = lg::ev_invalid; return p; }
		p.st = lg::ev_valid;
		p.hid = which == "other_hid" ? "h2" : "h1";
		p.copy_id = which == "other_copy" ? "c2" : "c1";
		p.epoch = "E1";
		return p;
	}

	void test_the_whole_evidence_matrix_never_lets_old_master_evidence_through()
	{
		const char* markers[] = { "absent", "pending", "fenced", "hold:no_grant", "invalid", "unreadable" };
		const char* records[] = { "absent", "serving", "replica", "left_pending", "invalid", "unreadable" };
		const char* pendings[] = { "absent", "match", "other_hid", "other_copy", "invalid", "unreadable" };
		int rows = 0;
		for (int rs = 0; rs < 2; rs++) {
		for (int e = 0; e < 2; e++) {
			for (int empty = 0; empty < 2; empty++) {
				for (int cf = 0; cf < 2; cf++) {
					for (size_t a = 0; a < 6; a++) {
						for (size_t b = 0; b < 6; b++) {
							for (size_t c = 0; c < 6; c++) {
								lg::inputs in;
								in.marker = marker_of(markers[a]);
								in.record = record_of(records[b]);
								in.pending = pending_of(pendings[c]);
								in.db_empty = empty != 0;
								in.copy_id_file_present = cf != 0;
								in.enforce_missing_record = e != 0;
								in.restored_copy = rs != 0;
								const lg::decision d = lg::classify(in);
								rows++;
								// in a restored copy the checkpoint's own record and detail key (valid or invalid) are another
								// copy's and are not evidence; everything else is
								const bool ignore_rec = rs != 0 && (in.record.st == lg::ev_valid || in.record.st == lg::ev_invalid);
								const bool ignore_det = rs != 0 && (in.pending.st == lg::ev_valid || in.pending.st == lg::ev_invalid);
								const bool any_g1 = in.marker.st != lg::ev_absent;
								const bool any_g2 = !ignore_rec && in.record.st == lg::ev_valid && in.record.kind == "left_pending";
								const bool any_detail = !ignore_det && in.pending.st != lg::ev_absent;
								const bool rec_bad = in.record.st == lg::ev_unreadable || (!ignore_rec && in.record.st == lg::ev_invalid);
								const bool det_bad = in.pending.st == lg::ev_unreadable || (!ignore_det && in.pending.st == lg::ev_invalid);
								const bool any_bad = in.marker.st == lg::ev_invalid || in.marker.st == lg::ev_unreadable || rec_bad || det_bad;
								// THE invariant: any trace of an old master, or any unreadable / contradicting medium, is never ok
								if (any_g1 || any_g2 || any_detail || any_bad) {
									if (d.st == lg::st_ok) {
										cut_fail("evidence classified ok: marker=%s record=%s detail=%s", markers[a], records[b], pendings[c]);
									}
								}
								// a fenced / hold copy needs ALL of: marker fenced|hold, a left record, a matching detail key
								if (d.st == lg::st_fenced) {
									cppcut_assert_equal(string("fenced"), in.marker.state);
									cppcut_assert_equal(string("left_pending"), in.record.kind);
									cppcut_assert_equal(string("match"), string(pendings[c]));
									cppcut_assert_equal(0, rs);
								}
								if (d.st == lg::st_hold) {
									cppcut_assert_equal(string("left_pending"), in.record.kind);
									cppcut_assert_equal(string("match"), string(pendings[c]));
									cppcut_assert_equal(0, rs);
								}
								// the open never produces undecided
								cppcut_assert_equal(true, d.st != lg::st_undecided);
								// ok means: nothing at all, or a healthy record alone
								if (d.st == lg::st_ok) {
									cppcut_assert_equal(true, !any_g1 && !any_g2 && !any_detail && !any_bad);
								}
							}
						}
					}
				}
			}
		}
		}
		cppcut_assert_equal(2 * 2 * 2 * 2 * 6 * 6 * 6, rows);
	}

	lg::decision classify_with(const char* marker, const char* record, const char* pending, bool db_empty, bool cf, bool enforce) {
		lg::inputs in;
		in.marker = marker_of(marker);
		in.record = record_of(record);
		in.pending = pending_of(pending);
		in.db_empty = db_empty;
		in.copy_id_file_present = cf;
		in.enforce_missing_record = enforce;
		return lg::classify(in);
	}

	void test_a_restored_copy_is_a_new_copy_whatever_its_checkpoint_carried()
	{
		lg::inputs in;
		in.db_empty = false;
		in.copy_id_file_present = false;		// a checkpoint carries no COPY_ID file
		in.enforce_missing_record = true;
		in.restored_copy = true;
		// a backup taken from a master that was prepared for a window: its record and detail key are not this copy's
		in.record = record_of("left_pending");
		in.pending = pending_of("match");
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(lg::classify(in).st));
		// from a serving master, from a replica, from a copy whose record does not parse: the same
		in.record = record_of("serving");
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(lg::classify(in).st));
		in.record = record_of("invalid");
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(lg::classify(in).st));
		// with no record at all, in the reader stage too (the open gives it its identity and its record)
		in.record = record_of("absent");
		in.pending = pending_of("absent");
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(lg::classify(in).st));
		// but a LEFT_FENCE marker in data_dir is evidence about data_dir, and an unreadable medium stays unreadable
		in.marker = marker_of("fenced");
		cppcut_assert_equal(static_cast<int>(lg::st_broken), static_cast<int>(lg::classify(in).st));
		in.marker = marker_of("absent");
		in.record = record_of("unreadable");
		cppcut_assert_equal(static_cast<int>(lg::st_broken), static_cast<int>(lg::classify(in).st));
	}

	void test_the_design_table_of_section_4_2_1a()
	{
		// serving / replica with nothing else: ok
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(classify_with("absent", "serving", "absent", false, true, true).st));
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(classify_with("absent", "replica", "absent", false, true, true).st));
		// serving + a marker: broken (a master record next to a fence marker cannot exist)
		cppcut_assert_equal(string("marker_with_serving"), classify_with("fenced", "serving", "absent", false, true, true).why);
		cppcut_assert_equal(string("marker_with_replica"), classify_with("pending", "replica", "absent", false, true, true).why);
		// a left record with a fenced marker and the matching detail key: fenced (the satisfied state)
		cppcut_assert_equal(static_cast<int>(lg::st_fenced), static_cast<int>(classify_with("fenced", "left_pending", "match", false, true, true).st));
		cppcut_assert_equal(static_cast<int>(lg::st_hold), static_cast<int>(classify_with("hold:no_grant", "left_pending", "match", false, true, true).st));
		// pending at open: the window ended or the process died before F4
		cppcut_assert_equal(string("pending_marker_at_open"), classify_with("pending", "left_pending", "match", false, true, true).why);
		cppcut_assert_equal(static_cast<int>(lg::st_broken), static_cast<int>(classify_with("pending", "left_pending", "match", false, true, true).st));
		// a left record without / with a different marker or detail key: broken
		cppcut_assert_equal(string("left_record_without_marker"), classify_with("absent", "left_pending", "match", false, true, true).why);
		cppcut_assert_equal(string("left_record_without_detail"), classify_with("fenced", "left_pending", "absent", false, true, true).why);
		cppcut_assert_equal(string("left_evidence_mismatch"), classify_with("fenced", "left_pending", "other_hid", false, true, true).why);
		cppcut_assert_equal(string("left_evidence_mismatch"), classify_with("fenced", "left_pending", "other_copy", false, true, true).why);
		// every unreadable / invalid medium: broken, named
		cppcut_assert_equal(string("marker_unreadable"), classify_with("unreadable", "absent", "absent", true, false, true).why);
		cppcut_assert_equal(string("copy_state_invalid"), classify_with("absent", "invalid", "absent", false, true, true).why);
		cppcut_assert_equal(string("left_pending_unreadable"), classify_with("absent", "serving", "unreadable", false, true, true).why);
		// a marker or a detail key with no record
		cppcut_assert_equal(string("marker_without_copy_state"), classify_with("fenced", "absent", "absent", false, true, true).why);
		cppcut_assert_equal(string("left_pending_key_without_copy_state"), classify_with("absent", "absent", "match", false, true, true).why);
		// no record at all: a new copy is ok; a non-empty copy is unknown only where the reader stage enforces
		cppcut_assert_equal(string("new_copy"), classify_with("absent", "absent", "absent", true, false, true).why);
		cppcut_assert_equal(static_cast<int>(lg::st_unknown), static_cast<int>(classify_with("absent", "absent", "absent", false, true, true).st));
		cppcut_assert_equal(static_cast<int>(lg::st_unknown), static_cast<int>(classify_with("absent", "absent", "absent", false, false, true).st));
		cppcut_assert_equal(static_cast<int>(lg::st_unknown), static_cast<int>(classify_with("absent", "absent", "absent", true, true, true).st));
		const lg::decision w = classify_with("absent", "absent", "absent", false, true, false);
		cppcut_assert_equal(static_cast<int>(lg::st_ok), static_cast<int>(w.st));
		cppcut_assert_equal(true, w.record_missing_tolerated);
		// stage 1 is the writer stage: the shipped default does not enforce the missing record
		cppcut_assert_equal(false, lg::kEnforceMissingRecord);
		lg::inputs d;
		cppcut_assert_equal(false, d.enforce_missing_record);
	}

	// ---- the check points -------------------------------------------------------------------------------------------

	void test_each_state_refuses_the_same_points_whatever_is_claimed()
	{
		const lg::point pts[] = { lg::pt_role_master, lg::pt_promote, lg::pt_map_self_master, lg::pt_user_write, lg::pt_internal_write, lg::pt_local_read };
		const lg::state sts[] = { lg::st_undecided, lg::st_ok, lg::st_broken, lg::st_unknown, lg::st_fenced, lg::st_hold };
		for (size_t i = 0; i < 6; i++) {
			for (int fs = 0; fs < 2; fs++) {
				for (size_t j = 0; j < 6; j++) {
					const string r = lg::refuse(sts[i], fs != 0, "", pts[j]);
					if (sts[i] == lg::st_ok && fs == 0) {
						cppcut_assert_equal(string(""), r);
					} else {
						cppcut_assert_equal(false, r.empty());
						// fence_started / fenced / hold are `left_fenced_refused`, the rest `left_guard_refused`
						const bool fenced_kind = fs != 0 || sts[i] == lg::st_fenced || sts[i] == lg::st_hold;
						const string want = fenced_kind ? "left_fenced_refused" : "left_guard_refused";
						cppcut_assert_equal(want, r.substr(0, want.size()));
						cppcut_assert_equal(true, r.find(lg::point_name(pts[j])) != string::npos);
					}
				}
			}
		}
		// ok with fence_started set is already refused (F1 closes the point at once, before any marker exists)
		cppcut_assert_equal(string("left_fenced_refused:role_master:fence_started"), lg::refuse(lg::st_ok, true, "", lg::pt_role_master));
	}
}
