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
 *	op_repl_snapshot.h
 *
 *	Physical reseed = "snapshot + WAL catch-up" bootstrap.
 *
 *	A reconstructing SLAVE (client side) pulls a consistent RocksDB
 *	checkpoint from its source (server side) as raw files, swaps it in as
 *	its live DB and seeds the replication cursor to the checkpoint's exact
 *	sequence number; the follow-up incremental WAL sync then ships only
 *	the delta. Compared to the logical full dump this transfers
 *	pre-compacted SST/blob files at network speed, generates NO write-path
 *	WAL churn on the receiver, and inherits the source's lineage token
 *	automatically (it travels inside the checkpoint as a reserved key).
 *
 *	Wire protocol (client → server, then server → client):
 *	  "repl_snapshot\r\n"
 *	  "SNAPSHOT <checkpoint_seq> <master_id> <nfiles>\r\n"
 *	  nfiles × ( "FILE <name> <size>\r\n" + <size> raw bytes )
 *	  "END\r\n"
 *	Errors: "SERVER_ERROR <msg>\r\n" at any line boundary.
 *
 *	VERIFICATION CAPTURE mode (CI-only kind driver, scripts/
 *	flare_v_capture_kind.py; never used by a reseed):
 *	  "repl_snapshot <bwlimit> capture [<deadline_sec>]\r\n"
 *	Before the checkpoint the server refuses ("SERVER_ERROR capture_refused
 *	<reason>") when a rebuild is in flight on this node, when the reserve,
 *	this copy's size or the free space (on tmpfs: cgroup memory headroom)
 *	is unknown, or when free < copy + reserve (the worst-case pin). While
 *	streaming: a write that makes no progress for kCaptureProgressMs or
 *	passes the total deadline (min(requested, kCaptureMaxDeadlineSec)) ends
 *	the serve, and a free-space drop below the reserve aborts it; every exit
 *	removes the checkpoint and releases the slot. The header carries a 5th
 *	token "capture" so the driver can refuse a server that ignored the mode.
 *
 *	A RESEED serve (no "capture" token) has the progress bound only
 *	(reseed_progress_timeout_ms, 120 s): a receiver that stays connected
 *	but stops reading ends the serve and releases the checkpoint, the pin
 *	and the slot; there is no total deadline and no capacity refusal.
 */
#ifndef	OP_REPL_SNAPSHOT_H
#define	OP_REPL_SNAPSHOT_H

#include "op.h"
#include <boost/function.hpp>
#include "storage.h"

using namespace std;

namespace gree {
namespace flare {

class op_repl_snapshot : public op {
public:
	// CONCURRENT SEED, client side (docs/design-concurrent-seed.md §1.2): what the source's header named. has_seed is the
	// capability: the source answered the offer with "seed <token> <total_bytes>", so the WAL stream may be started.
	struct seed_header {
		uint64_t	cp_seq;
		string		master_id;
		uint64_t	nfiles;
		bool		has_seed;
		string		token;
		uint64_t	total_bytes;
		seed_header(): cp_seq(0), nfiles(0), has_seed(false), total_bytes(0) {}
	};
protected:
	storage*			_storage;
	uint64_t			_bwlimit;					// KB/s: client's requested cap, sent with the request (0 = no preference)
	uint64_t			_peer_bwlimit_request;		// KB/s: server side — what the client asked for
	// R3-D: evaluated right before the swap replaces the local copy; false
	// refuses the swap (the staged copy is removed, the local copy is kept)
	boost::function<bool (string&)>	_pre_swap_gate;
	// COPY RETENTION (design §3.1): receive into this EXISTING empty
	// directory (data_dir/staging-<attempt>) and stop there — no gate, no
	// swap; the caller verifies and switches. "" = the legacy swap.
	string				_receive_dir;
	uint64_t			_received_seq;
	int64_t				_received_count;	// the live-key count the source stated for the checkpoint (-1 = none)
	bool				_busy;		// the source answered busy (one serve at a time)
	bool				_busy_space;	// ... "busy space": no room beside a concurrent seed's serve (design §4.2)
	string				_received_master_id;
	// checked between files and every kSpaceWatchBytes; false stops the transfer
	boost::function<bool (string&)>	_space_watch;
	// client side: (received bytes so far, the total the header named; 0 = not named), at most about once a second,
	// at the header, at each file's end and at the end
	boost::function<void (uint64_t, uint64_t)>	_progress;
	// client side: the receiver's offer of a concurrent seed and the hooks (see the setters)
	string				_seed_offer;
	boost::function<bool (const seed_header&, string&)>	_header_hook;
	boost::function<bool (string&)>	_first_file_hook;
	// server side: the request asked for capture mode (see the header)
	bool				_capture;
	bool				_want_ext_header;
	// server side: the request offered "seed <token>" (see snapshot_header.h); _seed_token_bad = the word was there
	// with a missing or malformed token (refused before anything is pinned)
	string				_seed_token;
	bool				_seed_token_bad;
	bool				_want_keepalive;		// server side: the requester skips KEEPALIVE lines
	string				_fail_cause;			// client side: why the last run_client ended early ("" = it did not)
	uint64_t			_capture_deadline_sec;

public:
	op_repl_snapshot(shared_connection c, storage* st);
	virtual ~op_repl_snapshot();

	void set_bwlimit(uint64_t bwlimit) { this->_bwlimit = bwlimit; };
	void set_pre_swap_gate(boost::function<bool (string&)> g) { this->_pre_swap_gate = g; };
	void set_receive_dir(const string& d) { this->_receive_dir = d; };
	void set_space_watch(boost::function<bool (string&)> w) { this->_space_watch = w; };
	void set_progress(boost::function<void (uint64_t, uint64_t)> f) { this->_progress = f; };
	// Offers "seed <token>" on the request (a source that serves it answers with the capability in the header).
	void set_seed_offer(const string& token) { this->_seed_offer = token; };
	// Called once with the parsed header, before the first file. false (with the reason) ends the transfer: the standby
	// starts its WAL reader here, on the capability, and refuses a header that names no room for it.
	void set_header_hook(boost::function<bool (const seed_header&, string&)> f) { this->_header_hook = f; };
	// Called once when the first FILE line has arrived (the reader has had a moment to measure the WAL rate): the
	// space precheck of design §2.4 rule 1. false (with the reason) ends the transfer.
	void set_first_file_hook(boost::function<bool (string&)> f) { this->_first_file_hook = f; };
	uint64_t get_received_seq() const { return this->_received_seq; };
	int64_t get_received_count() const { return this->_received_count; };
	bool is_busy() const { return this->_busy; };
	// Also busy, and the reason is space: asking again with the seed token cannot help on a small medium.
	bool is_busy_space() const { return this->_busy_space; };
	const string& get_failure_cause() const { return this->_fail_cause; };
	string get_received_master_id() const { return this->_received_master_id; };
	static const uint64_t kSpaceWatchBytes = 64ULL << 20;
	static const int kCaptureProgressMs = 30 * 1000;
	static const uint64_t kCaptureMaxDeadlineSec = 600;
	// RESEED serve (no capture): a write that makes no progress for this
	// long ends the serve — checkpoint removed, deletions re-enabled, slot
	// released — instead of pinning them for as long as a receiver stays
	// connected without reading. NO total deadline: a reseed throttled by
	// bwlimit takes as long as its size needs. Tests shorten it.
	static int reseed_progress_timeout_ms;
	// the source's checksum pass of a file sends nothing for as long as the throttled read takes (a
	// 256 MB file at 5 MB/s: ~50 s), and the receiver's read timeout is 30 s: a requester that asked
	// for keepalives gets one line at most this often while the source is silent. Tests shorten it.
	static int keepalive_interval_ms;

	// Pull the snapshot from the connected source and swap it in as the
	// local live DB (rocksdb only). Returns 0 on success; on any failure the
	// caller falls back to the legacy truncate+full-dump path.
	virtual int run_client();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
	virtual int _run_client();
	// client side: record and log why the transfer ended; returns -1
	int _fail(const string& cause);
	// client side: the reason a read from the source failed, from the connection
	string _read_failure();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_SNAPSHOT_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
