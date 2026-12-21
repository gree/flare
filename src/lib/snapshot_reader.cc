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
#include "snapshot_reader.h"
#include "util.h"

#include <algorithm>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/mman.h>
#endif

namespace gree {
namespace flare {

snapshot_reader::snapshot_reader(snapshot_throttle* t, size_t chunk):
		_throttle(t),
		_chunk(chunk),
		_fd(-1),
		_size(0),
		_pos(0),
		_released(0),
		_drop(false) {
}

snapshot_reader::~snapshot_reader() {
	this->close();
}

int snapshot_reader::open(const std::string& path) {
	this->close();
	int fd = ::open(path.c_str(), O_RDONLY);
	if (fd < 0) {
		return -1;
	}
	struct stat st;
	if (fstat(fd, &st) < 0) {
		::close(fd);
		return -1;
	}
	this->_fd = fd;
	this->_size = static_cast<uint64_t>(st.st_size);
	this->_pos = 0;
	this->_released = 0;
	this->_drop = false;
	this->_resident.clear();
#ifdef __linux__
	posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL);
	if (this->_size > 0) {
		// residency BEFORE any read: mincore on a mapping that is never touched
		void* m = mmap(NULL, static_cast<size_t>(this->_size), PROT_READ, MAP_SHARED, fd, 0);
		if (m != MAP_FAILED) {
			const long ps = sysconf(_SC_PAGESIZE);
			const size_t pages = static_cast<size_t>((this->_size + ps - 1) / ps);
			std::vector<unsigned char> vec(pages);
			if (mincore(m, static_cast<size_t>(this->_size), &vec[0]) == 0) {
				this->_resident.resize(pages);
				for (size_t i = 0; i < pages; i++) {
					this->_resident[i] = vec[i] & 1;
				}
				this->_drop = true;
			}
			munmap(m, static_cast<size_t>(this->_size));
		}
	}
#endif
	return 0;
}

void snapshot_reader::close() {
	if (this->_fd < 0) {
		return;
	}
	// an aborted serve: what was read and not yet released
	this->release_sent();
	::close(this->_fd);
	this->_fd = -1;
}

// drop the pages of [from, to) that were not cached before this reader's first read
void snapshot_reader::_drop_range(uint64_t from, uint64_t to) {
#ifdef __linux__
	if (!this->_drop || to <= from) {
		return;
	}
	const uint64_t ps = static_cast<uint64_t>(sysconf(_SC_PAGESIZE));
	// whole pages only: a page cut by the range end is left for the next call
	// (the final page is whole at EOF: `to` is rounded up there)
	uint64_t first = (from + ps - 1) / ps;
	uint64_t last = (to >= this->_size) ? (this->_size + ps - 1) / ps : to / ps;		// exclusive
	uint64_t p = first;
	while (p < last) {
		if (p < this->_resident.size() && this->_resident[p]) {
			p++;
			continue;
		}
		uint64_t q = p;
		while (q < last && !(q < this->_resident.size() && this->_resident[q])) {
			q++;
		}
		posix_fadvise(this->_fd, static_cast<off_t>(p * ps), static_cast<off_t>((q - p) * ps), POSIX_FADV_DONTNEED);
		p = q;
	}
#else
	(void)from;
	(void)to;
#endif
}

// drop what [released, pos) holds of non-resident pages; a page cut by `pos` is left for the next call
void snapshot_reader::_release_to(uint64_t& released, uint64_t pos) {
	if (pos > released) {
		this->_drop_range(released, pos);
		const uint64_t ps = static_cast<uint64_t>(sysconf(_SC_PAGESIZE));
		released = (pos >= this->_size) ? pos : (pos / ps) * ps;
	}
}

size_t snapshot_reader::_step() const {
	if (this->_throttle == NULL) {
		return this->_chunk;
	}
	const uint64_t bps = this->_throttle->bytes_per_sec();
	if (bps == 0) {
		return this->_chunk;
	}
	const uint64_t step = std::max<uint64_t>(bps / 4, 4096);
	return static_cast<size_t>(std::min<uint64_t>(step, this->_chunk));
}

int snapshot_reader::crc(uint32_t& out, char* buf, crc_progress_fn progress, void* ctx) {
	if (this->_fd < 0) {
		return -1;
	}
	uint32_t c = 0;
	uint64_t off = 0;
	uint64_t released = 0;
	while (off < this->_size) {
		size_t want = static_cast<size_t>(std::min<uint64_t>(this->_step(), this->_size - off));
		size_t have = 0;
		while (have < want) {
			ssize_t r = pread(this->_fd, buf + have, want - have, static_cast<off_t>(off + have));
			if (r < 0 && errno == EINTR) {
				continue;
			}
			if (r <= 0) {
				return -1;
			}
			have += static_cast<size_t>(r);
		}
		c = util::crc32(c, reinterpret_cast<const uint8_t*>(buf), have);
		off += have;
		this->_charge(have);
		// the pages this pass faulted in are dropped now (the originally resident ones stay)
		this->_release_to(released, off);
		if (progress != NULL && !progress(ctx, off)) {
			return -1;
		}
	}
	out = c;
	// the stream pass re-reads from disk (through the same limiter)
	return 0;
}

ssize_t snapshot_reader::read(char* buf, size_t want) {
	if (this->_fd < 0) {
		return -1;
	}
	const size_t step = this->_step();
	if (want > step) {
		want = step;
	}
	if (this->_pos >= this->_size) {
		return 0;
	}
	if (this->_pos + want > this->_size) {
		want = static_cast<size_t>(this->_size - this->_pos);
	}
	size_t have = 0;
	while (have < want) {
		ssize_t r = pread(this->_fd, buf + have, want - have, static_cast<off_t>(this->_pos + have));
		if (r < 0 && errno == EINTR) {
			continue;
		}
		if (r < 0) {
			return -1;
		}
		if (r == 0) {
			break;
		}
		have += static_cast<size_t>(r);
	}
	this->_pos += have;
	this->_charge(have);
	return static_cast<ssize_t>(have);
}

void snapshot_reader::release_sent() {
	this->_release_to(this->_released, this->_pos);
}

int snapshot_reader::page_resident(const std::string& path, uint64_t off) {
#ifdef __linux__
	int fd = ::open(path.c_str(), O_RDONLY);
	if (fd < 0) {
		return -1;
	}
	struct stat st;
	int ret = -1;
	if (fstat(fd, &st) == 0 && off < static_cast<uint64_t>(st.st_size)) {
		const uint64_t ps = static_cast<uint64_t>(sysconf(_SC_PAGESIZE));
		void* m = mmap(NULL, static_cast<size_t>(st.st_size), PROT_READ, MAP_SHARED, fd, 0);
		if (m != MAP_FAILED) {
			std::vector<unsigned char> vec((static_cast<size_t>(st.st_size) + ps - 1) / ps);
			if (mincore(m, static_cast<size_t>(st.st_size), &vec[0]) == 0) {
				ret = vec[off / ps] & 1;
			}
			munmap(m, static_cast<size_t>(st.st_size));
		}
	}
	::close(fd);
	return ret;
#else
	(void)path;
	(void)off;
	return -1;
#endif
}

}	// namespace flare
}	// namespace gree
