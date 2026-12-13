/**
 *	durable_count_s2_cold_open.cc — S2 measurement (docs/durable-key-count-s2.md, design 10).
 *
 *	A standalone program on the real storage_rocksdb (test code only, never part of flared):
 *
 *	  fill DIR N VALUE_BYTES THREADS     arm the node, build N live keys through set() from THREADS
 *	                                      threads, then kill -9 itself (no clean close: a WAL tail,
 *	                                      no clean-shutdown record). Prints the create rate.
 *	  open DIR                           evict the page cache of every file of DIR (posix_fadvise
 *	                                      DONTNEED), then time storage_rocksdb::open() (the counter
 *	                                      path), then evict again and time the full scan that the
 *	                                      open used to run (iter over every key: one blob read each).
 *	  writes DIR N VALUE_BYTES THREADS   the write-path cost: N creates, with the counter on (the
 *	                                      DB is armed) and the same with it off (DIR2 unarmed).
 *
 *	Build: see docs/durable-key-count-s2.md (links libflare.a and rocksdb).
 */
#include <app.h>
#include <storage_rocksdb.h>
#include <stats.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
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

uint64_t evict(const string& dir) {
	uint64_t bytes = 0;
	DIR* d = opendir(dir.c_str());
	if (d == NULL) {
		return 0;
	}
	struct dirent* e;
	while ((e = readdir(d)) != NULL) {
		const string n = e->d_name;
		if (n == "." || n == "..") continue;
		const string p = dir + "/" + n;
		struct stat st;
		if (stat(p.c_str(), &st) != 0) continue;
		if (S_ISDIR(st.st_mode)) {
			bytes += evict(p);
			continue;
		}
		int fd = open(p.c_str(), O_RDONLY);
		if (fd < 0) continue;
		fsync(fd);
		posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
		close(fd);
		bytes += st.st_size;
	}
	closedir(d);
	return bytes;
}

struct warg {
	storage_rocksdb* s;
	int id;
	int threads;
	uint64_t n;
	size_t vbytes;
	string prefix;
};

void* writer(void* p) {
	warg* a = static_cast<warg*>(p);
	// vbytes == 0: the production-like mix, 90% small inline values (100 B) and 10% of 6 KB
	// (>= min_blob_size 4096: blob files), about 650 B on average
	const string small(100, 'x');
	const string big(6144, 'y');
	for (uint64_t i = a->id; i < a->n; i += a->threads) {
		const string& value = a->vbytes != 0 ? (a->vbytes >= 4096 ? big : small) : (i % 10 == 0 ? big : small);
		storage::entry e;
		char k[64];
		snprintf(k, sizeof(k), "%s%012llu", a->prefix.c_str(), (unsigned long long)i);
		e.key = k;
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		if (a->s->set(e, r, 0) < 0) {
			fprintf(stderr, "set failed at %llu\n", (unsigned long long)i);
			_exit(2);
		}
	}
	return NULL;
}

storage_rocksdb* make(const string& dir) {
	mkdir(dir.c_str(), 0700);
	// the production shape: a big cache is not needed for the measurement
	return new storage_rocksdb(dir, 1024, 4096, 512, 64, 3, 86400, 10240, false);
}

double run_writers(storage_rocksdb* s, uint64_t n, size_t vbytes, int threads, const string& prefix) {
	vector<pthread_t> th(threads);
	vector<warg> a(threads);
	const double t0 = now_s();
	for (int i = 0; i < threads; i++) {
		a[i].s = s; a[i].id = i; a[i].threads = threads; a[i].n = n; a[i].vbytes = vbytes; a[i].prefix = prefix;
		pthread_create(&th[i], NULL, writer, &a[i]);
	}
	for (int i = 0; i < threads; i++) pthread_join(th[i], NULL);
	return now_s() - t0;
}
}

