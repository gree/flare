// S0 / T0 verification experiments for docs/design-durable-key-count.md.
// Standalone (RocksDB only, no flare code, no production behaviour change).
//
// Build (RocksDB 8.3.2):
//   R=<rocksdb-8.3.2 prefix>
//   g++ -std=c++17 -O1 -I$R/include durable_count_t0.cc -o durable_count_t0 \
//       -L$R/lib -Wl,-rpath,$R/lib -lrocksdb -lpthread
// Run:  ./durable_count_t0 <workdir> [e1|e2|e3|e4|e5|all]
//
// The counter model is the design's: shard keys "__flare_live_count_<i>" in the
// default family, int64 little-endian add merge operator, one Merge per
// key-creating/deleting WriteBatch.  "scan" = number of non-"__flare_" keys.
#include <rocksdb/db.h>
#include <rocksdb/merge_operator.h>
#include <rocksdb/options.h>
#include <rocksdb/utilities/checkpoint.h>
#include <rocksdb/write_batch.h>
#include <rocksdb/convenience.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>
#include <atomic>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <random>
#include <string>
#include <thread>
#include <vector>
#include <sys/stat.h>
#include <shared_mutex>
#include <rocksdb/table_properties.h>

using namespace rocksdb;
using std::string;

static const int S = 16;
static std::atomic<long> g_partial_calls{0}, g_full_calls{0}, g_partial_false{0};
static bool g_partial_enabled = true;

static string enc(int64_t v) { string s(8, 0); memcpy(&s[0], &v, 8); return s; }
static int64_t dec(const Slice& s) { int64_t v = 0; if (s.size() == 8) memcpy(&v, s.data(), 8); return v; }

class AddOp : public MergeOperator {
public:
	explicit AddOp(const char* name = "flare_int64_add") : _name(name) {}
	bool FullMergeV2(const MergeOperationInput& in, MergeOperationOutput* out) const override {
		g_full_calls++;
		int64_t v = in.existing_value ? dec(*in.existing_value) : 0;
		for (auto& op : in.operand_list) v += dec(op);
		out->new_value = enc(v);
		return true;
	}
	bool PartialMerge(const Slice&, const Slice& l, const Slice& r, string* nv, Logger*) const override {
		g_partial_calls++;
		if (!g_partial_enabled) { g_partial_false++; return false; }
		*nv = enc(dec(l) + dec(r));
		return true;
	}
	const char* Name() const override { return _name; }
private:
	const char* _name;
};

static string shard_key(int i) { return "__flare_live_count_" + std::to_string(i); }

struct Db {
	DB* db = nullptr;
	std::vector<ColumnFamilyHandle*> cfs;  // 0 = default, 1 = meta
};

static Options base_options(std::shared_ptr<MergeOperator> mo) {
	Options o;
	o.create_if_missing = true;
	o.create_missing_column_families = true;
	o.merge_operator = mo;
	o.write_buffer_size = 1 << 20;     // small: many flushes
	o.max_write_buffer_number = 3;
	o.level0_file_num_compaction_trigger = 4;
	o.enable_blob_files = true;        // flare keeps values in blob files
	o.min_blob_size = 64;
	return o;
}

static Status open_db(const string& path, std::shared_ptr<MergeOperator> mo, Db* d,
	WALRecoveryMode wm = WALRecoveryMode::kPointInTimeRecovery, bool ro = false) {
	Options o = base_options(mo);
	o.wal_recovery_mode = wm;
	std::vector<ColumnFamilyDescriptor> des;
	ColumnFamilyOptions co(o);
	des.emplace_back(kDefaultColumnFamilyName, co);
	des.emplace_back("meta", co);
	Status s;
	if (ro) {
		s = DB::OpenForReadOnly(DBOptions(o), path, des, &d->cfs, &d->db);
	} else {
		s = DB::Open(DBOptions(o), path, des, &d->cfs, &d->db);
	}
	return s;
}
static void close_db(Db* d) {
	for (auto* h : d->cfs) d->db->DestroyColumnFamilyHandle(h);
	d->cfs.clear();
	delete d->db;
	d->db = nullptr;
}

// Returns false + message if a shard is unreadable.
static bool count_sum(Db& d, int64_t* sum, string* err, const Snapshot* sn = nullptr) {
	ReadOptions ro; ro.snapshot = sn;
	*sum = 0;
	for (int i = 0; i < S; i++) {
		string v;
		Status s = d.db->Get(ro, d.cfs[0], shard_key(i), &v);
		if (s.IsNotFound()) continue;
		if (!s.ok()) { *err = "Get(shard " + std::to_string(i) + "): " + s.ToString(); return false; }
		*sum += dec(v);
	}
	return true;
}
static string g_scan_status;
static int64_t count_scan(Db& d, const Snapshot* sn = nullptr) {
	ReadOptions ro; ro.snapshot = sn;
	std::unique_ptr<Iterator> it(d.db->NewIterator(ro, d.cfs[0]));
	int64_t n = 0;
	for (it->SeekToFirst(); it->Valid(); it->Next())
		if (it->key().ToString().compare(0, 8, "__flare_") != 0) n++;
	g_scan_status = it->status().ToString();
	return n;
}

