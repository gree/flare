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
 *	op_repl_sync_wal.h
 *
 *	WAL-based incremental replication for RocksDB
 *
 *	$Id$
 */
#ifndef	OP_REPL_SYNC_WAL_H
#define	OP_REPL_SYNC_WAL_H

#include "op.h"
#include "storage.h"
#include "bwlimitter.h"

#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

using namespace std;

namespace gree {
namespace flare {

/**
 *	opcode class (repl_sync_wal)
 */
class op_repl_sync_wal : public op {
public:
	// Reason a client-side run ended. Used by the caller to decide
	// whether to fall back to a full dump and whether to adopt a new
	// master identity token after that dump.
	enum client_result {
		client_success          = 0,
		client_not_supported    = 1,  // server doesn't speak this op
		client_lsn_purged       = 2,  // slave too far behind
		client_lsn_ahead        = 3,  // slave newer than master
		client_master_id_mismatch = 4,// different lineage
		client_server_error     = 5,  // any other server-side failure
		client_apply_error      = 6,  // slave failed to apply a batch
		client_protocol_error   = 7,  // unparseable response
		client_epoch_mismatch   = 8,  // the source is serving a different history
		client_no_epoch         = 9,  // the source does not identify its history
		// STRICT FOLLOW only (set_follow_strict; the external standby). The
		// in-cluster follower never sees these: with strict off every one of
		// the cases below keeps the result it always had.
		client_wire_fault       = 10, // the reply itself is not provable: CRC, malformed line, gap, overlap, duplicate (get_wire_fault names it)
		client_source_changed   = 11, // the EPOCH line names another incarnation / master_id than the one followed
		client_unknown_reply    = 12, // a server error or a line this client does not know
		client_transport_error  = 13, // the request could not be written or the reply stream broke: the data is not in question
	};

protected:
	storage*	_storage;
	uint64_t	_lsn;
	string		_client_master_id;    // master_id the slave claims to follow
	string		_server_master_id;    // master_id extracted from a mismatch reply
	client_result _client_result;

	// Server-side throttling configuration. Set by the handler
	// before _run_server() runs; defaults are "no limit" so unit
	// tests that construct this op directly are unaffected.
	uint64_t	_max_batch_bytes;   // 0 = unlimited
	int			_bwlimit_kbps;      // 0 = no rate limit
	int			_interval_usec;     // 0 = no per-batch sleep
	// FOLLOW MODE (SAF-10b stage 3b). A follower asks for a BOUNDED slice of
	// the stream and is told whether more is waiting, so one response can
	// never materialise a far-behind reader's whole backlog, and the server
	// never holds the write path while a slow reader drains.
	string		_client_epoch;      // the history the follower's position belongs to
	uint64_t	_max_batches;       // 0 = unbounded (the reconstruction path)
	uint64_t	_max_response_bytes;
	// server side: "seed <token>" of the request (the attached reader of a concurrent seed); bad = word without a valid token
	string		_seed_token;
	bool		_seed_token_bad;
	// Server -> client: the history this source is serving, and whether more
	// updates are waiting after this response.
	string		_server_epoch;
	bool		_more_available;
	// Client side, for the follower's bookkeeping.
	string		_incarnation;       // the copy this apply belongs to
	uint64_t	_applied;
	uint64_t	_skipped;
	uint64_t	_server_latest_lsn;
	// Set by run_client_follow: a reply without an EPOCH line is refused
	// (never applied verbatim) in follow mode (D2).
	bool		_follow_mode;
	uint64_t	_follow_generation;	// D7: 0 = not checked
	// STRICT FOLLOW (docs/WAL_STANDBY_FOLLOW.md): a follower that is not in the
	// node map and cannot ask anybody what a surprise means. It refuses, and
	// writes nothing for, whatever it cannot prove: a CRC that is missing or
	// wrong, a batch that does not continue the previous one exactly (gap,
	// overlap, duplicate), a second or incomplete EPOCH line, a source copy
	// other than the one expected, an error or line it does not know.
	bool		_follow_strict;
	string		_expect_source_incarnation;	// "" = not checked
	string		_expect_source_master_id;	// "" = not checked
	uint64_t	_follow_from_lsn;		// the applied position the request carried
	bool		_strict_first;			// no batch of this reply was accepted yet
	uint64_t	_strict_next;			// the sequence the next batch must start at
	bool		_epoch_line_seen;
	string		_server_incarnation;	// from the EPOCH line
	string		_server_line_master_id;	// from the EPOCH line
	string		_wire_fault;			// why the reply was refused (strict)
	int _fail_wire(const char* fault);
	// TAIL DRAIN (reverse dial, standby_retire_policy.h). Server side: a demoted master that is
	// retiring serves the standby up to _retire_s (its last sequence when it stopped taking writes,
	// 0 = not retiring), never a batch beyond it, and says TAIL_END once everything up to it is in
	// the reply. Client side: the S the source named in TAIL_END (0 = none).
	uint64_t	_retire_s;
	bool		_tail_end_sent;
	uint64_t	_tail_end_s;
#ifdef HAVE_LIBROCKSDB
	// Follow mode: batches that passed their CRC and wait to be applied as
	// one group (see _parse_text_client_parameters).
	vector<pair<uint64_t, rocksdb::WriteBatch> >	_pending;
	size_t		_pending_bytes;
	size_t		_group_batches;
	size_t		_group_bytes;
	int _flush_pending();
#endif

public:
	void set_follow_generation(uint64_t g) { this->_follow_generation = g; }
	void set_follow_strict(bool b) { this->_follow_strict = b; }
	void set_expected_source(const string& incarnation, const string& master_id) {
		this->_expect_source_incarnation = incarnation;
		this->_expect_source_master_id = master_id;
	}
	const string& get_wire_fault() const { return this->_wire_fault; }
	// server side: only the dial worker of a RETIRING master sets this (an in-cluster follower never sees TAIL_END)
	void set_retire_tail(uint64_t s) { this->_retire_s = s; }
	bool get_tail_end_sent() const { return this->_tail_end_sent; }
	// client side: the S of a TAIL_END line of the last reply (0 = none)
	uint64_t get_tail_end() const { return this->_tail_end_s; }
	// server side: the position the follower asked from
	uint64_t get_request_lsn() const { return this->_lsn; }
	const string& get_server_incarnation() const { return this->_server_incarnation; }
	const string& get_server_line_master_id() const { return this->_server_line_master_id; }
#ifdef HAVE_LIBROCKSDB
	// How many verified batches / bytes one apply call takes (follow mode).
	// A group is one exclusive window of the apply lock.
	void set_apply_group(size_t batches, size_t bytes) { this->_group_batches = batches; this->_group_bytes = bytes; }
#endif
	static const size_t kMinWireBatchBytes = 12;
	static const size_t kMaxWireBatchBytes = static_cast<size_t>(1) << 30;
	// Slice bounds of the catch-up. The server never builds more than
	// kServerMaxSliceBytes of WAL for one request, whatever the client asks
	// (an unbounded request, 0, included); the catch-up asks for
	// kCatchUpSliceBytes. A batch is never split, so one slice can exceed the
	// bound by its last batch.
	//
	// THE BOUND (hard): the sender holds at most one slice plus ONE write.
	// One write is at most storage::entry::max_client_data_size (256 MiB, the
	// value a master accepts from a client, an append/prepend result included)
	// plus its metadata (key, header, RocksDB's write-group merge, default
	// max_write_batch_group_size_bytes ~1 MiB). So the sender holds at most
	// kServerMaxSliceBytes + 256 MiB + metadata, which is below the receiver's
	// kMaxWireBatchBytes wire limit: a batch the sender keeps is never one the
	// receiver refuses (no full re-copy because of a too-large batch). A write
	// applied by a replica, dump or WAL path is not held to the 256 MiB (a
	// replica keeps what an older master accepted, up to the 2 GiB protocol
	// limit); such a batch is served by WAL when it is under the wire limit.
	static const uint64_t kServerMaxSliceBytes = 256ULL * 1024 * 1024;
	static const uint64_t kCatchUpSliceBytes;
	// the byte bound the server applies to a request for `requested` (0 = unbounded)
	static uint64_t clamp_slice_bytes(uint64_t requested);
	// a test lowers the cap to see it applied without writing 256 MB; 0 restores the default
	static void set_server_max_slice_bytes_for_test(uint64_t bytes);
	static const size_t kApplyGroupBatches;
	static const size_t kApplyGroupBytes;
	op_repl_sync_wal(shared_connection c, storage* st);
	virtual ~op_repl_sync_wal();

