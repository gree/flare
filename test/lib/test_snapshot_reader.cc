/**
 *	test_snapshot_reader.cc
 *
 *	The sender's disk reads of a checkpoint file: both passes (CRC, stream) are
 *	charged to the limiter, the bytes do not depend on the fadvise path, and
 *	pages that were cached before are not dropped.
 */
#include <cppcutter.h>

#include <snapshot_reader.h>
#include <util.h>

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

namespace test_snapshot_reader
{
	const size_t kChunk = 1024 * 1024;
	string g_path;

	// records every charge; a fake clock advances by bytes/limit (a limiter that is exact)
	struct fake_throttle : public snapshot_throttle {
		uint64_t limit_bps;
		double clock_s;
		uint64_t total;
		size_t max_charge;
		vector<uint64_t> charges;
		fake_throttle(uint64_t bps) : limit_bps(bps), clock_s(0), total(0), max_charge(0) {}
		virtual void charge(uint64_t bytes) {
			total += bytes;
			clock_s += static_cast<double>(bytes) / static_cast<double>(limit_bps);
			if (bytes > max_charge) max_charge = bytes;
			charges.push_back(bytes);
		}
	};

	// a file of `size` pseudo-random bytes, flushed to disk (clean pages)
	string make_file(size_t size, string* content) {
		char tmpl[] = "tmp_snapshot_reader_XXXXXX";
		int fd = mkstemp(tmpl);
		string c(size, 'x');
		unsigned int seed = 7;
		for (size_t i = 0; i < size; i++) {
			c[i] = static_cast<char>(rand_r(&seed) & 0xff);
		}
		size_t off = 0;
		while (off < size) {
			ssize_t w = ::write(fd, c.data() + off, size - off);
			if (w <= 0) break;
			off += w;
		}
		fsync(fd);
		::close(fd);
		if (content != NULL) *content = c;
		return tmpl;
	}

	// read the stream pass to the end into a string
	string stream_all(snapshot_reader& r) {
		string out;
		vector<char> buf(kChunk);
		ssize_t got;
		while ((got = r.read(&buf[0], kChunk)) > 0) {
			out.append(&buf[0], got);
			r.release_sent();
		}
		return out;
	}

	void setup()
	{
		g_path.clear();
	}

	void teardown()
	{
		if (!g_path.empty()) unlink(g_path.c_str());
	}

	// the CRC and the streamed bytes are those of the file, odd size (a partial last page and chunk)
	void test_crc_and_stream_are_the_files_bytes()
	{
		string content;
		g_path = make_file(2 * kChunk + 12345, &content);
		fake_throttle t(1ULL << 30);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		cut_assert_equal_int(static_cast<int>(content.size()), static_cast<int>(r.size()));
		vector<char> buf(kChunk);
		uint32_t crc = 0;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		cut_assert_equal_int(static_cast<int>(util::crc32(0, reinterpret_cast<const uint8_t*>(content.data()), content.size())), static_cast<int>(crc));
		const string sent = stream_all(r);
		cut_assert_true(sent == content, cut_message("the streamed bytes differ from the file"));
	}

	// ALL disk reads are charged: the CRC pass and the stream pass, chunk by chunk; the fake
	// clock then bounds the read rate to the limit (before this change the CRC pass was free)
	void test_both_passes_are_charged_and_the_read_rate_is_bounded()
	{
		const size_t size = 5 * kChunk + 100;
		g_path = make_file(size, NULL);
		const uint64_t limit = 8ULL * 1024 * 1024;		// 8 MB/s
		fake_throttle t(limit);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		vector<char> buf(kChunk);
		uint32_t crc;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		cppcut_assert_equal(static_cast<uint64_t>(size), t.total);		// the CRC pass alone: the whole file
		stream_all(r);
		cppcut_assert_equal(static_cast<uint64_t>(2 * size), t.total);	// plus the stream pass
		cppcut_assert_equal(static_cast<size_t>(kChunk), t.max_charge);
		// the disk read rate over the fake clock never exceeds the limit
		const double rate = static_cast<double>(t.total) / t.clock_s;
		cut_assert_operator(rate, <=, static_cast<double>(limit) * 1.0001);
		cut_assert_operator(t.clock_s, >=, static_cast<double>(2 * size) / limit - 1e-9);
	}

