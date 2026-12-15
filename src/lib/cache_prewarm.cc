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
#include "cache_prewarm.h"

#include <algorithm>
#include <errno.h>
#include <stdint.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/mman.h>
#endif

namespace gree {
namespace flare {

namespace {
uint64_t now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

// first number of a one-line cgroup file; "max" and unreadable give -1
int64_t read_number(const char* path) {
	FILE* f = fopen(path, "r");
	if (f == NULL) {
		return -1;
	}
	char b[64];
	int64_t v = -1;
	if (fgets(b, sizeof(b), f) != NULL && b[0] >= '0' && b[0] <= '9') {
		v = static_cast<int64_t>(strtoull(b, NULL, 10));
	}
	fclose(f);
	return v;
}
}

// definitions of the in-class constants (they are bound to references by the tests)
const uint64_t cache_prewarm::kMaxBudgetMb;
const uint64_t cache_prewarm::kMaxDeadlineMs;
const uint64_t cache_prewarm::kMaxRateKbps;

cache_prewarm::cache_prewarm():
		_joinable(false),
		_cancel(false),
		_start_ms(0),
		_deadline_ms(0),
		_mem_floor(0),
		_throttle(NULL),
		_chunk(256 * 1024),
		_rate_kbps(0),
		_charged(0),
		_pace_start_ms(0),
		_own_throttle(this) {
	pthread_mutex_init(&this->_mutex, NULL);
	pthread_cond_init(&this->_cond, NULL);
}

cache_prewarm::~cache_prewarm() {
	this->cancel();
	this->wait();
	pthread_cond_destroy(&this->_cond);
	pthread_mutex_destroy(&this->_mutex);
}

int cache_prewarm::start(const std::vector<file_item>& files, uint64_t budget_bytes, uint64_t rate_kbps,
		uint64_t deadline_ms, uint64_t mem_floor_bytes, free_memory_fn free_mem,
		snapshot_throttle* throttle, size_t chunk) {
	if (rate_kbps > kMaxRateKbps || deadline_ms > kMaxDeadlineMs) {
		return -1;
	}
	pthread_mutex_lock(&this->_mutex);
	if (this->_stats.state == state_running) {
		pthread_mutex_unlock(&this->_mutex);
		return -1;
	}
	this->_join_locked();
	this->_cancel = false;
	this->_files = files;
	this->_deadline_ms = deadline_ms;
	this->_mem_floor = mem_floor_bytes;
	this->_free_mem = free_mem;
	// whole pages per chunk: residency and reads are page-granular
	const size_t ps = static_cast<size_t>(sysconf(_SC_PAGESIZE));
	this->_chunk = std::max<size_t>(ps, (chunk / ps) * ps);
	this->_rate_kbps = rate_kbps;
	this->_charged = 0;
	this->_pace_start_ms = now_ms();
	this->_throttle = throttle != NULL ? throttle : &this->_own_throttle;
	this->_stats = stats_t();
	this->_stats.state = state_running;
	this->_stats.files_total = files.size();
	this->_stats.bytes_budget = budget_bytes;
	this->_stats.rate_kbps = rate_kbps;
	this->_start_ms = now_ms();
	if (pthread_create(&this->_thread, NULL, &cache_prewarm::_entry, this) != 0) {
		this->_stats.state = state_aborted;
		this->_stats.reason = "thread";
		pthread_mutex_unlock(&this->_mutex);
		return -1;
	}
	this->_joinable = true;
	pthread_mutex_unlock(&this->_mutex);
	return 0;
}

void cache_prewarm::cancel() {
	pthread_mutex_lock(&this->_mutex);
	this->_cancel = true;
	pthread_cond_broadcast(&this->_cond);
	pthread_mutex_unlock(&this->_mutex);
}

bool cache_prewarm::cancel_and_wait(uint64_t timeout_ms) {
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	ts.tv_sec += timeout_ms / 1000;
	ts.tv_nsec += static_cast<long>(timeout_ms % 1000) * 1000000L;
	if (ts.tv_nsec >= 1000000000L) {
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&this->_mutex);
	this->_cancel = true;
	pthread_cond_broadcast(&this->_cond);
	while (this->_stats.state == state_running) {
		if (pthread_cond_timedwait(&this->_cond, &this->_mutex, &ts) == ETIMEDOUT) {
			break;
		}
	}
	const bool stopped = this->_stats.state != state_running;
	pthread_mutex_unlock(&this->_mutex);
	return stopped;
}

uint64_t cache_prewarm::pace_due_offset_ms(uint64_t charged, uint64_t rate_kbps) {
	if (rate_kbps == 0) {
		return 0;
	}
	const unsigned __int128 num = static_cast<unsigned __int128>(charged) * 1000;
	const unsigned __int128 den = static_cast<unsigned __int128>(rate_kbps) * 1024;		// > 0, cannot wrap in 128 bit
	const unsigned __int128 q = num / den;
	return q > UINT64_MAX ? UINT64_MAX : static_cast<uint64_t>(q);
}

void cache_prewarm::_pace(uint64_t bytes) {
	if (this->_rate_kbps == 0) {
		return;
	}
	this->_charged += bytes;
	// the time by which this many bytes are allowed: bytes / (rate KB/s * 1024); overflow-safe
	const uint64_t off = pace_due_offset_ms(this->_charged, this->_rate_kbps);
	const uint64_t due = off > UINT64_MAX - this->_pace_start_ms ? UINT64_MAX : this->_pace_start_ms + off;
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	const uint64_t now = now_ms();
	if (due <= now) {
		return;
	}
	// a pause is never longer than a day (a legitimate one is at most a chunk's worth at the lowest rate)
	const uint64_t wait = std::min<uint64_t>(due - now, 24ULL * 3600 * 1000);
	ts.tv_sec += wait / 1000;
	ts.tv_nsec += static_cast<long>(wait % 1000) * 1000000L;
	if (ts.tv_nsec >= 1000000000L) {
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&this->_mutex);
	while (!this->_cancel) {
		if (pthread_cond_timedwait(&this->_cond, &this->_mutex, &ts) == ETIMEDOUT) {
			break;
		}
	}
	pthread_mutex_unlock(&this->_mutex);
}

const char* cache_prewarm::_memory_blocks(uint64_t len) {
	const int64_t fm = this->_free_mem ? this->_free_mem() : -1;
	if (fm < 0) {
		return "memory_unknown";
	}
	if (static_cast<uint64_t>(fm) < this->_mem_floor + len) {
		return "memory";
	}
	return NULL;
}

void cache_prewarm::_join_locked() {
	if (this->_joinable) {
		pthread_t t = this->_thread;
		this->_joinable = false;
		pthread_mutex_unlock(&this->_mutex);
		pthread_join(t, NULL);
		pthread_mutex_lock(&this->_mutex);
	}
}

void cache_prewarm::wait() {
	pthread_mutex_lock(&this->_mutex);
	this->_join_locked();
	pthread_mutex_unlock(&this->_mutex);
}

cache_prewarm::stats_t cache_prewarm::get_stats() {
	pthread_mutex_lock(&this->_mutex);
	stats_t s = this->_stats;
	if (s.state == state_running) {
		s.elapsed_ms = now_ms() - this->_start_ms;
	}
	pthread_mutex_unlock(&this->_mutex);
	return s;
}

bool cache_prewarm::running() {
	return this->get_stats().state == state_running;
}

void* cache_prewarm::_entry(void* arg) {
	static_cast<cache_prewarm*>(arg)->_run();
	return NULL;
}

void cache_prewarm::_finish(state_t s, const char* reason) {
	pthread_mutex_lock(&this->_mutex);
	this->_stats.state = s;
	this->_stats.reason = reason;
	this->_stats.elapsed_ms = now_ms() - this->_start_ms;
	pthread_cond_broadcast(&this->_cond);
	pthread_mutex_unlock(&this->_mutex);
}

bool cache_prewarm::_stop_requested(const char*& reason) {
	pthread_mutex_lock(&this->_mutex);
	const bool c = this->_cancel;
	pthread_mutex_unlock(&this->_mutex);
	if (c) {
		reason = "cancelled";
		return true;
	}
	if (this->_deadline_ms > 0 && now_ms() - this->_start_ms >= this->_deadline_ms) {
		reason = "deadline";
		return true;
	}
	return false;
}

void cache_prewarm::_add(uint64_t read, uint64_t skipped) {
	pthread_mutex_lock(&this->_mutex);
	this->_stats.bytes_read += read;
	this->_stats.bytes_skipped_cached += skipped;
	pthread_mutex_unlock(&this->_mutex);
}

void cache_prewarm::_run() {
#ifdef __linux__
	const uint64_t ps = static_cast<uint64_t>(sysconf(_SC_PAGESIZE));
	std::vector<char> buf(this->_chunk);
	std::vector<unsigned char> vec;
	uint64_t read_total = 0;
	const uint64_t budget = this->_stats.bytes_budget;
	const char* why = NULL;

	for (size_t i = 0; i < this->_files.size(); i++) {
		if (read_total >= budget) {
			this->_finish(state_done, "budget");
			return;
		}
		if (this->_stop_requested(why)) {
			this->_finish(state_aborted, why);
			return;
		}
		int fd = ::open(this->_files[i].path.c_str(), O_RDONLY);
		struct stat st;
		if (fd < 0 || fstat(fd, &st) < 0) {
			if (fd >= 0) ::close(fd);
			pthread_mutex_lock(&this->_mutex);
			this->_stats.files_missing++;
			pthread_mutex_unlock(&this->_mutex);
			continue;
		}
		const uint64_t size = static_cast<uint64_t>(st.st_size);
		// no kernel read-ahead: the budget is the exact number of bytes this run reads
		posix_fadvise(fd, 0, 0, POSIX_FADV_RANDOM);
		void* m = size > 0 ? mmap(NULL, static_cast<size_t>(size), PROT_READ, MAP_SHARED, fd, 0) : MAP_FAILED;
		if (m == MAP_FAILED) {
			::close(fd);
			pthread_mutex_lock(&this->_mutex);
			this->_stats.files_done++;
			pthread_mutex_unlock(&this->_mutex);
			continue;
		}
		for (uint64_t off = 0; off < size; off += this->_chunk) {
			const uint64_t n = std::min<uint64_t>(this->_chunk, size - off);
			const uint64_t pages = (n + ps - 1) / ps;
			vec.assign(static_cast<size_t>(pages), 0);
			// residency now, not at the start: another reader may have faulted pages in
			if (mincore(static_cast<char*>(m) + off, static_cast<size_t>(n), &vec[0]) != 0) {
				std::fill(vec.begin(), vec.end(), 1);		// unknown: read nothing
			}
			uint64_t p = 0;
			while (p < pages) {
				const uint64_t from = off + p * ps;
				uint64_t q = p;
				const bool resident = (vec[p] & 1) != 0;
				while (q < pages && ((vec[q] & 1) != 0) == resident) {
					q++;
				}
				const uint64_t to = std::min<uint64_t>(off + q * ps, size);
				uint64_t len = to - from;
				p = q;
				if (resident) {
					this->_add(0, len);
					continue;
				}
				if (read_total + len > budget) {
					len = ((budget - read_total) / ps) * ps;		// whole pages: a cut page would be read again
					if (len == 0) {
						munmap(m, static_cast<size_t>(size));
						::close(fd);
						this->_finish(state_done, "budget");
						return;
					}
				}
				uint64_t have = 0;
				while (have < len) {
					const uint64_t want = std::min<uint64_t>(len - have, buf.size());
					// before every read: cancel / deadline, and the free memory (unknown = no read)
					const char* mem = NULL;
					if (this->_stop_requested(why) || (mem = this->_memory_blocks(want)) != NULL) {
						munmap(m, static_cast<size_t>(size));
						::close(fd);
						this->_finish(state_aborted, mem != NULL ? mem : why);
						return;
					}
					ssize_t r = pread(fd, &buf[0], static_cast<size_t>(want), static_cast<off_t>(from + have));
					if (r < 0 && errno == EINTR) {
						continue;
					}
					if (r <= 0) {
						break;
					}
					have += static_cast<uint64_t>(r);
					read_total += static_cast<uint64_t>(r);
					this->_add(static_cast<uint64_t>(r), 0);
					this->_throttle->charge(static_cast<uint64_t>(r));
				}
			}
		}
		munmap(m, static_cast<size_t>(size));
		::close(fd);
		pthread_mutex_lock(&this->_mutex);
		this->_stats.files_done++;
		pthread_mutex_unlock(&this->_mutex);
	}
	this->_finish(state_done, "completed");
#else
	this->_finish(state_aborted, "unsupported");
#endif
}

int64_t cache_prewarm::system_free_memory() {
	int64_t freemem = -1;
	FILE* f = fopen("/proc/meminfo", "r");
	if (f != NULL) {
		char line[256];
		while (fgets(line, sizeof(line), f) != NULL) {
			unsigned long long kb;
			if (sscanf(line, "MemFree: %llu kB", &kb) == 1) {
				freemem = static_cast<int64_t>(kb) * 1024;
				break;
			}
		}
		fclose(f);
	}
	// a container's limit: page cache counts against it and the kernel reclaims inside it,
	// so the headroom (limit - current) is what can be filled without evicting
	int64_t limit = read_number("/sys/fs/cgroup/memory.max");
	int64_t cur = read_number("/sys/fs/cgroup/memory.current");
	if (limit < 0 || cur < 0) {
		limit = read_number("/sys/fs/cgroup/memory/memory.limit_in_bytes");
		cur = read_number("/sys/fs/cgroup/memory/memory.usage_in_bytes");
		if (limit >= (static_cast<int64_t>(1) << 60)) {
			limit = -1;
		}
	}
	if (limit >= 0 && cur >= 0) {
		const int64_t head = limit > cur ? limit - cur : 0;
		if (freemem < 0 || head < freemem) {
			freemem = head;
		}
	}
	return freemem;
}

}	// namespace flare
}	// namespace gree