	// Entry point on the slave side. `lsn` is the slave's last applied
	// sequence number and `master_id` is the identity token the slave
	// believes its master has. An empty token means "I have no prior
	// lineage, treat me as fresh".
	virtual int run_client(uint64_t lsn, const string& master_id);
	// R3-D: reconstruction catch-up bound to a HISTORY. The copy's epoch is
	// sent; the source refuses another history, and nothing is applied
	// unless the reply identifies the SAME history (an epoch-less reply —
	// an older source — is refused, never treated as a match).
	int run_client_reconstruct(uint64_t lsn, const string& master_id, const string& expected_epoch);
	// Follow-mode entry point. Applies through the COMMON APPLY RULE
	// (storage_rocksdb::apply_wal_batch), never verbatim, and stops at the
	// bounds the caller set. Returns 0 when the slice was consumed.
	int run_client_follow(uint64_t lsn, const string& master_id, const string& expected_epoch,
		const string& incarnation, uint64_t max_batches, uint64_t max_response_bytes);
	bool get_more_available() const { return this->_more_available; }
	const string& get_server_epoch() const { return this->_server_epoch; }
	uint64_t get_applied() const { return this->_applied; }
	uint64_t get_skipped() const { return this->_skipped; }
	uint64_t get_server_latest_lsn() const { return this->_server_latest_lsn; }

	// Result inspectors populated after run_client() returns.
	client_result get_client_result() const { return this->_client_result; }
	const string& get_server_master_id() const { return this->_server_master_id; }

	// Server-side throttling configuration. These are applied only
	// on the streaming side (`_run_server`); receiving side is a
	// no-op for these settings.
	void set_max_batch_bytes(uint64_t n) { this->_max_batch_bytes = n; }
	void set_wal_sync_bwlimit(int kbps)  { this->_bwlimit_kbps    = kbps; }
	void set_wal_sync_interval(int usec) { this->_interval_usec   = usec; }

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
	virtual int _run_client(uint64_t lsn, const string& master_id);
	virtual int _parse_text_client_parameters();
	int _parse_text_client_stream();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_SYNC_WAL_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