// One W: create or delete a key, with the delta in the same batch.
// Writers own disjoint key ranges (as the slot lock would make the existence
// probe exact), so the delta is decided by the writer's own model.
static void writer_loop(Db* d, int tid, std::atomic<bool>* stop, bool sync, long maxops, int inc = 0) {
	std::mt19937_64 rng(tid * 7919 + 1);
	std::vector<bool> present(20000, false);
	WriteOptions wo; wo.sync = sync;
	for (long n = 0; !stop->load() && n < maxops; n++) {
		int k = rng() % present.size();
		string key = "k" + std::to_string(inc) + "_" + std::to_string(tid) + "_" + std::to_string(k);
		WriteBatch b;
		string val(100 + rng() % 200, 'v');
		if (!present[k]) {
			b.Put(d->cfs[0], key, val);
			b.Put(d->cfs[1], key, "meta");
			b.Merge(d->cfs[0], shard_key((tid + k) % S), enc(+1));
			present[k] = true;
		} else if (rng() % 3 == 0) {
			b.Delete(d->cfs[0], key);
			b.Merge(d->cfs[0], shard_key((tid + k) % S), enc(-1));
			present[k] = false;
		} else {
			b.Put(d->cfs[0], key, val);  // overwrite: delta 0, no Merge
		}
		Status s = d->db->Write(wo, &b);
		if (!s.ok()) { fprintf(stderr, "write failed: %s\n", s.ToString().c_str()); return; }
	}
}

static int g_fail = 0;
#define CHECK(c, ...) do { if (!(c)) { g_fail++; printf("  FAIL: "); printf(__VA_ARGS__); printf("\n"); } } while (0)
static void note(const char* fmt, ...) __attribute__((format(printf,1,2)));
static void note(const char* fmt, ...) { va_list a; va_start(a, fmt); printf("  "); vprintf(fmt, a); printf("\n"); va_end(a); }

static string rmrf(const string& p) { string c = "rm -rf '" + p + "'"; (void)!system(c.c_str()); return p; }

static bool verify(const string& path, const char* what, std::shared_ptr<MergeOperator> mo,
	WALRecoveryMode wm = WALRecoveryMode::kPointInTimeRecovery, bool ro = false, int64_t* out = nullptr) {
	Db d;
	Status s = open_db(path, mo, &d, wm, ro);
	if (!s.ok()) { printf("  [%s] open failed: %s\n", what, s.ToString().c_str()); g_fail++; return false; }
	int64_t sum; string err;
	bool ok = count_sum(d, &sum, &err);
	int64_t scan = count_scan(d);
	if (!ok) { printf("  [%s] %s\n", what, err.c_str()); g_fail++; close_db(&d); return false; }
	if (sum != scan) { printf("  [%s] MISMATCH sum=%lld scan=%lld\n", what, (long long)sum, (long long)scan); g_fail++; }
	if (out) *out = scan;
	close_db(&d);
	return sum == scan;
}

// ---------------------------------------------------------------- E1
static void e1(const string& wd) {
	printf("E1 PartialMerge / operand collapse\n");
	auto mo = std::make_shared<AddOp>();
	for (int variant = 0; variant < 2; variant++) {
		g_partial_enabled = (variant == 0);
		g_partial_calls = g_full_calls = g_partial_false = 0;
		string path = rmrf(wd + "/e1_" + std::to_string(variant));
		Db d; Status s = open_db(path, mo, &d);
		CHECK(s.ok(), "open %s", s.ToString().c_str());
		int64_t expect = 0;
		// 200 operands on one shard key across 20 flushes
		for (int f = 0; f < 20; f++) {
			for (int i = 0; i < 10; i++) {
				WriteBatch b;
				b.Put(d.cfs[0], "k" + std::to_string(f * 10 + i), "v");
				b.Merge(d.cfs[0], shard_key(0), enc(+1));
				d.db->Write(WriteOptions(), &b);
				expect++;
			}
			d.db->Flush(FlushOptions(), d.cfs[0]);
		}
		string v; int64_t sum; string err;
		count_sum(d, &sum, &err);
		CHECK(sum == expect, "sum %lld != %lld before compaction", (long long)sum, (long long)expect);
		std::string nsst; d.db->GetProperty(d.cfs[0], "rocksdb.num-files-at-level0", &nsst);
		note("variant=%s: L0 files before compaction=%s", variant == 0 ? "PartialMerge=true" : "PartialMerge=false", nsst.c_str());
		d.db->CompactRange(CompactRangeOptions(), d.cfs[0], nullptr, nullptr);
		count_sum(d, &sum, &err);
		CHECK(sum == expect, "sum %lld != %lld after compaction", (long long)sum, (long long)expect);
		// After full compaction operands should have collapsed onto a base value:
		ReadOptions ro; PinnableSlice ps;
		GetMergeOperandsOptions mop; mop.expected_max_number_of_operands = 1000;
		std::vector<PinnableSlice> ops(1000); int n = 0;
		s = d.db->GetMergeOperands(ro, d.cfs[0], shard_key(0), ops.data(), &mop, &n);
		note("after full compaction: GetMergeOperands status=%s operands=%d; partial calls=%ld full calls=%ld partial-returned-false=%ld",
			s.ToString().c_str(), n, g_partial_calls.load(), g_full_calls.load(), g_partial_false.load());
		// mixed: delete-after-merge on same key set, negative total
		{
			WriteBatch b; b.Merge(d.cfs[0], shard_key(0), enc(-expect - 5));
			d.db->Write(WriteOptions(), &b);
			count_sum(d, &sum, &err);
			CHECK(sum == -5, "negative sum %lld", (long long)sum);
			WriteBatch b2; b2.Merge(d.cfs[0], shard_key(0), enc(5));
			d.db->Write(WriteOptions(), &b2);
		}
		// Value size of the shard: int64 wrap / malformed record handling by the operator is OURS:
		{
			WriteBatch b; b.Merge(d.cfs[0], shard_key(1), "xyz");   // malformed 3-byte operand
			d.db->Write(WriteOptions(), &b);
			string out; Status gs = d.db->Get(ReadOptions(), d.cfs[0], shard_key(1), &out);
			note("malformed 3-byte operand: Get=%s value_len=%zu dec=%lld (operator treats size!=8 as 0 -> must be rejected by OUR validation)",
				gs.ToString().c_str(), out.size(), (long long)dec(out));
		}
		{
			WriteBatch b; b.Merge(d.cfs[0], shard_key(2), enc(INT64_MAX));
			b.Merge(d.cfs[0], shard_key(2), enc(1));
			d.db->Write(WriteOptions(), &b);
			string out; d.db->Get(ReadOptions(), d.cfs[0], shard_key(2), &out);
			note("INT64_MAX+1 in the operator: result=%lld (signed overflow wraps unless the operator checks; design requires saturating/refusing)", (long long)dec(out));
		}
		close_db(&d);
	}
	g_partial_enabled = true;
}

