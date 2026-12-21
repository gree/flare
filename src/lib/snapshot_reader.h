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
 *	snapshot_reader.h
 *
 *	The sender's disk reads of one checkpoint file (the CRC pass that precedes
 *	the stream, and the stream pass itself):
 *
 *	 - every byte read in either pass is charged to the same throttle, so the
 *	   snapshot-bwlimit bounds the disk read rate, not only the network rate;
 *	 - the file is read with POSIX_FADV_SEQUENTIAL, and the pages THIS reader
 *	   brought into the page cache are dropped (POSIX_FADV_DONTNEED) chunk by
 *	   chunk in BOTH passes (the CRC pass drops as it reads, the stream pass
 *	   as it sends). The stream pass therefore re-reads every non-resident
 *	   byte from disk (bounded by the same limiter; already in the 2x time).
 *	   Page residency is recorded (mincore) once, before the first read (the
 *	   CRC pass): a page that was cached before is never dropped, so a
 *	   snapshot serve does not evict the serving node's hot pages. (A page that
 *	   another reader faults in between the residency check and our read is
 *	   dropped too — it is then re-read on its next use, a bounded loss.)
 *	   Linux only; elsewhere the reader is a plain throttled pread.
 */
#ifndef	SNAPSHOT_READER_H
#define	SNAPSHOT_READER_H

#include <stdint.h>
#include <string>
#include <vector>
#include <sys/types.h>

#include "bwlimitter.h"

namespace gree {
namespace flare {

// where the bytes read from disk are accounted (and the reader is slowed down)
class snapshot_throttle {
public:
	virtual ~snapshot_throttle() {}
	virtual void charge(uint64_t bytes) = 0;
	// the configured rate in bytes per second (0 = unlimited or unknown): the reader bounds one step by it
	virtual uint64_t bytes_per_sec() const { return 0; }
};

// the node's limiter (rsync-style); bwlimit 0 = unlimited
class bwlimit_throttle : public snapshot_throttle {
private:
	bwlimitter&	_bw;
public:
	explicit bwlimit_throttle(bwlimitter& bw) : _bw(bw) {}
	// sleep_for_bwlimit sleeps by itself; its return value is the time already slept
	virtual void charge(uint64_t bytes) { _bw.sleep_for_bwlimit(bytes); }
	virtual uint64_t bytes_per_sec() const { return _bw.get_bwlimit() * 1024; }
};

class snapshot_reader {
private:
	snapshot_throttle*	_throttle;
	size_t				_chunk;
	int					_fd;
	uint64_t			_size;
	uint64_t			_pos;			// stream pass: next byte to read
	uint64_t			_released;		// stream pass: bytes below this are already dropped
	bool				_drop;			// page dropping is on (Linux, residency known)
	std::vector<unsigned char>	_resident;		// per page: cached before our first read

	// the read size of one step: the chunk, bounded so one step takes about 250 ms at the limiter's rate
	// (limit / 4, at least 4 KiB, at most the chunk); the chunk when there is no limit
	size_t _step() const;
	void _charge(uint64_t n) { if (this->_throttle != NULL && n > 0) this->_throttle->charge(n); }
	void _drop_range(uint64_t from, uint64_t to);
	void _release_to(uint64_t& released, uint64_t pos);

public:
	// chunk: the read size of both passes (the throttle is charged per chunk)
	snapshot_reader(snapshot_throttle* t, size_t chunk);
	~snapshot_reader();

	// opens, advises SEQUENTIAL, records which pages are cached. 0 or -1
	int open(const std::string& path);
	void close();
	uint64_t size() const { return this->_size; }
	bool dropping() const { return this->_drop; }

	// CRC-32 of the whole file; every chunk is charged. buf: chunk bytes of scratch. 0 or -1
	// progress (optional): called after every step (a chunk, or less at a low limit: see _step) with the bytes of THIS pass read so far (the caller rate-limits).
	// It returns false to stop the pass (the caller's bound, e.g. a capture deadline or a reader that went away); crc() then returns -1.
	typedef bool (*crc_progress_fn)(void* ctx, uint64_t pass_bytes);
	int crc(uint32_t& out, char* buf, crc_progress_fn progress = NULL, void* ctx = NULL);

	// stream pass: the next up to `want` (<= chunk) bytes; charged. Returns the count, 0 at EOF, -1 on error
	ssize_t read(char* buf, size_t want);

	// stream pass: the bytes returned so far were sent; drop the pages this reader brought in
	void release_sent();

	// test hook: is the page holding `off` cached now? (-1: unknown)
	static int page_resident(const std::string& path, uint64_t off);
};

}	// namespace flare
}	// namespace gree

#endif
