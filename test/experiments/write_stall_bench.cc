/**
 *	write_stall_bench.cc — write stall measurement (kjob flare-rocksdb-write-stall).
 *
 *	A standalone program on the real storage_rocksdb (test code only, never part of flared):
 *
 *	  fill DIR N                         build N keys (the production-like mix: 90% 100 B inline,
 *	                                     10% 6 KB blob, ~650 B average), close cleanly
 *	  run DIR SECS THREADS RATE READ_RATE [kill]
 *	                                     SECS of overwrites of random existing keys from THREADS
 *	                                     writers (RATE sets/s in total, open loop; 0 = as fast as
 *	                                     possible), READ_RATE gets/s on one reader thread, and one
 *	                                     follower polling get_updates_since like op_repl_sync_wal.
 *	                                     Prints one line per second and a summary; with `kill` the
 *	                                     process kill -9s itself at the end (a WAL tail to replay).
 *	  open DIR                           time storage_rocksdb::open() (the WAL replay after a kill -9)
 *
 *	Environment (the node's ini values): WAL_MB (rocksdb-max-total-wal-size-mb, default 16),
 *	CACHE_MB (64), WB_MB (64), MWB (3), WAL_TTL (10800), WAL_LIMIT_MB (4096), DEL_PCT (0: percent of
 *	writes that are a delete + set, which puts a record in the meta family), VB (value bytes; 0 = the
 *	90% 100 B + 10% 6 KB mix, 650 = every value 650 B, inline: no blob files), BLOB_GC_LOOP=1 (the
 *	blob GC compaction loop of flared runs beside the writers; GC_PAUSE_MS = the pause after a step,
 *	0 = steps back to back; PASS_STEPS (200) = steps per pass, 0 = each step on its own; LONG_SET_MS (50): sets that waited longer are listed as LONGSET lines), MAXJOBS / L0_TRIG / L0_SLOW / L0_STOP /
 *	SUBCOMP (RocksDB settings tried before they are defaults), META_PIN=1 (one record in the meta
 *	family at start: it pins the WAL until max_total_wal_size flushes that family), KILL_AT_WAL_MB (with
 *	`kill`: end the run as soon as the live WAL has reached this size), FLUSH_SLEEP_MS (every flush
 *	sleeps this long before it starts: a slow / blocked flush, as a busy disk or a stuck compaction
 *	slot would make it). The live WAL is the rocksdb_live_wal_bytes stat, sampled every 20 ms by its
 *	own thread, so the maximum is the peak and not a once-a-second reading.
 *	Latencies are from the INTENDED start of a set (open loop: a stall is not hidden by
 *	the writer being late), set_service is from the call.
 *
 *	Build: libflare.a + rocksdb, as durable_count_s2_cold_open.cc.
 */
#include <app.h>
#include <storage_rocksdb.h>
#include <stats.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <dirent.h>
#include <signal.h>
#include <unistd.h>
#include <pthread.h>
#include <rocksdb/listener.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <algorithm>
#include <string>
#include <vector>

using namespace gree::flare;
using namespace std;

