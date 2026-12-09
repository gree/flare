/**
 *	wal_standby.h
 *
 *	`flared --wal-standby-follow CONFIG` (docs/WAL_STANDBY_FOLLOW.md): an EXTERNAL
 *	standby. A flared on a VM outside the cluster, not in the node map, that
 *	connects OUT to each partition's master (no inbound connection, the
 *	operator never contacts it, no authentication). Per partition it pulls
 *	WAL with repl_sync_wal and applies it to its own RocksDB through the
 *	common apply rule, and it seeds / re-seeds with repl_snapshot.
 *
 *	It is fail closed (wal_standby_policy.h): when the identity changes or
 *	anything cannot be proven it stops applying and re-seeds. It reuses the
 *	in-cluster follower's pieces (op_repl_sync_wal::run_client_follow,
 *	storage_rocksdb::apply_wal_batches, op_repl_snapshot with the
 *	crash-safe swap_in_snapshot) and forks none of them.
 *
 *	It never sends a node command, never joins the node map and keeps no state
 *	the cluster can see: its failures cannot look like a promotion candidate or
 *	a replica repair state.
 */
#ifndef	WAL_STANDBY_H
#define	WAL_STANDBY_H

#include <signal.h>
#include <stdint.h>

#include <string>

#include "wal_standby_policy.h"

namespace gree {
namespace flare {
namespace wal_standby {

// Maps one op_repl_sync_wal result (strict follow) into the policy's class.
// `wire_fault` is op->get_wire_fault(); `detail` gets the text for the reason.
// The failing stage is carried by the result itself: connect failures never
// reach it (the caller retries), a request write failure and a reply read
// failure are client_transport_error, a malformed stream is
// client_protocol_error; both keep the cursor and retry.
slice_class classify_slice(int client_result, const std::string& wire_fault, std::string& detail);

// What the source says about itself on `stats` (the EPOCH line carries the
// same identity with every reply).
struct source_identity {
	bool		complete;		// epoch, incarnation and master_id were all read
	std::string	epoch;
	std::string	incarnation;
	std::string	master_id;
	std::string	epoch_reason;	// "continued" only after a planned handover with continuation
	source_identity(): complete(false) {}
	bool same_as(const source_identity& o) const {
		return complete && o.complete && epoch == o.epoch && incarnation == o.incarnation && master_id == o.master_id;
	}
};

bool probe_source(const std::string& host, int port, int connect_ms, int read_ms, source_identity& out);
// The current master of `p`: its static `source`, else `stats nodes` on the discovery endpoints.
bool find_master(const config& c, const partition_config& p, std::string& host, int& port, std::string& why);

class standby {
public:
	enum exit_code {
		exit_ok = 0,		// stopped by a signal
		exit_usage = 2,		// the configuration is not usable
		exit_fatal = 3,		// a data directory / database / state file failed: systemd restarts
	};
	explicit standby(const config& c);
	int run(volatile sig_atomic_t* stop);
private:
	config	_c;
};

// `flared --wal-standby-follow CONFIG_FILE`: reads, validates and runs.
int main_standby(const char* config_path, volatile sig_atomic_t* stop);

enum reset_exit_code {
	reset_exit_ok = 0,			// the request is written; the running (or the next started) follower acts on it
	reset_exit_usage = 2,		// the configuration or the arguments are not usable (no reason, unknown partition)
	reset_exit_not_held = 3,	// the partition is not held and --force was not given: its copy is being followed
	reset_exit_io = 4,			// the request could not be written
};

// `flared --wal-standby-reset CONFIG_FILE PARTITION REASON [--force]`: the user's explicit
// initialization of ONE partition. Writes STANDBY_RESET_REQUEST (with the reason) into that
// partition's data directory; the follower takes a new snapshot and replaces the copy. Without
// --force only a held partition is accepted. Needs the reason; touches nothing else.
int main_reset(const char* config_path, int partition, const char* reason, bool force);

enum restore_exit_code {
	restore_exit_ok = 0,			// every selected partition was pushed
	restore_exit_usage = 2,			// the configuration or the arguments are not usable
	restore_exit_refused = 3,		// a copy is not restorable (not proven, interrupted swap, identity changed)
	restore_exit_fatal = 4,			// a database could not be opened (the follower still holds it?)
	restore_exit_push_failed = 5,	// the destination declined or the transfer failed (some partitions may be pushed: see the stdout lines)
	restore_exit_destination = 6,	// the destination is not a reachable, empty new cluster (nothing was pushed)
};

// `flared --wal-standby-restore CONFIG_FILE HOST:PORT [PARTITION]`: pushes the standby's copy of
// every partition (or of PARTITION only) into the NEW cluster that answers on HOST:PORT
// (repl_snapshot_push; REDIRECT to the partition's master is followed). The follower must be
// stopped. Prints one `restore partition=N result=...` line per partition.
int main_restore(const char* config_path, const char* destination, int only_partition);

}	// namespace wal_standby
}	// namespace flare
}	// namespace gree

#endif	// WAL_STANDBY_H