// ---------------------------------------------------------------- E2 crash (SIGKILL of a writer process)
static void child_writer(const string& path, bool sync, int nthreads, int inc) {
	auto mo = std::make_shared<AddOp>();
	Db d;
	Status s = open_db(path, mo, &d);
	if (!s.ok()) _exit(3);
	std::atomic<bool> stop{false};
	std::vector<std::thread> th;
	for (int t = 0; t < nthreads; t++) th.emplace_back(writer_loop, &d, t, &stop, sync, 1L << 40, inc);
	// big multi-op batch loop on its own thread: atomicity of a batch of many creates
	th.emplace_back([&] {
		long gen = 0;
		while (true) {
			WriteBatch b;
			for (int i = 0; i < 500; i++) b.Put(d.cfs[0], "big" + std::to_string(inc) + "_" + std::to_string(gen) + "_" + std::to_string(i), string(300, 'b'));
			b.Merge(d.cfs[0], shard_key(15), enc(500));
			d.db->Write(WriteOptions(), &b);
			gen++;
		}
	});
	for (auto& t : th) t.join();
	_exit(0);
}

static void e2(const string& wd) {
	printf("E2 crash consistency (SIGKILL of a multi-thread writer, reopen, sum==scan)\n");
	auto mo = std::make_shared<AddOp>();
	std::mt19937 rng(42);
	for (int sync = 0; sync < 2; sync++) {
		int trials = sync ? 15 : 30, good = 0;
		string path = rmrf(wd + "/e2_" + std::to_string(sync));
		for (int t = 0; t < trials; t++) {
			pid_t p = fork();
			if (p == 0) child_writer(path, sync, 6, t + 1);
			usleep(150000 + rng() % 600000);   // let it write, flush and compact for a while
			kill(p, SIGKILL);
			int st; waitpid(p, &st, 0);
			int64_t scan = -1;
			if (verify(path, ("e2 sync=" + std::to_string(sync) + " trial " + std::to_string(t)).c_str(), mo,
				WALRecoveryMode::kPointInTimeRecovery, false, &scan)) good++;
			if (t == trials - 1) note("final scan=%lld", (long long)scan);
		}
		note("sync_writes=%d: %d/%d kills reopened with sum==scan", sync, good, trials);
		CHECK(good == trials, "inconsistent after crash");
	}
}

