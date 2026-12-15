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

	// the pacing arithmetic at the extremes: no input wraps the divisor (rate * 1024 at 2^54 is 0 in uint64: SIGFPE)
	void test_pace_due_offset_is_overflow_safe()
	{
		const uint64_t M = UINT64_MAX;
		cppcut_assert_equal(static_cast<uint64_t>(0), cache_prewarm::pace_due_offset_ms(123456, 0));		// unlimited
		cppcut_assert_equal(static_cast<uint64_t>(0), cache_prewarm::pace_due_offset_ms(0, 1));
		cppcut_assert_equal(static_cast<uint64_t>(1000), cache_prewarm::pace_due_offset_ms(1024, 1));		// 1 KB at 1 KB/s
		cppcut_assert_equal(static_cast<uint64_t>(1000), cache_prewarm::pace_due_offset_ms(51200ULL * 1024, 51200));
		cppcut_assert_equal(static_cast<uint64_t>(5000), cache_prewarm::pace_due_offset_ms(5 * kMB, 1024));
		// the rates that used to wrap the divisor: 2^54 (2^54 * 1024 = 2^64 = 0), 2^63, 2^64 - 1, the bound, bound + 1
		const uint64_t rates[] = { 1ULL << 54, (1ULL << 54) + 1, 1ULL << 63, M, cache_prewarm::kMaxRateKbps, cache_prewarm::kMaxRateKbps + 1 };
		const uint64_t charges[] = { 0, 1, 256 * 1024, 1ULL << 40, 1ULL << 63, M };
		for (size_t r = 0; r < sizeof(rates) / sizeof(rates[0]); r++) {
			for (size_t c = 0; c < sizeof(charges) / sizeof(charges[0]); c++) {
				const unsigned __int128 want = static_cast<unsigned __int128>(charges[c]) * 1000 / (static_cast<unsigned __int128>(rates[r]) * 1024);
				cppcut_assert_equal(static_cast<uint64_t>(want), cache_prewarm::pace_due_offset_ms(charges[c], rates[r]));
			}
		}
		cppcut_assert_equal(static_cast<uint64_t>(0), cache_prewarm::pace_due_offset_ms(1ULL << 40, 1ULL << 54));
		// the largest charge at the lowest rate: 2^64 * 1000 / 1024 fits; nothing saturates wrongly
		cppcut_assert_equal(static_cast<uint64_t>((static_cast<unsigned __int128>(M) * 1000) / 1024), cache_prewarm::pace_due_offset_ms(M, 1));
	}

	// start() refuses a rate or deadline above the bound (defence in depth behind op_prewarm)
	void test_start_refuses_values_above_the_bounds()
	{
		const string a = make_file(kMB);
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, kMB));
		const uint64_t bad[] = { cache_prewarm::kMaxRateKbps + 1, 1ULL << 54, 1ULL << 63, UINT64_MAX };
		for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
			cut_assert_equal_int(-1, p.start(fs, 1ULL << 30, bad[i], 0, 0, &plenty, NULL, kChunk));
			cut_assert_equal_int(-1, p.start(fs, 1ULL << 30, 1024, cache_prewarm::kMaxDeadlineMs + 1 + i, 0, &plenty, NULL, kChunk));
		}
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_idle), static_cast<int>(p.get_stats().state));
		// the largest allowed rate runs (and finishes) without a division fault
		cut_assert_equal_int(0, p.start(fs, 1ULL << 30, cache_prewarm::kMaxRateKbps, cache_prewarm::kMaxDeadlineMs, 0, &plenty, NULL, kChunk));
		p.wait();
		cppcut_assert_equal(string("completed"), p.get_stats().reason);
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

	// ---- the free memory cannot be observed: fail closed ----

	static int64_t mem_unknown() { return -1; }
	static int64_t& mem_value() { static int64_t v = 0; return v; }
	static int64_t mem_var() { return mem_value(); }
	static int& mem_calls() { static int c = 0; return c; }
	// known for the first calls, then unknown
	static int64_t mem_lost_after_two() { return ++mem_calls() <= 2 ? (1LL << 40) : -1; }

	// unknown at start: nothing is read, whatever the floor (0 included), and the reason says why
	void test_unknown_free_memory_at_start_reads_nothing()
	{
		const string a = make_file(2 * kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 2 * kMB));
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t, 0, &mem_unknown, 0);
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_aborted), static_cast<int>(s.state));
		cppcut_assert_equal(string("memory_unknown"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(0), s.bytes_read);
		cppcut_assert_equal(static_cast<uint64_t>(0), t.total);
		cut_assert_true(cold(a, 0));
		// no observer at all is the same: unknown
		cache_prewarm p2;
		s = run(p2, fs, 1ULL << 30, &t, 0, cache_prewarm::free_memory_fn(), 0);
		cppcut_assert_equal(string("memory_unknown"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(0), s.bytes_read);
	}

	// known at the start, unknown later: the run stops at that chunk (the floor is checked on every chunk)
	void test_free_memory_becoming_unknown_mid_run_stops_the_run()
	{
		const string a = make_file(8 * kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 8 * kMB));
		mem_calls() = 0;
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t, 0, &mem_lost_after_two, 0);
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_aborted), static_cast<int>(s.state));
		cppcut_assert_equal(string("memory_unknown"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(2 * kChunk), s.bytes_read);
		cut_assert_true(cold(a, 7 * kMB));
	}

	// known and above the floor: it reads; the floor is re-read per chunk (a value that drops below it stops the run)
	void test_known_free_memory_above_the_floor_reads()
	{
		const string a = make_file(2 * kMB);
		require_cache(a);
		fake_throttle t;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 2 * kMB));
		mem_value() = 1LL << 30;
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t, 0, &mem_var, 256 * kMB);
		cppcut_assert_equal(string("completed"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(2 * kMB), s.bytes_read);
		cppcut_assert_equal(1, cache_prewarm::page_resident(a, 2 * kMB - 1));
	}

	// ---- cancel is confirmable: it returns after the worker has stopped ----

	static double secs_since(const struct timespec& t0) {
		struct timespec t1;
		clock_gettime(CLOCK_MONOTONIC, &t1);
		return (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
	}

	// the own limiter at 256 KB/s with 256 KB chunks sleeps ~1 s per chunk: a cancel in the middle of a
	// sleep returns promptly (the sleep is cut short), and no read happens after it returned
	void test_cancel_during_a_long_throttle_sleep_returns_promptly_and_nothing_is_read_after()
	{
		const string a = make_file(8 * kMB);
		require_cache(a);
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 8 * kMB));
		cut_assert_equal_int(0, p.start(fs, 1ULL << 30, 256, 0, 0, &plenty, NULL, kChunk));
		usleep(300 * 1000);			// the first chunk is read, the run sleeps for its charge
		struct timespec t0;
		clock_gettime(CLOCK_MONOTONIC, &t0);
		cut_assert_true(p.cancel_and_wait(5000));
		cut_assert_operator(secs_since(t0), <, 0.5);		// not the ~1 s of the sleep
		cache_prewarm::stats_t s = p.get_stats();
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_aborted), static_cast<int>(s.state));
		cppcut_assert_equal(string("cancelled"), s.reason);
		cppcut_assert_equal(static_cast<uint64_t>(kChunk), s.bytes_read);
		usleep(1500 * 1000);
		cppcut_assert_equal(s.bytes_read, p.get_stats().bytes_read);		// nothing read after cancel returned
		cut_assert_true(cold(a, 7 * kMB));
	}

	// cancel while the run is reading (a throttle that takes 30 ms per chunk keeps it busy): when cancel
	// returns the state is stopped and the bytes read do not move any more
	void test_cancel_during_reads_stops_before_it_returns()
	{
		const string a = make_file(16 * kMB);
		require_cache(a);
		fake_throttle t;
		t.sleep_us = 30000;
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 16 * kMB));
		cut_assert_equal_int(0, p.start(fs, 1ULL << 30, 0, 0, 0, &plenty, &t, kChunk));
		usleep(200 * 1000);
		cut_assert_true(p.running());
		cut_assert_true(p.cancel_and_wait(5000));
		cut_assert_false(p.running());
		cache_prewarm::stats_t s = p.get_stats();
		cppcut_assert_equal(string("cancelled"), s.reason);
		cut_assert_operator(s.bytes_read, <, 16 * kMB);
		usleep(300 * 1000);
		cppcut_assert_equal(s.bytes_read, p.get_stats().bytes_read);
		cppcut_assert_equal(t.total, s.bytes_read);
	}

	// repeated cancel, cancel on an idle run, cancel after done: all return true at once and change nothing
	void test_repeated_cancel_and_cancel_after_done()
	{
		const string a = make_file(2 * kMB);
		cache_prewarm p;
		cut_assert_true(p.cancel_and_wait(100));		// never started
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 2 * kMB));
		fake_throttle t;
		cache_prewarm::stats_t s = run(p, fs, 1ULL << 30, &t);
		cppcut_assert_equal(string("completed"), s.reason);
		cut_assert_true(p.cancel_and_wait(100));
		cut_assert_true(p.cancel_and_wait(100));
		cache_prewarm::stats_t s2 = p.get_stats();
		cppcut_assert_equal(static_cast<int>(cache_prewarm::state_done), static_cast<int>(s2.state));
		cppcut_assert_equal(string("completed"), s2.reason);
		cppcut_assert_equal(s.bytes_read, s2.bytes_read);

		// repeated cancel of a running one; a new run can follow (the flag is per run)
		const string b = make_file(8 * kMB);
		fake_throttle slow;
		slow.sleep_us = 20000;
		vector<cache_prewarm::file_item> fb(1, cache_prewarm::file_item(b, 8 * kMB));
		cut_assert_equal_int(0, p.start(fb, 1ULL << 30, 0, 0, 0, &plenty, &slow, kChunk));
		cut_assert_true(p.cancel_and_wait(5000));
		cut_assert_true(p.cancel_and_wait(5000));
		p.cancel();
		cppcut_assert_equal(string("cancelled"), p.get_stats().reason);
		fake_throttle t3;
		s = run(p, fb, 1ULL << 30, &t3);
		cppcut_assert_equal(string("completed"), s.reason);
	}

	// a throttle that is not ours and does not return: cancel_and_wait gives up at its bound (false) and says so
	void test_cancel_and_wait_is_bounded_when_the_run_does_not_stop()
	{
		const string a = make_file(2 * kMB);
		fake_throttle t;
		t.sleep_us = 800000;			// a caller's throttle: its sleep is not interruptible
		cache_prewarm p;
		vector<cache_prewarm::file_item> fs(1, cache_prewarm::file_item(a, 2 * kMB));
		cut_assert_equal_int(0, p.start(fs, 1ULL << 30, 0, 0, 0, &plenty, &t, kChunk));
		usleep(100 * 1000);
		struct timespec t0;
		clock_gettime(CLOCK_MONOTONIC, &t0);
		cut_assert_false(p.cancel_and_wait(200));
		cut_assert_operator(secs_since(t0), <, 0.6);
		cut_assert_true(p.cancel_and_wait(5000));		// and the stop is then confirmed
		cppcut_assert_equal(string("cancelled"), p.get_stats().reason);
	}

	void test_system_free_memory_is_known_on_linux()
	{
		cut_assert_operator(cache_prewarm::system_free_memory(), >=, 0);
	}
}