namespace {
double now_s() {
	struct timeval tv;
	gettimeofday(&tv, NULL);
	return tv.tv_sec + tv.tv_usec / 1e6;
}

uint64_t envu(const char* n, uint64_t d) {
	const char* v = getenv(n);
	return v != NULL && v[0] != '\0' ? strtoull(v, NULL, 10) : d;
}

// a slow flush: the flush thread waits before it writes the memtable
struct slow_flush : public rocksdb::EventListener {
	explicit slow_flush(unsigned ms) : _ms(ms) {}
	void OnFlushBegin(rocksdb::DB*, const rocksdb::FlushJobInfo&) override { usleep(_ms * 1000); }
	unsigned _ms;
};

storage_rocksdb* make(const string& dir) {
	mkdir(dir.c_str(), 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 1024, 4096, envu("CACHE_MB", 64), envu("WB_MB", 64), envu("MWB", 3),
		envu("WAL_TTL", 10800), envu("WAL_LIMIT_MB", 4096), false);
	s->set_max_total_wal_size_mb(envu("WAL_MB", 16));
	// settings tried before they are defaults (0 / unset = the node's own)
	rocksdb::Options& o = s->options_for_experiment();
	if (envu("MAXJOBS", 0) > 0) o.max_background_jobs = static_cast<int>(envu("MAXJOBS", 0));
	if (envu("L0_TRIG", 0) > 0) o.level0_file_num_compaction_trigger = static_cast<int>(envu("L0_TRIG", 0));
	if (envu("L0_SLOW", 0) > 0) o.level0_slowdown_writes_trigger = static_cast<int>(envu("L0_SLOW", 0));
	if (envu("L0_STOP", 0) > 0) o.level0_stop_writes_trigger = static_cast<int>(envu("L0_STOP", 0));
	if (envu("SUBCOMP", 0) > 0) o.max_subcompactions = static_cast<uint32_t>(envu("SUBCOMP", 0));
	if (envu("FLUSH_SLEEP_MS", 0) > 0) o.listeners.push_back(std::make_shared<slow_flush>(static_cast<unsigned>(envu("FLUSH_SLEEP_MS", 0))));
	return s;
}

uint64_t dir_bytes(const string& dir, const char* suffix) {
	uint64_t total = 0;
	DIR* d = opendir(dir.c_str());
	if (d == NULL) return 0;
	struct dirent* e;
	const size_t sl = strlen(suffix);
	while ((e = readdir(d)) != NULL) {
		const string n = e->d_name;
		if (n == "." || n == "..") continue;
		const string p = dir + "/" + n;
		struct stat st;
		if (stat(p.c_str(), &st) != 0) continue;
		if (S_ISDIR(st.st_mode)) {
			if (n == "archive") total += dir_bytes(p, suffix);
			continue;
		}
		if (n.size() > sl && n.compare(n.size() - sl, sl, suffix) == 0) total += st.st_size;
	}
	closedir(d);
	return total;
}

static uint64_t now_s_bits() { struct timeval tv; gettimeofday(&tv, NULL); return tv.tv_usec; }

string key_of(uint64_t i) {
	char k[64];
	snprintf(k, sizeof(k), "k%012llu", (unsigned long long)i);
	return k;
}

int do_set(storage_rocksdb* s, uint64_t i) {
	// incompressible bytes (a repeated byte compresses to nothing and the
	// data would not be bigger than the cache)
	static const size_t vb = envu("VB", 0);
	const size_t len = vb > 0 ? vb : (i % 10 == 0 ? 6144 : 100);
	storage::entry e;
	e.key = key_of(i);
	e.flag = 0;
	e.expire = 0;
	e.version = 0;
	e.size = len;
	shared_byte data(new uint8_t[len]);
	uint64_t x = i * 0x9E3779B97F4A7C15ULL + now_s_bits();
	for (size_t j = 0; j < len; j += 8) {
		x ^= x << 13; x ^= x >> 7; x ^= x << 17;
		memcpy(data.get() + j, &x, min<size_t>(8, len - j));
	}
	e.data = data;
	storage::result r;
	return s->set(e, r, 0);
}

struct shared {
	storage_rocksdb* s;
	uint64_t nkeys;
	double t_end;
	double t_start;
	int threads;
	double rate_per_thread;	// 0 = closed loop
	double read_rate;
	vector<vector<uint32_t> > intended_us;
	vector<vector<uint32_t> > service_us;
	vector<vector<pair<double, double> > > long_sets;	// (end of the set, wait from its intended start in s) over LONG_SET_MS
	vector<uint64_t> sets;
	vector<uint32_t> read_us;
	uint32_t poll_max_us;
	uint32_t poll_iv_max_us;	// since the last line printed
	uint64_t poll_bytes;
	uint64_t poll_total_us;
	uint64_t polls;
	volatile bool stop;
	uint64_t errors;
	uint64_t gc_steps;
	volatile uint64_t max_live_wal;	// peak of the live WAL bytes (sampler thread)
	volatile uint64_t max_live_files;
	volatile double t_max_live;
};

struct targ { shared* sh; int id; };

static uint64_t rnd(uint64_t* x) {
	*x ^= *x << 13; *x ^= *x >> 7; *x ^= *x << 17;
	return *x;
}

void* writer(void* p) {
	targ* a = static_cast<targ*>(p);
	shared* sh = a->sh;
	uint64_t x = 88172645463325252ULL + a->id * 7919;
	double next = now_s();
	const double gap = sh->rate_per_thread > 0 ? 1.0 / sh->rate_per_thread : 0;
	const uint64_t del_pct = envu("DEL_PCT", 0);
	while (!sh->stop && now_s() < sh->t_end) {
		double t0 = now_s();
		if (gap > 0) {
			if (next > t0) {
				usleep(static_cast<useconds_t>((next - t0) * 1e6));
				t0 = now_s();
			}
		} else {
			next = t0;
		}
		const double intended = gap > 0 ? next : t0;
		const uint64_t k = rnd(&x) % sh->nkeys;
		if (del_pct > 0 && rnd(&x) % 100 < del_pct) {
			// a delete, then the key is set again: the tombstone record goes to the
			// meta family, which pins the WAL until it is flushed
			storage::entry de;
			de.key = key_of(k);
			de.version = 0;
			storage::result dr;
			sh->s->remove(de, dr, storage::behavior_skip_version);
		}
		if (do_set(sh->s, k) < 0) sh->errors++;
		const double t1 = now_s();
		sh->service_us[a->id].push_back(static_cast<uint32_t>(min(4e9, (t1 - t0) * 1e6)));
		sh->intended_us[a->id].push_back(static_cast<uint32_t>(min(4e9, (t1 - intended) * 1e6)));
		sh->sets[a->id]++;
		static const double long_ms = static_cast<double>(envu("LONG_SET_MS", 50));
		if ((t1 - intended) * 1000.0 > long_ms) {
			sh->long_sets[a->id].push_back(make_pair(t1, t1 - intended));
		}
		next += gap;
	}
	return NULL;
}

void* reader(void* p) {
	shared* sh = static_cast<shared*>(p);
	uint64_t x = 1234567;
	const double gap = sh->read_rate > 0 ? 1.0 / sh->read_rate : 0;
	double next = now_s();
	while (!sh->stop && now_s() < sh->t_end) {
		double t0 = now_s();
		if (next > t0) {
			usleep(static_cast<useconds_t>((next - t0) * 1e6));
			t0 = now_s();
		}
		storage::entry e;
		e.key = key_of(rnd(&x) % sh->nkeys);
		storage::result r;
		sh->s->get(e, r, 0);
		sh->read_us.push_back(static_cast<uint32_t>(min(4e9, (now_s() - t0) * 1e6)));
		next += gap;
	}
	return NULL;
}

// the blob GC loop of flared (handler_blob_gc): compaction steps of the files
// with garbage, which keep the compaction thread busy for as long as a step runs
void* blob_gc(void* p) {
	shared* sh = static_cast<shared*>(p);
	// PASS_STEPS: steps per pass, as handler_blob_gc runs them (the options are set once with the
	// first step and put back with blob_gc_pass_end); 0 = every step on its own (set + restore each)
	const uint64_t pass_steps = envu("PASS_STEPS", 200);
	uint64_t in_pass = 0;
	while (!sh->stop && now_s() < sh->t_end) {
		int r = sh->s->blob_gc_compact_step(0.0, 0, 0, pass_steps > 0);
		if (r == 1) sh->gc_steps++;
		if (pass_steps > 0 && (r != 1 || ++in_pass >= pass_steps)) {
			sh->s->blob_gc_pass_end();
			in_pass = 0;
		}
		// GC_PAUSE_MS: the pause after a step (0 = steps back to back)
		const uint64_t pause_ms = envu("GC_PAUSE_MS", r == 1 ? 1000 : 5000);
		usleep(static_cast<useconds_t>(pause_ms * 1000));
	}
	sh->s->blob_gc_pass_end();
	return NULL;
}

// a follower: polls the way op_repl_sync_wal does, from where it left off
void* follower(void* p) {
	shared* sh = static_cast<shared*>(p);
	uint64_t pos = sh->s->get_latest_sequence_number();
	while (!sh->stop && now_s() < sh->t_end) {
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		const double t0 = now_s();
		bool more = false;
		int rc = sh->s->get_updates_since(pos + 1, updates, 0, 4 * 1024 * 1024, &more, pos);
		const uint32_t us = static_cast<uint32_t>((now_s() - t0) * 1e6);
		if (us > sh->poll_max_us) sh->poll_max_us = us;
		if (us > sh->poll_iv_max_us) sh->poll_iv_max_us = us;
		sh->polls++;
		sh->poll_total_us += us;
		if (rc == 0) {
			for (size_t i = 0; i < updates.size(); i++) {
				sh->poll_bytes += updates[i].second.Data().size();
				pos = max(pos, updates[i].first + updates[i].second.Count() - 1);
			}
		}
		if (!more) usleep(100 * 1000);
	}
	return NULL;
}

// samples the live WAL (the stat's own source) every 20 ms: the peak, not a
// once-a-second reading
void* wal_sampler(void* p) {
	shared* sh = static_cast<shared*>(p);
	while (!sh->stop) {
		uint64_t b = 0, f = 0;
		if (sh->s->live_wal_size(b, f) && b > sh->max_live_wal) {
			sh->max_live_wal = b;
			sh->max_live_files = f;
			sh->t_max_live = now_s() - sh->t_start;
		}
		usleep(20 * 1000);
	}
	return NULL;
}

uint32_t pct(vector<uint32_t>& v, double q) {
	if (v.empty()) return 0;
	size_t i = static_cast<size_t>(q * (v.size() - 1));
	nth_element(v.begin(), v.begin() + i, v.end());
	return v[i];
}

uint64_t stat_of(const vector<pair<string, uint64_t> >& v, const string& n) {
	for (size_t i = 0; i < v.size(); i++) if (v[i].first == n) return v[i].second;
	return 0;
}
}

