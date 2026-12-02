/**
 *	test_wal_standby.cc
 *
 *	F2: the external standby follower on a real RocksDB (docs/WAL_STANDBY_FOLLOW.md).
 *	A source storage serves repl_sync_wal replies (op_repl_sync_wal's server side);
 *	a follower storage applies them through op_repl_sync_wal in STRICT follow mode,
 *	exactly as `flared --wal-standby-follow` does. Covers: the cursor is durable and
 *	moves with the batch (restart resumes without a double apply or a gap), and
 *	every fail-closed trigger (CRC, gap, duplicate, malformed or unknown reply,
 *	another source copy, epoch mismatch, lsn_purged) applies nothing and ends in
 *	a re-seed verdict, while a lost connection does not.
 */
#include <cppcutter.h>

#include <app.h>
#include <connection_iostream.h>
#include <op_repl_sync_wal.h>
#include <storage_rocksdb.h>
#include <wal_standby.h>
#include <wal_standby_policy.h>

#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <boost/lexical_cast.hpp>

using namespace std;
using namespace gree::flare;
using namespace gree::flare::wal_standby;

namespace test_wal_standby {
	const char src_dir[] = "tmp_standby_src";
	const char fol_dir[] = "tmp_standby_fol";

	void setup() {
		stats_object = new stats();
		stats_object->update_timestamp();
		cut_remove_path(src_dir, NULL);
		cut_remove_path(fol_dir, NULL);
	}

	void teardown() {
		cut_remove_path(src_dir, NULL);
		cut_remove_path(fol_dir, NULL);
		delete stats_object;
		stats_object = NULL;
	}

	storage_rocksdb* make_rocksdb(const char* dir) {
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
		s->open();
		return s;
	}