// ---------------------------------------------------------------- E3 WAL replay (no flush) + torn WAL tail
static void e3(const string& wd) {
	printf("E3 WAL replay: merge operands only in the WAL; torn WAL tail\n");
	auto mo = std::make_shared<AddOp>();
	string path = rmrf(wd + "/e3");
	{
		Options o = base_options(mo);
		o.write_buffer_size = 256 << 20;   // no flush: everything is only in the WAL
		o.avoid_flush_during_shutdown = true;
		DB* db; std::vector<ColumnFamilyHandle*> h;
		std::vector<ColumnFamilyDescriptor> des{{kDefaultColumnFamilyName, ColumnFamilyOptions(o)}, {"meta", ColumnFamilyOptions(o)}};
		Status s = DB::Open(DBOptions(o), path, des, &h, &db);
		CHECK(s.ok(), "open %s", s.ToString().c_str());
		for (int i = 0; i < 5000; i++) {
			WriteBatch b;
			b.Put(h[0], "k" + std::to_string(i), string(150, 'x'));
			b.Merge(h[0], shard_key(i % S), enc(+1));
			db->Write(WriteOptions(), &b);
		}
		// do NOT flush; leak the handle like a kill (no destructor => no flush, but WAL buffer is in the kernel)
		// simulate kill: fork-free approach: copy the DB dir (WAL included) while open, then close normally
		string cp = "cp -a '" + path + "' '" + path + "_kill'";
		(void)!system(cp.c_str());
		for (auto* x : h) db->DestroyColumnFamilyHandle(x);
		delete db;
	}
	string killed = path + "_kill";
	int64_t scan = -1;
	CHECK(verify(killed, "e3 replay of a copied-while-open dir", mo, WALRecoveryMode::kPointInTimeRecovery, false, &scan), "replay");
	note("after WAL replay the count is %lld (expected 5000)", (long long)scan);
	CHECK(scan == 5000, "replayed count %lld", (long long)scan);
	// torn tail: truncate the newest WAL at many offsets, in each recovery mode
	for (WALRecoveryMode wm : {WALRecoveryMode::kPointInTimeRecovery, WALRecoveryMode::kTolerateCorruptedTailRecords, WALRecoveryMode::kAbsoluteConsistency}) {
		const char* wn = wm == WALRecoveryMode::kPointInTimeRecovery ? "PointInTime" : wm == WALRecoveryMode::kTolerateCorruptedTailRecords ? "TolerateCorruptedTail" : "AbsoluteConsistency";
		int ok_open = 0, fail_open = 0, consistent = 0, total = 0;
		for (int cut = 1; cut <= 40; cut++) {
			string t = rmrf(wd + "/e3_torn");
			string c = "cp -a '" + path + "_kill' '" + t + "'";
			(void)!system(c.c_str());
			// find the WAL
			string wal;
			string ls = "ls '" + t + "'/*.log > '" + wd + "/wal_name' 2>/dev/null";
			(void)!system(ls.c_str());
			FILE* f = fopen((wd + "/wal_name").c_str(), "r");
			char buf[1024] = {0}; string last;
			while (f && fgets(buf, sizeof buf, f)) last = buf;
			if (f) fclose(f);
			while (!last.empty() && (last.back() == '\n')) last.pop_back();
			struct stat st; stat(last.c_str(), &st);
			off_t newsz = st.st_size - (cut * 997 + cut) % (st.st_size / 2 + 1);   // cut a variable amount from the tail
			if (truncate(last.c_str(), newsz) != 0) continue;
			total++;
			Db d;
			Status s = open_db(t, mo, &d, wm);
			if (!s.ok()) { fail_open++; continue; }
			ok_open++;
			int64_t sum; string err; count_sum(d, &sum, &err);
			int64_t sc = count_scan(d);
			if (sum == sc) consistent++;
			else printf("  [e3 %s cut=%d] MISMATCH sum=%lld scan=%lld\n", wn, cut, (long long)sum, (long long)sc);
			close_db(&d);
		}
		note("recovery_mode=%s: %d torn WALs: opened=%d refused=%d, of opened sum==scan in %d", wn, total, ok_open, fail_open, consistent);
		CHECK(consistent == ok_open, "torn WAL left an inexact count (%s)", wn);
	}
}

// ---------------------------------------------------------------- E4 checkpoint
static void e4(const string& wd) {
	printf("E4 checkpoint contents (taken while writers are active)\n");
	auto mo = std::make_shared<AddOp>();
	string path = rmrf(wd + "/e4");
	Db d; Status s = open_db(path, mo, &d);
	CHECK(s.ok(), "open");
	std::atomic<bool> stop{false};
	std::vector<std::thread> th;
	for (int t = 0; t < 4; t++) th.emplace_back(writer_loop, &d, t, &stop, false, 1L << 40, 0);
	usleep(500000);
	for (int round = 0; round < 3; round++) {
		string cpdir = rmrf(wd + "/e4_cp" + std::to_string(round));
		Checkpoint* cp; Checkpoint::Create(d.db, &cp);
		uint64_t seq = 0;
		s = cp->CreateCheckpoint(cpdir, round == 0 ? 0 : 1 << 30 /* log_size_for_flush: never flush => WAL files are linked/copied */, &seq);
		delete cp;
		CHECK(s.ok(), "checkpoint %s", s.ToString().c_str());
		note("checkpoint %d: seq=%llu", round, (unsigned long long)seq);
		int64_t scan;
		verify(cpdir, ("e4 cp rw " + std::to_string(round)).c_str(), mo, WALRecoveryMode::kPointInTimeRecovery, false, &scan);
		verify(cpdir, ("e4 cp read-only " + std::to_string(round)).c_str(), mo, WALRecoveryMode::kPointInTimeRecovery, true, &scan);
		usleep(200000);
	}
	// read-only open WITHOUT the merge operator
	{
		string cpdir = wd + "/e4_cp1";
		Db r;
		Status s2 = open_db(cpdir, nullptr, &r, WALRecoveryMode::kPointInTimeRecovery, true);
		note("checkpoint opened read-only WITHOUT operator: open=%s", s2.ToString().c_str());
		if (s2.ok()) {
			string v; Status g = r.db->Get(ReadOptions(), r.cfs[0], shard_key(0), &v);
			note("  Get(shard) without operator: %s", g.ToString().c_str());
			int64_t sc = count_scan(r);
			note("  scan still works: %lld", (long long)sc);
			close_db(&r);
		}
	}
	stop = true;
	for (auto& t : th) t.join();
	close_db(&d);
}

