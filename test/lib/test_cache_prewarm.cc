#include <cutter.h>
#include <cppcutter.h>

#include <cache_prewarm.h>

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;

namespace test_cache_prewarm
{
	const size_t kChunk = 256 * 1024;
	const uint64_t kMB = 1024 * 1024;
	vector<string> g_paths;

	// charges are recorded; `cancel_after` bytes in, the run is cancelled (a deterministic cancel point)
	struct fake_throttle : public snapshot_throttle {
		uint64_t total;
		size_t max_charge;
		uint64_t cancel_after;
		cache_prewarm* target;
		useconds_t sleep_us;
		fake_throttle() : total(0), max_charge(0), cancel_after(0), target(NULL), sleep_us(0) {}
		virtual void charge(uint64_t bytes) {
			total += bytes;
			if (bytes > max_charge) max_charge = bytes;
			if (cancel_after > 0 && total >= cancel_after && target != NULL) target->cancel();
			if (sleep_us > 0) usleep(sleep_us);
		}
	};

	// a file of `size` bytes, on disk and then dropped from the page cache
	string make_file(size_t size, bool cold = true) {
		char tmpl[] = "tmp_cache_prewarm_XXXXXX";
		int fd = mkstemp(tmpl);
		string c(size, 'x');
		unsigned int seed = 11;
		for (size_t i = 0; i < size; i++) c[i] = static_cast<char>(rand_r(&seed) & 0xff);
		size_t off = 0;
		while (off < size) {
			ssize_t w = ::write(fd, c.data() + off, size - off);
			if (w <= 0) break;
			off += w;
		}
		fsync(fd);
		if (cold) posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
		::close(fd);
		g_paths.push_back(tmpl);
		return tmpl;
	}

	void make_resident(const string& path) {
		int fd = ::open(path.c_str(), O_RDONLY);
		vector<char> b(kChunk);
		while (::read(fd, &b[0], kChunk) > 0) {}
		::close(fd);
	}

	bool cold(const string& path, uint64_t off) {
		return cache_prewarm::page_resident(path, off) == 0;
	}

	// the page cache must be observable and controllable for these tests
	void require_cache(const string& path) {
		if (cache_prewarm::page_resident(path, 0) != 0) {
			cut_omit("the page cache is not controllable here (mincore / DONTNEED)");
		}
	}

	int64_t plenty() { return 1LL << 40; }

	cache_prewarm::stats_t run(cache_prewarm& p, const vector<cache_prewarm::file_item>& fs, uint64_t budget,
			snapshot_throttle* t, uint64_t deadline_ms = 0, cache_prewarm::free_memory_fn fm = &plenty, uint64_t floor = 0) {
		cut_assert_equal_int(0, p.start(fs, budget, 0, deadline_ms, floor, fm, t, kChunk));
		p.wait();
		return p.get_stats();
	}

	void setup() { g_paths.clear(); }

	void teardown()
	{
		for (size_t i = 0; i < g_paths.size(); i++) unlink(g_paths[i].c_str());
	}

	// every cold file is read into the page cache, in the order given; odd size included
	void test_reads_cold_files_into_the_page_cache()
	{
		const string a = make_file(2 * kMB + 5000), b = make_file(kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs;
		fs.push_back(cache_prewarm::file_item(a, 2 * kMB + 5000));
		fs.push_back(cache_prewarm::file_item(b, kMB));
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t);
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(s.state));
		cppcut_assert_equal(string("completed"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(3 * kMB + 5000), s.bytes_read);
		cppcut_assert_equal(static_cast<uint64_t>(0), s.bytes_skipped_cached);
		cppcut_assert_equal(static_cast<uint64_t>(2), s.files_done);
		cppcut_assert_equal(static_cast<uint64_t>(2), s.files_total);
		cppcut_assert_equal(1, cache_prewarm::page_resident(a, 0));
		cppcut_assert_equal(1, cache_prewarm::page_resident(a, 2 * kMB + 4999));
		cppcut_assert_equal(1, cache_prewarm::page_resident(b, kMB - 1));
		cppcut_assert_equal(s.bytes_read, t.total);		// everything read was charged
	}

	// the byte budget: stops there, files in the given order (newest first), nothing past it
	void test_the_byte_budget_bounds_the_bytes_and_the_order_is_kept()
	{
		const string a = make_file(2 * kMB), b = make_file(2 * kMB), c = make_file(kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs;
		fs.push_back(cache_prewarm::file_item(a, 2 * kMB));
		fs.push_back(cache_prewarm::file_item(b, 2 * kMB));
		fs.push_back(cache_prewarm::file_item(c, kMB));
		const uint64_t budget = 3 * kMB;
		cache_prewarm::stats_t s = run(p, fs, budget, &t);
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(s.state));
		cppcut_assert_equal(string("budget"), s.reason);
		cut_assert_operator(s.bytes_read, <=, budget);
		cut_assert_operator(s.bytes_read, >=, budget - 4096);
		cppcut_assert_equal(1, cache_prewarm::page_resident(a, 2 * kMB - 1));		// the first file whole
		cppcut_assert_equal(1, cache_prewarm::page_resident(b, 100));			// the second to the budget
		cut_assert_true(cold(b, 2 * kMB - 1));
		cut_assert_true(cold(c, 0));							// the third not at all
	}

