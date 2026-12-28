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
 *	rebuild_seed.h
 *
 *	THE IN-CLUSTER SIDE OF A CONCURRENT SEED (docs/design-concurrent-seed.md §6.1, §5, §8; PR 4 of §11).
 *
 *	One object per attempt of handler_reconstruction::_staged_rebuild. It offers the seed token on the snapshot request,
 *	starts the WAL reader on the header's capability, watches it while the files arrive, replays the spool onto the
 *	staging copy and ends the attempt (stops the reader, removes the spool, publishes the numbers). Everything that is
 *	decided here is testable without a cluster: the caller hands in the paths, the numbers of its disk, a connection
 *	factory and the snapshot operation.
 *
 *	A master that does not answer the offer with the capability (an old master) leaves concurrent() false and the
 *	rebuild is the serial one it always was. So does a concurrent seed that cannot start (no room for the spool, the
 *	reader cannot be started) or whose serve ended before the reader attached: the attempt goes on serially. A master that
 *	refuses the offer for lack of space ("busy space") ends the attempt; the next ones offer no token (params.memory). Every way out of an attempt removes the spool (the destructor does, and so
 *	does end()); the live copy is never touched by this class.
 */
#ifndef	REBUILD_SEED_H
#define	REBUILD_SEED_H

#include <stdint.h>

#include <functional>
#include <memory>
#include <string>

#include "op_repl_snapshot.h"
#include "seed_wal_spool.h"

using namespace std;

namespace gree {
namespace flare {

class storage_rocksdb;

class rebuild_seed {
public:
	struct params {
		bool			offer;			// seed-concurrent-wal = auto
		string			spool_dir;		// <data_dir>/rebuild-spool-<attempt> (a sibling of the staging copy, same device)
		string			base_dir;		// the parent of spool_dir: where space is measured (the data dir)
		string			epoch;			// the history probed before the rebuild (S3)
		string			master_id;		// the lineage probed before the rebuild (S3)
		uint64_t		cap_bytes;		// seed-wal-spool-max-bytes (0 = auto)
		uint64_t		floor_bytes;	// kept free besides the files and the spool
		int64_t			max_lag_ms;		// seed-spool-max-lag-s
		uint64_t		max_bps;		// seed-wal-reader-max-bps
		uint64_t		replay_max_ms;	// the replay loop's deadline (0 = none): writes faster than the replay abandon the attempt
		double			snapshot_bytes_per_second;	// the estimate of the transfer rate for the precheck (0 = 50 MiB/s)
		seed_spool::connection_factory	factory;	// the reader's own connection to the source
		// the medium's room (default: seed_spool::probe_space); a test substitutes it
		std::function<seed_spool::space_info(const string&)>	probe;
		// every number the reader has changed (the node's stats); may be empty
		std::function<void(bool active, uint64_t spool_bytes, uint64_t lag_s)>	publish;
		std::function<void(const string& reason)>	aborted;		// seed_aborted_total{reason}: once per attempt
		storage_rocksdb*	memory;		// where a "busy space" refusal is kept across attempts (NULL = nowhere)
		params(): offer(true), cap_bytes(0), floor_bytes(1ULL << 30), max_lag_ms(120000), max_bps(64ULL << 20), replay_max_ms(1800000),
			snapshot_bytes_per_second(0), memory(NULL) {}
	};

	explicit rebuild_seed(const params& p);
	~rebuild_seed();

	// The offer on the request and the hooks on the header and the first file. The watcher shuts `snapshot_conn`'s socket
	// down (through a socket_kick taken here) when the reader fails, which ends a transfer blocked on a throttled stream at
	// once; the connection itself stays the receiver's, who closes it after transfer_done().
	void attach(op_repl_snapshot* sp, shared_connection snapshot_conn);
	// The hooks attach() binds (public so a test drives them without a transfer): the header (capability, reader start),
	// the first file (space precheck), the progress (bytes received so far).
	bool on_header(const op_repl_snapshot::seed_header& h, string& why);
	bool on_first_file(string& why);
	void on_progress(uint64_t received);
	// The header named the capability and the reader runs (false again after a return to the serial rebuild).
	bool concurrent() const { return this->_concurrent; }
	// The reader failed (or the header check refused): the named reason ("" = none). A reader that ended unattached is
	// not a failure.
	bool reader_failed(string& reason) const;
	// The reason the transfer was refused by a hook (source_changed): "" when it was not.
	string refused() const { return this->_refused; }
	// S4: the staged checkpoint belongs to the history the reader follows.
	bool checkpoint_matches(const string& staged_epoch, const string& staged_master_id) const;
	// The transfer is over: stop the watcher (the reader goes on, unless it ended unattached: then it is dropped).
	// busy_space = the source refused the offer for lack of space (op_repl_snapshot::is_busy_space).
	void transfer_done(bool busy_space = false);
	// Replay rounds onto `stg` until it holds everything the reader had; the reader is stopped when this returns
	// converged. `stop` is asked between rounds. A reader that turns out to have ended unattached is dropped and the
	// result is converged with concurrent() false: `stg` is still the checkpoint.
	seed_spool::drive_result replay(storage_rocksdb* stg, const string& incarnation, std::function<bool()> stop);
	// Counted once per attempt (the part of the reason before ':').
	void note_aborted(const string& reason);
	// The attempt is over, whatever the way: the reader stops, the spool is removed, the node's numbers are cleared.
	void end();

	seed_spool::seed_wal_spool* spool() { return this->_spool.get(); }
	const string& dir() const { return this->_p.spool_dir; }
	uint64_t cp_seq() const { return this->_cp_seq; }

private:
	void _publish();
	void _serial(const string& why);
	void _stop_watch();
	params								_p;
	string								_token;
	bool								_concurrent;
	bool								_same_device;
	uint64_t							_total_bytes;
	uint64_t							_received;
	uint64_t							_cp_seq;
	uint64_t							_behind_since_ms;
	string								_refused;
	string								_aborted;
	std::shared_ptr<seed_spool::socket_kick>	_kick;
	std::unique_ptr<seed_spool::seed_wal_spool>	_spool;
	std::unique_ptr<seed_spool::reader_watch>	_watch;
	rebuild_seed(const rebuild_seed&);
	rebuild_seed& operator=(const rebuild_seed&);
};

}	// namespace flare
}	// namespace gree

#endif	// REBUILD_SEED_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent
