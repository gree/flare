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
 *	op_repl_snapshot_push.h
 *
 *	Physical INITIAL TRANSFER for cluster replication (source → destination
 *	cluster with the SAME partition count).
 *
 *	The intra-cluster snapshot bootstrap (op_repl_snapshot) is a PULL by the
 *	reconstructing slave; cluster replication pushes from the source master,
 *	so this op inverts the roles: the SOURCE (client) connects to the
 *	destination cluster and pushes a checkpoint + WAL tail; the DESTINATION
 *	node (server) receives, verifies and swaps it in.
 *
 *	Wire protocol (client = source partition master):
 *	  C: "repl_snapshot_push <partition> <partition_size> <bwlimit_kbps>\r\n"
 *	  S: "REDIRECT <host> <port>\r\n"       (receiver is not that partition's
 *	                                         master — reconnect there)
 *	   | "SERVER_ERROR <reason>\r\n"        (declined: partition count mismatch,
 *	                                         destination not fresh, ...)
 *	   | "OK\r\n"
 *	  C: "SNAPSHOT <checkpoint_seq> <master_id> <nfiles>\r\n"
 *	     nfiles × ( "FILE <name> <size> <crc32>\r\n" + raw bytes )
 *	     "END\r\n"
 *	  S: "SWAPPED\r\n"                      (files verified + swapped in)
 *	  C: repeated "WBATCH <lsn> <size>\r\n" + raw WriteBatch bytes — the WAL
 *	     tail since <checkpoint_seq>, closing the gap between the checkpoint
 *	     and the swap (live duplicate writes delivered before the swap were
 *	     wiped BY the swap; they are all in this range because everything on
 *	     the wire originated on the source) — then "WEND\r\n"
 *	  S: "STORED <applied>\r\n"
 *
 *	WAL-retention independence: the source holds RocksDB
 *	DisableFileDeletions() from just before the checkpoint until the WAL tail
 *	has been pushed, so the needed range can NOT be purged mid-transfer no
 *	matter how small wal-ttl/size caps are — the cost is source disk growth
 *	bounded by the transfer duration (bwlimit-bound; raise
 *	rocksdb-snapshot-bwlimit for large migrations).
 *
 *	INTRA-DESTINATION FAN-OUT: files arrive via a checkpoint, not via the
 *	write path, so the destination master's OWN slaves would silently stay
 *	empty (relay only ships normal writes). The receiving master therefore
 *	chains the same op to each Active slave of its partition (request flag
 *	`relay=1`; a slave accepts a relay hop instead of redirecting) and
 *	forwards the WAL-tail batches to them as it applies each one — every
 *	replica ends on the same lineage and cursor, and the live duplicate
 *	stream continues through the normal write relay afterwards.
 *
 *	Safety: the destination accepts only when it is FRESH (at most a few
 *	thousand keys — the live-duplicate trickle that lands between `enable` and
 *	this push; everything it wipes is by construction contained in the
 *	checkpoint ∪ WAL tail). A destination with real data declines and the
 *	source falls back to the legacy merge dump.
 */
#ifndef	OP_REPL_SNAPSHOT_PUSH_H
#define	OP_REPL_SNAPSHOT_PUSH_H

#include "op.h"
#include "cluster.h"
#include "storage.h"

using namespace std;

namespace gree {
namespace flare {

class op_repl_snapshot_push : public op {
public:
	enum client_result {
		client_result_none = 0,
		client_result_success,
		client_result_redirect,
		client_result_declined,
		client_result_error,
	};

	// destinations holding more keys than this decline the push. Non-zero
	// because the live duplicate stream starts delivering the moment
	// replication is enabled, a moment before this op can arrive — those
	// keys all originated on the source and are recovered by the
	// checkpoint + WAL tail, so wiping them is safe.
	static const uint64_t fresh_destination_threshold = 4096;

	// DESTINATION side: does this node accept a snapshot push at all? Set by
	// flared from `cluster-replication-snapshot-push` at start and on every
	// reload (one switch: a node with it false neither SENDS a push as a
	// source nor ACCEPTS one as a destination). The per-key-only seed of the
	// first cross-cluster migration (user decision 2026-10-13, item 1) must
	// not enter the push / history-adoption path by configuration, and a
	// switch honoured only by the source left a fresh destination open to a
	// push from any other source (default true) or a hand-sent command.
	static bool accept_push;

protected:
	cluster*			_cluster;
	storage*			_storage;
	int					_partition;
	int					_partition_size;
	uint64_t			_bwlimit;			// KB/s the SOURCE throttles the file stream at
	bool				_relay;				// server side: intra-destination hop (master -> its slave)
	string				_restore_id;		// server side: the reservation of this restore request ("" = none)
	bool				_restore;			// server side: strict empty-destination rule; client side: send the mark
	bool				_dry_run;			// restore only: judge the destination, receive nothing
	bool				_skip_wal_tail;		// client side: send the checkpoint only (restore from a quiescent standby)
	client_result		_client_result;
	string				_redirect_host;
	int					_redirect_port;

public:
	op_repl_snapshot_push(shared_connection c, cluster* cl, storage* st);
	virtual ~op_repl_snapshot_push();

	void set_bwlimit(uint64_t bwlimit) { this->_bwlimit = bwlimit; };
	// SOURCE side: stream no WAL tail (an empty WBATCH list, then WEND). Only
	// for a source nothing writes to after the checkpoint (the standby
	// restore): its tail would be the writes of its own open(), which address
	// the SOURCE's column family ids, and the destination recreates its
	// metadata family at the swap, so it would refuse them.
	// SOURCE side: mark the request as a restore ("restore=1"). The
	// destination then applies the strict empty rule instead of the freshness
	// tolerance, and must say so in its reply or nothing is sent.
	void set_restore(bool restore) { this->_restore = restore; };
	// SOURCE side, with set_restore: only ask whether the destination would accept
	// ("dryrun=1"); a receiver that would answers "OK restore=1" and changes nothing.
	void set_dry_run(bool dry) { this->_dry_run = dry; };
	// DESTINATION side: the strict rule of a restore. Live keys 0, tombstones
	// exactly 0 (an unknown count is not empty) and no client write ever.
	static bool restore_destination_is_empty(uint64_t live, bool tombstones_known, uint64_t tombstones, bool pristine) {
		return live == 0 && tombstones_known && tombstones == 0 && pristine;
	}
	void set_skip_wal_tail(bool skip) { this->_skip_wal_tail = skip; };
	client_result get_client_result() const { return this->_client_result; };
	string get_redirect_host() const { return this->_redirect_host; };
	int get_redirect_port() const { return this->_redirect_port; };

	// SOURCE side: push this node's storage (its partition's data) into the
	// destination cluster. Returns 0 on success; on redirect, sets
	// client_result_redirect + redirect host/port and returns -1.
	virtual int run_client(int partition, int partition_size);

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
	virtual int _run_client(int partition, int partition_size);
	int _relay_staging_to_slaves(const string& staging, uint64_t cp_seq,
			vector<shared_connection>& slave_sessions);
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_SNAPSHOT_PUSH_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
