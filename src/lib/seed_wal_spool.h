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
 *	seed_wal_spool.h
 *
 *	THE RECEIVER'S WAL SPOOL OF A CONCURRENT SEED (docs/design-concurrent-seed.md,
 *	§2, §3, §6; PR 2 of §11).
 *
 *	While the snapshot files of a seed are arriving, a second stream reads the
 *	WAL after the checkpoint sequence `cp_seq` from the same source and keeps it
 *	in a durable SPOOL: a directory of the WAL archive's own segment files
 *	(wal_archive.h), so the format, the CRC checks and the reader are the ones
 *	that already exist. When the files are in and verified, the spool is
 *	replayed onto the copy through storage_rocksdb::apply_wal_batches.
 *
 *	This file is the LIBRARY. It never opens the snapshot, never touches the
 *	standby state or the in-cluster rebuild, and talks to the source through a
 *	connection factory, so a test can put a scripted source behind it. The
 *	callers (PR 3 standby, PR 4 in-cluster) hand it a factory, the identity
 *	they probed, and the numbers of their disk.
 *
 *	Rules it enforces (design §3, each is checked, none is assumed):
 *	  S1 the first spooled record is cp_seq + 1      (seam_gap / seam_overlap)
 *	  S2 every following record is previous + count  (seam_gap)
 *	  S3 every slice carries the identity pinned at the first one, and the
 *	     identity the caller probed                  (source_changed, ...)
 *	  S5 the batch CRC is verified on arrival and again when the segment is
 *	     read for the replay
 *	  S6 any breach, a spool write error, lsn_purged, lsn_ahead, a retiring
 *	     source, an unknown reply: the attempt FAILS with a named reason. The
 *	     library never repairs, skips or drops a batch.
 *
 *	The spool is bounded. When it is full the reader PAUSES (it asks for
 *	nothing) and never drops; a pause is not silent: every probe interval the
 *	reader asks the source for one batch at its position and throws the answer
 *	away, so a source that purged the position is found while the transfer is
 *	still running (lsn_purged -> seed_wal_lost), not after the commit.
 */
#ifndef	SEED_WAL_SPOOL_H
#define	SEED_WAL_SPOOL_H

#include <stdint.h>
#include <pthread.h>

#include <functional>
#include <string>
#include <vector>

#include "connection.h"
#include "wal_archive.h"

using namespace std;

namespace gree {
namespace flare {

class storage_rocksdb;

namespace seed_spool {

// {{{ wire tokens (the master's handling comes with PR 1)
// A new token for one attempt: 16 random bytes, 32 hex characters.
string make_token();
// "repl_sync_wal <lsn> <master_id> <epoch> <max_batches> <max_bytes> seed <token>\r\n"
string format_wal_request(uint64_t lsn, const string& master_id, const string& epoch,
	uint64_t max_batches, uint64_t max_bytes, const string& token);
// The receiver's offer on the snapshot request: " seed <token>" (to append after the bandwidth).
string snapshot_offer_suffix(const string& token);
// The header of the snapshot stream: "SNAPSHOT <cp_seq> <master_id> <nfiles> [seed <token> <total_bytes>]".
// has_seed is the master's capability: false for an old master (serial seed).
struct snapshot_header {
	uint64_t	cp_seq;
	string		master_id;
	uint64_t	nfiles;
	bool		has_seed;
	string		token;
	uint64_t	total_bytes;
	snapshot_header(): cp_seq(0), nfiles(0), has_seed(false), total_bytes(0) {}
};
// 0 = parsed; -1 = not a SNAPSHOT header. Trailing tokens that are not `seed <token> <total_bytes>` are ignored.
int parse_snapshot_header(const string& line, snapshot_header& out);
// }}}

// {{{ the reason a seed attempt ended (named, stable: the RUNBOOK table of PR 5 lists them)
extern const char* const kReasonSeamGap;			// S1/S2: a hole
extern const char* const kReasonSeamOverlap;		// S1/S2: a batch that starts at or before the position
extern const char* const kReasonCrc;				// S5: the batch CRC did not match on arrival
extern const char* const kReasonBadBatch;			// S5: a batch that is not a WriteBatch
extern const char* const kReasonSourceChanged;		// S3: other incarnation / master_id / identity moved mid-slice
extern const char* const kReasonEpochMismatch;		// S3: other epoch
extern const char* const kReasonNoIdentity;			// S3: an EPOCH line that does not name the copy and lineage
extern const char* const kReasonWireFault;			// a reply that is not a slice (second EPOCH, END without EPOCH, ...)
extern const char* const kReasonWalLost;			// lsn_purged: the source no longer has the position
extern const char* const kReasonLsnAhead;			// the source is behind cp_seq: it lost data or was rolled back
extern const char* const kReasonSeedUnknown;		// the source knows no serve of this token
extern const char* const kReasonSourceRetired;		// TAIL_END: the source is retiring
extern const char* const kReasonSourceLost;			// the connection could not be kept
extern const char* const kReasonUnknownReply;		// a SERVER_ERROR this reader does not know
extern const char* const kReasonSpoolIo;			// a spool write failed
extern const char* const kReasonSpoolDiskSlow;		// the durable head lags the in-memory head by more than seed-spool-max-lag-s
extern const char* const kReasonSpoolDirty;			// the spool directory holds something that is not this attempt's
extern const char* const kReasonCheckpointIdentity;	// S4: the checkpoint is of another history than the WAL stream
extern const char* const kReasonRamMeminfoUnreadable;	// RAM-backed spool: MemAvailable could not be read -> room 0 (pause)
extern const char* const kReasonRamCgroupUnreadable;	// RAM-backed spool: the cgroup's memory limit/usage could not be read -> room 0 (pause)
// }}}

// {{{ capacity (pure; the numbers are measured by test_seed_wal_spool.cc)
// The default cap of a spool on a DISK: min(free - S - floor, 25 % of the device, 256 GiB); 0 when nothing is left.
uint64_t auto_cap_disk(uint64_t free_bytes, uint64_t total_files_bytes, uint64_t floor_bytes, uint64_t device_bytes);
// The default cap of a spool on RAM-backed storage (tmpfs): the spool is memory, so min(10 % of the memory the process
// can still get, configured (0 = none)). That memory is the smaller of MemAvailable and `cgroup_room` (the room the
// process's cgroup has left, see cgroup_room(); ~0 = no cgroup bound). `configured` is seed-wal-spool-max-bytes.
uint64_t auto_cap_ram(uint64_t mem_available, uint64_t configured, uint64_t cgroup_room = ~0ULL);
// spool_min = max(1 GiB, 2 x wal_bytes_per_second x (estimated_transfer_s + 600)): what the receiver needs free for the
// spool besides the files (design §2.4 rule 1).
uint64_t spool_min_bytes(double wal_bytes_per_second, double estimated_transfer_s);
// The precheck before the first byte: free >= total_bytes + spool_min + floor.
bool precheck_ok(uint64_t free_bytes, uint64_t total_files_bytes, uint64_t spool_min, uint64_t floor_bytes);
// The cap in force NOW: the static cap, lowered to what the medium has left above `reserve` (the floor plus the snapshot
// files still to arrive). `used` is what the spool already holds, so a medium that shrank under it pauses the reader
// and a medium with room does not raise the cap beyond the configured one. Never below `used` (nothing is dropped).
uint64_t effective_cap(uint64_t cap, uint64_t used, uint64_t free_now, uint64_t reserve);
// Converged (design §6.1.4): what is still to be replayed (durable spool + the group in memory) is at most
// max(4 MiB, 2 s of the observed WAL rate).
bool converged(uint64_t pending_bytes, double observed_bytes_per_second);

struct space_info {
	uint64_t	free_bytes;		// available to this process on the spool's medium (disk: statvfs; tmpfs: min(tmpfs free, MemAvailable, cgroup room))
	uint64_t	device_bytes;	// size of the device (disk) or 0
	bool		ram_backed;		// the medium is tmpfs/ramfs
	uint64_t	mem_available;	// MemAvailable (kB * 1024) from the meminfo file, 0 if unreadable
	uint64_t	cgroup_room;	// RAM-backed: memory.max - memory.current - margin of the tightest cgroup on the path; ~0 = no bound
	bool		cgroup_limited;	// RAM-backed: some cgroup on the path has a limit
	string		unreadable;		// RAM-backed: empty, or the named reason (kReasonRam*Unreadable) the room could not be read: free_bytes is 0
	string		detail;			// what exactly could not be read (for the log)
	bool		ok;
	space_info(): free_bytes(0), device_bytes(0), ram_backed(false), mem_available(0), cgroup_room(~0ULL),
		cgroup_limited(false), ok(false) {}
};

// The memory room of the process's own cgroup (docs/seed-wal-spool.md): tmpfs pages are charged to the cgroup of the
// writer, so the limit that matters is memory.max, not the host's memory.
struct cgroup_result {
	bool		ok;			// false: a file that had to be read could not be (fail closed: the caller uses room 0)
	bool		limited;	// some cgroup from the process's own up to the mount root has a limit
	uint64_t	room;		// min over the limited cgroups of (limit - current - margin), floored at 0; ~0 when not limited
	string		detail;		// the failing file, or "v2"/"v1" and the tightest level
	cgroup_result(): ok(false), limited(false), room(~0ULL) {}
};
// The margin kept below a limit for the process's own growth (block cache, memtables, snapshot receive buffers):
// max(10 % of the limit, 1 GiB).
uint64_t cgroup_margin(uint64_t limit_bytes);
// `proc_cgroup` is /proc/self/cgroup, `root` the cgroup mount (/sys/fs/cgroup). cgroup v2 first; v1 when v2 files are absent.
cgroup_result cgroup_room(const string& proc_cgroup = "/proc/self/cgroup", const string& root = "/sys/fs/cgroup");

// statvfs + statfs of `path`, and MemAvailable from `meminfo_path`. For RAM-backed storage free_bytes is the smallest of the
// tmpfs free space, MemAvailable and the cgroup room; a read failure of either leaves 0 and names the reason in `unreadable`.
// Disk-backed media: statvfs only.
space_info probe_space(const string& path, const string& meminfo_path = "/proc/meminfo",
	const string& proc_cgroup = "/proc/self/cgroup", const string& cgroup_root = "/sys/fs/cgroup");
// The precheck before the first byte, on a measured medium. A RAM-backed medium whose room cannot be read refuses
// (`why` names it); otherwise as the plain precheck_ok on free_bytes. The serial seed path does not call this.
bool precheck_ok(const space_info& s, uint64_t total_files_bytes, uint64_t spool_min, uint64_t floor_bytes, string* why = NULL);
// MemAvailable of a meminfo text, in bytes; 0 if absent.
uint64_t parse_mem_available(const string& meminfo_text);
// }}}

// {{{ the reply of one repl_sync_wal request in spool mode
struct slice {
	enum status {
		ok = 0,
		transport,		// the connection broke or the reply could not be read: nothing was kept, the position is good
		abort_attempt,	// the attempt ends with `reason`
	};
	status						st;
	string						reason;
	vector<wal_archive::record>	records;	// contiguous from position + 1, CRC verified
	bool						more;		// MORE: the source has more after this slice
	uint64_t					latest;		// the source's latest sequence (EPOCH line)
	uint64_t					bytes;		// raw batch bytes in `records`
	slice(): st(transport), more(false), latest(0), bytes(0) {}
};
// Reads ONE reply from `c` (the request is already written). `id` is the expected identity: epoch and master_id must be
// given; incarnation may be empty and is then pinned from the first EPOCH line into `id` (so every later slice and the
// checkpoint check use it). `position` is the last sequence the caller holds; the first record must be position + 1.
// Nothing of a reply is returned unless it ends in END (the source re-checks its identity after the slice and sends an
// error instead of END when it moved).
slice read_slice(shared_connection c, wal_archive::identity& id, uint64_t position);
// }}}

typedef std::function<shared_connection()> connection_factory;

struct config {
	string		dir;				// the spool: a directory of segments, owned by this attempt
	string		token;				// `seed <token>` of this attempt; empty = none sent
	uint64_t	cp_seq;				// the checkpoint sequence
	wal_archive::identity	id;		// epoch and master_id as probed before the seed; incarnation "" = pin from the first slice
	bool		resume;				// the directory holds segments of THIS attempt (restart during the replay, §5.3b): verify and keep them
	uint64_t	resume_from;		// resume with an empty directory: the position to read from (the copy's cursor)
	uint64_t	cap_bytes;			// resolved cap (0 = no cap): see auto_cap_disk / auto_cap_ram
	uint64_t	group_bytes;		// a segment is written when the group reaches this many bytes ...
	int64_t		group_ms;			// ... or this old
	uint64_t	slice_batches;		// bounds asked of the source
	uint64_t	slice_bytes;
	int			poll_ms;			// idle poll, and the pause wait
	int			probe_ms;			// while paused: one purge probe per this
	int64_t		max_lag_ms;			// seed-spool-max-lag-s: a batch held in memory longer than this without becoming durable aborts (spool_disk_slow)
	uint64_t	max_bps;			// seed-wal-reader-max-bps (0 = none)
	int			transport_retries;	// reconnects before the attempt ends as source_lost (0 for the dial control connection)
	int			retry_ms;
	int			recheck_ms;			// how often the free space / MemAvailable is read again
	string		meminfo_path;
	string		proc_cgroup;		// /proc/self/cgroup (a test supplies a file)
	string		cgroup_root;		// /sys/fs/cgroup (a test supplies a tree)
	// Free space on the spool's medium. Default: probe_space(dir). A test substitutes it.
	std::function<space_info()>	space;
	// Bytes that must stay free on the medium besides the spool: the floor plus the snapshot files still to arrive. Default 0.
	std::function<uint64_t()>	reserve;
	// Called before a segment is written (a test seam to slow the spool's fsync) and every probe interval while the
	// reader is paused or idle (the dial caller sends its `stats` keepalive from here). Default: none.
	std::function<void()>		before_flush;
	std::function<void()>		keepalive;
	// The connection the factory returns is BORROWED: already open and owned by the caller (the control connection a
	// master dialed to a standby). The reader neither opens nor closes it; it is never retried (transport_retries 0).
	bool						borrowed;
	// Around every request/response of the reader (the write and the whole reply). The dial caller takes its session
	// mutex here (and sets the read deadline), so a `stats` probe of its own never interleaves with a slice.
	std::function<void()>		exchange_lock;
	std::function<void()>		exchange_unlock;
	config(): cp_seq(0), resume(false), resume_from(0), cap_bytes(0),
		group_bytes(16ULL << 20), group_ms(10000), slice_batches(1000), slice_bytes(16ULL << 20),
		poll_ms(500), probe_ms(60000), max_lag_ms(120000), max_bps(64ULL << 20),
		transport_retries(3), retry_ms(1000), recheck_ms(5000), meminfo_path("/proc/meminfo"),
		proc_cgroup("/proc/self/cgroup"), cgroup_root("/sys/fs/cgroup"), borrowed(false) {}
};

struct spool_stats {
	uint64_t	head;			// last sequence held (memory or disk)
	uint64_t	durable_head;	// last sequence of the last renamed segment
	uint64_t	spool_bytes;	// bytes of the segment files on disk
	uint64_t	mem_bytes;		// raw bytes of the group in memory
	uint64_t	wal_bytes;		// raw batch bytes received in total
	uint64_t	records;
	uint64_t	segments_written;
	uint64_t	slices;
	uint64_t	probes;
	uint64_t	paused_ms;		// total time the reader did not ask because the spool was full / the medium low
	bool		paused;
	string		pause_reason;	// while paused for an unreadable RAM room: the named reason; else empty
	bool		caught_up;		// the last slice said there was nothing more
	double		wal_bytes_per_second;	// since the first slice
	uint64_t	cap_in_force;
	uint64_t	last_lag_ms;
	spool_stats(): head(0), durable_head(0), spool_bytes(0), mem_bytes(0), wal_bytes(0), records(0), segments_written(0),
		slices(0), probes(0), paused_ms(0), paused(false), caught_up(false), wal_bytes_per_second(0), cap_in_force(0),
		last_lag_ms(0) {}
};

// What one replay round did.
struct replay_result {
	enum status {
		progressed = 0,	// applied a whole number of segments (possibly none: the spool had nothing past the cursor)
		failed,			// `reason`; the copy holds a valid prefix, nothing past the refusal was applied
	};
	status		st;
	string		reason;
	uint64_t	cursor;		// the copy's position after the round
	uint64_t	applied;	// batches applied (the rest of the group refused or skipped by the common rule are not counted)
	uint64_t	batches;	// batches handed to apply
	uint64_t	segments;	// segments consumed (and deleted) this round
	replay_result(): st(progressed), cursor(0), applied(0), batches(0), segments(0) {}
};

// The watcher of a transfer: a thread that asks `failed` every `poll_ms` and, the first time it answers true, calls `on_fail`
// once (the standby shuts down the snapshot socket through a socket_kick, which ends a read blocked on a throttled stream) and ends. stop() ends and
// joins it without calling on_fail; it is safe to call twice and from the destructor.
class reader_watch {
public:
	reader_watch(std::function<bool()> failed, std::function<void()> on_fail, int poll_ms = 100);
	~reader_watch();
	bool start();			// false: the thread could not be created
	void stop();
	bool fired() const;		// on_fail was called
private:
	static void* _run(void* a);
	std::function<bool()>	_failed;
	std::function<void()>	_on_fail;
	int						_poll_ms;
	pthread_t				_th;
	bool					_running;
	int						_stop;
	int						_fired;
	reader_watch(const reader_watch&);
	reader_watch& operator=(const reader_watch&);
};

class seed_wal_spool;
// Whether the reader's state must end the snapshot transfer: it failed, other than by ending unattached.
bool reader_ends_transfer(const seed_wal_spool& sp);

// How the watcher ends a read blocked on the snapshot stream without touching the receiving connection: a duplicate of the
// connection's socket, taken before the watcher starts, that fire() only shuts down. A shutdown acts on the socket, not on
// a descriptor, so the receiver's read (or write) returns at once, and the receiver alone keeps its connection, its buffers
// and its close. The duplicate is closed by the destructor, which the owner runs after the watcher is joined: while the
// watcher can fire, the descriptor it shuts down stays open and its number cannot be handed to another socket.
class socket_kick {
public:
	explicit socket_kick(int sock);						// sock < 0 or a failed dup: valid() is false and fire() does nothing
	explicit socket_kick(const shared_connection& c);	// the socket of an open TCP connection (other kinds: not valid)
	~socket_kick();
	bool valid() const { return this->_fd >= 0; }
	void fire() const;
private:
	int		_fd;
	socket_kick(const socket_kick&);
	socket_kick& operator=(const socket_kick&);
};

class seed_wal_spool {
public:
	seed_wal_spool(const config& cfg, connection_factory factory);
	~seed_wal_spool();