// ---------------------------------------------------------------- E5 rolling skew
static void e5(const string& wd) {
	printf("E5 rolling skew\n");
	auto mo = std::make_shared<AddOp>();
	// (a) NEW binary opens an OLD DB (no merge records, no counter)
	{
		string path = rmrf(wd + "/e5a");
		Db d; Status s = open_db(path, nullptr, &d);   // old binary: no operator
		for (int i = 0; i < 1000; i++) d.db->Put(WriteOptions(), d.cfs[0], "k" + std::to_string(i), "v");
		d.db->Flush(FlushOptions(), d.cfs[0]);
		close_db(&d);
		Db n; s = open_db(path, mo, &n);
		note("(a) new binary on old DB: open=%s", s.ToString().c_str());
		string v; Status g = n.db->Get(ReadOptions(), n.cfs[0], shard_key(0), &v);
		note("    Get(shard) on an old DB: %s (must mean state=absent -> unknown)", g.ToString().c_str());
		// start emitting and then roll back to the old binary
		for (int i = 1000; i < 1100; i++) {
			WriteBatch b; b.Put(n.cfs[0], "k" + std::to_string(i), "v"); b.Merge(n.cfs[0], shard_key(0), enc(1));
			n.db->Write(WriteOptions(), &b);
		}
		close_db(&n);
	}
	// (b) OLD binary (no operator) on a DB with merge records: in the WAL, in SST, after compaction
	for (int where = 0; where < 3; where++) {
		const char* names[] = {"merge records only in the WAL", "merge operands in an SST (flushed)", "merge operands + old binary compaction"};
		string path = rmrf(wd + "/e5b" + std::to_string(where));
		{
			Options o = base_options(mo);
			if (where == 0) o.write_buffer_size = 256 << 20;
			Db d; open_db(path, mo, &d);
			for (int i = 0; i < 300; i++) {
				WriteBatch b; b.Put(d.cfs[0], "k" + std::to_string(i), "v"); b.Merge(d.cfs[0], shard_key(i % 4), enc(1));
				d.db->Write(WriteOptions(), &b);
			}
			if (where >= 1) d.db->Flush(FlushOptions(), d.cfs[0]);
			close_db(&d);   // clean close flushes memtables unless avoided; (0) is thus also an SST case, so also try crash copy below
		}
		Db o_; Status s = open_db(path, nullptr, &o_);
		note("(b%d) old binary on DB with %s: open=%s", where, names[where], s.ToString().c_str());
		if (s.ok()) {
			string v; Status g = o_.db->Get(ReadOptions(), o_.cfs[0], "k5", &v);
			note("     Get(data key)=%s", g.ToString().c_str());
			g = o_.db->Get(ReadOptions(), o_.cfs[0], shard_key(0), &v);
			note("     Get(shard) without operator=%s", g.ToString().c_str());
			int64_t sc = count_scan(o_);
			note("     scan (non-reserved keys)=%lld (expected 300), iterator status=%s", (long long)sc, g_scan_status.c_str());
			// old binary keeps writing and compacting
			Status w = Status::OK();
			for (int i = 300; i < 600; i++) w = o_.db->Put(WriteOptions(), o_.cfs[0], "k" + std::to_string(i), "v");
			note("     old binary Put=%s", w.ToString().c_str());
			Status f = o_.db->Flush(FlushOptions(), o_.cfs[0]);
			note("     old binary Flush=%s", f.ToString().c_str());
			Status c = o_.db->CompactRange(CompactRangeOptions(), o_.cfs[0], nullptr, nullptr);
			note("     old binary CompactRange=%s", c.ToString().c_str());
			Status w2 = o_.db->Put(WriteOptions(), o_.cfs[0], "after", "v");
			note("     Put after compaction=%s", w2.ToString().c_str());
			close_db(&o_);
		}
	}
	// (c) old binary on a CRASHED DB whose WAL holds merge records (replay without operator)
	{
		string path = rmrf(wd + "/e5c");
		Options o = base_options(mo); o.write_buffer_size = 256 << 20;
		{
			DB* db; std::vector<ColumnFamilyHandle*> h;
			std::vector<ColumnFamilyDescriptor> des{{kDefaultColumnFamilyName, ColumnFamilyOptions(o)}, {"meta", ColumnFamilyOptions(o)}};
			DB::Open(DBOptions(o), path, des, &h, &db);
			for (int i = 0; i < 300; i++) {
				WriteBatch b; b.Put(h[0], "k" + std::to_string(i), "v"); b.Merge(h[0], shard_key(i % 4), enc(1));
				db->Write(WriteOptions(), &b);
			}
			string cp = "cp -a '" + path + "' '" + path + "_crash'";
			(void)!system(cp.c_str());
			for (auto* x : h) db->DestroyColumnFamilyHandle(x);
			delete db;
		}
		for (WALRecoveryMode wm : {WALRecoveryMode::kPointInTimeRecovery, WALRecoveryMode::kTolerateCorruptedTailRecords,
			WALRecoveryMode::kAbsoluteConsistency, WALRecoveryMode::kSkipAnyCorruptedRecords}) {
			const char* wn = wm == WALRecoveryMode::kPointInTimeRecovery ? "PointInTime(default)" : wm == WALRecoveryMode::kTolerateCorruptedTailRecords ? "TolerateCorruptedTail"
				: wm == WALRecoveryMode::kAbsoluteConsistency ? "AbsoluteConsistency" : "SkipAnyCorruptedRecords";
			string t = rmrf(wd + "/e5c_try");
			string c = "cp -a '" + path + "_crash' '" + t + "'";
			(void)!system(c.c_str());
			Db d; Status s = open_db(t, nullptr, &d, wm);
			note("(c) OLD binary (no operator) replaying a WAL with merge records, wal_recovery_mode=%s: open=%s", wn, s.ToString().c_str());
			if (s.ok()) {
				int64_t sc = count_scan(d);
				note("     scan=%lld (expected 300) iterator status=%s", (long long)sc, g_scan_status.c_str());
				Status f = d.db->Flush(FlushOptions(), d.cfs[0]);
				note("     Flush after replay=%s", f.ToString().c_str());
				close_db(&d);
				int64_t scan2 = -1;
				Db n; Status ns = open_db(t, mo, &n);
				if (ns.ok()) { scan2 = count_scan(n); close_db(&n); }
				note("     the NEW binary reopening what the old binary replayed+flushed sees %lld keys (data lost beyond the first merge batch if < 300)", (long long)scan2);
			}
		}
	}
	// (d) operator NAME mismatch
	{
		string path = rmrf(wd + "/e5d");
		Db d; open_db(path, mo, &d);
		WriteBatch b; b.Put(d.cfs[0], "k", "v"); b.Merge(d.cfs[0], shard_key(0), enc(1));
		d.db->Write(WriteOptions(), &b);
		d.db->Flush(FlushOptions(), d.cfs[0]);
		close_db(&d);
		auto other = std::make_shared<AddOp>("some_other_name");
		Db d2; Status s = open_db(path, other, &d2);
		note("(d) reopen with a different operator name: open=%s", s.ToString().c_str());
		if (s.ok()) close_db(&d2);
	}
}