int main(int argc, char** argv) {
	stats_object = new stats();
	stats_object->update_timestamp();
	if (argc < 3) {
		fprintf(stderr, "usage: fill DIR N | run DIR SECS THREADS RATE READ_RATE [kill] | open DIR\n");
		return 1;
	}
	const string mode = argv[1];
	const string dir = argv[2];
	if (mode == "fill") {
		const uint64_t n = strtoull(argv[3], NULL, 10);
		storage_rocksdb* s = make(dir);
		if (s->open() < 0) return 3;
		const double t0 = now_s();
		for (uint64_t i = 0; i < n; i++) {
			if (do_set(s, i) < 0) return 2;
		}
		fprintf(stderr, "filled %llu keys in %.1f s (%.0f/s)\n", (unsigned long long)n, now_s() - t0, n / (now_s() - t0));
		s->close();
		delete s;
		printf("FILL keys=%llu db_bytes=%llu\n", (unsigned long long)n, (unsigned long long)dir_bytes(dir + "/flare.rocksdb", ".sst"));
		return 0;
	}
	if (mode == "open") {
		storage_rocksdb* s = make(dir);
		const uint64_t wal_bytes = dir_bytes(dir + "/flare.rocksdb", ".log") - dir_bytes(dir + "/flare.rocksdb/archive", ".log");
		const double t0 = now_s();
		if (s->open() < 0) return 3;
		printf("OPEN wal_mb=%llu live_wal_mb_to_replay=%.0f open_seconds=%.3f curr_items=%u\n", (unsigned long long)envu("WAL_MB", 16), wal_bytes / 1048576.0, now_s() - t0, s->count());
		s->close();
		delete s;
		return 0;
	}
	if (mode == "run") {
		const double secs = atof(argv[3]);
		shared sh;
		sh.threads = atoi(argv[4]);
		const double rate = atof(argv[5]);
		sh.read_rate = atof(argv[6]);
		const bool kill9 = argc > 7 && string(argv[7]) == "kill";
		sh.rate_per_thread = rate > 0 ? rate / sh.threads : 0;
		sh.s = make(dir);
		if (sh.s->open() < 0) return 3;
		sh.nkeys = sh.s->count();
		if (envu("META_PIN", 0) > 0 && sh.s->put_meta_raw_for_test("pin", "1") < 0) { fprintf(stderr, "no meta family\n"); return 5; }
		if (sh.nkeys == 0) return 4;
		sh.t_start = now_s();
		sh.t_end = sh.t_start + secs;
		sh.stop = false;
		sh.errors = 0;
		sh.poll_max_us = 0;
		sh.poll_iv_max_us = 0;
		sh.poll_bytes = 0;
		sh.poll_total_us = 0;
		sh.polls = 0;
		sh.intended_us.resize(sh.threads);
		sh.service_us.resize(sh.threads);
		sh.long_sets.resize(sh.threads);
		sh.sets.assign(sh.threads, 0);
		vector<pthread_t> th(sh.threads);
		vector<targ> ta(sh.threads);
		for (int i = 0; i < sh.threads; i++) {
			ta[i].sh = &sh; ta[i].id = i;
			sh.intended_us[i].reserve(1 << 20);
			pthread_create(&th[i], NULL, writer, &ta[i]);
		}
		pthread_t rt, ft, gt;
		sh.gc_steps = 0;
		sh.max_live_wal = sh.max_live_files = 0;
		sh.t_max_live = 0;
		pthread_t wt;
		pthread_create(&wt, NULL, wal_sampler, &sh);
		const bool do_gc = envu("BLOB_GC_LOOP", 0) > 0;
		if (do_gc) pthread_create(&gt, NULL, blob_gc, &sh);
		const bool do_read = sh.read_rate > 0;
		if (do_read) pthread_create(&rt, NULL, reader, &sh);
		pthread_create(&ft, NULL, follower, &sh);
		const string db = dir + "/flare.rocksdb";
		uint64_t max_l0 = 0, max_wal = 0, max_arch = 0, max_pending = 0;
		uint64_t last_sets = 0;
		printf("t l0 stopped delay_rate stall_ms sets/s live_wal_mb archive_mb pending_gb poll_max_ms\n");
		while (now_s() < sh.t_end) {
			sleep(1);
			vector<pair<string, uint64_t> > st = sh.s->write_stall_stats();
			uint64_t sets = 0;
			for (int i = 0; i < sh.threads; i++) sets += sh.sets[i];
			const uint64_t l0 = stat_of(st, "rocksdb_cf_default_l0_files");
			const uint64_t live = stat_of(st, "rocksdb_live_wal_bytes");
			// archived WAL are in db/archive
			const uint64_t archb = dir_bytes(db + "/archive", ".log");
			const uint64_t pend = stat_of(st, "rocksdb_pending_compaction_bytes");
			max_l0 = max(max_l0, l0);
			max_wal = max(max_wal, live);
			max_arch = max(max_arch, archb);
			max_pending = max(max_pending, pend);
			const uint32_t pivm = sh.poll_iv_max_us;
			sh.poll_iv_max_us = 0;
			printf("%.0f %llu %llu %llu %llu %llu %.0f %.0f %.2f %.1f\n", now_s() - sh.t_start, (unsigned long long)l0,
				(unsigned long long)stat_of(st, "rocksdb_write_stopped"), (unsigned long long)stat_of(st, "rocksdb_write_delayed_rate_bytes"),
				(unsigned long long)(stat_of(st, "rocksdb_write_stall_micros_total") / 1000), (unsigned long long)(sets - last_sets),
				live / 1048576.0, archb / 1048576.0, pend / 1e9, pivm / 1000.0);
			fflush(stdout);
			last_sets = sets;
			// kill_at_wal_mb: stop as soon as the live WAL has grown to this many MB, so the
			// kill -9 leaves the worst case for the replay (the WAL bound just reached)
			if (kill9 && envu("KILL_AT_WAL_MB", 0) > 0 && live / 1048576.0 >= envu("KILL_AT_WAL_MB", 0)) {
				sh.t_end = now_s();
			}
		}
		sh.stop = true;
		pthread_join(wt, NULL);
		for (int i = 0; i < sh.threads; i++) pthread_join(th[i], NULL);
		if (do_read) pthread_join(rt, NULL);
		pthread_join(ft, NULL);
		if (do_gc) pthread_join(gt, NULL);
		vector<uint32_t> inten, serv;
		uint64_t total = 0;
		for (int i = 0; i < sh.threads; i++) {
			inten.insert(inten.end(), sh.intended_us[i].begin(), sh.intended_us[i].end());
			serv.insert(serv.end(), sh.service_us[i].begin(), sh.service_us[i].end());
			total += sh.sets[i];
		}
		vector<pair<string, uint64_t> > st = sh.s->write_stall_stats();
		uint64_t mx = 0, mxs = 0;
		for (size_t i = 0; i < inten.size(); i++) mx = max<uint64_t>(mx, inten[i]);
		for (size_t i = 0; i < serv.size(); i++) mxs = max<uint64_t>(mxs, serv[i]);
		uint64_t over100 = 0, over1000 = 0;
		for (size_t i = 0; i < inten.size(); i++) { if (inten[i] > 100000) over100++; if (inten[i] > 1000000) over1000++; }
		printf("SUMMARY wal_mb=%llu sets=%llu sets_per_s=%.0f errors=%llu\n", (unsigned long long)envu("WAL_MB", 16), (unsigned long long)total,
			total / secs, (unsigned long long)sh.errors);
		printf("SUMMARY set_latency_ms p50=%.2f p99=%.2f p999=%.2f max=%.1f service_max=%.1f over100ms=%llu over1s=%llu\n",
			pct(inten, 0.5) / 1000.0, pct(inten, 0.99) / 1000.0, pct(inten, 0.999) / 1000.0, mx / 1000.0, mxs / 1000.0,
			(unsigned long long)over100, (unsigned long long)over1000);
		if (do_read) printf("SUMMARY get_latency_ms p50=%.3f p99=%.3f max=%.1f\n", pct(sh.read_us, 0.5) / 1000.0, pct(sh.read_us, 0.99) / 1000.0,
			(sh.read_us.empty() ? 0 : *max_element(sh.read_us.begin(), sh.read_us.end())) / 1000.0);
		printf("SUMMARY stall delays=%llu stops=%llu (l0 %llu/%llu memtable %llu/%llu compaction %llu/%llu) stall_ms=%llu max_l0=%llu max_pending_gb=%.2f\n",
			(unsigned long long)stat_of(st, "rocksdb_cf_default_stall_delays_total"), (unsigned long long)stat_of(st, "rocksdb_cf_default_stall_stops_total"),
			(unsigned long long)stat_of(st, "rocksdb_cf_default_stall_l0_delays_total"), (unsigned long long)stat_of(st, "rocksdb_cf_default_stall_l0_stops_total"),
			(unsigned long long)stat_of(st, "rocksdb_cf_default_stall_memtable_delays_total"), (unsigned long long)stat_of(st, "rocksdb_cf_default_stall_memtable_stops_total"),
			(unsigned long long)stat_of(st, "rocksdb_cf_default_stall_compaction_delays_total"), (unsigned long long)stat_of(st, "rocksdb_cf_default_stall_compaction_stops_total"),
			(unsigned long long)(stat_of(st, "rocksdb_write_stall_micros_total") / 1000), (unsigned long long)max_l0, max_pending / 1e9);
		// every set that waited more than LONG_SET_MS (default 50), as epoch seconds (the same clock as BLOB_GC_TRACE),
		// to be matched with the timestamps of a GC step's phases (BLOB_GC_TRACE in the library, when built in)
		for (int i = 0; i < sh.threads; i++) {
			for (size_t j = 0; j < sh.long_sets[i].size(); j++) {
				printf("LONGSET end_epoch=%.3f wait_ms=%.1f thread=%d\n", sh.long_sets[i][j].first,
					sh.long_sets[i][j].second * 1000.0, i);
			}
		}
		printf("SUMMARY blob_gc_steps=%llu\n", (unsigned long long)sh.gc_steps);
		printf("SUMMARY live_wal bound_mb=%llu peak_mb=%.0f peak_files=%llu at_s=%.1f peak_over_bound=%.2f (20 ms samples of rocksdb_live_wal_bytes; 1 s max %.0f MB)\n",
			(unsigned long long)envu("WAL_MB", 16), sh.max_live_wal / 1048576.0, (unsigned long long)sh.max_live_files, sh.t_max_live,
			sh.max_live_wal / 1048576.0 / (double)envu("WAL_MB", 16), max_wal / 1048576.0);
		printf("SUMMARY wal max_live_mb=%.0f max_archive_mb=%.0f follower polls=%llu max_poll_ms=%.1f avg_poll_ms=%.1f avg_poll_bytes=%.0f\n", max_wal / 1048576.0, max_arch / 1048576.0,
			(unsigned long long)sh.polls, sh.poll_max_us / 1000.0, sh.polls ? sh.poll_total_us / 1000.0 / sh.polls : 0.0, sh.polls ? sh.poll_bytes / (double)sh.polls : 0.0);
		fflush(stdout);
		if (kill9) {
			sh.s->set_count_record_on_close_for_test(false);
			kill(getpid(), SIGKILL);
		}
		sh.s->close();
		delete sh.s;
		return 0;
	}
	return 1;
}