	// Prepares the directory (a fresh attempt removes whatever it holds: nothing of an older cp_seq may survive, §3 S6; a
	// resume verifies the existing segments) and starts the reader thread. 0 = started, -1 = reason() names why.
	int start();
	// Stops the reader (the connection is closed, the in-memory group is written if it is whole). Files stay.
	void stop();
	// Removes the spool directory and everything in it (the abandon paths, and after the replay is durable).
	void cleanup();

	bool failed() const;
	// The source's serve was gone before the reader ever attached: failed with seed_unknown to a request naming the token,
	// and no slice was ever served (a small snapshot is sent before the reader's first request). Nothing was spooled, so
	// the caller drops the reader and goes on with the serial seed. Every other failure answers false (fail closed).
	bool ended_unattached() const;
	string reason() const;
	bool running() const;
	spool_stats snapshot() const;
	// The identity the stream pinned (incarnation included once the first slice arrived).
	wal_archive::identity identity() const;
	// S4: the checkpoint the files made must be of the stream's history. True when epoch and master_id are the reader's.
	bool checkpoint_matches(const string& staged_epoch, const string& staged_master_id) const;

	// One replay round onto `stg` (the staging copy at cp_seq, or the committed standby copy): every segment whose
	// records continue the copy's cursor is streamed through apply_wal_batches in groups; after a segment is applied the
	// cursor is made durable (sync_wal_now) and only then is the segment deleted. Segments entirely at or below the
	// cursor are deleted the same way. Stops at the first refusal. `follow_generation` as the follower's (0 = none).
	// `incarnation` is the copy's own. Safe to call while the reader runs: it only consumes renamed segments.
	replay_result replay_round(storage_rocksdb* stg, const string& incarnation, uint64_t follow_generation = 0);
	// True when the reader has nothing more from the source for now and what is left to replay is within the
	// convergence bound (§6.1.4). The caller then stops the reader, runs a last round and hands over.
	bool converged_at(uint64_t cursor) const;
	// Diagnostics for tests.
	static const char* const kSegmentSuffix;
	// The names of the segment files in `dir`, sorted, each "<first>-<last>-<ms>.wal" (leftover .tmp files are ignored).
	static int list_segments(const string& dir, vector<string>& names);

private:
	struct impl;
	impl*	_p;
	seed_wal_spool(const seed_wal_spool&);
	seed_wal_spool& operator=(const seed_wal_spool&);
};

// The in-cluster rebuild's replay loop (design §6.1 steps 3-4; PR 4): replay rounds of `sp` onto the staging copy `stg`
// while the reader runs, until the copy has caught up with the reader (converged), then stop the reader and run the last
// rounds. Nothing here touches the source: after it returns the caller's own catch_up_to(L1) does the remainder.
struct drive_result {
	enum status {
		converged = 0,		// the copy holds everything the reader had; the reader is stopped
		failed,				// `reason`: a replay refusal, the reader failed (lsn_purged, identity, spool full for too long ...), or it ended
							// before convergence (reader_ended: only a stop() or a failure ends it, so that is a failure)
		stopped,			// the caller's stop() asked
		abandoned,			// `reason` replay_not_converging: the deadline passed before the copy caught up (writes outrun the replay)
	};
	status		st;
	string		reason;
	uint64_t	rounds;
	uint64_t	cursor;
	drive_result(): st(converged), rounds(0), cursor(0) {}
};
// `stop` is asked between rounds. `note` is called after each round with the reader's numbers (the metrics). `idle_ms`
// is the wait after a round that applied nothing. `max_ms` bounds the loop (0 = unbounded). The reader is stopped on EVERY
// way out (converged, stopped, failed, abandoned, an exception): the reader never ends by itself.
drive_result drive_replay(seed_wal_spool& sp, storage_rocksdb* stg, const string& incarnation,
	std::function<bool()> stop, std::function<void(const spool_stats&)> note, int idle_ms = 50, uint64_t max_ms = 0);

}	// namespace seed_spool
}	// namespace flare
}	// namespace gree

#endif	// SEED_WAL_SPOOL_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 noexpandtab autoindent