int main(int argc, char** argv) {
	stats_object = new stats();
	stats_object->update_timestamp();
	if (argc < 3) {
		fprintf(stderr, "usage: fill|open|writes DIR ...\n");
		return 1;
	}
	const string mode = argv[1];
	const string dir = argv[2];
	if (mode == "fill") {
		const uint64_t n = strtoull(argv[3], NULL, 10);
		const size_t vb = strtoull(argv[4], NULL, 10);
		const int th = atoi(argv[5]);
		storage_rocksdb* s = make(dir);
		if (s->open() < 0) return 3;
		string r;
		s->durable_count_arm("v1:2:7:bench", r);
		s->close();
		delete s;
		s = make(dir);
		if (s->open() < 0) return 3;
		fprintf(stderr, "armed, counter on: %d\n", s->durable_count_on() ? 1 : 0);
		const double t = run_writers(s, n, vb, th, "k");
		// deletes (every 7th key) so the counter also carries -1 deltas
		fprintf(stderr, "created %llu keys of %zu bytes in %.1f s (%.0f creates/s), curr_items=%u emitted=%llu\n",
			(unsigned long long)n, vb, t, n / t, s->count(), (unsigned long long)s->live_count_emitted());
		for (uint64_t i = 0; i < n; i += 7) {
			storage::entry e;
			char k[64];
			snprintf(k, sizeof(k), "k%012llu", (unsigned long long)i);
			e.key = k; e.version = 0;
			storage::result rr;
			s->remove(e, rr, storage::behavior_skip_version);
		}
		fprintf(stderr, "after deletes curr_items=%u emitted=%llu; kill -9 now\n", s->count(), (unsigned long long)s->live_count_emitted());
		s->set_count_record_on_close_for_test(false);
		kill(getpid(), SIGKILL);
		return 0;
	}
	if (mode == "open") {
		const uint64_t bytes = evict(dir);
		fprintf(stderr, "evicted %.2f GB of page cache\n", bytes / 1e9);
		storage_rocksdb* s = make(dir);
		double t0 = now_s();
		if (s->open() < 0) return 3;
		const double open_s = now_s() - t0;
		printf("OPEN counter_on=%d count_exact=%d scans=%llu curr_items=%u open_seconds=%.3f\n", s->durable_count_on() ? 1 : 0,
			s->count_exact() ? 1 : 0, (unsigned long long)s->live_count_scans_for_test(), s->count(), open_s);
		uint64_t n = 0;
		s->read_live_counter_for_test(n);
		evict(dir);
		t0 = now_s();
		uint64_t scan = 0;
		string k;
		s->iter_begin();
		while (s->iter_next(k) == storage::iteration_continue) scan++;
		s->iter_end();
		const double scan_s = now_s() - t0;
		printf("SCAN keys=%llu counter=%llu equal=%d scan_seconds=%.3f\n", (unsigned long long)scan, (unsigned long long)n, scan == n ? 1 : 0, scan_s);
		s->close();
		delete s;
		return scan == n ? 0 : 4;
	}
	if (mode == "writes") {
		const uint64_t n = strtoull(argv[3], NULL, 10);
		const size_t vb = strtoull(argv[4], NULL, 10);
		const int th = atoi(argv[5]);
		const bool arm = argc > 6 && string(argv[6]) == "arm";
		storage_rocksdb* s = make(dir);
		if (s->open() < 0) return 3;
		if (arm) {
			string r;
			s->durable_count_arm("v1:2:7:bench", r);
			s->close();
			delete s;
			s = make(dir);
			if (s->open() < 0) return 3;
		}
		const double t = run_writers(s, n, vb, th, "w");
		printf("WRITES counter=%d threads=%d value=%zu creates=%llu seconds=%.2f rate=%.0f/s emitted=%llu\n", s->durable_count_on() ? 1 : 0, th, vb,
			(unsigned long long)n, t, n / t, (unsigned long long)s->live_count_emitted());
		s->close();
		delete s;
		return 0;
	}
	return 1;
}
