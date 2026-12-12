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
 *	cache_prewarm.h
 *
 *	Reads a list of files (the data CF's SST / blob files, newest first) into
 *	the OS page cache on a thread of its own, so that a successor that is about
 *	to become the master does not serve its first minutes of reads from a cold
 *	cache (docs/switch-latency-analysis.md, improvement 2-A).
 *
 *	 - bounded rate: every byte read is charged to a throttle (the node's
 *	   bwlimitter by default);
 *	 - bounded bytes: at most `budget` bytes are brought in;
 *	 - bounded time: a deadline, and cancel() — both are checked per chunk, before each read and
 *	   after each throttle charge; the run's own throttle sleeps on a condition variable that cancel()
 *	   wakes, so a cancel does not wait out a sleep. cancel_and_wait() returns once the run has
 *	   stopped: after that no read of the run is in flight or will start. (A throttle supplied by the
 *	   caller is charged as given; its own sleep is not interruptible.) The residual I/O after a
 *	   cancel is the one read already in flight: at most one chunk (256 KB by default);
 *	 - it never evicts what the node already has: pages that are resident
 *	   (mincore, per chunk) are skipped, not read and not charged to the
 *	   budget, and a chunk is not read when the free memory (not "available":
 *	   reclaimable cache is exactly what must not be spent) would fall below
 *	   the floor — the run then ends as aborted/memory. The free memory is observed before every
 *	   read; when it cannot be observed (unknown, no observer) nothing is read: fail closed,
 *	   aborted/memory_unknown;
 *	 - it does not touch writes or replication apply: it only reads files, on
 *	   its own thread, and ignores a file that has been deleted meanwhile.
 *	Linux only (mincore); elsewhere it reads nothing and ends as aborted/unsupported.
 */
#ifndef	CACHE_PREWARM_H
#define	CACHE_PREWARM_H

#include <stdint.h>
#include <string>
#include <vector>
#include <pthread.h>
#include <boost/function.hpp>

#include "snapshot_reader.h"

namespace gree {
namespace flare {

class cache_prewarm {
public:
	enum state_t { state_idle, state_running, state_done, state_aborted };

	struct file_item {
		std::string	path;
		uint64_t	size;
		file_item() : size(0) {}
		file_item(const std::string& p, uint64_t s) : path(p), size(s) {}
	};

	struct stats_t {
		state_t			state;
		std::string		reason;				// done: completed | budget; aborted: cancelled | deadline | memory | unsupported
		uint64_t		files_total;
		uint64_t		files_done;
		uint64_t		files_missing;		// deleted (compacted away) before they were read
		uint64_t		bytes_read;			// brought into the page cache by this run
		uint64_t		bytes_skipped_cached;	// already resident: not read
		uint64_t		bytes_budget;
		uint64_t		rate_kbps;
		uint64_t		elapsed_ms;
		stats_t() : state(state_idle), files_total(0), files_done(0), files_missing(0), bytes_read(0),
				bytes_skipped_cached(0), bytes_budget(0), rate_kbps(0), elapsed_ms(0) {}
	};

	// Upper bounds of the arguments of `prewarm start` (op_prewarm rejects above them; start() and
	// prewarm_start() re-check). Every product below fits uint64 (and the pacing runs in 128 bit anyway).
	static const uint64_t kMaxBudgetMb = 1ULL << 20;				// 1 TiB
	static const uint64_t kMaxDeadlineMs = 24ULL * 3600 * 1000;		// 24 h
	static const uint64_t kMaxRateKbps = 1ULL << 24;				// 16 GiB/s

	// Milliseconds after the start of the run by which `charged` bytes are allowed at rate_kbps KB/s:
	// charged * 1000 / (rate_kbps * 1024), computed in 128 bit so no input wraps (a wrapped divisor
	// of 0 would be SIGFPE). rate_kbps 0 = unlimited: 0. The result saturates at UINT64_MAX.
	static uint64_t pace_due_offset_ms(uint64_t charged, uint64_t rate_kbps);

	// free memory in bytes, < 0 unknown
	typedef boost::function<int64_t ()> free_memory_fn;

	cache_prewarm();
	~cache_prewarm();

	// starts a run on a thread of its own. `throttle` NULL: the run's own
	// bwlimitter at rate_kbps (0 = unlimited). The throttle must outlive the run.
	// 0, or -1 when a run is in flight.
	int start(const std::vector<file_item>& files, uint64_t budget_bytes, uint64_t rate_kbps,
			uint64_t deadline_ms, uint64_t mem_floor_bytes, free_memory_fn free_mem,
			snapshot_throttle* throttle = NULL, size_t chunk = 256 * 1024);
	// asks the run to stop (at the next chunk, a throttle sleep is cut short); does not wait
	void cancel();
	// cancel(), then waits up to `timeout_ms` for the run to have stopped (not running). true: stopped
	// (or no run), no read is in flight any more; false: still running at the bound
	bool cancel_and_wait(uint64_t timeout_ms);
	// waits for the thread (a finished run, or a cancelled one)
	void wait();
	stats_t get_stats();
	bool running();

	// MemFree of the node, capped by the headroom of the cgroup (memory.max - memory.current); < 0 unknown
	static int64_t system_free_memory();
	// is the page of `path` holding `off` resident? (-1 unknown)
	static int page_resident(const std::string& path, uint64_t off) { return snapshot_reader::page_resident(path, off); }

private:
	pthread_mutex_t		_mutex;
	pthread_cond_t		_cond;			// signalled by cancel() and by the end of a run
	pthread_t			_thread;
	bool				_joinable;
	bool				_cancel;
	stats_t				_stats;
	uint64_t			_start_ms;

	std::vector<file_item>	_files;
	uint64_t			_deadline_ms;
	uint64_t			_mem_floor;
	free_memory_fn		_free_mem;
	snapshot_throttle*	_throttle;
	size_t				_chunk;
	uint64_t			_rate_kbps;
	uint64_t			_charged;		// bytes charged to the own throttle
	uint64_t			_pace_start_ms;
	struct own_throttle : public snapshot_throttle {
		cache_prewarm*	owner;
		explicit own_throttle(cache_prewarm* o) : owner(o) {}
		virtual void charge(uint64_t bytes) { owner->_pace(bytes); }
	};
	own_throttle		_own_throttle;

	static void* _entry(void* arg);
	void _run();
	void _finish(state_t s, const char* reason);
	bool _stop_requested(const char*& reason);
	void _add(uint64_t read, uint64_t skipped);
	// the own throttle: sleeps until `bytes` charged so far fit the rate, woken by cancel()
	void _pace(uint64_t bytes);
	// 0 = the memory can be observed and `len` more fits above the floor; else the abort reason
	const char* _memory_blocks(uint64_t len);
	void _join_locked();
};

}	// namespace flare
}	// namespace gree

#endif
