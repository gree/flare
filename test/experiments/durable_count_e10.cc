// E10 for docs/design-durable-key-count.md (5.7.5): does an extra (empty) column
// family `__flare_count_v1` make the pre-S1 flared open paths refuse the DB?
// Standalone (RocksDB only), test code only; no production behaviour change.
//
// Build (RocksDB 8.3.2):
//   R=<rocksdb-8.3.2 prefix>
//   g++ -std=c++17 -O1 -I$R/include durable_count_e10.cc -o durable_count_e10 \
//       -L$R/lib -Wl,-rpath,$R/lib -lrocksdb -lpthread
// Run:  ./durable_count_e10 <workdir>
//
// The "old binary" open paths are copies of the code at the tags (identical in
// v0.1.0-rc67/rc68/rc80/rc81 and HEAD for the three seams below):
//   legacy : DB::Open(options, path, &db)                    (rc1..rc40, default CF only)
//   open_db: storage_rocksdb::_open_db  = ListColumnFamilies, then keep ONLY
//            {default, flare_repl_meta}, DB::Open            (rc67..HEAD)
//   ro_all : open_read_only_all_cfs = ListColumnFamilies (ALL), OpenForReadOnly
//   replay : wal_archive.cc replay = ListColumnFamilies (ALL), DB::Open
#include <rocksdb/db.h>
#include <rocksdb/merge_operator.h>
#include <rocksdb/options.h>
#include <rocksdb/write_batch.h>
#include <rocksdb/convenience.h>
#include <rocksdb/utilities/checkpoint.h>
#include <dirent.h>
#include <sys/wait.h>
#include <memory>
#include <sys/stat.h>
#include <unistd.h>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>
using namespace rocksdb;
using std::string;
using std::vector;

static const char* kMeta = "flare_repl_meta";
static const char* kMarker = "__flare_count_v1";
static string enc(int64_t v) { string s(8, 0); memcpy(&s[0], &v, 8); return s; }
static int64_t dec(const Slice& s) { int64_t v = 0; if (s.size() == 8) memcpy(&v, s.data(), 8); return v; }
struct AddOp : MergeOperator {
	bool FullMergeV2(const MergeOperationInput& in, MergeOperationOutput* out) const override {
		int64_t v = in.existing_value ? dec(*in.existing_value) : 0;
		for (auto& op : in.operand_list) v += dec(op);
		out->new_value = enc(v); return true;
	}
	bool PartialMerge(const Slice&, const Slice& l, const Slice& r, string* nv, Logger*) const override { *nv = enc(dec(l) + dec(r)); return true; }
	const char* Name() const override { return "flare_int64_add"; }
};
static Options base_opts(bool merge) {
	Options o; o.create_if_missing = true; o.create_missing_column_families = false;
	o.enable_blob_files = true; o.min_blob_size = 64; o.write_buffer_size = 1 << 20;
	if (merge) o.merge_operator = std::make_shared<AddOp>();
	return o;
}
// snapshot of the directory content (name -> size + FNV-1a of bytes), LOG* excluded (the info log is appended)
static std::map<string, string> dir_state(const string& d) {
	std::map<string, string> m; DIR* dp = opendir(d.c_str()); if (!dp) return m;
	while (dirent* e = readdir(dp)) {
		string n = e->d_name; if (n == "." || n == ".." || n.rfind("LOG", 0) == 0) continue;
		std::ifstream f(d + "/" + n, std::ios::binary); uint64_t h = 1469598103934665603ULL; size_t sz = 0; char buf[65536];
		while (f.read(buf, sizeof buf) || f.gcount()) { for (std::streamsize i = 0; i < f.gcount(); i++) { h ^= (unsigned char)buf[i]; h *= 1099511628211ULL; } sz += f.gcount(); }
		char b[64]; snprintf(b, sizeof b, "%zu/%016llx", sz, (unsigned long long)h); m[n] = b;
	}
	closedir(dp); return m;
}
static string diff_state(const std::map<string, string>& a, const std::map<string, string>& b) {
	string r;
	for (auto& kv : a) { auto it = b.find(kv.first); if (it == b.end()) r += " deleted:" + kv.first; else if (it->second != kv.second) r += " changed:" + kv.first; }
	for (auto& kv : b) if (!a.count(kv.first)) r += " new:" + kv.first;
	return r.empty() ? "UNCHANGED" : r;
}
static void rmrf(const string& d) { string c = "rm -rf '" + d + "'"; if (system(c.c_str())) {} }
static void cp(const string& a, const string& b) { string c = "rm -rf '" + b + "' && cp -a '" + a + "' '" + b + "'"; if (system(c.c_str())) {} }