	int set_key(storage* s, const string& key, const string& value) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}

	bool has_key(storage* s, const string& key, string* out = NULL) {
		storage::entry e;
		e.key = key;
		storage::result r;
		const int rc = s->get(e, r, 0);
		if (rc < 0 || r == storage::result_not_found) {
			return false;
		}
		if (out != NULL) {
			out->assign(reinterpret_cast<const char*>(e.data.get()), e.size);
		}
		return true;
	}

	struct serving_sync_wal : public op_repl_sync_wal {
		serving_sync_wal(shared_connection c, storage* st) : op_repl_sync_wal(c, st) { }
		using op_repl_sync_wal::_parse_text_server_parameters;
		using op_repl_sync_wal::_run_server;
	};

	// {{{ fixture: a source with n single-key writes and a follower staged at the source's identity
	struct fixture {
		storage_rocksdb* src;
		storage_rocksdb* live;
		storage_rocksdb* stg;
		string epoch, mid, src_inc, loc_inc;
		uint64_t l0;
		fixture(): src(NULL), live(NULL), stg(NULL), l0(0) {}
		// a failed assertion leaves through an exception: the databases are closed on the
		// way out, so one failure does not hold the directory's lock against the next test
		~fixture();
	};
	void close_fixture(fixture& f);
	fixture::~fixture() { close_fixture(*this); }

	void open_fixture(fixture& f, int n) {
		f.src = make_rocksdb(src_dir);
		f.live = make_rocksdb(fol_dir);
		set_key(f.src, "seed", "x");
		f.l0 = f.src->get_latest_sequence_number();
		f.epoch = f.src->get_source_epoch();
		f.mid = f.src->get_master_id();
		f.src_inc = f.src->get_incarnation();
		f.stg = f.live->open_staging("a1", false);
		cut_assert_not_null(f.stg);
		cut_assert_equal_int(0, f.stg->adopt_history(f.mid, f.epoch, f.l0));
		f.loc_inc = f.stg->get_incarnation();
		for (int i = 0; i < n; i++) {
			cut_assert_equal_int(0, set_key(f.src, "g" + boost::lexical_cast<string>(i), "v" + boost::lexical_cast<string>(i)));
		}
	}

	void close_fixture(fixture& f) {
		if (f.stg != NULL) { f.stg->close(); delete f.stg; f.stg = NULL; }
		if (f.live != NULL) { f.live->close(); delete f.live; f.live = NULL; }
		if (f.src != NULL) { f.src->close(); delete f.src; f.src = NULL; }
	}

	// the follower's copy closed and opened again from its files (a restart)
	void restart_follower(fixture& f) {
		f.stg->close();
		delete f.stg;
		f.stg = f.live->open_staging("a1", true);
		cut_assert_not_null(f.stg);
	}

	// the reply the source gives to a request made from `cursor`
	string serve(fixture& f, uint64_t cursor, uint64_t max_batches = 1000, const string& epoch_in_request = "") {
		char request[BUFSIZ];
		snprintf(request, sizeof(request), " %llu %s %s %llu %llu\r\n", (unsigned long long)cursor, f.mid.c_str(),
			epoch_in_request.empty() ? f.epoch.c_str() : epoch_in_request.c_str(),
			(unsigned long long)max_batches, (unsigned long long)(4 << 20));
		shared_connection sc(new connection_sstream(request));
		serving_sync_wal srv(sc, f.src);
		cut_assert_equal_int(0, srv._parse_text_server_parameters());
		srv._run_server();
		return static_cast<connection_sstream*>(sc.get())->get_output();
	}

	struct outcome {
		int rc;
		int result;
		string fault;
		string request;
		bool more;
		string server_incarnation;
	};

	// the follower's side, as partition_runner::_follow_once does it
	outcome follow(fixture& f, const string& reply, bool strict = true) {
		const uint64_t cursor = f.stg->get_repl_last_lsn();
		shared_connection cc(new connection_sstream(reply));
		op_repl_sync_wal op(cc, f.stg);
		op.set_follow_strict(strict);
		if (strict) {
			op.set_expected_source(f.src_inc, f.mid);
		}
		outcome o;
		o.rc = op.run_client_follow(cursor, f.mid, f.stg->get_source_epoch(), f.loc_inc, 1000, 4 << 20);
		o.result = static_cast<int>(op.get_client_result());
		o.fault = op.get_wire_fault();
		o.more = op.get_more_available();
		o.server_incarnation = op.get_server_incarnation();
		o.request = static_cast<connection_sstream*>(cc.get())->get_output();
		return o;
	}

	// {{{ reply surgery
	vector<size_t> record_offsets(const string& reply) {
		vector<size_t> v;
		size_t pos = 0;
		while ((pos = reply.find("LSN ", pos)) != string::npos) {
			if (pos == 0 || reply[pos - 1] == '\n') {
				v.push_back(pos);
			}
			pos += 4;
		}
		return v;
	}
	// [begin, end) of record k (the last one ends at the END line)
	void record_span(const string& reply, const vector<size_t>& offs, size_t k, size_t& b, size_t& e) {
		b = offs[k];
		e = k + 1 < offs.size() ? offs[k + 1] : reply.rfind("END\r\n");
	}
	string record(const string& reply, size_t k) {
		const vector<size_t> offs = record_offsets(reply);
		size_t b, e;
		record_span(reply, offs, k, b, e);
		return reply.substr(b, e - b);
	}
	// }}}

	// every key g0..g(n-1) below `applied` is in the follower, none above
	void expect_prefix(fixture& f, int n, int applied) {
		for (int i = 0; i < n; i++) {
			const string k = "g" + boost::lexical_cast<string>(i);
			string v;
			if (i < applied) {
				cut_assert_true(has_key(f.stg, k, &v));
				cut_assert_equal_string(("v" + boost::lexical_cast<string>(i)).c_str(), v.c_str());
			} else {
				cut_assert_false(has_key(f.stg, k));
			}
		}
	}
	// }}}

	// {{{ following and the durable cursor
	void test_strict_follow_applies_everything() {
		fixture f;
		open_fixture(f, 20);
		const outcome o = follow(f, serve(f, f.stg->get_repl_last_lsn()));
		cut_assert_equal_int(0, o.rc);
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cut_assert_equal_string("", o.fault.c_str());
		cppcut_assert_equal(f.src->get_latest_sequence_number(), f.stg->get_repl_last_lsn());
		cut_assert_equal_string(f.src_inc.c_str(), o.server_incarnation.c_str());
		expect_prefix(f, 20, 20);
		close_fixture(f);
	}

	void test_request_names_the_real_epoch_and_is_bounded() {
		fixture f;
		open_fixture(f, 3);
		const outcome o = follow(f, serve(f, f.stg->get_repl_last_lsn()));
		// "repl_sync_wal <lsn> <master_id> <epoch> <max_batches> <max_bytes>": never an empty epoch
		const string expect_line = "repl_sync_wal " + boost::lexical_cast<string>(f.l0) + " " + f.mid + " " + f.epoch + " 1000 4194304";
		cut_assert_not_null(strstr(o.request.c_str(), expect_line.c_str()));
		cut_assert_equal_int(0, o.rc);
		close_fixture(f);
	}

	void test_cursor_survives_restart_and_resume_is_idempotent() {
		fixture f;
		const int n = 30;
		open_fixture(f, n);
		// a slice of 7 batches only
		outcome o = follow(f, serve(f, f.stg->get_repl_last_lsn(), 7));
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cut_assert_true(o.more);
		const uint64_t c1 = f.stg->get_repl_last_lsn();
		cppcut_assert_equal(f.l0 + 7, c1);
		const string epoch1 = f.stg->get_source_epoch();
		const string inc1 = f.stg->get_incarnation();
		const string reply_first = serve(f, f.l0, 1000);		// the whole backlog from the seed, kept for later

		restart_follower(f);
		// the cursor, the identity and the data of exactly the applied batches survived
		cppcut_assert_equal(c1, f.stg->get_repl_last_lsn());
		cut_assert_equal_string(epoch1.c_str(), f.stg->get_source_epoch().c_str());
		cut_assert_equal_string(inc1.c_str(), f.stg->get_incarnation().c_str());
		cut_assert_equal_string(f.mid.c_str(), f.stg->get_master_id().c_str());
		expect_prefix(f, n, 7);

		// resume: no gap, no double apply
		for (int guard = 0; guard < 20; guard++) {
			o = follow(f, serve(f, f.stg->get_repl_last_lsn(), 7));
			cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
			if (!o.more) break;
		}
		cppcut_assert_equal(f.src->get_latest_sequence_number(), f.stg->get_repl_last_lsn());
		expect_prefix(f, n, n);
		cppcut_assert_equal(f.src->count() - 1, f.stg->count());		// the source's "seed" key predates the follower's position

		// a reply that is asked for again after the cursor passed it is a duplicate: refused, nothing moves
		const uint64_t before = f.stg->get_repl_last_lsn();
		const uint32_t items = f.stg->count();
		o = follow(f, reply_first);
		cut_assert_equal_int(op_repl_sync_wal::client_wire_fault, o.result);
		cut_assert_equal_string("duplicate", o.fault.c_str());
		cppcut_assert_equal(before, f.stg->get_repl_last_lsn());
		cppcut_assert_equal(items, f.stg->count());
		// and the common apply rule alone (not strict) would have skipped it too: same data
		o = follow(f, reply_first, false);
		cppcut_assert_equal(before, f.stg->get_repl_last_lsn());
		cppcut_assert_equal(items, f.stg->count());
		expect_prefix(f, n, n);
		close_fixture(f);
	}

	void test_idle_reply_is_a_success_without_progress() {
		fixture f;
		open_fixture(f, 5);
		follow(f, serve(f, f.stg->get_repl_last_lsn()));
		const uint64_t c = f.stg->get_repl_last_lsn();
		const outcome o = follow(f, serve(f, c));		// nothing new
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cut_assert_false(o.more);
		cppcut_assert_equal(c, f.stg->get_repl_last_lsn());
		close_fixture(f);
	}
	// }}}

	// {{{ every fail-closed trigger applies nothing past the proof and ends in a verdict
	// `applied` = how many of the 10 batches the follower may hold afterwards.
	void expect_fault(fixture& f, const string& reply, int result, const char* fault, int applied, slice_class sc, action act) {
		const outcome o = follow(f, reply);
		cut_assert_equal_int(result, o.result);
		cut_assert_equal_string(fault, o.fault.c_str());
		cppcut_assert_equal(f.l0 + applied, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, applied);
		string detail;
		const slice_class got = classify_slice(o.result, o.rc == 0 || o.result != op_repl_sync_wal::client_protocol_error, o.fault, detail);
		cut_assert_equal_int(sc, got);
		cut_assert_equal_int(act, judge_slice(got, detail, 1, 3).act);
	}

	void test_crc_mismatch_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		cppcut_assert_equal(static_cast<size_t>(10), offs.size());
		const size_t data = reply.find('\n', reply.find("BATCH ", offs[4])) + 1;
		reply[data + 14] ^= 0x01;			// a bit of the 5th batch
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "crc_mismatch", 4, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_missing_crc_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		const size_t line = reply.find("BATCH ", offs[4]);
		const size_t eol = reply.find('\r', line);
		const size_t last_space = reply.rfind(' ', eol);
		reply.erase(last_space, eol - last_space);	// "BATCH <size>" without the CRC
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "crc_missing", 4, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_gap_in_the_middle_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		size_t b, e;
		record_span(reply, offs, 4, b, e);
		reply.erase(b, e - b);				// the 5th batch never arrives; the 6th does
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "gap", 4, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_gap_at_the_start_reseeds() {
		fixture f;
		open_fixture(f, 10);
		// the source answers from a later position than the follower asked for
		const string reply = serve(f, f.l0 + 3);
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "gap", 0, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_duplicate_batch_in_the_reply_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		const string again = record(reply, 2);
		reply.insert(offs[4], again);		// batch 3 again, after batch 4
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "duplicate", 4, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_reply_that_starts_behind_the_cursor_reseeds() {
		fixture f;
		open_fixture(f, 10);
		const string reply = serve(f, f.l0);		// 10 batches from the seed
		// the follower already holds the first three, and asks again from there; the old reply arrives
		follow(f, serve(f, f.l0, 3));
		cppcut_assert_equal(f.l0 + 3, f.stg->get_repl_last_lsn());
		const outcome o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_wire_fault, o.result);
		cut_assert_equal_string("duplicate", o.fault.c_str());
		cppcut_assert_equal(f.l0 + 3, f.stg->get_repl_last_lsn());
		close_fixture(f);
	}

	void test_malformed_lsn_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		reply.replace(offs[4], 4 + boost::lexical_cast<string>(f.l0 + 5).size(), "LSN abc");
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "malformed_lsn", 4, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_unexpected_line_is_unprovable_and_bounded() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		reply.insert(offs[4], "WHAT IS THIS\r\n");
		expect_fault(f, reply, op_repl_sync_wal::client_unknown_reply, "unexpected_line", 4, sc_unprovable, act_retry);
		// asked again a bounded number of times, then a re-seed
		cut_assert_equal_int(act_reseed, judge_slice(sc_unprovable, "unexpected_line", 3, 3).act);
		close_fixture(f);
	}

	void test_second_epoch_line_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		const size_t eb = reply.find("EPOCH ");
		const string epoch_line = reply.substr(eb, reply.find('\n', eb) + 1 - eb);
		reply.insert(offs[2], epoch_line);
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "duplicate_epoch_line", 2, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_incomplete_epoch_line_reseeds() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const size_t eb = reply.find("EPOCH ");
		const size_t ee = reply.find('\n', eb) + 1;
		reply.replace(eb, ee - eb, "EPOCH " + f.epoch + " 99\r\n");		// no incarnation, no master_id
		expect_fault(f, reply, op_repl_sync_wal::client_wire_fault, "epoch_line_incomplete", 0, sc_wire_fault, act_reseed);
		close_fixture(f);
	}

	void test_other_source_copy_applies_nothing() {
		fixture f;
		open_fixture(f, 10);
		const string good = serve(f, f.l0);
		const size_t eb = good.find("EPOCH ");
		const size_t ee = good.find('\n', eb) + 1;
		// the same epoch and lineage, another physical copy
		string reply = good;
		reply.replace(eb, ee - eb, "EPOCH " + f.epoch + " 99 OTHER-INCARNATION " + f.mid + "\r\n");
		outcome o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_source_changed, o.result);
		cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 0);
		string detail;
		cut_assert_equal_int(sc_identity_changed, classify_slice(o.result, true, o.fault, detail));
		// another lineage
		reply = good;
		reply.replace(eb, ee - eb, "EPOCH " + f.epoch + " 99 " + f.src_inc + " OTHER-MASTER\r\n");
		o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_source_changed, o.result);
		cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 0);
		close_fixture(f);
	}

	void test_epoch_mismatch_is_never_read_past() {
		fixture f;
		open_fixture(f, 10);
		// the source is on another history: it refuses before it sends one batch
		const string reply = serve(f, f.l0, 1000, "SOME-OTHER-EPOCH");
		cut_assert_not_null(strstr(reply.c_str(), "SERVER_ERROR epoch_mismatch"));
		cut_assert_null(strstr(reply.c_str(), "LSN "));
		const outcome o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_epoch_mismatch, o.result);
		cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 0);
		string detail;
		const slice_class sc = classify_slice(o.result, true, o.fault, detail);
		cut_assert_equal_int(sc_identity_changed, sc);
		// F1's decision with no evidence: the chain ends
		local_view l;
		l.state.phase = state_record::phase_following;
		l.state.epoch = f.epoch;
		l.state.incarnation = f.src_inc;
		l.state.master_id = f.mid;
		l.state.local_incarnation = f.loc_inc;
		l.state.seed_seq = f.l0;
		l.cursor = f.l0;
		chain_master_view m;
		m.complete = true;
		m.epoch = "SOME-OTHER-EPOCH";
		m.incarnation = "OTHER";
		m.master_id = f.mid;
		m.epoch_reason = "continued";
		no_evidence_source none;
		cut_assert_equal_int(act_reseed, judge_identity(l, m, none, 1, 3).act);
		close_fixture(f);
	}

	void test_lsn_purged_and_master_id_mismatch() {
		fixture f;
		open_fixture(f, 10);
		outcome o = follow(f, "SERVER_ERROR lsn_purged\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_lsn_purged, o.result);
		string detail;
		cut_assert_equal_int(sc_cursor_purged, classify_slice(o.result, true, o.fault, detail));
		cut_assert_equal_int(act_reseed, judge_slice(sc_cursor_purged, detail, 1, 3).act);
		o = follow(f, "SERVER_ERROR lsn_ahead 5\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_lsn_ahead, o.result);
		cut_assert_equal_int(sc_cursor_ahead, classify_slice(o.result, true, o.fault, detail));
		o = follow(f, "SERVER_ERROR master_id_mismatch OTHER\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_master_id_mismatch, o.result);
		cut_assert_equal_int(sc_identity_changed, classify_slice(o.result, true, o.fault, detail));
		o = follow(f, "SERVER_ERROR generations_unavailable\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_no_epoch, o.result);
		cut_assert_equal_int(sc_identity_changed, classify_slice(o.result, true, o.fault, detail));
		cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		close_fixture(f);
	}

	void test_unknown_server_error_is_unprovable_and_bounded() {
		fixture f;
		open_fixture(f, 10);
		const char* errors[] = { "wal_read_error", "restored_unverified", "internal_error", "something_new", "batch_too_large" };
		for (size_t i = 0; i < sizeof(errors) / sizeof(errors[0]); i++) {
			const outcome o = follow(f, string("SERVER_ERROR ") + errors[i] + "\r\n");
			cut_assert_equal_int(op_repl_sync_wal::client_unknown_reply, o.result);
			string detail;
			const slice_class sc = classify_slice(o.result, true, o.fault, detail);
			cut_assert_equal_int(sc_unprovable, sc);
			cut_assert_equal_int(act_retry, judge_slice(sc, detail, 1, 3).act);
			cut_assert_equal_int(act_reseed, judge_slice(sc, detail, 3, 3).act);
			cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		}
		close_fixture(f);
	}

	void test_lost_connection_is_not_a_trigger() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		// the stream ends in the middle of the 5th batch: the 4 verified batches stay applied
		reply.erase(offs[4] + 30);
		const outcome o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_protocol_error, o.result);
		cut_assert_equal_string("", o.fault.c_str());
		cppcut_assert_equal(f.l0 + 4, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 4);
		string detail;
		const slice_class sc = classify_slice(o.result, false, o.fault, detail);
		cut_assert_equal_int(sc_transport, sc);
		cut_assert_equal_int(act_retry, judge_slice(sc, detail, 1, 3).act);
		close_fixture(f);
	}

	void test_not_strict_keeps_the_in_cluster_behaviour() {
		// the in-cluster follower never sees the strict-only results
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		const size_t data = reply.find('\n', reply.find("BATCH ", offs[4])) + 1;
		reply[data + 14] ^= 0x01;
		const outcome o = follow(f, reply, false);
		cut_assert_equal_int(op_repl_sync_wal::client_protocol_error, o.result);
		cppcut_assert_equal(f.l0 + 4, f.stg->get_repl_last_lsn());
		const outcome u = follow(f, "SERVER_ERROR something_new\r\n", false);
		cut_assert_equal_int(op_repl_sync_wal::client_server_error, u.result);
		close_fixture(f);
	}
	// }}}

	// {{{ classification of every result
	void test_classify_every_result() {
		string d;
		struct row { int result; bool transport; slice_class sc; action act1; action act3; };
		const row rows[] = {
			{ op_repl_sync_wal::client_success, true, sc_ok, act_follow, act_follow },
			{ op_repl_sync_wal::client_protocol_error, false, sc_transport, act_retry, act_retry },
			{ op_repl_sync_wal::client_lsn_purged, true, sc_cursor_purged, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_lsn_ahead, true, sc_cursor_ahead, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_epoch_mismatch, true, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_master_id_mismatch, true, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_no_epoch, true, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_source_changed, true, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_wire_fault, true, sc_wire_fault, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_unknown_reply, true, sc_unprovable, act_retry, act_reseed },
			{ op_repl_sync_wal::client_not_supported, true, sc_unprovable, act_retry, act_reseed },
			{ op_repl_sync_wal::client_apply_error, true, sc_unprovable, act_retry, act_reseed },
			{ op_repl_sync_wal::client_server_error, true, sc_unprovable, act_retry, act_reseed },
		};
		for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
			const slice_class got = classify_slice(rows[i].result, rows[i].transport, "x", d);
			cut_assert_equal_int(rows[i].sc, got);
			// 1st occurrence / 3rd in a row (the limit); identity changes are judged with the identity read
			if (got != sc_identity_changed) {
				cut_assert_equal_int(rows[i].act1, judge_slice(got, d, 1, 3).act);
				cut_assert_equal_int(rows[i].act3, judge_slice(got, d, 3, 3).act);
			} else {
				cut_assert_equal_int(act_reseed, judge_slice(got, d, 1, 3).act);
			}
		}
	}
	// }}}

	// {{{ a snapshot interrupted in the middle is never continued
	void test_interrupted_snapshot_is_not_continued() {
		// a copy that was a proven follower of history E1
		storage_rocksdb* s = make_rocksdb(fol_dir);
		cut_assert_equal_int(0, set_key(s, "k", "v"));
		cut_assert_equal_int(0, s->set_repl_last_lsn(1500));
		s->close();
		delete s;
		local_view l;
		l.state.phase = state_record::phase_seeding;		// the record written before the snapshot was asked for
		l.state.partition = 3;
		verdict v = check_local(l);
		cut_assert_equal_int(act_reseed, v.act);
		cut_assert_equal_string("interrupted_snapshot", v.reason.c_str());

		// swap_in_snapshot's sentinel: a crash between the destroy of the old copy and the
		// completion batch leaves it; the database is discarded at open, nothing is exposed
		const string pending = string(fol_dir) + "/.flare_restore_pending";
		FILE* fp = fopen(pending.c_str(), "w");
		cut_assert_not_null(fp);
		fclose(fp);
		s = make_rocksdb(fol_dir);
		cppcut_assert_equal(static_cast<uint64_t>(0), s->get_repl_last_lsn());
		cut_assert_false(has_key(s, "k"));
		// even with a record that says "following", what is left is not the proven copy
		l = local_view();
		l.state.phase = state_record::phase_following;
		l.state.partition = 3;
		l.state.epoch = "E1";
		l.state.incarnation = "SRC1";
		l.state.master_id = "M1";
		l.state.local_incarnation = "LOC1";
		l.state.seed_seq = 1000;
		l.epoch = s->get_source_epoch();
		l.master_id = s->get_master_id();
		l.incarnation = s->get_incarnation();
		l.cursor = s->get_repl_last_lsn();
		v = check_local(l);
		cut_assert_equal_int(act_reseed, v.act);
		s->close();
		delete s;
	}
	// }}}
}