// Operator variants for E6.
class StrictOp : public MergeOperator {   // returns false on malformed/overflow
public:
	bool FullMergeV2(const MergeOperationInput& in, MergeOperationOutput* out) const override {
		int64_t v = 0;
		if (in.existing_value) { if (in.existing_value->size() != 8) return false; v = dec(*in.existing_value); }
		for (auto& op : in.operand_list) {
			if (op.size() != 8) return false;
			if (__builtin_add_overflow(v, dec(op), &v)) return false;
		}
		out->new_value = enc(v);
		return true;
	}
	bool PartialMerge(const Slice&, const Slice& l, const Slice& r, string* nv, Logger*) const override {
		int64_t v; if (l.size() != 8 || r.size() != 8 || __builtin_add_overflow(dec(l), dec(r), &v)) return false;
		*nv = enc(v); return true;
	}
	const char* Name() const override { return "flare_int64_add"; }
};
static const int64_t POISON = INT64_MIN;
class TotalOp : public MergeOperator {    // never fails: malformed/overflow -> sticky POISON sentinel
public:
	static int64_t add(int64_t a, const Slice& b) {
		if (a == POISON || b.size() != 8) return POISON;
		int64_t x = dec(b), r;
		if (x == POISON || __builtin_add_overflow(a, x, &r)) return POISON;
		return r;
	}
	bool FullMergeV2(const MergeOperationInput& in, MergeOperationOutput* out) const override {
		int64_t v = 0;
		if (in.existing_value) v = in.existing_value->size() == 8 ? dec(*in.existing_value) : POISON;
		for (auto& op : in.operand_list) v = add(v, op);
		out->new_value = enc(v); return true;
	}
	bool PartialMerge(const Slice&, const Slice& l, const Slice& r, string* nv, Logger*) const override {
		*nv = enc(add(l.size() == 8 ? dec(l) : POISON, r)); return true;
	}
	const char* Name() const override { return "flare_int64_add"; }
};

// ---------------------------------------------------------------- E6 operator that fails / total operator
static void e6(const string& wd) {
	printf("E6 what a failing merge operator does; a total operator with a poison sentinel\n");
	{
		auto mo = std::make_shared<StrictOp>();
		string path = rmrf(wd + "/e6a");
		Db d; open_db(path, mo, &d);
		WriteBatch b; b.Put(d.cfs[0], "k1", "v"); b.Merge(d.cfs[0], shard_key(0), enc(INT64_MAX));
		b.Merge(d.cfs[0], shard_key(0), enc(5));
		Status ws = d.db->Write(WriteOptions(), &b);
		note("StrictOp: Write of an overflowing pair=%s (merge is lazy: the write itself succeeds)", ws.ToString().c_str());
		string v; Status g = d.db->Get(ReadOptions(), d.cfs[0], shard_key(0), &v);
		note("StrictOp: Get(shard)=%s", g.ToString().c_str());
		Status f = d.db->Flush(FlushOptions(), d.cfs[0]);
		note("StrictOp: Flush=%s", f.ToString().c_str());
		Status w2 = d.db->Put(WriteOptions(), d.cfs[0], "k2", "v");
		note("StrictOp: later ordinary Put=%s", w2.ToString().c_str());
		Status c = d.db->CompactRange(CompactRangeOptions(), d.cfs[0], nullptr, nullptr);
		note("StrictOp: CompactRange=%s", c.ToString().c_str());
		Status w3 = d.db->Put(WriteOptions(), d.cfs[0], "k3", "v");
		note("StrictOp: Put after the failed compaction=%s  (8.3.2: no background error; the unmerged operands are kept and every Get of the key stays Corruption)", w3.ToString().c_str());
		close_db(&d);
	}
	{
		auto mo = std::make_shared<TotalOp>();
		string path = rmrf(wd + "/e6b");
		Db d; open_db(path, mo, &d);
		WriteBatch b; b.Put(d.cfs[0], "k1", "v"); b.Merge(d.cfs[0], shard_key(0), enc(INT64_MAX)); b.Merge(d.cfs[0], shard_key(0), enc(5));
		b.Merge(d.cfs[0], shard_key(1), "xyz"); b.Merge(d.cfs[0], shard_key(2), enc(3));
		d.db->Write(WriteOptions(), &b);
		d.db->Flush(FlushOptions(), d.cfs[0]);
		Status c = d.db->CompactRange(CompactRangeOptions(), d.cfs[0], nullptr, nullptr);
		Status w = d.db->Put(WriteOptions(), d.cfs[0], "k2", "v");
		note("TotalOp: flush+compaction with overflow and malformed operands: compact=%s, later Put=%s", c.ToString().c_str(), w.ToString().c_str());
		for (int i = 0; i < 3; i++) { string v; d.db->Get(ReadOptions(), d.cfs[0], shard_key(i), &v);
			note("TotalOp: shard %d = %lld%s", i, (long long)dec(v), dec(v) == POISON ? " (POISON -> open must reject)" : ""); }
		// poison is sticky across later good operands
		WriteBatch b2; b2.Merge(d.cfs[0], shard_key(0), enc(-5));
		d.db->Write(WriteOptions(), &b2);
		string v; d.db->Get(ReadOptions(), d.cfs[0], shard_key(0), &v);
		note("TotalOp: poison after a later -5 = %lld (sticky: %s)", (long long)dec(v), dec(v) == POISON ? "yes" : "NO");
		close_db(&d);
	}
}