	// the real limiter, measured: two passes over 2 MiB at 4096 KB/s take about 1 s
	// (the limiter skips sleeps below 0.1 s of backlog, hence the 0.8 s floor)
	void test_the_real_limiter_bounds_the_measured_rate()
	{
		const size_t size = 2 * kChunk;
		g_path = make_file(size, NULL);
		bwlimitter bw;
		bw.set_bwlimit(4096);
		bwlimit_throttle t(bw);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		vector<char> buf(kChunk);
		struct timespec a, b;
		clock_gettime(CLOCK_MONOTONIC, &a);
		uint32_t crc;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		stream_all(r);
		clock_gettime(CLOCK_MONOTONIC, &b);
		const double s = (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9;
		cut_notify("4 MiB read through the limiter at 4096 KB/s: %.2f s (%.1f MB/s)", s, 4.0 * 1.048576 / s);
		cut_assert_operator(s, >=, 0.8);
		cut_assert_operator(s, <, 3.0);
	}

	// unlimited: nothing is slept
	void test_unlimited_does_not_sleep()
	{
		g_path = make_file(3 * kChunk, NULL);
		bwlimitter bw;
		bw.set_bwlimit(0);
		bwlimit_throttle t(bw);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		vector<char> buf(kChunk);
		uint32_t crc;
		struct timespec a, b;
		clock_gettime(CLOCK_MONOTONIC, &a);
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		stream_all(r);
		clock_gettime(CLOCK_MONOTONIC, &b);
		cut_assert_operator((b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9, <, 1.0);
	}

	// pages that were cached before the read are still cached after it
	void test_pages_cached_before_are_not_dropped()
	{
		g_path = make_file(4 * kChunk, NULL);
		{	// make the whole file resident
			int fd = ::open(g_path.c_str(), O_RDONLY);
			vector<char> b(kChunk);
			while (::read(fd, &b[0], kChunk) > 0) {}
			::close(fd);
		}
		if (snapshot_reader::page_resident(g_path, 0) != 1) {
			cut_omit("the page cache is not observable here (mincore)");
		}
		fake_throttle t(1ULL << 30);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		vector<char> buf(kChunk);
		uint32_t crc;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		for (int i = 0; i < 4; i++) {		// still cached after the CRC pass alone
			cppcut_assert_equal(1, snapshot_reader::page_resident(g_path, i * kChunk + 77));
		}
		stream_all(r);
		r.close();
		for (int i = 0; i < 4; i++) {
			cppcut_assert_equal(1, snapshot_reader::page_resident(g_path, i * kChunk + 77));
		}
	}

	// pages this reader brought in are dropped already after the CRC pass, and stay dropped after
	// the stream pass (the old expectation, "cached after the CRC pass", pinned the defect that the
	// CRC pass alone evicted the node's hot pages)
	void test_pages_it_brought_in_are_dropped_after_sending()
	{
		g_path = make_file(4 * kChunk, NULL);
		{	// start cold
			int fd = ::open(g_path.c_str(), O_RDONLY);
			posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
			::close(fd);
		}
		if (snapshot_reader::page_resident(g_path, 0) != 0) {
			cut_omit("could not make the file cold (DONTNEED not honoured here)");
		}
		fake_throttle t(1ULL << 30);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		cut_assert_true(r.dropping());
		vector<char> buf(kChunk);
		uint32_t crc;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		for (int i = 0; i < 4; i++) {
			cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, i * kChunk + 77));
			cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, (i + 1) * kChunk - 1));
		}
		stream_all(r);
		for (int i = 0; i < 4; i++) {
			cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, i * kChunk + 77));
			cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, (i + 1) * kChunk - 1));
		}
	}

	// a file half cached before: only the cold half is dropped
	void test_a_partly_cached_file_keeps_its_cached_half()
	{
		g_path = make_file(4 * kChunk, NULL);
		{
			int fd = ::open(g_path.c_str(), O_RDONLY);
			posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
			posix_fadvise(fd, 0, 0, POSIX_FADV_RANDOM);		// no read-ahead into the cold half
			vector<char> b(kChunk);
			::pread(fd, &b[0], kChunk, 0);				// chunks 0 and 1 cached
			::pread(fd, &b[0], kChunk, kChunk);
			::close(fd);
		}
		if (snapshot_reader::page_resident(g_path, 0) != 1 || snapshot_reader::page_resident(g_path, 2 * kChunk + 100) != 0 || snapshot_reader::page_resident(g_path, 3 * kChunk) != 0) {
			cut_omit("the page cache is not controllable here");
		}
		fake_throttle t(1ULL << 30);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		vector<char> buf(kChunk);
		uint32_t crc;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		// after the CRC pass alone: the cached half is kept, the cold half is not cached
		cppcut_assert_equal(1, snapshot_reader::page_resident(g_path, 100));
		cppcut_assert_equal(1, snapshot_reader::page_resident(g_path, kChunk + 100));
		cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, 2 * kChunk + 100));
		cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, 3 * kChunk + 100));
		stream_all(r);
		cppcut_assert_equal(1, snapshot_reader::page_resident(g_path, 100));
		cppcut_assert_equal(1, snapshot_reader::page_resident(g_path, kChunk + 100));
		cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, 2 * kChunk + 100));
		cppcut_assert_equal(0, snapshot_reader::page_resident(g_path, 3 * kChunk + 100));
	}

	void test_empty_file_and_missing_file()
	{
		g_path = make_file(0, NULL);
		fake_throttle t(1ULL << 30);
		snapshot_reader r(&t, kChunk);
		cut_assert_equal_int(0, r.open(g_path));
		vector<char> buf(kChunk);
		uint32_t crc = 1;
		cut_assert_equal_int(0, r.crc(crc, &buf[0]));
		cut_assert_equal_int(0, static_cast<int>(crc));
		cut_assert_equal_int(0, static_cast<int>(r.read(&buf[0], kChunk)));
		cut_assert_equal_int(-1, r.open("tmp_snapshot_reader_does_not_exist"));
	}
}