// Build a source DB: default(+meta)(+marker) with N keys; the last WAL part is NOT flushed (child _exit, no clean close).
// merge_ops: also write Merge operands on the counter shard (as S2 would).
static string g_self;
static void build_child(const string& d, bool with_meta, bool with_marker, bool merge_ops, int n);
// the writer runs in a fresh process (re-exec of this binary): forking a process that
// already has RocksDB background threads deadlocks, and an unclean exit is the point.
static void build(const string& d, bool with_meta, bool with_marker, bool merge_ops, int n) {
	rmrf(d);
	char cmd[1024]; snprintf(cmd, sizeof cmd, "'%s' --build '%s' %d %d %d %d", g_self.c_str(), d.c_str(), with_meta, with_marker, merge_ops, n);
	if (system(cmd)) {}
}
static void build_child(const string& d, bool with_meta, bool with_marker, bool merge_ops, int n) {
	{
		Options o = base_opts(merge_ops); DB* db = nullptr; vector<ColumnFamilyHandle*> hs;
		if (DB::Open(o, d, &db).ok()) {
			ColumnFamilyHandle *m = nullptr, *k = nullptr;
			if (with_meta) db->CreateColumnFamily(ColumnFamilyOptions(o), kMeta, &m);
			if (with_marker) db->CreateColumnFamily(ColumnFamilyOptions(o), kMarker, &k);
			for (int i = 0; i < n; i++) {
				WriteBatch b; char key[32]; snprintf(key, sizeof key, "key%06d", i);
				b.Put(string(key), string(100, 'v'));
				if (merge_ops) b.Merge("__flare_live_count_0", enc(1));
				if (with_meta && i % 10 == 0) b.Put(m, "meta" + string(key), "x");
				db->Write(WriteOptions(), &b);
				if (i == n / 2) db->Flush(FlushOptions());   // half in SST, half only in the WAL
			}
		}
		_exit(0);   // no flush, no close: WAL tail only
	}
}

static string st(const Status& s) { return s.ok() ? "OK" : s.ToString(); }
static int count_default(DB* db, vector<ColumnFamilyHandle*>* hs) {
	std::unique_ptr<Iterator> it(db->NewIterator(ReadOptions(), hs ? (*hs)[0] : db->DefaultColumnFamily()));
	int c = 0; for (it->SeekToFirst(); it->Valid(); it->Next()) if (it->key().ToString().rfind("__flare_", 0) != 0) c++;
	return c;
}
static void drop(DB* db, vector<ColumnFamilyHandle*>& hs) { for (auto h : hs) db->DestroyColumnFamilyHandle(h); hs.clear(); delete db; }

// ---- the four old open paths ----
static string open_legacy(const string& d, int* cnt) {
	Options o = base_opts(false); o.create_if_missing = false; DB* db = nullptr;
	Status s = DB::Open(o, d, &db); if (s.ok()) { *cnt = count_default(db, nullptr); delete db; } return st(s);
}
static string open_db_path(const string& d, int* cnt, bool* has_marker_listed = nullptr) {
	Options o = base_opts(false); o.create_if_missing = false;
	vector<string> ex; Status ls = DB::ListColumnFamilies(DBOptions(o), d, &ex); bool has_meta = false;
	if (ls.ok()) for (auto& n : ex) if (n == kMeta) has_meta = true;
	vector<ColumnFamilyDescriptor> ds; ds.emplace_back(kDefaultColumnFamilyName, ColumnFamilyOptions(o));
	if (has_meta) ds.emplace_back(kMeta, ColumnFamilyOptions(o));
	vector<ColumnFamilyHandle*> hs; DB* db = nullptr; Status s = DB::Open(DBOptions(o), d, ds, &hs, &db);
	if (s.ok()) { *cnt = count_default(db, &hs); drop(db, hs); } return st(s);
}
static string open_ro_all(const string& d, int* cnt) {
	Options o = base_opts(false); vector<string> names; Status ls = DB::ListColumnFamilies(DBOptions(o), d, &names);
	if (!ls.ok() || names.empty()) { names.clear(); names.push_back(kDefaultColumnFamilyName); }
	vector<ColumnFamilyDescriptor> ds; for (auto& n : names) ds.emplace_back(n, ColumnFamilyOptions(o));
	vector<ColumnFamilyHandle*> hs; DB* db = nullptr; Status s = DB::OpenForReadOnly(DBOptions(o), d, ds, &hs, &db);
	if (s.ok()) { *cnt = count_default(db, &hs); drop(db, hs); } return st(s) + " (cfs listed=" + std::to_string(names.size()) + ")";
}
static string open_replay(const string& d, int* cnt) {
	Options o = base_opts(false); o.create_if_missing = false; vector<string> cfs; Status ls = DB::ListColumnFamilies(DBOptions(o), d, &cfs);
	if (!ls.ok() || cfs.empty()) return "list: " + st(ls);
	vector<ColumnFamilyDescriptor> ds; for (auto& n : cfs) ds.emplace_back(n, ColumnFamilyOptions(o));
	vector<ColumnFamilyHandle*> hs; DB* db = nullptr; Status s = DB::Open(DBOptions(o), d, ds, &hs, &db);
	if (s.ok()) { *cnt = count_default(db, &hs); drop(db, hs); } return st(s) + " (cfs listed=" + std::to_string(cfs.size()) + ")";
}