	// every byte is charged to the throttle, in chunks no larger than the chunk
	void test_every_read_is_charged_in_bounded_chunks()
	{
		const string a = make_file(3 * kMB + 100);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 3 * kMB + 100));
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t);
		cppcut_assert_equal(s.bytes_read, t.total);
		cut_assert_operator(t.max_charge, <=, kChunk);
	}

	// the real limiter: 3 MiB at 2048 KB/s takes about 1.5 s (sleeps below 0.1 s of backlog are skipped)
	void test_the_real_limiter_bounds_the_measured_rate()
	{
		const string a = make_file(3 * kMB);
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 3 * kMB));
		struct timespec t0, t1;
		clock_gettime(CLOCK_MONOTONIC, &t0);
		cut_assert_equal_int(0, p.start(fs, 1ULL << 30, 2048, 0, 0, &plenty, NULL, kChunk));
		p.wait();
		clock_gettime(CLOCK_MONOTONIC, &t1);
		const double sec = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
		cut_notify("3 MiB prewarmed at 2048 KB/s: %.2f s (%.1f MB/s)", sec, 3.0 * 1.048576 / sec);
		cut_assert_operator(sec, >=, 1.0);
		cut_assert_operator(sec, <, 4.0);
		cppcut_assert_equal(static_cast<uint64_t>(2048), p.get_stats().rate_kbps);
	}

	// cancel: the run ends at the next chunk with aborted/cancelled; a new run may start after it
	void test_cancel_stops_the_run_and_a_new_run_can_follow()
	{
		const string a = make_file(8 * kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		t.target = &p;
		t.cancel_after = 2 * kChunk;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 8 * kMB));
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t);
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_aborted), static_cast<int>(s.state));
		cppcut_assert_equal(string("cancelled"), s.reason);
		cut_assert_operator(s.bytes_read, <=, 3 * kChunk);
		cut_assert_true(cold(a, 7 * kMB));
		p.cancel();				// idle: harmless
		fake_throttle t2;
		s = run(p, fs, 1ULL << 30, &t2);
		cppcut_assert_equal(string("completed"), s.reason);
		// what the cancelled run had read is resident: skipped, not read again
		cppcut_assert_equal(static_cast<uint64_t>(8 * kMB), s.bytes_read + s.bytes_skipped_cached);
		cut_assert_operator(s.bytes_skipped_cached, >, 0);
		cppcut_assert_equal(1, cache_prewarm::page_resident(a, 8 * kMB - 1));
	}

	// the deadline ends a slow run; a second start while one runs is refused
	void test_deadline_aborts_and_a_second_start_is_refused()
	{
		const string a = make_file(8 * kMB);
		fake_throttle t;
		t.sleep_us = 20000;			// 20 ms per chunk: 32 chunks would take 0.64 s
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 8 * kMB));
		cut_assert_equal_int(0, p.start(fs, 1ULL << 30, 0, 150, 0, &plenty, &t, kChunk));
		cut_assert_true(p.running());
		cut_assert_equal_int(-1, p.start(fs, 1ULL << 30, 0, 0, 0, &plenty, &t, kChunk));
		p.wait();
		cache_prewarm::stats_t s = p.get_stats();
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_aborted), static_cast<int>(s.state));
		cppcut_assert_equal(string("deadline"), s.reason);
		cut_assert_operator(s.bytes_read, <, 8 * kMB);
		cut_assert_operator(s.elapsed_ms, >=, 150);
	}

	// pages already cached are neither read nor counted against the budget, and stay cached
	void test_pages_already_cached_are_skipped_and_kept()
	{
		const string hot = make_file(2 * kMB), cold_f = make_file(kMB);
		require_cache(hot);
		make_resident(hot);
		cppcut_assert_equal(1, cache_prewarm::page_resident(hot, 0));
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs;
		fs.push_back(cache_prewarm::file_item(hot, 2 * kMB));
		fs.push_back(cache_prewarm::file_item(cold_f, kMB));
		// a budget that covers only the cold file: the cached file must not use it up
		cache_prewarm::stats_t s = run(p, fs, kMB, &t);
		cppcut_assert_equal(static_cast<uint64_t>(kMB), s.bytes_read);
		cppcut_assert_equal(static_cast<uint64_t>(2 * kMB), s.bytes_skipped_cached);
		cppcut_assert_equal(s.bytes_read, t.total);			// the cached file cost no read and no rate
		cppcut_assert_equal(1, cache_prewarm::page_resident(hot, 0));
		cppcut_assert_equal(1, cache_prewarm::page_resident(hot, 2 * kMB - 1));
		cppcut_assert_equal(1, cache_prewarm::page_resident(cold_f, kMB - 1));
	}

	// free memory below the floor: nothing is read (the successor's own pages would be evicted)
	void test_memory_floor_stops_the_run_before_it_evicts()
	{
		const string a = make_file(2 * kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 2 * kMB));
		struct local { static int64_t low() { return 100 * 1024 * 1024; } };
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t, 0, &local::low, 128 * kMB);		// floor above the free memory
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_aborted), static_cast<int>(s.state));
		cppcut_assert_equal(string("memory"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(0), s.bytes_read);
		cut_assert_true(cold(a, 0));
	}

	// a file compacted away meanwhile is counted and the run goes on
	void test_a_missing_file_is_counted_and_skipped()
	{
		const string a = make_file(kMB);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs;
		fs.push_back(cache_prewarm::file_item("tmp_cache_prewarm_does_not_exist", kMB));
		fs.push_back(cache_prewarm::file_item(a, kMB));
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t);
		cppcut_assert_equal(static_cast<uint64_t>(1), s.files_missing);
		cppcut_assert_equal(static_cast<uint64_t>(kMB), s.bytes_read);
		cppcut_assert_equal(string("completed"), s.reason);
	}

	void test_system_free_memory_is_known_on_linux()
	{
		cut_assert_operator(cache_prewarm::system_free_memory(), >=, 0);
	}
}
