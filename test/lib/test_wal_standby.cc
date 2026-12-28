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
#include <op_repl_snapshot_push.h>
#include <storage_rocksdb.h>
#include <wal_archive.h>
#include <seed_wal_spool.h>
#include <algorithm>
#include <functional>
#include <rocksdb/write_batch.h>
#include <dirent.h>
#include <wal_standby.h>
#include <wal_standby_policy.h>

#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <signal.h>
#include <pthread.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <poll.h>
#include <connection_tcp.h>

#include <fstream>
#include <sstream>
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
		uint64_t tail_end;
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
		o.tail_end = op.get_tail_end();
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
	void test_main_standby_without_a_config_is_a_usage_error() {
		volatile sig_atomic_t stop = 0;
		cut_assert_equal_int(2, wal_standby::main_standby(NULL, &stop));
		cut_assert_equal_int(2, wal_standby::main_standby("", &stop));
		cut_assert_equal_int(2, wal_standby::main_standby("/nonexistent/wal-standby.conf", &stop));
	}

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
		const slice_class got = classify_slice(o.result, o.fault, detail);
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
		cut_assert_equal_int(sc_identity_changed, classify_slice(o.result, o.fault, detail));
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
		const slice_class sc = classify_slice(o.result, o.fault, detail);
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
		cut_assert_equal_int(sc_cursor_purged, classify_slice(o.result, o.fault, detail));
		cut_assert_equal_int(act_reseed, judge_slice(sc_cursor_purged, detail, 1, 3).act);
		o = follow(f, "SERVER_ERROR lsn_ahead 5\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_lsn_ahead, o.result);
		cut_assert_equal_int(sc_cursor_ahead, classify_slice(o.result, o.fault, detail));
		o = follow(f, "SERVER_ERROR master_id_mismatch OTHER\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_master_id_mismatch, o.result);
		cut_assert_equal_int(sc_identity_changed, classify_slice(o.result, o.fault, detail));
		o = follow(f, "SERVER_ERROR generations_unavailable\r\n");
		cut_assert_equal_int(op_repl_sync_wal::client_no_epoch, o.result);
		cut_assert_equal_int(sc_identity_changed, classify_slice(o.result, o.fault, detail));
		cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		close_fixture(f);
	}

	void test_unknown_server_error_is_unprovable_and_bounded() {
		fixture f;
		open_fixture(f, 10);
		const char* errors[] = { "wal_read_error", "restored_unverified", "internal_error", "something_new", "batch_too_large", "batch_too_large 268435456" };
		for (size_t i = 0; i < sizeof(errors) / sizeof(errors[0]); i++) {
			const outcome o = follow(f, string("SERVER_ERROR ") + errors[i] + "\r\n");
			cut_assert_equal_int(op_repl_sync_wal::client_unknown_reply, o.result);
			string detail;
			const slice_class sc = classify_slice(o.result, o.fault, detail);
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
		// a stream that ends inside a batch is the connection breaking (the reply read stage)
		cut_assert_true(o.result == op_repl_sync_wal::client_transport_error || o.result == op_repl_sync_wal::client_protocol_error);
		cut_assert_equal_string("", o.fault.c_str());
		cppcut_assert_equal(f.l0 + 4, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 4);
		string detail;
		const slice_class sc = classify_slice(o.result, o.fault, detail);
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


	// {{{ a REAL socket: a transport failure keeps the cursor and never re-seeds
	enum peer_mode { peer_reset_at_once, peer_close_after_request, peer_send_then_close };

	struct peer {
		int listen_fd;
		int port;
		peer_mode mode;
		string reply;
		pthread_t th;
		bool joined;
		peer(peer_mode m, const string& r = ""): listen_fd(-1), port(0), mode(m), reply(r), joined(false) {}
	};

	static void* peer_main(void* arg) {
		peer* p = static_cast<peer*>(arg);
		const int fd = accept(p->listen_fd, NULL, NULL);
		if (fd < 0) {
			return NULL;
		}
		if (p->mode == peer_reset_at_once) {
			struct linger lg;
			lg.l_onoff = 1;
			lg.l_linger = 0;
			setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
			close(fd);			// RST: the client's next write fails
			return NULL;
		}
		// the request line
		string req;
		char ch;
		while (req.find('\n') == string::npos && read(fd, &ch, 1) == 1) {
			req += ch;
		}
		if (p->mode == peer_send_then_close) {
			size_t off = 0;
			while (off < p->reply.size()) {
				const ssize_t n = write(fd, p->reply.data() + off, p->reply.size() - off);
				if (n <= 0) break;
				off += n;
			}
		}
		close(fd);				// no END: the reply stream breaks
		return NULL;
	}

	void start_peer(peer& p) {
		p.listen_fd = socket(AF_INET, SOCK_STREAM, 0);
		cut_assert_operator(p.listen_fd, >=, 0);
		struct sockaddr_in a;
		memset(&a, 0, sizeof(a));
		a.sin_family = AF_INET;
		a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		a.sin_port = 0;
		cut_assert_equal_int(0, bind(p.listen_fd, reinterpret_cast<struct sockaddr*>(&a), sizeof(a)));
		cut_assert_equal_int(0, listen(p.listen_fd, 4));
		socklen_t l = sizeof(a);
		cut_assert_equal_int(0, getsockname(p.listen_fd, reinterpret_cast<struct sockaddr*>(&a), &l));
		p.port = ntohs(a.sin_port);
		cut_assert_equal_int(0, pthread_create(&p.th, NULL, &peer_main, &p));
	}
	void stop_peer(peer& p) {
		if (!p.joined) {
			pthread_join(p.th, NULL);
			p.joined = true;
		}
		close(p.listen_fd);
	}

	// one attempt over a real connection_tcp, as partition_runner::_follow_once does it.
	// `settle`: wait for the peer to be gone (and its RST to arrive) before the request goes out.
	outcome follow_over_socket(fixture& f, peer& p, bool settle) {
		signal(SIGPIPE, SIG_IGN);		// flared ignores it too: a write to a reset peer is an error, not a signal
		connection_tcp* t = new connection_tcp("127.0.0.1", p.port);
		t->set_connect_timeout_ms(2000);
		t->set_connect_retry_limit(1);
		t->set_read_timeout(2000);
		shared_connection c(t);
		cut_assert_equal_int(0, c->open());
		if (settle) {
			pthread_join(p.th, NULL);
			p.joined = true;
			usleep(200000);
		}
		const uint64_t cursor = f.stg->get_repl_last_lsn();
		op_repl_sync_wal op(c, f.stg);
		op.set_follow_strict(true);
		op.set_expected_source(f.src_inc, f.mid);
		outcome o;
		o.rc = op.run_client_follow(cursor, f.mid, f.stg->get_source_epoch(), f.loc_inc, 1000, 4 << 20);
		o.result = static_cast<int>(op.get_client_result());
		o.fault = op.get_wire_fault();
		o.more = op.get_more_available();
		return o;
	}

	// what partition_runner does with one attempt's result: the unprovable counter and the verdict
	action runner_verdict(const outcome& o, unsigned& unprovable) {
		string detail;
		const slice_class sc = classify_slice(o.result, o.fault, detail);
		if (sc == sc_unprovable) {
			unprovable++;
		} else if (sc == sc_ok) {
			unprovable = 0;
		}
		return judge_slice(sc, detail, unprovable, 3).act;
	}

	void test_socket_request_write_failure_keeps_the_cursor_and_retries() {
		fixture f;
		open_fixture(f, 10);
		const uint64_t c0 = f.stg->get_repl_last_lsn();
		unsigned unprovable = 0;
		for (int i = 0; i < 6; i++) {		// well past unprovable_limit
			peer p(peer_reset_at_once);
			start_peer(p);
			const outcome o = follow_over_socket(f, p, true);
			cut_assert_operator(o.rc, <, 0);
			cut_assert_equal_int(op_repl_sync_wal::client_transport_error, o.result);
			cut_assert_equal_int(act_retry, runner_verdict(o, unprovable));
			cppcut_assert_equal(c0, f.stg->get_repl_last_lsn());
			stop_peer(p);
		}
		cppcut_assert_equal(static_cast<unsigned>(0), unprovable);
		expect_prefix(f, 10, 0);
		close_fixture(f);
	}

	void test_socket_reply_read_failure_keeps_the_cursor_and_retries() {
		fixture f;
		open_fixture(f, 10);
		const uint64_t c0 = f.stg->get_repl_last_lsn();
		unsigned unprovable = 0;
		for (int i = 0; i < 6; i++) {
			peer p(peer_close_after_request);
			start_peer(p);
			const outcome o = follow_over_socket(f, p, false);
			stop_peer(p);
			cut_assert_operator(o.rc, <, 0);
			cut_assert_equal_int(op_repl_sync_wal::client_transport_error, o.result);
			cut_assert_equal_int(act_retry, runner_verdict(o, unprovable));
			cppcut_assert_equal(c0, f.stg->get_repl_last_lsn());
		}
		cppcut_assert_equal(static_cast<unsigned>(0), unprovable);
		expect_prefix(f, 10, 0);
		close_fixture(f);
	}

	void test_socket_cut_mid_reply_keeps_the_verified_part_and_retries() {
		fixture f;
		open_fixture(f, 10);
		string reply = serve(f, f.l0);
		const vector<size_t> offs = record_offsets(reply);
		reply.erase(offs[4] + 30);		// the connection drops inside the 5th batch
		peer p(peer_send_then_close, reply);
		start_peer(p);
		const outcome o = follow_over_socket(f, p, false);
		stop_peer(p);
		cut_assert_true(o.result == op_repl_sync_wal::client_transport_error || o.result == op_repl_sync_wal::client_protocol_error);
		unsigned unprovable = 0;
		cut_assert_equal_int(act_retry, runner_verdict(o, unprovable));
		cppcut_assert_equal(f.l0 + 4, f.stg->get_repl_last_lsn());		// the 4 verified batches stay, nothing is lost or re-seeded
		expect_prefix(f, 10, 4);
		// the retry from the kept cursor finishes the job
		const outcome o2 = follow(f, serve(f, f.stg->get_repl_last_lsn()));
		cut_assert_equal_int(op_repl_sync_wal::client_success, o2.result);
		expect_prefix(f, 10, 10);
		close_fixture(f);
	}

	void test_socket_genuine_unknown_reply_still_counts_toward_the_limit() {
		fixture f;
		open_fixture(f, 10);
		unsigned unprovable = 0;
		for (int i = 1; i <= 3; i++) {
			peer p(peer_send_then_close, "SERVER_ERROR something_new\r\n");
			start_peer(p);
			const outcome o = follow_over_socket(f, p, false);
			stop_peer(p);
			cut_assert_equal_int(op_repl_sync_wal::client_unknown_reply, o.result);
			// the 1st and 2nd are retried, the 3rd (unprovable_limit) re-seeds
			cut_assert_equal_int(i < 3 ? act_retry : act_reseed, runner_verdict(o, unprovable));
			cppcut_assert_equal(f.l0, f.stg->get_repl_last_lsn());
		}
		cppcut_assert_equal(static_cast<unsigned>(3), unprovable);
		close_fixture(f);
	}
	// }}}

	// {{{ classification of every result
	void test_classify_every_result() {
		string d;
		struct row { int result; slice_class sc; action act1; action act3; };
		const row rows[] = {
			{ op_repl_sync_wal::client_success, sc_ok, act_follow, act_follow },
			{ op_repl_sync_wal::client_protocol_error, sc_transport, act_retry, act_retry },
			{ op_repl_sync_wal::client_transport_error, sc_transport, act_retry, act_retry },
			{ op_repl_sync_wal::client_lsn_purged, sc_cursor_purged, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_lsn_ahead, sc_cursor_ahead, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_epoch_mismatch, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_master_id_mismatch, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_no_epoch, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_source_changed, sc_identity_changed, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_wire_fault, sc_wire_fault, act_reseed, act_reseed },
			{ op_repl_sync_wal::client_unknown_reply, sc_unprovable, act_retry, act_reseed },
			{ op_repl_sync_wal::client_not_supported, sc_unprovable, act_retry, act_reseed },
			{ op_repl_sync_wal::client_apply_error, sc_unprovable, act_retry, act_reseed },
			{ op_repl_sync_wal::client_server_error, sc_unprovable, act_retry, act_reseed },
		};
		for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
			const slice_class got = classify_slice(rows[i].result, "x", d);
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

	// {{{ the restore pushes the checkpoint only: no WAL tail
	// The tail of a restore source is the writes of its own open(); they address the
	// SOURCE's column family ids, and the destination recreates its metadata family at the
	// swap, so applying them failed ("Invalid column family specified in write batch").
	std::string run_push_client(bool skip_tail, int* rc) {
		storage_rocksdb* s = make_rocksdb(src_dir);
		for (int i = 0; i < 20; i++) {
			cut_assert_equal_int(0, set_key(s, "key" + boost::lexical_cast<string>(i), "value"));
		}
		shared_connection c(new connection_sstream("OK\r\nSWAPPED\r\nSTORED 0\r\n"));
		op_repl_snapshot_push* sp = new op_repl_snapshot_push(c, NULL, s);
		sp->set_skip_wal_tail(skip_tail);
		*rc = sp->run_client(0, 1);
		delete sp;
		const std::string out = static_cast<connection_sstream*>(c.get())->get_output();
		s->close();
		delete s;
		return out;
	}

	void test_restore_push_sends_no_wal_tail() {
		int rc = -1;
		const std::string out = run_push_client(true, &rc);
		cut_assert_equal_int(0, rc);
		cut_assert_true(out.find("WBATCH") == std::string::npos, cut_message("no WAL tail batch: [%s]", out.c_str()));
		cut_assert_true(out.find("WEND\r\n") != std::string::npos, cut_message("the tail is closed empty: [%s]", out.c_str()));
	}

	void test_default_push_still_sends_the_wal_tail() {
		int rc = -1;
		const std::string out = run_push_client(false, &rc);
		cut_assert_equal_int(0, rc);
		cut_assert_true(out.find("WBATCH") != std::string::npos, cut_message("the ordinary push keeps its tail: [%s]", out.c_str()));
	}
	// }}}

	// {{{ the restore mark and the strict empty rule of the destination
	std::string run_restore_client(const char* reply, int* rc, op_repl_snapshot_push::client_result* cr, bool dry = false) {
		storage_rocksdb* s = make_rocksdb(src_dir);
		cut_assert_equal_int(0, set_key(s, "key", "value"));
		shared_connection c(new connection_sstream(reply));
		op_repl_snapshot_push* sp = new op_repl_snapshot_push(c, NULL, s);
		sp->set_skip_wal_tail(true);
		sp->set_restore(true);
		sp->set_dry_run(dry);
		*rc = sp->run_client(0, 1);
		*cr = sp->get_client_result();
		delete sp;
		const std::string out = static_cast<connection_sstream*>(c.get())->get_output();
		s->close();
		delete s;
		return out;
	}

	void test_restore_request_carries_the_mark() {
		int rc = -1;
		op_repl_snapshot_push::client_result cr = op_repl_snapshot_push::client_result_none;
		const std::string out = run_restore_client("OK restore=1\r\nSWAPPED\r\nSTORED 0\r\n", &rc, &cr);
		cut_assert_equal_int(0, rc);
		cut_assert_true(out.find(" restore=1\r\n") != std::string::npos, cut_message("request: [%s]", out.c_str()));
		int r2 = -1;
		const std::string plain = run_push_client(true, &r2);
		cut_assert_true(plain.find("restore=1") == std::string::npos, cut_message("an ordinary push is unmarked: [%s]", plain.c_str()));
	}

	void test_restore_fails_closed_against_a_receiver_that_ignores_the_mark() {
		// an older receiver answers a plain OK (it applied the freshness tolerance): nothing may be sent
		int rc = 0;
		op_repl_snapshot_push::client_result cr = op_repl_snapshot_push::client_result_none;
		const std::string out = run_restore_client("OK\r\nSWAPPED\r\nSTORED 0\r\n", &rc, &cr);
		cut_assert_equal_int(-1, rc);
		cut_assert_equal_int(op_repl_snapshot_push::client_result_declined, cr);
		cut_assert_true(out.find("SNAPSHOT") == std::string::npos, cut_message("nothing sent: [%s]", out.c_str()));
		cut_assert_true(out.find("FILE") == std::string::npos);
	}

	void test_restore_dry_run_asks_and_sends_nothing() {
		int rc = -1;
		op_repl_snapshot_push::client_result cr = op_repl_snapshot_push::client_result_none;
		std::string out = run_restore_client("OK restore=1\r\n", &rc, &cr, true);
		cut_assert_equal_int(0, rc);
		cut_assert_true(out.find(" restore=1 dryrun=1\r\n") != std::string::npos, cut_message("request: [%s]", out.c_str()));
		cut_assert_true(out.find("SNAPSHOT") == std::string::npos, cut_message("nothing sent: [%s]", out.c_str()));
		// an older receiver (plain OK) never counts as accepting
		out = run_restore_client("OK\r\n", &rc, &cr, true);
		cut_assert_equal_int(-1, rc);
		cut_assert_equal_int(op_repl_snapshot_push::client_result_declined, cr);
		// a refusal is a refusal
		out = run_restore_client("SERVER_ERROR restore_destination_not_empty\r\n", &rc, &cr, true);
		cut_assert_equal_int(-1, rc);
		cut_assert_equal_int(op_repl_snapshot_push::client_result_declined, cr);
	}

	void test_restore_destination_rule() {
		typedef op_repl_snapshot_push P;
		cut_assert_true(P::restore_destination_is_empty(0, true, 0, true));
		cut_assert_false(P::restore_destination_is_empty(1, true, 0, true));		// a live key
		cut_assert_false(P::restore_destination_is_empty(0, true, 1, true));		// a tombstone
		cut_assert_false(P::restore_destination_is_empty(0, false, 0, true));		// tombstones unknown
		cut_assert_false(P::restore_destination_is_empty(0, true, 0, false));		// a write was taken once
	}

	int del_key(storage* s, const string& key) {
		storage::entry e;
		e.key = key;
		storage::result r;
		return s->remove(e, r, 0);
	}

	void test_pristine_ends_with_the_first_client_write() {
		storage_rocksdb* s = make_rocksdb(src_dir);
		cut_assert_true(s->is_pristine());
		s->close();
		delete s;
		s = make_rocksdb(src_dir);			// a restart changes nothing
		cut_assert_true(s->is_pristine());
		cut_assert_equal_int(0, set_key(s, "k", "v"));
		cut_assert_false(s->is_pristine());
		cut_assert_equal_int(0, del_key(s, "k"));
		cppcut_assert_equal(static_cast<uint32_t>(0), s->count());
		cut_assert_false(s->is_pristine());	// no key left, no tombstone: the history is what remains
		s->close();
		delete s;
		s = make_rocksdb(src_dir);
		cut_assert_false(s->is_pristine());	// and it survives a restart
		s->close();
		delete s;
	}

	void test_pristine_ends_with_a_delete_of_a_missing_key_or_a_truncate() {
		storage_rocksdb* s = make_rocksdb(src_dir);
		cut_assert_equal_int(0, del_key(s, "nothing"));
		cut_assert_false(s->is_pristine());
		s->close();
		delete s;
		cut_remove_path(src_dir, NULL);
		s = make_rocksdb(src_dir);
		cut_assert_true(s->is_pristine());
		cut_assert_equal_int(0, s->truncate(0));
		cut_assert_false(s->is_pristine());
		s->close();
		delete s;
	}

	// }}}

	// {{{ the tail drain: a retiring source serves up to S and says TAIL_END (standby_retire_policy.h)
	// the reply of a source that is retiring with last position `s`
	string serve_retiring(fixture& f, uint64_t cursor, uint64_t s, uint64_t max_batches = 1000) {
		char request[BUFSIZ];
		snprintf(request, sizeof(request), " %llu %s %s %llu %llu\r\n", (unsigned long long)cursor, f.mid.c_str(), f.epoch.c_str(),
			(unsigned long long)max_batches, (unsigned long long)(4 << 20));
		shared_connection sc(new connection_sstream(request));
		serving_sync_wal srv(sc, f.src);
		cut_assert_equal_int(0, srv._parse_text_server_parameters());
		srv.set_retire_tail(s);
		srv._run_server();
		return static_cast<connection_sstream*>(sc.get())->get_output();
	}

	void test_a_retiring_source_ends_its_reply_with_tail_end_and_the_follower_reaches_s_exactly() {
		fixture f;
		open_fixture(f, 10);
		const uint64_t s = f.src->get_latest_sequence_number();
		const string reply = serve_retiring(f, f.stg->get_repl_last_lsn(), s);
		const string tail = "TAIL_END " + boost::lexical_cast<string>(s) + "\r\nEND\r\n";
		cut_assert_equal_int(static_cast<int>(reply.size() - tail.size()), static_cast<int>(reply.rfind(tail)));
		const outcome o = follow(f, reply);
		cut_assert_equal_int(0, o.rc);
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cppcut_assert_equal(s, o.tail_end);
		cppcut_assert_equal(s, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 10);
		close_fixture(f);
	}

	void test_what_the_source_wrote_after_s_is_neither_sent_nor_counted() {
		// the node applied a successor's writes after its demotion, in its own numbering: not the history of S
		fixture f;
		open_fixture(f, 10);
		const uint64_t s = f.src->get_latest_sequence_number();
		for (int i = 10; i < 16; i++) {
			cut_assert_equal_int(0, set_key(f.src, "g" + boost::lexical_cast<string>(i), "later"));
		}
		cut_assert_true(f.src->get_latest_sequence_number() > s);
		const string reply = serve_retiring(f, f.stg->get_repl_last_lsn(), s);
		cut_assert_true(reply.find("later") == string::npos);
		// the EPOCH line names S as the source's position, not the node's latest
		const string epoch_line = "EPOCH " + f.epoch + " " + boost::lexical_cast<string>(s) + " ";
		cut_assert_true(reply.find(epoch_line) != string::npos);
		cut_assert_true(reply.find("MORE") == string::npos);
		const outcome o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cppcut_assert_equal(s, o.tail_end);
		cppcut_assert_equal(s, f.stg->get_repl_last_lsn());
		expect_prefix(f, 10, 10);
		cut_assert_false(has_key(f.stg, "g10"));
		close_fixture(f);
	}

	void test_a_reply_cut_by_the_bounds_has_more_and_no_tail_end_until_s_is_covered() {
		fixture f;
		open_fixture(f, 10);
		const uint64_t s = f.src->get_latest_sequence_number();
		const string first = serve_retiring(f, f.stg->get_repl_last_lsn(), s, 4);
		cut_assert_true(first.find("MORE\r\n") != string::npos);
		cut_assert_true(first.find("TAIL_END") == string::npos);
		outcome o = follow(f, first);
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cut_assert_true(o.more);
		cppcut_assert_equal(static_cast<uint64_t>(0), o.tail_end);
		cut_assert_true(f.stg->get_repl_last_lsn() < s);
		// asking again from where it is: the rest, then TAIL_END
		for (int i = 0; i < 5 && f.stg->get_repl_last_lsn() < s; i++) {
			o = follow(f, serve_retiring(f, f.stg->get_repl_last_lsn(), s, 4));
			cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		}
		cppcut_assert_equal(s, f.stg->get_repl_last_lsn());
		cppcut_assert_equal(s, o.tail_end);
		expect_prefix(f, 10, 10);
		close_fixture(f);
	}

	void test_a_follower_already_at_s_is_told_tail_end_at_once() {
		fixture f;
		open_fixture(f, 6);
		const uint64_t s = f.src->get_latest_sequence_number();
		cut_assert_equal_int(op_repl_sync_wal::client_success, follow(f, serve(f, f.stg->get_repl_last_lsn())).result);
		cppcut_assert_equal(s, f.stg->get_repl_last_lsn());
		const string reply = serve_retiring(f, s, s);
		cut_assert_true(reply.find("LSN ") == string::npos);
		const outcome o = follow(f, reply);
		cut_assert_equal_int(op_repl_sync_wal::client_success, o.result);
		cppcut_assert_equal(s, o.tail_end);
		cppcut_assert_equal(s, f.stg->get_repl_last_lsn());
		close_fixture(f);
	}

	void test_a_follower_past_s_is_refused_as_ahead() {
		fixture f;
		open_fixture(f, 6);
		const uint64_t s = f.src->get_latest_sequence_number();
		for (int i = 6; i < 9; i++) {
			cut_assert_equal_int(0, set_key(f.src, "g" + boost::lexical_cast<string>(i), "later"));
		}
		const string reply = serve_retiring(f, s + 1, s);
		cut_assert_true(reply.find("SERVER_ERROR lsn_ahead") != string::npos);
		cut_assert_true(reply.find("TAIL_END") == string::npos);
		close_fixture(f);
	}

	void test_a_source_that_is_not_retiring_never_says_tail_end() {
		fixture f;
		open_fixture(f, 5);
		const string reply = serve(f, f.stg->get_repl_last_lsn());
		cut_assert_true(reply.find("TAIL_END") == string::npos);
		const outcome o = follow(f, reply);
		cppcut_assert_equal(static_cast<uint64_t>(0), o.tail_end);
		close_fixture(f);
	}

	// a retiring reply of 4 batches with `edit` applied to it, followed by a fresh follower
	outcome follow_edited_tail(const std::string& what) {
		fixture f;
		open_fixture(f, 4);
		const uint64_t s = f.src->get_latest_sequence_number();
		const string good = serve_retiring(f, f.stg->get_repl_last_lsn(), s);
		const string tail = "TAIL_END " + boost::lexical_cast<string>(s) + "\r\n";
		const size_t at = good.rfind(tail);
		cut_assert_true(at != string::npos);
		string bad = good;
		if (what == "malformed") {
			bad.replace(at, tail.size(), "TAIL_END nonsense\r\n");
		} else if (what == "repeated") {
			bad.insert(at, tail);
		} else {
			// a batch after TAIL_END: the reply is not the tail of anything
			bad.insert(at + tail.size(), record(good, 0));
		}
		const outcome o = follow(f, bad);
		close_fixture(f);
		return o;
	}

	void test_a_malformed_tail_end_is_a_wire_fault() {
		const outcome o = follow_edited_tail("malformed");
		cut_assert_equal_int(op_repl_sync_wal::client_wire_fault, o.result);
		cut_assert_equal_string("tail_end_malformed", o.fault.c_str());
	}

	void test_a_repeated_tail_end_is_a_wire_fault() {
		const outcome o = follow_edited_tail("repeated");
		cut_assert_equal_int(op_repl_sync_wal::client_wire_fault, o.result);
		cut_assert_equal_string("duplicate_tail_end", o.fault.c_str());
	}

	void test_a_batch_after_tail_end_is_a_wire_fault() {
		const outcome o = follow_edited_tail("batch_after");
		cut_assert_equal_int(op_repl_sync_wal::client_wire_fault, o.result);
		cut_assert_equal_string("batch_after_tail_end", o.fault.c_str());
	}
	// }}}

	// {{{ a held copy after a restart (the process, not the policy): hold 1 and phase hold from the first status, nothing applied
	struct standby_process {
		string		config_path;
		volatile sig_atomic_t	stop;
		int			rc;
		pthread_t	thread;
		standby_process(): stop(0), rc(-1) {}
	};
	void* run_standby_process(void* arg) {
		standby_process* sp = static_cast<standby_process*>(arg);
		sp->rc = wal_standby::main_standby(sp->config_path.c_str(), &sp->stop);
		return NULL;
	}
	string read_whole(const string& path) {
		ifstream f(path.c_str());
		stringstream ss;
		ss << f.rdbuf();
		return ss.str();
	}
	// the value of `key=` in a status line, "" when the line has none
	string status_value(const string& line, const string& key) {
		const string k = " " + key + "=";
		const size_t b = line.find(k);
		if (b == string::npos) {
			return "";
		}
		const size_t e = line.find(' ', b + k.size());
		return line.substr(b + k.size(), e == string::npos ? string::npos : e - b - k.size());
	}

	void test_a_held_copy_is_held_from_the_first_status_after_a_restart() {
		const string root = "tmp_standby_hold_restart";
		cut_remove_path(root.c_str(), NULL);
		mkdir(root.c_str(), 0700);
		char cwd[4096];
		cut_assert_not_null(getcwd(cwd, sizeof(cwd)));
		const string dir = string(cwd) + "/" + root + "/p0";
		// a held copy of 5 keys, as the process before the restart left it
		{
			storage_rocksdb* s = make_rocksdb(dir.c_str());
			for (int i = 0; i < 5; i++) {
				cut_assert_equal_int(0, set_key(s, "k" + boost::lexical_cast<string>(i), "v" + boost::lexical_cast<string>(i)));
			}
			s->close();
			delete s;
		}
		const uint64_t cursor_before = [&]() {
			storage_rocksdb* s = make_rocksdb(dir.c_str());
			const uint64_t c = s->get_repl_last_lsn();
			s->close();
			delete s;
			return c;
		}();
		hold_record h;
		h.partition = 0;
		h.reason = "master_id_mismatch/not_continued";
		h.kind = hold_kind(h.reason);
		h.since_unix = time(NULL) - 100;
		h.master_id = "M1";
		h.cursor = cursor_before;
		{
			ofstream f((dir + "/" + kHoldFileName).c_str());
			f << format_hold(h);
		}
		standby_process sp;
		sp.config_path = string(cwd) + "/" + root + "/standby.conf";
		{
			ofstream f(sp.config_path.c_str());
			f << "mode = dial\nlisten = 127.0.0.1:" << (30000 + getpid() % 20000) << "\ncluster_id = c1\nallow_from = 127.0.0.0/8\n"
				<< "status_interval_s = 1\nblock_cache_mb = 8\nwrite_buffer_mb = 8\n[partition 0]\ndata_dir = " << dir << "\n";
		}
		cut_assert_equal_int(0, pthread_create(&sp.thread, NULL, &run_standby_process, &sp));
		// every status line the process writes says hold 1 and phase hold (there is no master: no hello will come); the file
		// is not there before the first line, and the first line is not a hold 0
		int reads = 0;
		string last;
		for (int i = 0; i < 400 && reads < 4; i++) {
			usleep(25000);
			const string line = read_whole(dir + "/" + kStatusFileName);
			if (line.empty() || line == last) {
				continue;
			}
			last = line;
			reads++;
			cut_assert_equal_string("1", status_value(line, "hold").c_str(), line.c_str());
			cut_assert_equal_string("hold", status_value(line, "phase").c_str(), line.c_str());
			cut_assert_equal_string("master_id_mismatch/not_continued", status_value(line, "hold_reason").c_str(), line.c_str());
		}
		sp.stop = 1;
		pthread_join(sp.thread, NULL);
		cppcut_assert_operator(1, <=, reads);
		cut_assert_equal_int(0, sp.rc);
		// the stop's last status is the hold too, and the hold record and the copy are as they were
		const string fin = read_whole(dir + "/" + kStatusFileName);
		cut_assert_equal_string("1", status_value(fin, "hold").c_str(), fin.c_str());
		cut_assert_equal_string("0", status_value(fin, "snapshots").c_str(), fin.c_str());
		hold_record again;
		cut_assert_equal_int(0, parse_hold(read_whole(dir + "/" + kHoldFileName), again));
		cut_assert_equal_int(static_cast<int>(h.since_unix), static_cast<int>(again.since_unix));
		storage_rocksdb* s = make_rocksdb(dir.c_str());
		cppcut_assert_equal(cursor_before, s->get_repl_last_lsn());
		for (int i = 0; i < 5; i++) {
			string v;
			cut_assert_true(has_key(s, "k" + boost::lexical_cast<string>(i), &v));
			cut_assert_equal_string(("v" + boost::lexical_cast<string>(i)).c_str(), v.c_str());
		}
		s->close();
		delete s;
		cut_remove_path(root.c_str(), NULL);
	}
	// }}}

	// {{{ the concurrent seed at the standby (docs/design-concurrent-seed.md §5.3b, §6.2, §8; PR 3)
	// A standby copy committed from a source's checkpoint (as a seed leaves it), with the record `following` names for it.
	struct seeded_copy {
		string		dir;			// the standby's partition directory
		uint64_t	cp_seq;
		string		epoch, master_id, src_incarnation, loc_incarnation;
		seeded_copy(): cp_seq(0) {}
	};
	int copy_files_flat(const string& from, const string& to) {
		DIR* d = opendir(from.c_str());
		if (d == NULL) {
			return -1;
		}
		struct dirent* e;
		int rc = 0;
		while (rc == 0 && (e = readdir(d)) != NULL) {
			const string n = e->d_name;
			if (n == "." || n == "..") {
				continue;
			}
			ifstream in((from + "/" + n).c_str(), ios::binary);
			ofstream out((to + "/" + n).c_str(), ios::binary);
			out << in.rdbuf();
			if (!in.good() && !in.eof()) {
				rc = -1;
			}
			out.close();
			if (!out) {
				rc = -1;
			}
		}
		closedir(d);
		return rc;
	}
	// `src` (open, with keys) is checkpointed and committed into a new standby directory `dir`; the copy is closed afterwards.
	void seed_copy_from(storage_rocksdb* src, const string& dir, seeded_copy& out) {
		string cp;
		uint64_t cp_seq = 0;
		cut_assert_equal_int(0, src->create_snapshot_checkpoint(cp, cp_seq));
		storage_rocksdb* fol = make_rocksdb(dir.c_str());
		string staging;
		cut_assert_equal_int(0, fol->prepare_snapshot_staging(staging));
		cut_assert_equal_int(0, copy_files_flat(cp, staging));
		cut_assert_equal_int(0, src->remove_snapshot_checkpoint(cp));
		cut_assert_equal_int(0, fol->commit_staged_snapshot(staging, cp_seq));
		out.dir = dir;
		out.cp_seq = cp_seq;
		out.epoch = fol->get_source_epoch();
		out.master_id = fol->get_master_id();
		out.src_incarnation = src->get_incarnation();
		out.loc_incarnation = fol->get_incarnation();
		cppcut_assert_equal(cp_seq, fol->get_repl_last_lsn());
		fol->close();
		delete fol;
	}
	state_record following_record(const seeded_copy& c, const string& spool) {
		state_record r;
		r.phase = state_record::phase_following;
		r.partition = 0;
		r.source = "127.0.0.1:1";
		r.epoch = c.epoch;
		r.incarnation = c.src_incarnation;
		r.master_id = c.master_id;
		r.local_incarnation = c.loc_incarnation;
		r.seed_seq = c.cp_seq;
		r.seeded_unix = time(NULL) - 10;
		r.seed_count = 1;
		r.spool = spool;
		return r;
	}
	void write_text(const string& path, const string& text) {
		ofstream f(path.c_str(), ios::binary);
		f << text;
	}
	// The batches the source wrote after `cursor`, as the reader would keep them.
	vector<wal_archive::record> wal_records_after(storage_rocksdb* src, uint64_t cursor) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > u;
		cut_assert_equal_int(0, src->get_updates_since(cursor, u, 0, 0, NULL, cursor));
		vector<wal_archive::record> out;
		for (size_t i = 0; i < u.size(); i++) {
			wal_archive::record r;
			r.lsn = u[i].first;
			r.count = u[i].second.Count();
			r.time_us = 1 + static_cast<int64_t>(i);
			r.data = u[i].second.Data();
			out.push_back(r);
		}
		return out;
	}
	// a spool directory of the attempt `attempt` with the records in `per_segment` groups
	void write_spool(const seeded_copy& c, storage_rocksdb* src, const string& attempt, const vector<wal_archive::record>& recs, size_t per_segment) {
		const string sdir = c.dir + "/seed-spool-" + attempt;
		mkdir(sdir.c_str(), 0700);
		wal_archive::identity id;
		id.epoch = c.epoch;
		id.incarnation = c.src_incarnation;
		id.master_id = c.master_id;
		for (size_t i = 0; i < recs.size(); i += per_segment) {
			vector<wal_archive::record> g(recs.begin() + i, recs.begin() + std::min(recs.size(), i + per_segment));
			string path, err;
			cut_assert_equal_int(0, wal_archive::write_segment(sdir, id, g, 1000 + static_cast<int64_t>(i), path, err));
		}
	}
	size_t count_spool_dirs(const string& dir) {
		size_t n = 0;
		DIR* d = opendir(dir.c_str());
		if (d == NULL) {
			return 0;
		}
		struct dirent* e;
		while ((e = readdir(d)) != NULL) {
			if (string(e->d_name).compare(0, 11, "seed-spool-") == 0) {
				n++;
			}
		}
		closedir(d);
		return n;
	}

	struct standby_run {
		string			root, dir, conf;
		standby_process	sp;
	};
	// starts the pull-mode standby on `dir` (its source does not answer); returns once `done` holds or `max_ms` passed
	void run_standby_until(standby_run& r, const string& dir, const string& extra_conf, std::function<bool()> done, int max_ms) {
		char cwd[4096];
		cut_assert_not_null(getcwd(cwd, sizeof(cwd)));
		r.sp.config_path = dir + ".conf";
		{
			ofstream f(r.sp.config_path.c_str());
			f << "status_interval_s = 1\nblock_cache_mb = 8\nwrite_buffer_mb = 8\nretry_initial_ms = 100\nretry_max_ms = 200\nconnect_timeout_ms = 200\n"
				<< extra_conf << "[partition 0]\nsource = 127.0.0.1:1\ndata_dir = " << dir << "\n";
		}
		cut_assert_equal_int(0, pthread_create(&r.sp.thread, NULL, &run_standby_process, &r.sp));
		for (int i = 0; i < max_ms / 25; i++) {
			usleep(25000);
			if (done()) {
				break;
			}
		}
		r.sp.stop = 1;
		pthread_join(r.sp.thread, NULL);
		cut_assert_equal_int(0, r.sp.rc);
	}

	// ACCEPTANCE CONDITION OF THE CONCURRENT SEED: a standby that is FOLLOWING and is upgraded (restarted on the new binary,
	// which reads the record an older binary wrote) keeps following: no new snapshot, no spool, no hold, the record is as it was.
	void test_a_following_standby_upgraded_to_this_build_follows_and_does_not_reseed() {
		const string root = "tmp_standby_upgrade_noreseed";
		cut_remove_path(root.c_str(), NULL);
		mkdir(root.c_str(), 0700);
		char cwd[4096];
		cut_assert_not_null(getcwd(cwd, sizeof(cwd)));
		const string dir = string(cwd) + "/" + root + "/p0";
		storage_rocksdb* src = make_rocksdb(src_dir);
		for (int i = 0; i < 5; i++) {
			cut_assert_equal_int(0, set_key(src, "k" + boost::lexical_cast<string>(i), "v" + boost::lexical_cast<string>(i)));
		}
		seeded_copy c;
		seed_copy_from(src, dir, c);
		// the record exactly as a binary without the spool key wrote it
		const state_record rec = following_record(c, "");
		const string old_text = format_state(rec);
		cut_assert_null(strstr(old_text.c_str(), "spool"));
		write_text(dir + "/" + kStateFileName, old_text);
		standby_run r;
		run_standby_until(r, dir, "seed_concurrent_wal = auto\n", [&]() {
			const string line = read_whole(dir + "/" + kStatusFileName);
			return !line.empty() && status_value(line, "phase") != "starting" && status_value(line, "phase") != "";
		}, 5000);
		usleep(500000);
		// (the loop above stopped the process: one more run shows the same on a second start)
		standby_run r2;
		run_standby_until(r2, dir, "", [&]() { return false; }, 1500);
		const string fin = read_whole(dir + "/" + kStatusFileName);
		cut_assert_equal_string("0", status_value(fin, "snapshots").c_str(), fin.c_str());
		cut_assert_equal_string("0", status_value(fin, "hold").c_str(), fin.c_str());
		cut_assert_not_null(strstr(fin.c_str(), "phase="));
		cut_assert_null(strstr(fin.c_str(), "phase=seeding"));
		cut_assert_null(strstr(fin.c_str(), "spool_bytes"));
		cut_assert_equal_string(old_text.c_str(), read_whole(dir + "/" + kStateFileName).c_str());
		cppcut_assert_equal(static_cast<size_t>(0), count_spool_dirs(dir));
		storage_rocksdb* s = make_rocksdb(dir.c_str());
		cppcut_assert_equal(c.cp_seq, s->get_repl_last_lsn());
		cut_assert_equal_string(c.loc_incarnation.c_str(), s->get_incarnation().c_str());
		s->close();
		delete s;
		src->close();
		delete src;
		cut_remove_path(root.c_str(), NULL);
	}

	// §5.3b: a restart while the record names a spool applies its durable segments first (the source may have purged them),
	// clears the record, removes the directory, and the follower goes on from the cursor.
	void test_a_restart_during_the_replay_applies_the_spool_and_clears_the_record() {
		const string root = "tmp_standby_spool_resume";
		cut_remove_path(root.c_str(), NULL);
		mkdir(root.c_str(), 0700);
		char cwd[4096];
		cut_assert_not_null(getcwd(cwd, sizeof(cwd)));
		const string dir = string(cwd) + "/" + root + "/p0";
		storage_rocksdb* src = make_rocksdb(src_dir);
		for (int i = 0; i < 5; i++) {
			cut_assert_equal_int(0, set_key(src, "k" + boost::lexical_cast<string>(i), "v" + boost::lexical_cast<string>(i)));
		}
		seeded_copy c;
		seed_copy_from(src, dir, c);
		// the writes after the checkpoint: what the reader spooled before the process stopped
		for (int i = 0; i < 12; i++) {
			cut_assert_equal_int(0, set_key(src, "g" + boost::lexical_cast<string>(i), "w" + boost::lexical_cast<string>(i)));
		}
		const uint64_t latest = src->get_latest_sequence_number();
		const vector<wal_archive::record> recs = wal_records_after(src, c.cp_seq);
		cppcut_assert_equal(static_cast<size_t>(12), recs.size());
		write_spool(c, src, "A1", recs, 5);
		// a spool of an attempt that never committed is of no use and is removed at the start
		write_spool(c, src, "A0", vector<wal_archive::record>(recs.begin(), recs.begin() + 2), 2);
		write_text(dir + "/" + kStateFileName, format_state(following_record(c, "A1")));
		standby_run r;
		run_standby_until(r, dir, "", [&]() {
			state_record now;
			return parse_state(read_whole(dir + "/" + kStateFileName), now) == 0 && now.spool.empty();
		}, 8000);
		state_record after;
		cut_assert_equal_int(0, parse_state(read_whole(dir + "/" + kStateFileName), after));
		cut_assert_equal_string("", after.spool.c_str());
		cut_assert_equal_int(state_record::phase_following, after.phase);
		cppcut_assert_equal(c.cp_seq, after.seed_seq);
		cppcut_assert_equal(static_cast<size_t>(0), count_spool_dirs(dir));
		const string fin = read_whole(dir + "/" + kStatusFileName);
		cut_assert_equal_string("0", status_value(fin, "snapshots").c_str(), fin.c_str());
		cut_assert_equal_string("0", status_value(fin, "hold").c_str(), fin.c_str());
		storage_rocksdb* s = make_rocksdb(dir.c_str());
		cppcut_assert_equal(latest, s->get_repl_last_lsn());
		for (int i = 0; i < 12; i++) {
			string v;
			cut_assert_true(has_key(s, "g" + boost::lexical_cast<string>(i), &v));
			cut_assert_equal_string(("w" + boost::lexical_cast<string>(i)).c_str(), v.c_str());
		}
		for (int i = 0; i < 5; i++) {
			cut_assert_true(has_key(s, "k" + boost::lexical_cast<string>(i)));
		}
		s->close();
		delete s;
		src->close();
		delete src;
		cut_remove_path(root.c_str(), NULL);
	}

	// A bit flipped in a spool segment on the standby's disk is an abort, not an apply (S5): the copy keeps the valid prefix
	// (the segments before it), is HELD with the named reason, and the record no longer names the spool.
	void test_a_corrupt_spool_segment_holds_the_copy_at_its_valid_prefix() {
		const string root = "tmp_standby_spool_corrupt";
		cut_remove_path(root.c_str(), NULL);
		mkdir(root.c_str(), 0700);
		char cwd[4096];
		cut_assert_not_null(getcwd(cwd, sizeof(cwd)));
		const string dir = string(cwd) + "/" + root + "/p0";
		storage_rocksdb* src = make_rocksdb(src_dir);
		cut_assert_equal_int(0, set_key(src, "k0", "v0"));
		seeded_copy c;
		seed_copy_from(src, dir, c);
		for (int i = 0; i < 9; i++) {
			cut_assert_equal_int(0, set_key(src, "g" + boost::lexical_cast<string>(i), "w" + boost::lexical_cast<string>(i)));
		}
		const vector<wal_archive::record> recs = wal_records_after(src, c.cp_seq);
		cppcut_assert_equal(static_cast<size_t>(9), recs.size());
		write_spool(c, src, "A1", recs, 3);
		// flip a byte in the middle of the LAST segment's body
		vector<string> names;
		cut_assert_equal_int(0, seed_spool::seed_wal_spool::list_segments(dir + "/seed-spool-A1", names));
		cppcut_assert_equal(static_cast<size_t>(3), names.size());
		{
			const string path = dir + "/seed-spool-A1/" + names.back();
			string bytes = read_whole(path);
			bytes[bytes.size() / 2] ^= 0x55;
			write_text(path, bytes);
		}
		write_text(dir + "/" + kStateFileName, format_state(following_record(c, "A1")));
		standby_run r;
		run_standby_until(r, dir, "", [&]() {
			return status_value(read_whole(dir + "/" + kStatusFileName), "hold") == "1";
		}, 8000);
		const string fin = read_whole(dir + "/" + kStatusFileName);
		cut_assert_equal_string("1", status_value(fin, "hold").c_str(), fin.c_str());
		cut_assert_not_null(strstr(read_whole(dir + "/" + kHoldFileName).c_str(), "seed_spool_replay:"));
		state_record after;
		cut_assert_equal_int(0, parse_state(read_whole(dir + "/" + kStateFileName), after));
		cut_assert_equal_string("", after.spool.c_str());
		storage_rocksdb* s = make_rocksdb(dir.c_str());
		// the first two segments (6 batches) were applied, nothing of the damaged one
		cppcut_assert_equal(recs[5].last_lsn(), s->get_repl_last_lsn());
		cut_assert_true(has_key(s, "g5"));
		cut_assert_false(has_key(s, "g6"));
		s->close();
		delete s;
		src->close();
		delete src;
		cut_remove_path(root.c_str(), NULL);
	}
	// }}}

	// {{{ "busy space": the source has no room for a concurrent seed, so the next attempt is the serial seed
	// A master as the standby sees it up to the refusal: `stats` names its identity, repl_snapshot is answered `reply`.
	// Pull mode: the standby connects here. Reverse dial: this side dials `standby_port`, as the master does.
	struct refusing_master {
		int					listen_fd, port, standby_port;
		string				reply;
		pthread_t			th;
		pthread_mutex_t		mu;
		vector<string>		snapshots;		// the repl_snapshot request lines
		string				epoch;
		int					stop;
		refusing_master(const string& r): listen_fd(-1), port(0), standby_port(0), reply(r), epoch("e1"), stop(0) {
			pthread_mutex_init(&this->mu, NULL);
		}
		~refusing_master() { pthread_mutex_destroy(&this->mu); }
		bool stopping() { return __atomic_load_n(&this->stop, __ATOMIC_SEQ_CST) != 0; }
		vector<string> requests() {
			pthread_mutex_lock(&this->mu);
			const vector<string> v = this->snapshots;
			pthread_mutex_unlock(&this->mu);
			return v;
		}
		void set_epoch(const string& e) {
			pthread_mutex_lock(&this->mu);
			this->epoch = e;
			pthread_mutex_unlock(&this->mu);
		}
		string current_epoch() {
			pthread_mutex_lock(&this->mu);
			const string e = this->epoch;
			pthread_mutex_unlock(&this->mu);
			return e;
		}
	};
	// one line, the newline stripped; false = the peer closed or the fake is stopping
	bool fake_read_line(refusing_master& m, int fd, string& line) {
		line.clear();
		while (!m.stopping()) {
			struct pollfd pf = { fd, POLLIN, 0 };
			if (poll(&pf, 1, 50) <= 0) {
				continue;
			}
			char ch;
			if (read(fd, &ch, 1) != 1) {
				return false;
			}
			if (ch == '\n') {
				return true;
			}
			if (ch != '\r') {
				line += ch;
			}
		}
		return false;
	}
	void fake_write(int fd, const string& s) {
		(void)send(fd, s.data(), s.size(), MSG_NOSIGNAL);
	}
	string fake_stats(refusing_master& m) {
		return "STAT rocksdb_source_epoch " + m.current_epoch() + "\r\nSTAT rocksdb_incarnation i1\r\nSTAT rocksdb_master_id m1\r\nEND\r\n";
	}
	void fake_record(refusing_master& m, const string& line) {
		pthread_mutex_lock(&m.mu);
		m.snapshots.push_back(line);
		pthread_mutex_unlock(&m.mu);
	}
	static void* refusing_pull_main(void* arg) {
		refusing_master& m = *static_cast<refusing_master*>(arg);
		while (!m.stopping()) {
			struct pollfd pf = { m.listen_fd, POLLIN, 0 };
			if (poll(&pf, 1, 50) <= 0) {
				continue;
			}
			const int fd = accept(m.listen_fd, NULL, NULL);
			if (fd < 0) {
				continue;
			}
			string line;
			while (fake_read_line(m, fd, line)) {
				if (line == "stats") {
					fake_write(fd, fake_stats(m));
				} else if (line.compare(0, 14, "repl_snapshot ") == 0) {
					fake_record(m, line);
					fake_write(fd, m.reply);
					break;
				} else {
					break;
				}
			}
			close(fd);
		}
		return NULL;
	}
	int fake_connect(int port) {
		const int fd = socket(AF_INET, SOCK_STREAM, 0);
		struct sockaddr_in a;
		memset(&a, 0, sizeof(a));
		a.sin_family = AF_INET;
		a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		a.sin_port = htons(port);
		if (connect(fd, reinterpret_cast<struct sockaddr*>(&a), sizeof(a)) != 0) {
			close(fd);
			return -1;
		}
		return fd;
	}
	static void* refusing_dial_main(void* arg) {
		refusing_master& m = *static_cast<refusing_master*>(arg);
		while (!m.stopping()) {
			const int ctl = fake_connect(m.standby_port);
			if (ctl < 0) {
				usleep(50000);
				continue;
			}
			const string id = " cid " + m.current_epoch() + " i1 m1";
			fake_write(ctl, "repl_dial 0" + id + "\r\n");
			string line;
			while (fake_read_line(m, ctl, line)) {
				if (line == "stats") {
					fake_write(ctl, fake_stats(m));
					continue;
				}
				istringstream is(line);
				string verb, partition, gen, attempt;
				is >> verb >> partition >> gen >> attempt;
				if (verb != "repl_snapshot_request") {
					continue;		// repl_dial_ok
				}
				fake_write(ctl, "OK\r\n");
				const int snap = fake_connect(m.standby_port);
				if (snap < 0) {
					break;
				}
				fake_write(snap, "repl_dial_snapshot 0" + id + " " + gen + " " + attempt + "\r\n");
				string request;
				if (fake_read_line(m, snap, request)) {
					fake_record(m, request);
					fake_write(snap, m.reply);
				}
				close(snap);
			}
			close(ctl);
		}
		return NULL;
	}

	struct refused_run {
		vector<string>	requests;
		string			status;
	};
	bool offers_seed_token(const string& request) {
		return request.find(" seed ") != string::npos;
	}
	// The standby seeds against a source that refuses every snapshot with `reply` until it has asked `asks` times.
	// `change_epoch`: the source is another history after the first refusal.
	void run_against_refusing_master(bool dial, const string& reply, size_t asks, bool change_epoch, refused_run& out) {
		const string root = "tmp_standby_busy_space";
		cut_remove_path(root.c_str(), NULL);
		mkdir(root.c_str(), 0700);
		char cwd[4096];
		cut_assert_not_null(getcwd(cwd, sizeof(cwd)));
		const string dir = string(cwd) + "/" + root + "/p0";
		signal(SIGPIPE, SIG_IGN);

		refusing_master m(reply);
		m.listen_fd = socket(AF_INET, SOCK_STREAM, 0);
		cut_assert_operator(m.listen_fd, >=, 0);
		struct sockaddr_in a;
		memset(&a, 0, sizeof(a));
		a.sin_family = AF_INET;
		a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		cut_assert_equal_int(0, bind(m.listen_fd, reinterpret_cast<struct sockaddr*>(&a), sizeof(a)));
		socklen_t l = sizeof(a);
		cut_assert_equal_int(0, getsockname(m.listen_fd, reinterpret_cast<struct sockaddr*>(&a), &l));
		m.port = ntohs(a.sin_port);

		standby_process sp;
		sp.config_path = dir + ".conf";
		{
			ofstream f(sp.config_path.c_str());
			f << "status_interval_s = 1\nblock_cache_mb = 8\nwrite_buffer_mb = 8\nretry_initial_ms = 100\nretry_max_ms = 100\n"
				<< "reseed_min_interval_s = 0\n";
			if (dial) {
				// the port just bound is free again for the standby: the fake master dials it
				close(m.listen_fd);
				m.listen_fd = -1;
				m.standby_port = m.port;
				f << "mode = dial\nlisten = 127.0.0.1:" << m.standby_port << "\ncluster_id = cid\nallow_from = 127.0.0.1/32\n"
					<< "[partition 0]\ndata_dir = " << dir << "\n";
			} else {
				cut_assert_equal_int(0, listen(m.listen_fd, 4));
				f << "[partition 0]\nsource = 127.0.0.1:" << m.port << "\ndata_dir = " << dir << "\n";
			}
		}
		cut_assert_equal_int(0, pthread_create(&m.th, NULL, dial ? &refusing_dial_main : &refusing_pull_main, &m));
		cut_assert_equal_int(0, pthread_create(&sp.thread, NULL, &run_standby_process, &sp));
		bool changed = false;
		for (int i = 0; i < 800 && m.requests().size() < asks; i++) {
			usleep(5000);
			if (change_epoch && !changed && m.requests().size() >= 1) {
				m.set_epoch("e2");
				changed = true;
			}
		}
		out.requests = m.requests();
		// the status file is written once a second: wait for the next one
		usleep(1500000);
		out.status = read_whole(dir + "/" + kStatusFileName);
		// one line per partition: its last field must not keep the newline
		out.status = out.status.substr(0, out.status.find('\n'));
		sp.stop = 1;
		pthread_join(sp.thread, NULL);
		__atomic_store_n(&m.stop, 1, __ATOMIC_SEQ_CST);
		pthread_join(m.th, NULL);
		if (m.listen_fd >= 0) {
			close(m.listen_fd);
		}
		cut_remove_path(root.c_str(), NULL);
		cut_assert_equal_int(0, sp.rc);
		cut_assert_operator_int(static_cast<int>(out.requests.size()), >=, static_cast<int>(asks));
	}
	void assert_space_refusal_goes_serial(bool dial) {
		refused_run r;
		run_against_refusing_master(dial, "SERVER_ERROR busy space\r\n", 3, false, r);
		cut_assert_true(offers_seed_token(r.requests[0]));
		for (size_t i = 1; i < r.requests.size(); i++) {
			cut_assert_false(offers_seed_token(r.requests[i]), cut_message("%s", r.requests[i].c_str()));
		}
		// counted once: the serial attempts answered the same are not concurrent seeds
		cut_assert_equal_string("source_no_space:1", status_value(r.status, "seed_aborted").c_str(), cut_message("%s", r.status.c_str()));
	}
	void test_standby_refused_busy_space_asks_for_the_serial_seed_next() {
		assert_space_refusal_goes_serial(false);
	}
	void test_dial_standby_refused_busy_space_asks_for_the_serial_seed_next() {
		assert_space_refusal_goes_serial(true);
	}
	void test_standby_refused_plain_busy_keeps_the_offer() {
		refused_run r;
		run_against_refusing_master(false, "SERVER_ERROR busy\r\n", 3, false, r);
		for (size_t i = 0; i < r.requests.size(); i++) {
			cut_assert_true(offers_seed_token(r.requests[i]));
		}
		cut_assert_null(strstr(r.status.c_str(), "source_no_space"));
	}
	void test_standby_offers_again_to_another_source_history() {
		refused_run r;
		run_against_refusing_master(false, "SERVER_ERROR busy space\r\n", 4, true, r);
		// the first request at e1 and the first at e2 offer; nothing else does
		size_t offers = 0;
		for (size_t i = 0; i < r.requests.size(); i++) {
			offers += offers_seed_token(r.requests[i]) ? 1 : 0;
		}
		cut_assert_equal_int(2, static_cast<int>(offers));
	}
	// }}}
}