// ---------------------------------------------------------------- E7 audit: sum at a snapshot == scan at the same snapshot, writers running
static void e7(const string& wd) {
	printf("E7 audit without a write pause: sum(shards)@SN == scan@SN while writers run\n");
	auto mo = std::make_shared<AddOp>();
	string path = rmrf(wd + "/e7");
	Db d; open_db(path, mo, &d);
	std::atomic<bool> stop{false};
	std::vector<std::thread> th;
	for (int t = 0; t < 6; t++) th.emplace_back(writer_loop, &d, t, &stop, false, 1L << 40, 0);
	int bad = 0, n = 12;
	for (int i = 0; i < n; i++) {
		usleep(100000);
		const Snapshot* sn = d.db->GetSnapshot();
		int64_t sum; string err; count_sum(d, &sum, &err, sn);
		int64_t scan = count_scan(d, sn);
		d.db->ReleaseSnapshot(sn);
		if (sum != scan) { bad++; printf("  [e7] MISMATCH sum=%lld scan=%lld\n", (long long)sum, (long long)scan); }
		if (i == n - 1) note("last audit: sum=%lld scan=%lld", (long long)sum, (long long)scan);
	}
	stop = true; for (auto& t : th) t.join();
	note("%d/%d audits equal", n - bad, n);
	CHECK(bad == 0, "audit mismatch");
	close_db(&d);
}

// ---------------------------------------------------------------- E8 online backfill (design 6.2) racing writers, with kills
static void e8(const string& wd) {
	printf("E8 online backfill of an old copy while writers run (design 6.2), then kill/restart\n");
	auto mo = std::make_shared<AddOp>();
	string path = rmrf(wd + "/e8");
	const int OLD = 120000, T = 6;
	{   // old copy: no counter, no merge records
		Db d; open_db(path, nullptr, &d);
		WriteBatch b;
		for (int i = 0; i < OLD; i++) { b.Put(d.cfs[0], "old_" + std::to_string(i), string(120, 'o')); if (i % 1000 == 999) { d.db->Write(WriteOptions(), &b); b.Clear(); } }
		close_db(&d);
	}
	Db d; Status s = open_db(path, mo, &d);
	CHECK(s.ok(), "open");
	std::shared_mutex wholelock;           // the "short write exclusion" of 6.2 step 1
	std::atomic<bool> emit{false}, stop{false};
	std::vector<std::thread> th;
	for (int t = 0; t < T; t++) th.emplace_back([&, t] {
		std::mt19937_64 rng(t + 99);
		std::vector<bool> oldp(OLD, true);       // thread t owns old keys i % T == t
		std::vector<bool> newp(20000, false);
		while (!stop) {
			std::shared_lock<std::shared_mutex> lk(wholelock);
			bool e = emit.load();
			WriteBatch b; int64_t delta = 0;
			if (rng() % 2) {  // touch an old key I own: delete or recreate
				int i = (rng() % (OLD / T)) * T + t; string key = "old_" + std::to_string(i);
				if (oldp[i]) { b.Delete(d.cfs[0], key); delta = -1; oldp[i] = false; }
				else { b.Put(d.cfs[0], key, string(120, 'n')); delta = +1; oldp[i] = true; }
			} else {
				int i = rng() % newp.size(); string key = "new_" + std::to_string(t) + "_" + std::to_string(i);
				if (!newp[i]) { b.Put(d.cfs[0], key, "v"); delta = +1; newp[i] = true; }
				else if (rng() % 2) { b.Delete(d.cfs[0], key); delta = -1; newp[i] = false; }
				else b.Put(d.cfs[0], key, "v2");
			}
			if (e && delta) b.Merge(d.cfs[0], shard_key((t + (int)(rng() % 7)) % S), enc(delta));
			d.db->Write(WriteOptions(), &b);
		}
	});
	usleep(200000);
	// step 1: exclusion, state + zeros, emission on, snapshot
	const Snapshot* sn;
	{
		std::unique_lock<std::shared_mutex> lk(wholelock);
		WriteBatch b; b.Put(d.cfs[0], "__flare_live_count_state", "backfilling:1");
		for (int i = 0; i < S; i++) b.Put(d.cfs[0], shard_key(i), enc(0));
		d.db->Write(WriteOptions(), &b);
		emit = true;
		sn = d.db->GetSnapshot();
	}
	usleep(100000);
	// step 3: the background scan of SN while writers continue
	int64_t C = count_scan(d, sn);
	d.db->ReleaseSnapshot(sn);
	// step 4: ready
	{
		WriteBatch b; b.Merge(d.cfs[0], shard_key(0), enc(C)); b.Put(d.cfs[0], "__flare_live_count_state", "ready");
		d.db->Write(WriteOptions(), &b);
	}
	note("C (count at SN)=%lld", (long long)C);
	// writers keep running; audit under snapshot several times
	int bad = 0;
	for (int i = 0; i < 6; i++) {
		usleep(80000);
		const Snapshot* s2 = d.db->GetSnapshot();
		int64_t sum; string err; count_sum(d, &sum, &err, s2); int64_t scan = count_scan(d, s2);
		d.db->ReleaseSnapshot(s2);
		if (sum != scan) { bad++; printf("  [e8] MISMATCH sum=%lld scan=%lld\n", (long long)sum, (long long)scan); }
	}
	stop = true; for (auto& t : th) t.join();
	note("post-ready audits under load: %d/6 equal", 6 - bad);
	CHECK(bad == 0, "backfill left an inexact count");
	close_db(&d);
	verify(path, "e8 final reopen", mo);
	// crash during step 3: state=backfilling must be visible, the counter is meaningless -> open must not use it
	{
		string p2 = rmrf(wd + "/e8b");
		Db o; open_db(p2, nullptr, &o);
		for (int i = 0; i < 1000; i++) o.db->Put(WriteOptions(), o.cfs[0], "old_" + std::to_string(i), "v");
		close_db(&o);
		Db n; open_db(p2, mo, &n);
		WriteBatch b; b.Put(n.cfs[0], "__flare_live_count_state", "backfilling:1");
		for (int i = 0; i < S; i++) b.Put(n.cfs[0], shard_key(i), enc(0));
		n.db->Write(WriteOptions(), &b);
		WriteBatch w; w.Put(n.cfs[0], "newkey", "v"); w.Merge(n.cfs[0], shard_key(3), enc(1)); n.db->Write(WriteOptions(), &w);
		close_db(&n);   // "crash" before step 4
		Db r; open_db(p2, mo, &r);
		string st; r.db->Get(ReadOptions(), r.cfs[0], "__flare_live_count_state", &st);
		int64_t sum; string err; count_sum(r, &sum, &err);
		note("crash before step 4: state=%s sum=%lld scan=%lld -> sum != scan, so the state (not the sum) is what open must trust", st.c_str(), (long long)sum, (long long)count_scan(r));
		CHECK(st == "backfilling:1" && sum != count_scan(r), "state must still say backfilling");
		close_db(&r);
	}
}