typedef string (*OpenFn)(const string&, int*);
static string wrap_open_db(const string& d, int* c) { return open_db_path(d, c); }

int main(int argc, char** argv) {
	g_self = argv[0];
	if (argc == 7 && !strcmp(argv[1], "--build")) { build_child(argv[2], atoi(argv[3]), atoi(argv[4]), atoi(argv[5]), atoi(argv[6])); return 0; }
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc < 2) { fprintf(stderr, "usage: %s <workdir>\n", argv[0]); return 2; }
	string W = argv[1]; string mk = "mkdir -p '" + W + "'"; if (system(mk.c_str())) {}
	printf("E10 extra column family vs. old open paths, RocksDB %d.%d.%d\n", ROCKSDB_MAJOR, ROCKSDB_MINOR, ROCKSDB_PATCH);
	struct P { const char* name; OpenFn f; } paths[] = {
		{"legacy  (rc1..rc40  DB::Open default only)", open_legacy},
		{"open_db (rc67..HEAD _open_db default+meta)", wrap_open_db},
		{"ro_all  (OpenForReadOnly, all CFs listed)  ", open_ro_all},
		{"replay  (wal_archive replay, all CFs listed)", open_replay}};
	struct Sc { const char* name; bool meta, marker, merge; } scs[] = {
		{"A control: default only (no marker)", false, false, false},
		{"B control: default+meta (no marker)", true, false, false},
		{"C marker on default+meta+marker, no merge ops", true, true, false},
		{"D marker on default+marker (no meta), no merge ops", false, true, false},
		{"E marker + merge operands in WAL and SST (S2 state)", true, true, true},
		{"F NO marker but merge operands (today's E5 hazard)", true, false, true}};
	const int N = 2000;
	printf("\n== Part 1: old open path vs DB (unflushed WAL tail present: half the %d writes only in the WAL)\n", N);
	for (auto& s : scs) {
		printf("\nScenario %s\n", s.name);
		string src = W + "/src"; build(src, s.meta, s.marker, s.merge, N);
		for (auto& p : paths) {
			string d = W + "/work"; cp(src, d);
			auto before = dir_state(d); int cnt = -1; string r = p.f(d, &cnt); auto after = dir_state(d);
			string wal_before; for (auto& kv : before) if (kv.first.size() > 4 && kv.first.substr(kv.first.size() - 4) == ".log") wal_before += kv.first + " ";
			printf("  %s -> %s%s  dir: %s\n", p.name, r.c_str(), r == "OK" || r.rfind("OK ", 0) == 0 ? (" keys=" + std::to_string(cnt)).c_str() : "", diff_state(before, after).c_str());
		}
	}
	printf("\n(dir: UNCHANGED means every non-LOG file has identical size+FNV hash after the attempt: no WAL deleted/rewritten, no flush from replay, no new MANIFEST/OPTIONS)\n");

	// Part 2: failure happens before WAL replay: a refused open must not have produced an SST from the WAL
	printf("\n== Part 2: a refused open leaves the WAL tail replayable later\n");
	{
		string src = W + "/src"; build(src, true, true, false, N); string d = W + "/work"; cp(src, d);
		int c = -1; string r1 = open_db_path(d, &c);
		// now the new binary (lists all CFs) must still see all N keys
		Options o = base_opts(false); vector<string> names; DB::ListColumnFamilies(DBOptions(o), d, &names);
		vector<ColumnFamilyDescriptor> ds; for (auto& n : names) ds.emplace_back(n, ColumnFamilyOptions(o));
		vector<ColumnFamilyHandle*> hs; DB* db = nullptr; Status s = DB::Open(DBOptions(o), d, ds, &hs, &db);
		int c2 = s.ok() ? count_default(db, &hs) : -1; if (s.ok()) drop(db, hs);
		printf("  old open_db: %s; afterwards a binary that lists every CF opens: %s, keys=%d (expected %d)\n", r1.c_str(), st(s).c_str(), c2, N);
	}

	// Part 3: reverse. New binary creates the marker CF + merge operands, purge/downgrade procedure, then old binary.
	printf("\n== Part 3: downgrade purge: delete counter namespace, flush, bottommost compaction, DROP marker CF, then old binaries\n");
	for (int variant = 0; variant < 3; variant++) {
		const char* vn[] = {"purge in the documented order (purge+proof, then drop marker)",
			"drop marker FIRST while merge operands are still in the WAL (wrong order, for contrast)",
			"drop marker, but never flush: WAL tail still holds records written to the marker CF"};
		printf("\nVariant %d: %s\n", variant, vn[variant]);
		string d = W + "/down"; build(d, true, true, true, N);
		// new binary
		{
			Options o = base_opts(true); vector<string> names; DB::ListColumnFamilies(DBOptions(o), d, &names);
			vector<ColumnFamilyDescriptor> ds; for (auto& n : names) ds.emplace_back(n, ColumnFamilyOptions(o));
			vector<ColumnFamilyHandle*> hs; DB* db = nullptr; Status s = DB::Open(DBOptions(o), d, ds, &hs, &db);
			printf("  new binary open: %s (cfs=%zu)\n", st(s).c_str(), names.size());
			if (!s.ok()) continue;
			std::map<string, ColumnFamilyHandle*> by; for (size_t i = 0; i < names.size(); i++) by[names[i]] = hs[i];
			string v; db->Get(ReadOptions(), by["default"], "__flare_live_count_0", &v);
			printf("  counter before = %lld, scan = %d\n", (long long)dec(v), count_default(db, &hs));
			if (variant == 2) { WriteBatch b; b.Put(by[kMarker], "k", "v"); db->Write(WriteOptions(), &b); }
			if (variant != 1) {
				db->Delete(WriteOptions(), by["default"], "__flare_live_count_0");   // namespace purge
				db->Flush(FlushOptions());
				CompactRangeOptions co; co.bottommost_level_compaction = BottommostLevelCompaction::kForce;
				db->CompactRange(co, by["default"], nullptr, nullptr);
				ColumnFamilyHandle* none = nullptr; (void)none;
				if (variant == 2) { /* nothing more: marker CF has records only in the WAL */ }
			}
			Status ds2 = db->DropColumnFamily(by[kMarker]);
			printf("  DropColumnFamily(marker): %s\n", st(ds2).c_str());
			// crash: no clean close, so the WAL (variant 1,2) is not flushed
			for (auto h : hs) db->DestroyColumnFamilyHandle(h);
			if (variant == 0) delete db; else { /* leak: simulate kill */ }
			if (variant != 0) { /* child-less simulation: copy the dir while open */ string c = "rm -rf '" + d + "_k' && cp -a '" + d + "' '" + d + "_k'"; if (system(c.c_str())) {} delete db; d = d + "_k"; }
		}
		for (auto& p : paths) {
			string w = W + "/work"; cp(d, w); int c = -1; string r = p.f(w, &c);
			printf("  old %s -> %s%s\n", p.name, r.c_str(), r.rfind("OK", 0) == 0 ? (" keys=" + std::to_string(c) + " (expected " + std::to_string(N) + ")").c_str() : "");
		}
		// old binary writes+compacts, then the new binary reopens
		string w = W + "/work"; cp(d, w); int c = -1; string r = open_db_path(w, &c);
		printf("  (old open_db then new binary reopen of that dir: ");
		Options o = base_opts(true); vector<string> names; DB::ListColumnFamilies(DBOptions(o), w, &names);
		string ns; for (auto& n : names) ns += n + ","; printf("cfs=%s)\n", ns.c_str());
	}

	// Part 4: checkpoint of an emitting DB carries the marker CF
	printf("\n== Part 4: checkpoint of a DB with the marker CF\n");
	{
		string d = W + "/cpsrc"; build(d, true, true, true, 500);
		Options o = base_opts(true); vector<string> names; DB::ListColumnFamilies(DBOptions(o), d, &names);
		vector<ColumnFamilyDescriptor> ds; for (auto& n : names) ds.emplace_back(n, ColumnFamilyOptions(o));
		vector<ColumnFamilyHandle*> hs; DB* db = nullptr; Status s = DB::Open(DBOptions(o), d, ds, &hs, &db);
		if (s.ok()) {
			string cpd = W + "/cp"; rmrf(cpd); Checkpoint* c = nullptr; Checkpoint::Create(db, &c);
			Status cs = c->CreateCheckpoint(cpd, 0); delete c;
			printf("  CreateCheckpoint: %s\n", st(cs).c_str());
			drop(db, hs);
			int n1 = -1; string r1 = open_ro_all(cpd, &n1); int n2 = -1; string r2 = open_db_path(cpd, &n2);
			printf("  old ro_all on the checkpoint: %s keys=%d\n  old open_db on the checkpoint: %s\n", r1.c_str(), n1, r2.c_str());
		}
	}
	return 0;
}