// ---------------------------------------------------------------- E9 downgrade purge: make a merged DB safe for an old binary
static void e9(const string& wd) {
	printf("E9 downgrade purge: Delete counter keys, flush, full compaction, then the OLD binary\n");
	auto mo = std::make_shared<AddOp>();
	string path = rmrf(wd + "/e9");
	{
		Db d; open_db(path, mo, &d);
		for (int i = 0; i < 400; i++) {
			WriteBatch b; b.Put(d.cfs[0], "k" + std::to_string(i), "v"); b.Merge(d.cfs[0], shard_key(i % S), enc(1));
			d.db->Write(WriteOptions(), &b);
			if (i % 100 == 99) d.db->Flush(FlushOptions(), d.cfs[0]);
		}
		// purge
		WriteBatch p; for (int i = 0; i < S; i++) p.Delete(d.cfs[0], shard_key(i)); p.Delete(d.cfs[0], "__flare_live_count_state");
		d.db->Write(WriteOptions(), &p);
		d.db->Flush(FlushOptions(), d.cfs[0]);
		CompactRangeOptions co; co.bottommost_level_compaction = BottommostLevelCompaction::kForce;
		Status c = d.db->CompactRange(co, d.cfs[0], nullptr, nullptr);
		TablePropertiesCollection tp; d.db->GetPropertiesOfAllTables(d.cfs[0], &tp);
		uint64_t ops = 0; for (auto& kv : tp) ops += kv.second->num_merge_operands;
		note("purge: compact=%s, merge operands left in SSTs=%llu", c.ToString().c_str(), (unsigned long long)ops);
		CHECK(ops == 0, "operands left");
		close_db(&d);
	}
	Db o; Status s = open_db(path, nullptr, &o);
	note("OLD binary on the purged DB: open=%s", s.ToString().c_str());
	if (s.ok()) { int64_t sc = count_scan(o); note("scan=%lld (expected 400) iterator=%s", (long long)sc, g_scan_status.c_str());
		CHECK(sc == 400 && g_scan_status == "OK", "old binary cannot read the purged DB");
		Status w = o.db->Put(WriteOptions(), o.cfs[0], "x", "v"); Status c = o.db->CompactRange(CompactRangeOptions(), o.cfs[0], nullptr, nullptr);
		note("old binary Put=%s CompactRange=%s", w.ToString().c_str(), c.ToString().c_str());
		close_db(&o); }
}

int main(int argc, char** argv) {
	if (argc < 2) { fprintf(stderr, "usage: %s workdir [e1..e9|all]\n", argv[0]); return 2; }
	string wd = argv[1]; mkdir(wd.c_str(), 0755);
	string which = argc > 2 ? argv[2] : "all";
	printf("RocksDB %d.%d.%d\n", ROCKSDB_MAJOR, ROCKSDB_MINOR, ROCKSDB_PATCH);
	if (which == "all" || which == "e1") e1(wd);
	if (which == "all" || which == "e2") e2(wd);
	if (which == "all" || which == "e3") e3(wd);
	if (which == "all" || which == "e4") e4(wd);
	if (which == "all" || which == "e5") e5(wd);
	if (which == "all" || which == "e6") e6(wd);
	if (which == "all" || which == "e7") e7(wd);
	if (which == "all" || which == "e8") e8(wd);
	if (which == "all" || which == "e9") e9(wd);
	printf(g_fail ? "RESULT: %d FAILURES\n" : "RESULT: all checks passed\n", g_fail);
	return g_fail ? 1 : 0;
}
