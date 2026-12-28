/**
 *	wal_standby_policy.h
 *
 *	F2 (docs/WAL_STANDBY_FOLLOW.md): the pure rules of `flared --wal-standby-follow`,
 *	a follower that is NOT in the node map. It connects out to the partition
 *	master, pulls its WAL with repl_sync_wal, applies it to its own RocksDB, and
 *	seeds / re-seeds with repl_snapshot.
 *
 *	The follower is FAIL CLOSED: whenever the epoch, master_id, incarnation or
 *	any identity changes, or anything cannot be proven (gap, overlap, duplicate,
 *	CRC, unknown reply), it stops applying. The chain continuation of F1
 *	(chain_continuation.h) is the only way an established copy is kept across a
 *	change of master, and only on a complete receipt.
 *
 *	A standby is the LAST copy of the data, so it never replaces a copy by
 *	itself (docs/WAL_STANDBY_FOLLOW.md, "HOLD_COPY"): the one automatic seed is
 *	the FIRST one (no seed was ever started: the durable latch is absent, and
 *	the copy is empty). Every other `act_reseed` verdict below is turned into
 *	`act_hold` by apply_seed_policy(): the copy is not touched, nothing is
 *	applied, the state and the reason are recorded, and only the user's
 *	explicit reset (`flared --wal-standby-reset`) takes a new snapshot.
 *
 *	Nothing here reads a socket, a disk or a clock, so every rule is
 *	unit-testable (test/lib/test_wal_standby.cc). The IO is in wal_standby.cc.
 */
#ifndef	WAL_STANDBY_POLICY_H
#define	WAL_STANDBY_POLICY_H

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <map>
#include <string>
#include <vector>

#include "chain_continuation.h"
#include "standby_dial_policy.h"
#include "standby_retire_policy.h"

namespace gree {
namespace flare {
namespace wal_standby {

// {{{ batch sequence (strict follow)
enum seq_verdict {
	seq_ok = 0,
	seq_gap,			// a sequence between the position and the batch was never delivered
	seq_duplicate,		// everything the batch carries was already delivered
	seq_overlap,		// the batch starts inside what the previous batch covered
};

inline const char* seq_verdict_name(seq_verdict v) {
	switch (v) {
	case seq_ok: return "ok";
	case seq_gap: return "gap";
	case seq_duplicate: return "duplicate";
	case seq_overlap: return "overlap";
	}
	return "?";
}

/**
 *	One batch of a repl_sync_wal reply, covering [base, base+count-1].
 *	  first          no batch of this reply was accepted yet
 *	  cursor         the applied LSN the request was made from
 *	  next_expected  (not first) the first sequence the batch must start at
 *	The FIRST batch is the one that holds cursor+1, so it may start at or below
 *	cursor (the common apply rule skips what is already applied); it may not
 *	start above cursor+1 and may not end at or below cursor. Every later batch
 *	starts exactly where the previous one ended. A batch of no changes covers no
 *	sequence and is not judged.
 */
inline seq_verdict check_batch_sequence(uint64_t cursor, bool first, uint64_t next_expected,
		uint64_t base, uint32_t count) {
	if (count == 0) {
		return seq_ok;
	}
	const uint64_t end = base + count - 1;
	if (first) {
		if (base > cursor + 1) {
			return seq_gap;
		}
		if (end <= cursor) {
			return seq_duplicate;
		}
		return seq_ok;
	}
	if (base > next_expected) {
		return seq_gap;
	}
	if (base < next_expected) {
		return end < next_expected ? seq_duplicate : seq_overlap;
	}
	return seq_ok;
}
// }}}

// {{{ "busy space": the source has no room for a concurrent seed's serve (docs/design-concurrent-seed.md §4.2)
// Only a request with the seed token is admitted on space, so after such a refusal the next attempts at that source
// (master_id, epoch) offer none: the classic serial seed. In memory only: a restart offers once more.
struct seed_space_refusal {
	bool		refused;
	std::string	master_id;
	std::string	epoch;
	seed_space_refusal(): refused(false) {}
	void note(const std::string& m, const std::string& e) {
		refused = true;
		master_id = m;
		epoch = e;
	}
	// false = offer no token; asked about another source, the record is dropped
	bool offer_allowed(const std::string& m, const std::string& e) {
		if (refused && (master_id != m || epoch != e)) {
			refused = false;
		}
		return !refused;
	}
	void clear() { refused = false; }
};
// }}}

// {{{ durable state (STANDBY_STATE in the data directory)
/**
 *	What the follower durably knows about the copy in its data directory.
 *	  seeding    a snapshot was asked for and has not been proven: the copy in
 *	             the directory is NOT to be continued (nor served)
 *	  following  the copy is a proven snapshot of `epoch` / `incarnation` /
 *	             `master_id` taken at `seed_seq`
 *	The applied cursor is NOT here: it lives in the database, in the same
 *	WriteBatch as the changes it covers (storage_rocksdb::apply_wal_batches).
 */
struct state_record {
	enum phase_t { phase_none = 0, phase_seeding, phase_following };
	phase_t		phase;
	int			partition;
	std::string	attempt;			// seeding: this attempt's id
	std::string	source;				// "host:port" the snapshot was taken from
	std::string	epoch;				// following: the history the copy belongs to
	std::string	incarnation;		// following: the SOURCE copy that history was read from
	std::string	master_id;			// following: the lineage
	std::string	local_incarnation;	// following: this follower's own copy (minted by the swap)
	uint64_t	seed_seq;			// the checkpoint's exact sequence
	int64_t		seeded_unix;
	uint64_t	seed_count;			// snapshots taken into this directory so far
	// following with a spool still to replay (docs/design-concurrent-seed.md §6.2): the attempt whose spool directory holds
	// WAL the copy has not applied yet. Empty = none. Written only while set, so a state file without a spool is byte-for-byte
	// what an older binary wrote and reads, and a new binary reads an old file as "no spool".
	std::string	spool;
	state_record(): phase(phase_none), partition(-1), seed_seq(0), seeded_unix(0), seed_count(0) {}
};

static const char* const kStateFileName = "STANDBY_STATE";
static const char* const kStatusFileName = "STANDBY_STATUS";

inline std::string format_state(const state_record& r) {
	std::string o = "FLARE_STANDBY 1\n";
	o += std::string("phase ") + (r.phase == state_record::phase_following ? "following"
		: (r.phase == state_record::phase_seeding ? "seeding" : "none")) + "\n";
	char num[64];
	snprintf(num, sizeof(num), "%d", r.partition);
	o += std::string("partition ") + num + "\n";
	o += "attempt " + (r.attempt.empty() ? std::string("-") : r.attempt) + "\n";
	o += "source " + (r.source.empty() ? std::string("-") : r.source) + "\n";
	o += "epoch " + (r.epoch.empty() ? std::string("-") : r.epoch) + "\n";
	o += "incarnation " + (r.incarnation.empty() ? std::string("-") : r.incarnation) + "\n";
	o += "master_id " + (r.master_id.empty() ? std::string("-") : r.master_id) + "\n";
	o += "local_incarnation " + (r.local_incarnation.empty() ? std::string("-") : r.local_incarnation) + "\n";
	snprintf(num, sizeof(num), "%llu", (unsigned long long)r.seed_seq);
	o += std::string("seed_seq ") + num + "\n";
	snprintf(num, sizeof(num), "%lld", (long long)r.seeded_unix);
	o += std::string("seeded_unix ") + num + "\n";
	snprintf(num, sizeof(num), "%llu", (unsigned long long)r.seed_count);
	o += std::string("seed_count ") + num + "\n";
	if (!r.spool.empty()) {
		o += "spool " + r.spool + "\n";
	}
	o += "end\n";
	return o;
}

/**
 *	0 = parsed; -1 = not trustworthy (wrong header, a missing or unknown key, a
 *	number that does not parse, no `end` line). An untrustworthy state is the
 *	same as no state: the copy is re-seeded.
 */
inline int parse_state(const std::string& text, state_record& out) {
	state_record r;
	size_t pos = 0;
	bool header = false, ended = false;
	unsigned seen = 0;
	while (pos < text.size()) {
		size_t nl = text.find('\n', pos);
		if (nl == std::string::npos) {
			return -1;		// a last line without its newline: torn
		}
		const std::string line = text.substr(pos, nl - pos);
		pos = nl + 1;
		if (ended) {
			return -1;		// something after `end`
		}
		if (!header) {
			if (line != "FLARE_STANDBY 1") {
				return -1;
			}
			header = true;
			continue;
		}
		if (line == "end") {
			ended = true;
			continue;
		}
		const size_t sp = line.find(' ');
		if (sp == std::string::npos || sp == 0) {
			return -1;
		}
		const std::string k = line.substr(0, sp);
		std::string v = line.substr(sp + 1);
		if (v == "-") {
			v.clear();
		}
		char* e = NULL;
		if (k == "phase") {
			if (v == "following") r.phase = state_record::phase_following;
			else if (v == "seeding") r.phase = state_record::phase_seeding;
			else if (v == "none") r.phase = state_record::phase_none;
			else return -1;
			seen |= 1;
		} else if (k == "partition") {
			r.partition = static_cast<int>(strtol(v.c_str(), &e, 10));
			if (v.empty() || *e != '\0') return -1;
			seen |= 2;
		} else if (k == "attempt") { r.attempt = v; seen |= 4; }
		else if (k == "source") { r.source = v; seen |= 8; }
		else if (k == "epoch") { r.epoch = v; seen |= 16; }
		else if (k == "incarnation") { r.incarnation = v; seen |= 32; }
		else if (k == "master_id") { r.master_id = v; seen |= 64; }
		else if (k == "local_incarnation") { r.local_incarnation = v; seen |= 128; }
		else if (k == "seed_seq") {
			r.seed_seq = strtoull(v.c_str(), &e, 10);
			if (v.empty() || *e != '\0') return -1;
			seen |= 256;
		} else if (k == "seeded_unix") {
			r.seeded_unix = static_cast<int64_t>(strtoll(v.c_str(), &e, 10));
			if (v.empty() || *e != '\0') return -1;
			seen |= 512;
		} else if (k == "seed_count") {
			r.seed_count = strtoull(v.c_str(), &e, 10);
			if (v.empty() || *e != '\0') return -1;
			seen |= 1024;
		} else if (k == "spool") {
			// optional: absent in every file an older binary wrote; a value is a word (an attempt id)
			if (v.empty()) return -1;
			r.spool = v;
		} else {
			return -1;
		}
	}
	if (!header || !ended || seen != 2047) {
		return -1;
	}
	out = r;
	return 0;
}
// }}}

// {{{ verdicts
enum action {
	act_follow = 0,		// keep following (or: the copy is proven, start / continue)
	act_retry,			// nothing is wrong with the copy; ask again after a backoff
	act_reseed,			// stop applying; take a snapshot
	act_continue,		// F1: the chain continues on the new master: switch the copy to it (one batch), then follow
	act_hold,			// HOLD_COPY: keep the copy untouched, apply nothing, record why, wait for the user's reset
};

struct verdict {
	action		act;
	std::string	reason;
	verdict(action a, const std::string& r): act(a), reason(r) {}
};

/**
 *	What the follower holds locally, read at start and before every slice.
 */
struct local_view {
	state_record	state;			// the durable record (phase_none = absent / untrusted)
	std::string		epoch;			// the database's source epoch
	std::string		master_id;		// the database's lineage
	std::string		incarnation;	// the database's own copy identity
	uint64_t		cursor;			// the database's applied position
	local_view(): cursor(0) {}
};

/**
 *	Is the copy in the data directory provably the one the durable record
 *	describes? Anything else is a re-seed: no record, an interrupted snapshot
 *	(seeding), a copy whose identity or cursor moved under the record.
 */
inline verdict check_local(const local_view& l) {
	switch (l.state.phase) {
	case state_record::phase_none:
		return verdict(act_reseed, "no_state");
	case state_record::phase_seeding:
		return verdict(act_reseed, "interrupted_snapshot");
	case state_record::phase_following:
		break;
	}
	const state_record& s = l.state;
	if (s.epoch.empty() || s.incarnation.empty() || s.master_id.empty() || s.local_incarnation.empty() || s.seed_seq == 0) {
		return verdict(act_reseed, "state_incomplete");
	}
	if (l.epoch.empty() || l.master_id.empty() || l.incarnation.empty() || l.cursor == 0) {
		return verdict(act_reseed, "local_identity_missing");
	}
	if (l.epoch != s.epoch) {
		return verdict(act_reseed, "local_epoch_changed");
	}
	if (l.master_id != s.master_id) {
		return verdict(act_reseed, "local_master_id_changed");
	}
	if (l.incarnation != s.local_incarnation) {
		return verdict(act_reseed, "local_copy_replaced");
	}
	if (l.cursor < s.seed_seq) {
		return verdict(act_reseed, "cursor_below_seed");
	}
	return verdict(act_follow, "local_proven");
}

/**
 *	May a repl_sync_wal request be made at all? The expected epoch, lineage and
 *	copy identity must all be known: an empty expected_epoch (or any other
 *	trick) would let the source answer past an epoch mismatch, and a batch of
 *	another history would be applied. Never relaxed.
 */
inline bool request_allowed(const local_view& l, std::string& why) {
	if (check_local(l).act != act_follow) {
		why = check_local(l).reason;
		return false;
	}
	if (l.epoch.empty() || l.master_id.empty() || l.incarnation.empty()
			|| l.state.incarnation.empty() || l.cursor == 0) {
		why = "identity_unknown";
		return false;
	}
	return true;
}
// }}}

// {{{ slice classification and judgement
/**
 *	What one repl_sync_wal attempt turned out to be, independent of the
 *	transport (the IO layer maps the op's result into this).
 */
enum slice_class {
	sc_ok = 0,				// applied (or nothing new), carrying the identity followed
	sc_transport,			// could not connect / the stream broke: the data is not in question
	sc_cursor_purged,		// lsn_purged: the source no longer holds our position
	sc_cursor_ahead,		// lsn_ahead: we claim more than the source has
	sc_identity_changed,	// epoch / master_id / incarnation differ, or the source cannot name its history
	sc_wire_fault,			// CRC, malformed line, gap, overlap, duplicate: evidence of loss or corruption
	sc_unprovable,			// unknown reply, apply refusal, a server error: stop applying, ask again a bounded number of times
};

inline const char* slice_class_name(slice_class c) {
	switch (c) {
	case sc_ok: return "ok";
	case sc_transport: return "transport";
	case sc_cursor_purged: return "lsn_purged";
	case sc_cursor_ahead: return "lsn_ahead";
	case sc_identity_changed: return "identity_changed";
	case sc_wire_fault: return "wire_fault";
	case sc_unprovable: return "unprovable";
	}
	return "?";
}

/**
 *	The verdict for a slice that does not need the source's identity read
 *	again. `detail` (the wire fault, the server error) is appended to the
 *	reason. `unprovable_count` is how many unprovable replies came in a row
 *	INCLUDING this one; at the limit the follower re-seeds. sc_identity_changed
 *	is judged by judge_identity() instead (it needs the source's full identity).
 */
inline verdict judge_slice(slice_class c, const std::string& detail,
		unsigned unprovable_count, unsigned unprovable_limit) {
	const std::string suffix = detail.empty() ? std::string() : (":" + detail);
	switch (c) {
	case sc_ok:
		return verdict(act_follow, "ok");
	case sc_transport:
		// a lost connection is never a repair trigger: reconnect and resume at the cursor
		return verdict(act_retry, "transport");
	case sc_cursor_purged:
		return verdict(act_reseed, "lsn_purged");
	case sc_cursor_ahead:
		return verdict(act_reseed, "lsn_ahead");
	case sc_wire_fault:
		return verdict(act_reseed, "wire_fault" + suffix);
	case sc_unprovable:
		if (unprovable_count >= unprovable_limit) {
			return verdict(act_reseed, "unprovable_limit" + suffix);
		}
		return verdict(act_retry, "unprovable" + suffix);
	case sc_identity_changed:
		// the caller must read the source's identity; without that it is not provable
		return verdict(act_reseed, "identity_changed" + suffix);
	}
	return verdict(act_reseed, "unknown_slice_class");
}

/**
 *	Whether the follower may keep its copy when the master it follows changed
 *	needs the durable continuation record the successor wrote with its
 *	continuation commit (docs/design-wal-standby-chain.md §5). An evidence
 *	source reads it (the repl_continuation probe, wal_standby.cc). A source
 *	that cannot read it answers false and the answer is a re-seed.
 */
class evidence_source {
public:
	virtual ~evidence_source() {}
	// false = no evidence / not supported. `ev` and `nb` are then untouched.
	virtual bool read(const chain_follower& f, const chain_master_view& m,
		chain_evidence& ev, chain_next_batch& nb) = 0;
};

class no_evidence_source : public evidence_source {
public:
	virtual bool read(const chain_follower&, const chain_master_view&, chain_evidence&, chain_next_batch&) {
		return false;
	}
};

/**
 *	The follower's chain as chain_continuation.h wants it: the identity of the
 *	SOURCE copy it followed (state: epoch, incarnation, master_id) and its
 *	applied position.
 */
inline chain_follower chain_follower_of(const local_view& l, chain_follower::cursor_state cs) {
	chain_follower f;
	f.epoch = l.state.epoch;
	f.incarnation = l.state.incarnation;
	f.master_id = l.state.master_id;
	f.applied_lsn = l.cursor;
	f.cursor = cs;
	return f;
}

/**
 *	How long a run of identity waits has lasted, for judge_identity's `waited_s`.
 *	The caller passes a MONOTONIC clock in milliseconds (CLOCK_MONOTONIC), never the wall
 *	clock: a wall clock stepped by NTP or an operator would end the window early (or never)
 *	and send a planned handover's standby into HOLD for nothing. A clock that reads earlier
 *	than the start (it must not, but a caller may mix clocks) counts as 0 s waited, not as a
 *	huge unsigned value.
 */
struct identity_wait_timer {
	bool		running;
	uint64_t	since_ms;
	identity_wait_timer(): running(false), since_ms(0) {}
	void start(uint64_t mono_now_ms) { this->running = true; this->since_ms = mono_now_ms; }
	void stop() { this->running = false; this->since_ms = 0; }
	unsigned waited_s(uint64_t mono_now_ms) const {
		if (!this->running || mono_now_ms <= this->since_ms) {
			return 0;
		}
		const uint64_t s = (mono_now_ms - this->since_ms) / 1000;
		return s > UINT_MAX ? UINT_MAX : static_cast<unsigned>(s);
	}
};

/**
 *	A signal says the identity changed (epoch_mismatch, master_id_mismatch, the
 *	EPOCH line names another copy, the source cannot name its history): decide
 *	with F1's pure decision, with whatever evidence the source gives (none
 *	today).
 *	  reseed                   -> reseed (the chain ends)
 *	  wait                     -> retry, bounded by `wait_limit` identity reads
 *	                              in a row (`wait_count` includes this one), then reseed;
 *	                              same_epoch_other_copy also for `wait_window_s` seconds
 *	  continue_same            -> the identity reads as unchanged although the
 *	                              source said otherwise: not provable, retry, bounded
 *	  continue_successor       -> act_continue: the caller switches the copy to the
 *	                              successor's chain (one batch) and follows from S
 */
inline verdict judge_identity(const local_view& l, const chain_master_view& m,
		evidence_source& src, unsigned wait_count, unsigned wait_limit,
		unsigned waited_s = UINT_MAX, unsigned wait_window_s = 0) {
	chain_evidence ev;
	chain_next_batch nb;
	const chain_follower f = chain_follower_of(l, chain_follower::cursor_ok);
	if (!src.read(f, m, ev, nb)) {
		ev = chain_evidence();
		nb = chain_next_batch();
	}
	const chain_result r = decide_chain(f, m, ev, nb);
	const std::string name = chain_reason_name(r.reason);
	switch (r.decision) {
	case chain_reseed:
		return verdict(act_reseed, name);
	case chain_wait:
		// a successor of a planned handover reads as "same epoch, other copy" until it commits the continuation, and
		// the handover (the old master's drain) takes far longer than `wait_limit` backed-off reads: this wait is
		// bounded by time as well (`waited_s` since the first read of this wait, against `wait_window_s`)
		if (wait_count >= wait_limit && !(r.reason == reason_same_epoch_other_copy && waited_s < wait_window_s)) {
			return verdict(act_reseed, "wait_limit:" + name);
		}
		return verdict(act_retry, name);
	case chain_continue_same:
		if (wait_count >= wait_limit) {
			return verdict(act_reseed, "wait_limit:identity_unchanged_after_mismatch");
		}
		return verdict(act_retry, "identity_unchanged_after_mismatch");
	case chain_continue_successor:
		return verdict(act_continue, name);
	}
	return verdict(act_reseed, "unknown_chain_decision");
}
// }}}

// {{{ F1: the probe reply and the follower's own record of a switch
// (docs/design-wal-standby-chain.md §4, §7)
inline std::vector<std::string> split_ws(const std::string& line) {
	std::vector<std::string> t;
	size_t i = 0;
	while (i < line.size()) {
		while (i < line.size() && line[i] == ' ') {
			i++;
		}
		const size_t b = i;
		while (i < line.size() && line[i] != ' ') {
			i++;
		}
		if (i > b) {
			t.push_back(line.substr(b, i - b));
		}
	}
	return t;
}

inline bool parse_u64(const std::string& s, uint64_t& v) {
	if (s.empty() || s.size() > 20 || s.find_first_not_of("0123456789") != std::string::npos) {
		return false;
	}
	v = strtoull(s.c_str(), NULL, 10);
	return true;
}

/**
 *	What `repl_continuation <epoch>` answered. ok = the reply is whole and in
 *	the exact form (a line more or less, a number that does not parse, an
 *	identity token that is "-": not ok, and never a record).
 */
struct probe_reply {
	bool		ok;
	std::string	epoch, incarnation, master_id;	// the master's identity (the EPOCH line)
	uint64_t	latest;
	bool		has_record;
	std::string	why;							// no record: absent / unreadable / other_from_epoch / stale / ...
	std::string	hid, from_epoch, to_epoch, left_master_id, left_incarnation, rec_master_id, rec_incarnation;
	uint64_t	seq, old_last_lsn, leader_epoch, map_version;
	bool		caught_up;
	bool		next_known;
	uint64_t	next_base;
	probe_reply(): ok(false), latest(0), has_record(false), seq(0), old_last_lsn(0), leader_epoch(0), map_version(0),
		caught_up(false), next_known(false), next_base(0) {}
};

inline bool parse_probe_reply(const std::vector<std::string>& lines, probe_reply& out) {
	out = probe_reply();
	probe_reply r;
	if (lines.size() < 2 || lines.size() > 3) {
		return false;
	}
	const std::vector<std::string> e = split_ws(lines[0]);
	if (e.size() != 5 || e[0] != "EPOCH" || !parse_u64(e[2], r.latest) || e[1] == "-" || e[3] == "-" || e[4] == "-") {
		return false;
	}
	r.epoch = e[1];
	r.incarnation = e[3];
	r.master_id = e[4];
	const std::vector<std::string> c = split_ws(lines[1]);
	if (c.size() < 2 || c[0] != "CONTINUATION") {
		return false;
	}
	if (c[1] == "none") {
		if (c.size() != 3 || lines.size() != 2) {
			return false;
		}
		r.why = c[2];
		r.ok = true;
		out = r;
		return true;
	}
	if (c.size() != 15 || c[1] != "v1" || c[14] != "completed" || lines.size() != 3) {
		return false;
	}
	uint64_t caught = 0;
	if (!parse_u64(c[5], r.seq) || !parse_u64(c[10], r.old_last_lsn) || !parse_u64(c[11], caught) || caught > 1
			|| !parse_u64(c[12], r.leader_epoch) || !parse_u64(c[13], r.map_version)) {
		return false;
	}
	r.hid = c[2];
	r.from_epoch = c[3];
	r.to_epoch = c[4];
	r.left_master_id = c[6];
	r.left_incarnation = c[7];
	r.rec_master_id = c[8];
	r.rec_incarnation = c[9];
	r.caught_up = caught == 1;
	const std::vector<std::string> n = split_ws(lines[2]);
	if (n.size() != 2 || n[0] != "NEXT") {
		return false;
	}
	if (n[1] != "none") {
		if (!parse_u64(n[1], r.next_base)) {
			return false;
		}
		r.next_known = true;
	}
	r.has_record = true;
	r.ok = true;
	out = r;
	return true;
}

/**
 *	The chain evidence a probe reply carries. `durable` is true because the
 *	server answers only with a record it READ from the database (design §4);
 *	`partition_ok` is the hid naming this follower's partition ("p<N>-...");
 *	`cluster_ok` is the caller's proof that the receipt comes from the cluster
 *	this follower is bound to (reverse dial: the hello's cluster_id; false =
 *	the receipt is never used).
 */
inline void evidence_of_probe(const probe_reply& r, int partition, chain_evidence& ev, chain_next_batch& nb, bool cluster_ok = false) {
	ev = chain_evidence();
	nb = chain_next_batch();
	if (!r.ok || !r.has_record) {
		return;
	}
	ev.present = true;
	ev.durable = true;
	ev.completed = true;
	ev.hid = r.hid;
	ev.cluster_ok = cluster_ok;
	ev.from_epoch = r.from_epoch;
	ev.to_epoch = r.to_epoch;
	ev.left_master_id = r.left_master_id;
	ev.left_incarnation = r.left_incarnation;
	ev.master_id = r.rec_master_id;
	ev.incarnation = r.rec_incarnation;
	ev.seq = r.seq;
	ev.has_old_last_lsn = true;
	ev.old_last_lsn = r.old_last_lsn;
	ev.successor_caught_up = r.caught_up;
	char tag[48];
	snprintf(tag, sizeof(tag), "p%d-", partition);
	ev.partition_ok = r.hid.compare(0, strlen(tag), tag) == 0;
	nb.known = r.next_known;
	nb.base = r.next_base;
}

/**
 *	The follower's own record of the switch it made (storage_rocksdb
 *	kStandbyContinuationKey): "v1 <hid> <from_epoch> <to_epoch> <seq> <left_master_id>
 *	<left_incarnation> <master_id> <incarnation> <old_last_lsn> <caught_up> <leader_epoch>
 *	<map_version> completed follower <follower_incarnation>".
 */
struct standby_switch_record {
	std::string	hid, from_epoch, to_epoch, left_master_id, left_incarnation, master_id, incarnation, follower_incarnation;
	uint64_t	seq, old_last_lsn;
	bool		caught_up;
	standby_switch_record(): seq(0), old_last_lsn(0), caught_up(false) {}
};

inline bool parse_standby_switch(const std::string& text, standby_switch_record& out) {
	const std::vector<std::string> c = split_ws(text);
	if (c.size() != 16 || c[0] != "v1" || c[13] != "completed" || c[14] != "follower") {
		return false;
	}
	standby_switch_record r;
	uint64_t caught = 0, leader = 0, mapv = 0;
	if (!parse_u64(c[4], r.seq) || !parse_u64(c[9], r.old_last_lsn) || !parse_u64(c[10], caught) || caught > 1
			|| !parse_u64(c[11], leader) || !parse_u64(c[12], mapv)) {
		return false;
	}
	r.hid = c[1];
	r.from_epoch = c[2];
	r.to_epoch = c[3];
	r.left_master_id = c[5];
	r.left_incarnation = c[6];
	r.master_id = c[7];
	r.incarnation = c[8];
	r.follower_incarnation = c[15];
	r.caught_up = caught == 1;
	out = r;
	return true;
}

/**
 *	A switch batch reached the database but the state file was not rewritten
 *	(a crash between the two, design §7-6). The database's epoch differs from
 *	the state's, and the database holds the follower's own record of a switch
 *	FROM the state's chain TO the database's. Only then may the state be
 *	advanced to it; anything else stays `local_epoch_changed` (a re-seed).
 */
inline bool reconcile_state(const local_view& l, const std::string& db_record, state_record& out) {
	const state_record& s = l.state;
	if (s.phase != state_record::phase_following || l.epoch.empty() || l.epoch == s.epoch || db_record.empty()) {
		return false;
	}
	standby_switch_record r;
	if (!parse_standby_switch(db_record, r)) {
		return false;
	}
	if (r.from_epoch != s.epoch || r.to_epoch != l.epoch || r.left_master_id != s.master_id
			|| r.left_incarnation != s.incarnation || r.master_id != l.master_id
			|| r.follower_incarnation != s.local_incarnation || l.incarnation != s.local_incarnation
			|| !r.caught_up || r.seq == 0 || l.cursor < r.seq) {
		return false;
	}
	out = s;
	out.epoch = r.to_epoch;
	out.incarnation = r.incarnation;
	out.master_id = r.master_id;
	out.seed_seq = r.seq;
	return true;
}
// }}}

// {{{ finding the master (`stats nodes` on a client endpoint)
inline bool split_host_port(const std::string& s, std::string& host, int& port) {
	const size_t c = s.rfind(':');
	if (c == std::string::npos || c == 0 || c + 1 >= s.size()) {
		return false;
	}
	char* e = NULL;
	const long p = strtol(s.c_str() + c + 1, &e, 10);
	if (*e != '\0' || p <= 0 || p > 65535) {
		return false;
	}
	host = s.substr(0, c);
	port = static_cast<int>(p);
	return true;
}

/**
 *	`stats nodes` lines ("STAT <host:port>:role master", ":state active",
 *	":partition 3" ...). The master of a partition is the ONE node that is
 *	role=master, state=active and serves that partition. Zero or several
 *	(a switch in progress) is "not known now": the caller waits.
 */
inline bool parse_stats_nodes(const std::vector<std::string>& lines, int partition,
		std::string& host, int& port, std::string& why) {
	struct node { std::string role, state; long partition; bool has_partition; node(): partition(-1), has_partition(false) {} };
	std::map<std::string, node> nodes;
	for (size_t i = 0; i < lines.size(); i++) {
		std::string line = lines[i];
		while (!line.empty() && (line[line.size() - 1] == '\r' || line[line.size() - 1] == '\n')) {
			line.erase(line.size() - 1);
		}
		if (line.compare(0, 5, "STAT ") != 0) {
			continue;
		}
		const std::string rest = line.substr(5);
		const size_t sp = rest.find(' ');
		if (sp == std::string::npos) {
			continue;
		}
		const std::string key = rest.substr(0, sp);
		const std::string value = rest.substr(sp + 1);
		const size_t c = key.rfind(':');
		if (c == std::string::npos) {
			continue;
		}
		const std::string node_key = key.substr(0, c);
		const std::string field = key.substr(c + 1);
		node& n = nodes[node_key];
		if (field == "role") {
			n.role = value;
		} else if (field == "state") {
			n.state = value;
		} else if (field == "partition") {
			char* e = NULL;
			n.partition = strtol(value.c_str(), &e, 10);
			n.has_partition = !value.empty() && *e == '\0';
		}
	}
	std::string found;
	int count = 0;
	for (std::map<std::string, node>::const_iterator it = nodes.begin(); it != nodes.end(); ++it) {
		if (it->second.role == "master" && it->second.state == "active"
				&& it->second.has_partition && it->second.partition == partition) {
			found = it->first;
			count++;
		}
	}
	if (count == 0) {
		why = "no_active_master";
		return false;
	}
	if (count > 1) {
		why = "several_active_masters";
		return false;
	}
	if (!split_host_port(found, host, port)) {
		why = "bad_node_key";
		return false;
	}
	return true;
}
/**
 *	The nodes of `stats nodes` that may hold `partition` ("host:port", the order of the lines' keys), except `except`
 *	(the new master). A follower that restarted around a planned switch has no memory of the old master's address: these
 *	are the candidates it asks for the old chain's tail. Any role: the old master is a proxy by then. A node that
 *	names another partition is left out (a demoted master is a proxy: partition -1, kept); the strict follow (expected incarnation and master_id) refuses a wrong node.
 */
inline std::vector<std::string> parse_stats_node_candidates(const std::vector<std::string>& lines, int partition, const std::string& except) {
	struct node { long partition; bool has_partition; node(): partition(-1), has_partition(false) {} };
	std::map<std::string, node> nodes;
	for (size_t i = 0; i < lines.size(); i++) {
		std::string line = lines[i];
		while (!line.empty() && (line[line.size() - 1] == '\r' || line[line.size() - 1] == '\n')) {
			line.erase(line.size() - 1);
		}
		if (line.compare(0, 5, "STAT ") != 0) {
			continue;
		}
		const std::string rest = line.substr(5);
		const size_t sp = rest.find(' ');
		if (sp == std::string::npos) {
			continue;
		}
		const std::string key = rest.substr(0, sp);
		const std::string value = rest.substr(sp + 1);
		const size_t c = key.rfind(':');
		if (c == std::string::npos) {
			continue;
		}
		node& n = nodes[key.substr(0, c)];
		if (key.compare(c + 1, std::string::npos, "partition") == 0) {
			char* e = NULL;
			n.partition = strtol(value.c_str(), &e, 10);
			n.has_partition = !value.empty() && *e == '\0';
		}
	}
	std::vector<std::string> out;
	for (std::map<std::string, node>::const_iterator it = nodes.begin(); it != nodes.end(); ++it) {
		std::string h;
		int pt = 0;
		if (it->first == except || !split_host_port(it->first, h, pt)) {
			continue;
		}
		if (it->second.has_partition && it->second.partition >= 0 && it->second.partition != partition) {
			continue;
		}
		out.push_back(it->first);
	}
	return out;
}
// }}}

// {{{ configuration
struct partition_config {
	int			partition;
	std::string	source;		// "host:port" of the master to follow; "" = find it with `discovery`
	std::string	data_dir;
	partition_config(): partition(-1) {}
};

struct config {
	std::vector<std::string>		discovery;			// client endpoints that answer `stats nodes`
	std::vector<partition_config>	partitions;
	uint64_t	max_batches;			// per repl_sync_wal request
	uint64_t	max_response_bytes;
	int			poll_interval_ms;		// between requests when caught up
	int			retry_initial_ms;		// backoff after a failure
	int			retry_max_ms;
	int			connect_timeout_ms;
	int			read_timeout_ms;
	int			reseed_min_interval_s;	// at least this long between two snapshots of one partition
	unsigned	unprovable_limit;		// unprovable replies / unreadable identities in a row before a re-seed
	unsigned	identity_wait_s;		// a successor read at the same epoch under another copy (a planned handover that has not committed yet) is waited for this long
	int			snapshot_bwlimit_kbps;	// 0 = the source's default
	int			status_interval_s;
	bool		sync_writes;			// fsync the database's WAL on every applied group
	uint64_t	block_cache_mb;
	uint64_t	write_buffer_mb;
	// REVERSE DIAL (mode = dial): the master connects to this standby; nothing here connects out
	bool		dial;					// mode = dial (false = pull, the default)
	std::string	listen;					// host:port to listen on
	std::string	cluster_id;				// the FlareCluster UID: another cluster's master is refused
	std::string	allow_from;				// IPv4 CIDR list the master's address must be in
	int			commit_lock_timeout_ms;	// a hello waits at most this long for a snapshot commit (then it is closed)
	int			snapshot_connect_wait_ms;	// how long a re-seed waits for the master's snapshot connection
	int			retire_drain_timeout_ms;	// a new master's hello is held at most this long for the old master's tail (then it is adopted)
	std::string	metrics_dir;			// optional: flare_standby_p<N>.prom is written here too (a textfile collector's directory)
	// CONCURRENT SEED (docs/design-concurrent-seed.md): the WAL is read into a spool while the files arrive
	bool		seed_concurrent_wal;	// seed_concurrent_wal = auto (true: offer the token) | off (the classic serial seed)
	uint64_t	seed_spool_max_bytes;	// 0 = auto (min(free - S - floor, 25 % of the device, 256 GiB); RAM-backed: 10 % of the memory room)
	std::string	seed_spool_dir;			// "" = next to the staging copy; else a directory on another device (segments are copied, not renamed)
	uint64_t	seed_spool_max_lag_s;	// a batch held in memory this long without becoming durable aborts the seed (spool_disk_slow)
	uint64_t	seed_reader_max_bps;	// ceiling of the WAL reader (0 = none)
	int			cluster_partitions;		// restore only: the NEW cluster's partition count (0 = not set: the [partition N] sections are all of them, 0..n-1)
	config(): max_batches(1000), max_response_bytes(4ULL << 20), poll_interval_ms(200),
		retry_initial_ms(1000), retry_max_ms(30000), connect_timeout_ms(3000), read_timeout_ms(30000),
		reseed_min_interval_s(60), unprovable_limit(3), identity_wait_s(180), snapshot_bwlimit_kbps(0), status_interval_s(10),
		sync_writes(true), block_cache_mb(256), write_buffer_mb(64),
		dial(false), seed_concurrent_wal(true), seed_spool_max_bytes(0), seed_spool_max_lag_s(120), seed_reader_max_bps(64ULL << 20), cluster_partitions(0), commit_lock_timeout_ms(30000), snapshot_connect_wait_ms(30000), retire_drain_timeout_ms(30000) {}
};

namespace detail {
inline std::string trim(const std::string& s) {
	size_t b = 0, e = s.size();
	while (b < e && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r')) b++;
	while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r')) e--;
	return s.substr(b, e - b);
}
// one token of a `key=value` line: no blanks, no control characters
inline std::string token(const std::string& s) {
	std::string o = s;
	for (size_t i = 0; i < o.size(); i++) {
		if (o[i] == ' ' || o[i] == '\t' || o[i] == '\r' || o[i] == '\n') o[i] = '_';
	}
	return o;
}
inline bool to_u64(const std::string& v, uint64_t& out) {
	if (v.empty() || v[0] == '-') return false;
	char* e = NULL;
	out = strtoull(v.c_str(), &e, 10);
	return *e == '\0';
}
}	// namespace detail

/**
 *	  # comment
 *	  discovery = host:12121, host2:12121      (global)
 *	  [partition 0]
 *	  source = host:12121                      (optional: follow this node, no discovery)
 *	  data_dir = /var/lib/flare-standby/p0
 *	Unknown keys are an error (a typo must not become a default).
 *	0 = ok; -1 = `err` says what is wrong.
 */
inline int parse_config(const std::string& text, config& out, std::string& err) {
	config c;
	int cur = -1;			// index into c.partitions, -1 = global
	size_t pos = 0;
	int lineno = 0;
	while (pos <= text.size()) {
		size_t nl = text.find('\n', pos);
		if (nl == std::string::npos) nl = text.size();
		std::string line = detail::trim(text.substr(pos, nl - pos));
		pos = nl + 1;
		lineno++;
		if (line.empty() || line[0] == '#' || line[0] == ';') {
			continue;
		}
		char where[64];
		snprintf(where, sizeof(where), "line %d: ", lineno);
		if (line[0] == '[') {
			if (line[line.size() - 1] != ']') { err = std::string(where) + "unterminated section"; return -1; }
			const std::string sec = detail::trim(line.substr(1, line.size() - 2));
			if (sec == "global") { cur = -1; continue; }
			if (sec.compare(0, 10, "partition ") != 0) { err = std::string(where) + "unknown section [" + sec + "]"; return -1; }
			uint64_t p = 0;
			if (!detail::to_u64(detail::trim(sec.substr(10)), p) || p > 1000000) { err = std::string(where) + "bad partition number"; return -1; }
			for (size_t i = 0; i < c.partitions.size(); i++) {
				if (c.partitions[i].partition == static_cast<int>(p)) { err = std::string(where) + "partition listed twice"; return -1; }
			}
			partition_config pc;
			pc.partition = static_cast<int>(p);
			c.partitions.push_back(pc);
			cur = static_cast<int>(c.partitions.size()) - 1;
			continue;
		}
		const size_t eq = line.find('=');
		if (eq == std::string::npos) { err = std::string(where) + "expected key = value"; return -1; }
		const std::string k = detail::trim(line.substr(0, eq));
		const std::string v = detail::trim(line.substr(eq + 1));
		uint64_t n = 0;
		if (cur >= 0) {
			partition_config& pc = c.partitions[cur];
			if (k == "source") pc.source = v;
			else if (k == "data_dir") pc.data_dir = v;
			else { err = std::string(where) + "unknown partition key " + k; return -1; }
			continue;
		}
		if (k == "discovery") {
			c.discovery.clear();
			size_t b = 0;
			while (b <= v.size()) {
				size_t cm = v.find(',', b);
				if (cm == std::string::npos) cm = v.size();
				const std::string item = detail::trim(v.substr(b, cm - b));
				if (!item.empty()) c.discovery.push_back(item);
				b = cm + 1;
			}
		}
		else if (k == "mode") {
			if (v == "dial") c.dial = true;
			else if (v == "pull") c.dial = false;
			else { err = std::string(where) + "mode is dial or pull"; return -1; }
		}
		else if (k == "listen") c.listen = v;
		else if (k == "cluster_id") c.cluster_id = v;
		else if (k == "allow_from") c.allow_from = v;
		else if (k == "metrics_dir") c.metrics_dir = v;
		else if (k == "seed_spool_dir" || k == "seed-wal-spool-dir") c.seed_spool_dir = v;
		else if (k == "seed_concurrent_wal" || k == "seed-concurrent-wal") {
			if (v == "auto") c.seed_concurrent_wal = true;
			else if (v == "off") c.seed_concurrent_wal = false;
			else { err = std::string(where) + "seed_concurrent_wal is auto or off"; return -1; }
		}
		else if (k == "sync_writes") {
			if (v == "true" || v == "1") c.sync_writes = true;
			else if (v == "false" || v == "0") c.sync_writes = false;
			else { err = std::string(where) + "sync_writes is true or false"; return -1; }
		}
		else if (!detail::to_u64(v, n)) { err = std::string(where) + "the value of " + k + " is not a number"; return -1; }
		else if (k == "max_batches") c.max_batches = n;
		else if (k == "max_response_bytes") c.max_response_bytes = n;
		else if (k == "poll_interval_ms") c.poll_interval_ms = static_cast<int>(n);
		else if (k == "retry_initial_ms") c.retry_initial_ms = static_cast<int>(n);
		else if (k == "retry_max_ms") c.retry_max_ms = static_cast<int>(n);
		else if (k == "connect_timeout_ms") c.connect_timeout_ms = static_cast<int>(n);
		else if (k == "read_timeout_ms") c.read_timeout_ms = static_cast<int>(n);
		else if (k == "reseed_min_interval_s") c.reseed_min_interval_s = static_cast<int>(n);
		else if (k == "unprovable_limit") c.unprovable_limit = static_cast<unsigned>(n);
		else if (k == "identity_wait_s") c.identity_wait_s = static_cast<unsigned>(n);
		else if (k == "snapshot_bwlimit_kbps") c.snapshot_bwlimit_kbps = static_cast<int>(n);
		else if (k == "status_interval_s") c.status_interval_s = static_cast<int>(n);
		else if (k == "commit_lock_timeout_ms") c.commit_lock_timeout_ms = static_cast<int>(n);
		else if (k == "snapshot_connect_wait_ms") c.snapshot_connect_wait_ms = static_cast<int>(n);
		else if (k == "retire_drain_timeout_ms") c.retire_drain_timeout_ms = static_cast<int>(n);
		else if (k == "seed_spool_max_bytes" || k == "seed-wal-spool-max-bytes") c.seed_spool_max_bytes = n;
		else if (k == "seed_spool_max_lag_s" || k == "seed-spool-max-lag-s") c.seed_spool_max_lag_s = n;
		else if (k == "seed_reader_max_bps" || k == "seed-wal-reader-max-bps") c.seed_reader_max_bps = n;
		else if (k == "cluster_partitions") {
			if (n < 1 || n > 1000000) { err = std::string(where) + "cluster_partitions must be 1..1000000"; return -1; }
			c.cluster_partitions = static_cast<int>(n);
		}
		else if (k == "block_cache_mb") c.block_cache_mb = n;
		else if (k == "write_buffer_mb") c.write_buffer_mb = n;
		else { err = std::string(where) + "unknown key " + k; return -1; }
	}
	out = c;
	return 0;
}

/**
 *	The requests must be BOUNDED (max_batches and max_response_bytes both set and
 *	within limits), every partition must have its own data directory, and every
 *	partition must have a way to find its master.
 */
inline int validate_config(const config& c, std::string& err) {
	if (c.partitions.empty()) { err = "no [partition N] section"; return -1; }
	if (c.max_batches < 1 || c.max_batches > 100000) { err = "max_batches must be 1..100000 (a request must be bounded)"; return -1; }
	if (c.max_response_bytes < 1024 || c.max_response_bytes > (64ULL << 20)) { err = "max_response_bytes must be 1024..67108864 (a request must be bounded)"; return -1; }
	if (c.poll_interval_ms < 10) { err = "poll_interval_ms must be at least 10"; return -1; }
	if (c.retry_initial_ms < 100) { err = "retry_initial_ms must be at least 100"; return -1; }
	if (c.retry_max_ms < c.retry_initial_ms) { err = "retry_max_ms must not be below retry_initial_ms"; return -1; }
	if (c.connect_timeout_ms < 100 || c.read_timeout_ms < 1000) { err = "connect_timeout_ms >= 100 and read_timeout_ms >= 1000"; return -1; }
	if (c.unprovable_limit < 1) { err = "unprovable_limit must be at least 1"; return -1; }
	if (c.status_interval_s < 1) { err = "status_interval_s must be at least 1"; return -1; }
	if (c.block_cache_mb < 1 || c.write_buffer_mb < 1) { err = "block_cache_mb and write_buffer_mb must be at least 1"; return -1; }
	if (c.dial) {
		// the master connects here: nothing is discovered, nothing is dialed out
		if (!c.discovery.empty()) { err = "mode = dial does not use discovery (the master connects to this standby)"; return -1; }
		std::string h; int port;
		if (c.listen.empty() || !split_host_port(c.listen, h, port)) { err = "mode = dial needs listen = host:port"; return -1; }
		if (!dial::valid_token(c.cluster_id)) { err = "mode = dial needs cluster_id (the FlareCluster UID, one word)"; return -1; }
		std::vector<dial::cidr> cidrs;
		if (!dial::parse_allow_from(c.allow_from, cidrs, err)) { return -1; }
		if (c.commit_lock_timeout_ms < 100) { err = "commit_lock_timeout_ms must be at least 100"; return -1; }
		if (c.snapshot_connect_wait_ms < 1000) { err = "snapshot_connect_wait_ms must be at least 1000"; return -1; }
		if (c.retire_drain_timeout_ms < 1000 || c.retire_drain_timeout_ms > 600000) { err = "retire_drain_timeout_ms must be between 1000 and 600000"; return -1; }
		for (size_t i = 0; i < c.partitions.size(); i++) {
			if (!c.partitions[i].source.empty()) { err = "mode = dial does not use a partition source"; return -1; }
		}
	} else if (!c.listen.empty() || !c.cluster_id.empty() || !c.allow_from.empty()) {
		err = "listen, cluster_id and allow_from belong to mode = dial";
		return -1;
	}
	if (!c.seed_spool_dir.empty() && c.seed_spool_dir[0] != '/') { err = "seed_spool_dir must be an absolute path"; return -1; }
	if (c.seed_spool_max_lag_s < 1) { err = "seed_spool_max_lag_s must be at least 1"; return -1; }
	if (!c.metrics_dir.empty() && c.metrics_dir[0] != '/') { err = "metrics_dir must be an absolute path"; return -1; }
	std::map<std::string, int> dirs;
	for (size_t i = 0; i < c.discovery.size(); i++) {
		std::string h; int p;
		if (!split_host_port(c.discovery[i], h, p)) { err = "discovery endpoint " + c.discovery[i] + " is not host:port"; return -1; }
	}
	for (size_t i = 0; i < c.partitions.size(); i++) {
		const partition_config& p = c.partitions[i];
		if (p.data_dir.empty() || p.data_dir[0] != '/') { err = "partition has no absolute data_dir"; return -1; }
		if (dirs.count(p.data_dir)) { err = "two partitions share the data_dir " + p.data_dir; return -1; }
		dirs[p.data_dir] = p.partition;
		if (c.dial) {
			// the master finds this standby
		} else if (p.source.empty()) {
			if (c.discovery.empty()) { err = "a partition has neither source nor a discovery endpoint"; return -1; }
		} else {
			std::string h; int port;
			if (!split_host_port(p.source, h, port)) { err = "source " + p.source + " is not host:port"; return -1; }
		}
	}
	return 0;
}
// }}}

// {{{ restore (docs/WAL_STANDBY_FOLLOW.md, "Restore from the standby")
/**
 *	`flared --wal-standby-restore` pushes each configured partition's copy into
 *	a NEW cluster; a pushed partition N lands on the new cluster's partition N.
 *	The new cluster's partition count is the number of partitions in the
 *	configuration, so they must be exactly 0..n-1 -- unless `cluster_partitions`
 *	states the count: then the sections are any distinct subset of 0..count-1
 *	(the other partitions are restored from another host's configuration). A
 *	partition outside the range, or a subset without the count, cannot line up
 *	and is refused before anything is opened.
 */
inline int validate_restore_partitions(const config& c, std::string& err) {
	const size_t n = c.partitions.size();
	char num[32];
	if (c.cluster_partitions > 0) {
		if (n > static_cast<size_t>(c.cluster_partitions)) {
			snprintf(num, sizeof(num), "%d", c.cluster_partitions);
			err = std::string("more [partition N] sections than cluster_partitions = ") + num;
			return -1;
		}
		for (size_t i = 0; i < n; i++) {
			const int p = c.partitions[i].partition;
			if (p < 0 || p >= c.cluster_partitions) {
				snprintf(num, sizeof(num), "%d", c.cluster_partitions - 1);
				err = std::string("the partitions must be within 0..") + num + " (cluster_partitions is the new cluster's partition count)";
				return -1;
			}
		}
		return 0;		// duplicates were refused by parse_config
	}
	std::vector<bool> seen(n, false);
	for (size_t i = 0; i < n; i++) {
		const int p = c.partitions[i].partition;
		if (p < 0 || static_cast<size_t>(p) >= n) {
			snprintf(num, sizeof(num), "%lu", (unsigned long)(n - 1));
			err = std::string("the partitions must be exactly 0..") + num
				+ " (without cluster_partitions, the new cluster's partition count is the number of [partition N] sections)";
			return -1;
		}
		seen[p] = true;
	}
	for (size_t i = 0; i < n; i++) {
		if (!seen[i]) {
			snprintf(num, sizeof(num), "%lu", (unsigned long)i);
			err = std::string("partition ") + num + " is missing (to restore only some partitions here, set cluster_partitions)";
			return -1;
		}
	}
	return 0;
}

/**
 *	May this copy be pushed as the restore source? Only a copy the follower had
 *	PROVEN (`following`, identity and cursor as recorded) and that no swap was
 *	left half-done in. A copy that is mid-snapshot (`seeding`), unrecorded or
 *	changed under its record holds nothing a restore may rely on.
 */
inline verdict check_restore(const local_view& l, bool swap_sentinel_present) {
	if (swap_sentinel_present) {
		return verdict(act_reseed, "interrupted_swap");
	}
	const verdict v = check_local(l);
	if (v.act != act_follow) {
		return v;
	}
	return verdict(act_follow, "restorable");
}

/**
 *	What the restore found out about one selected partition before pushing
 *	anything: the record, the swap sentinel, whether the database opened, and
 *	the identity and cursor it holds.
 */
struct restore_probe {
	int			partition;
	bool		state_ok;		// the state file parsed and names this partition
	bool		sentinel;		// an interrupted snapshot swap is in the directory
	bool		opened;			// the database opened
	local_view	view;			// record + identity + cursor of the opened database
	restore_probe(): partition(-1), state_ok(false), sentinel(false), opened(false) {}
};

/** 0 = this copy may be pushed; else the exit code (3 refused, 4 cannot open) and the reason */
inline int check_restore_probe(const restore_probe& p, std::string& reason) {
	char num[32];
	snprintf(num, sizeof(num), "%d", p.partition);
	const std::string who = std::string("partition ") + num + ": ";
	if (!p.state_ok) {
		reason = who + "the state file is absent or not trustworthy: the copy was never proven";
		return 3;
	}
	if (p.sentinel) {
		reason = who + "an interrupted snapshot swap is in the data directory: the copy is not restorable (start the follower to re-seed it)";
		return 3;
	}
	if (!p.opened) {
		reason = who + "cannot open the database (is the follower still running? stop it first)";
		return 4;
	}
	const verdict v = check_restore(p.view, false);
	if (v.act != act_follow) {
		reason = who + "the copy is not restorable: " + v.reason;
		return 3;
	}
	return 0;
}

/**
 *	The value of one `STAT <name> <value>` line (an unsigned number); false =
 *	absent or not a number.
 */
inline bool parse_stat_uint(const std::vector<std::string>& lines, const std::string& name, uint64_t& out) {
	const std::string prefix = "STAT " + name + " ";
	for (size_t i = 0; i < lines.size(); i++) {
		if (lines[i].compare(0, prefix.size(), prefix) != 0) {
			continue;
		}
		const std::string v = lines[i].substr(prefix.size());
		if (v.empty() || v.find_first_not_of("0123456789") != std::string::npos) {
			return false;
		}
		out = strtoull(v.c_str(), NULL, 10);
		return true;
	}
	return false;
}

/**
 *	The two phases of a restore. Phase 1 judges EVERY selected partition
 *	(`probe(i, restore_probe&)` opens its database and fills the probe;
 *	`destination(i, reason)` returns 0 or an exit code when the destination of
 *	that partition is not an empty new cluster) and stops at the first one that
 *	cannot be restored: nothing is pushed. Only when all of them pass does
 *	Phase 2 push (`push(i)`; false = it failed, the partitions after it are
 *	not attempted). 0 / the exit code of the first refusal / 5.
 */
template <class Probe, class Destination, class Push>
int restore_execute(size_t n, Probe probe, Destination destination, Push push, std::string& reason) {
	for (size_t i = 0; i < n; i++) {
		restore_probe p;
		probe(i, p);
		const int rc = check_restore_probe(p, reason);
		if (rc != 0) {
			return rc;
		}
	}
	for (size_t i = 0; i < n; i++) {
		const int rc = destination(i, reason);
		if (rc != 0) {
			return rc;
		}
	}
	for (size_t i = 0; i < n; i++) {
		if (!push(i)) {
			reason = "push failed";
			return 5;
		}
	}
	return 0;
}
// }}}

// {{{ HOLD_COPY: the first-seed latch, the hold record, the user's reset request
// (STANDBY-RESEED-POLICY). All three live in the data directory NEXT TO the database, never in it: a
// database that was emptied, replaced or half-written must not read as "never seeded".
static const char* const kLatchFileName = "STANDBY_LATCH";
static const char* const kProvenFileName = "STANDBY_PROVEN";
static const char* const kHoldFileName = "STANDBY_HOLD";
static const char* const kResetFileName = "STANDBY_RESET_REQUEST";
static const char* const kResetLogFileName = "STANDBY_RESET_LOG";
static const char* const kMetricsFileName = "STANDBY_METRICS";

namespace detail {
/**
 *	One `FLARE_STANDBY_<KIND> 1` header, `key value` lines, `end`. Every key of `keys` exactly once, nothing
 *	else, nothing after `end`, a last line without its newline is torn. 0 = parsed into `kv`.
 */
inline int parse_record(const std::string& text, const std::string& header, const char* const* keys, size_t nkeys,
		std::map<std::string, std::string>& kv, const char* version = "1") {
	kv.clear();
	size_t pos = 0;
	bool seen_header = false, ended = false;
	while (pos < text.size()) {
		const size_t nl = text.find('\n', pos);
		if (nl == std::string::npos) {
			return -1;
		}
		const std::string line = text.substr(pos, nl - pos);
		pos = nl + 1;
		if (ended) {
			return -1;
		}
		if (!seen_header) {
			if (line != header + " " + version) {
				return -1;
			}
			seen_header = true;
			continue;
		}
		if (line == "end") {
			ended = true;
			continue;
		}
		const size_t sp = line.find(' ');
		if (sp == std::string::npos || sp == 0 || sp + 1 >= line.size()) {
			return -1;
		}
		const std::string k = line.substr(0, sp);
		bool known = false;
		for (size_t i = 0; i < nkeys; i++) {
			known = known || k == keys[i];
		}
		if (!known || kv.count(k)) {
			return -1;
		}
		kv[k] = line.substr(sp + 1);
	}
	return (seen_header && ended && kv.size() == nkeys) ? 0 : -1;
}
inline bool num(const std::map<std::string, std::string>& kv, const char* k, uint64_t& out) {
	std::map<std::string, std::string>::const_iterator it = kv.find(k);
	return it != kv.end() && to_u64(it->second, out);
}
inline std::string dashed(const std::string& v) { return v.empty() ? std::string("-") : token(v); }
inline std::string undashed(const std::string& v) { return v == "-" ? std::string() : v; }
inline std::string u64s(uint64_t v) {
	char b[32];
	snprintf(b, sizeof(b), "%llu", (unsigned long long)v);
	return b;
}
}	// namespace detail

/**
 *	What STANDBY_RESET_LOG says about the finished initializations of one partition: how many, when the last one
 *	was done and its reason. The log is append-only and lives next to the database, so a restarted process reads
 *	its reset_count back from it instead of starting at 0. Lines that are not a whole `reset` line of this
 *	partition (a torn last line, another partition's) are not counted.
 */
struct reset_log_summary {
	uint64_t	count;
	int64_t		last_done_unix;
	std::string	last_reason;		// as the line wrote it (a token, "-" = none)
	reset_log_summary(): count(0), last_done_unix(0) {}
};

inline reset_log_summary summarize_reset_log(const std::string& text, int partition) {
	reset_log_summary out;
	size_t pos = 0;
	while (pos < text.size()) {
		const size_t nl = text.find('\n', pos);
		if (nl == std::string::npos) {
			break;						// a torn last line
		}
		const std::string line = text.substr(pos, nl - pos);
		pos = nl + 1;
		std::map<std::string, std::string> kv;
		size_t at = 0;
		bool head = false;
		while (at <= line.size()) {
			size_t sp = line.find(' ', at);
			if (sp == std::string::npos) {
				sp = line.size();
			}
			const std::string w = line.substr(at, sp - at);
			at = sp + 1;
			if (!head) {
				if (w != "reset") {
					kv.clear();
					break;
				}
				head = true;
				continue;
			}
			const size_t eq = w.find('=');
			if (eq != std::string::npos && eq > 0) {
				kv[w.substr(0, eq)] = w.substr(eq + 1);
			}
		}
		uint64_t part = 0, done = 0;
		if (!head || !detail::num(kv, "partition", part) || !detail::num(kv, "done_unix", done) || !kv.count("reason")
				|| kv["reason"].empty() || static_cast<int>(part) != partition) {
			continue;
		}
		out.count++;
		out.last_done_unix = static_cast<int64_t>(done);
		out.last_reason = kv["reason"];
	}
	return out;
}

/**
 *	The first-seed latch: written (durably) BEFORE the first snapshot of a data directory is asked for, never
 *	removed. Absent = no seed of this directory was ever started. A latch that cannot be parsed is NOT absent:
 *	the caller treats it as set.
 */
struct latch_record {
	int			partition;
	int64_t		first_seed_unix;
	bool		tracks_proven;		// written by a build that records the proof of a seed (STANDBY_PROVEN): format 2
	bool		own_first_seed;		// format 2 `origin first_seed`: written by this directory's own first seed, not backfilled
	latch_record(): partition(-1), first_seed_unix(0), tracks_proven(true), own_first_seed(true) {}
};

/**
 *	What a read of a file found. Only ENOENT is "absent"; a file that exists but cannot be read (EACCES, EIO, ...)
 *	is "unknown", and the callers read unknown like present: a doubt never means "was never there".
 */
enum file_read { file_absent, file_present, file_unknown };

/**
 *	Format 2 (written now) names that this directory's proof of a seed is recorded in STANDBY_PROVEN, so the
 *	absence of that file means "no seed was ever proven here". Format 1 (an older build) cannot say that: a
 *	directory with a format 1 latch may have been proven long ago, so it is read as "unknown" (see ever_proven).
 */
inline std::string format_latch(const latch_record& r) {
	if (!r.tracks_proven) {
		return "FLARE_STANDBY_LATCH 1\npartition " + detail::u64s(static_cast<uint64_t>(r.partition)) + "\nfirst_seed_unix "
			+ detail::u64s(static_cast<uint64_t>(r.first_seed_unix)) + "\nend\n";
	}
	return "FLARE_STANDBY_LATCH 2\npartition " + detail::u64s(static_cast<uint64_t>(r.partition)) + "\nfirst_seed_unix "
		+ detail::u64s(static_cast<uint64_t>(r.first_seed_unix)) + "\norigin " + (r.own_first_seed ? "first_seed" : "backfill")
		+ "\nend\n";
}

inline int parse_latch(const std::string& text, latch_record& out) {
	static const char* const keys1[] = { "partition", "first_seed_unix" };
	static const char* const keys2[] = { "partition", "first_seed_unix", "origin" };
	std::map<std::string, std::string> kv;
	bool tracks = true;
	bool own = false;
	if (detail::parse_record(text, "FLARE_STANDBY_LATCH", keys2, 3, kv, "2") == 0) {
		if (kv["origin"] == "first_seed") {
			own = true;
		} else if (kv["origin"] != "backfill") {
			return -1;
		}
	} else {
		tracks = false;
		if (detail::parse_record(text, "FLARE_STANDBY_LATCH", keys1, 2, kv, "1") < 0) {
			return -1;
		}
	}
	uint64_t p = 0, t = 0;
	if (!detail::num(kv, "partition", p) || !detail::num(kv, "first_seed_unix", t) || p > 1000000) {
		return -1;
	}
	out.partition = static_cast<int>(p);
	out.first_seed_unix = static_cast<int64_t>(t);
	out.tracks_proven = tracks;
	out.own_first_seed = own;
	return 0;
}

/**
 *	The record that a seed of this data directory was PROVEN (STANDBY_STATE reached `following`): written
 *	durably by the follower BEFORE anything relies on the proof, never removed.
 */
struct proven_record {
	int			partition;
	int64_t		proven_unix;
	proven_record(): partition(-1), proven_unix(0) {}
};

inline std::string format_proven(const proven_record& r) {
	return "FLARE_STANDBY_PROVEN 1\npartition " + detail::u64s(static_cast<uint64_t>(r.partition)) + "\nproven_unix "
		+ detail::u64s(static_cast<uint64_t>(r.proven_unix)) + "\nend\n";
}

inline int parse_proven(const std::string& text, proven_record& out) {
	static const char* const keys[] = { "partition", "proven_unix" };
	std::map<std::string, std::string> kv;
	if (detail::parse_record(text, "FLARE_STANDBY_PROVEN", keys, 2, kv) < 0) {
		return -1;
	}
	uint64_t p = 0, t = 0;
	if (!detail::num(kv, "partition", p) || !detail::num(kv, "proven_unix", t) || p > 1000000) {
		return -1;
	}
	out.partition = static_cast<int>(p);
	out.proven_unix = static_cast<int64_t>(t);
	return 0;
}

/**
 *	Was a seed ever PROVEN in this data directory? FALSE only when it can be shown that none was; every doubt is TRUE
 *	(fail closed: the policy then holds as before).
 *	  - STANDBY_PROVEN is there, or could not be read (unknown): proven.
 *	  - the durable state is `following` now: proven (the crash fell between the state and the record).
 *	  - a format 2 latch of this partition written by this directory's OWN first seed (`origin first_seed`), no
 *	    proven record, state not following: never proven. Only a build that writes the proven record before it
 *	    relies on the proof writes that latch, and only _begin_first_seed writes that origin.
 *	  - anything else: proven. A latch that was backfilled (the directory had a state before it had a latch), a
 *	    format 1 latch (an older build), a latch that cannot be read or names another partition: "unknown", and
 *	    unknown holds. No latch but a state (`state_started`, a directory that predates the latch) was seeded.
 *	    No latch and no state: nothing was started, the question does not arise.
 */
inline bool ever_proven(file_read latch, const std::string& latch_text, int partition, bool state_following,
		file_read proven, bool state_started = false) {
	if (proven != file_absent || state_following) {
		return true;
	}
	if (latch == file_absent) {
		return state_started;
	}
	latch_record l;
	return !(latch == file_present && parse_latch(latch_text, l) == 0 && l.partition == partition && l.tracks_proven
		&& l.own_first_seed);
}

/**
 *	Is the first-seed latch SET for this data directory? `exists` = the file is there, `text` its content.
 *	A file that is there is a set latch even when it cannot be read or names another partition (a seed was started
 *	once; a damaged mark is never read as "never seeded"). No file: set only when the durable state already shows a
 *	seed (an upgraded directory that predates the latch). `readable` is set when the mark is intact.
 */
inline bool latch_is_set(bool exists, const std::string& text, int partition, bool state_started, bool* readable = NULL) {
	latch_record l;
	const bool ok = exists && parse_latch(text, l) == 0 && l.partition == partition;
	if (readable != NULL) {
		*readable = ok;
	}
	return exists || state_started;
}

/**
 *	Why the copy is held. Written when the follower stops, removed when the user's reset has seeded the copy again.
 *	It survives a restart: a held copy stays held.
 */
struct hold_record {
	int			partition;
	std::string	reason;			// the verdict's reason (e.g. "no_evidence", "interrupted_snapshot")
	std::string	kind;			// hold_kind(reason): the class an alert groups by
	int64_t		since_unix;
	std::string	epoch, incarnation, master_id;	// the history the held copy was following (empty: none)
	uint64_t	cursor;			// the copy's applied position when it was held
	std::string	source;			// the master that was being followed / answered ("" = none)
	hold_record(): partition(-1), since_unix(0), cursor(0) {}
};

inline std::string format_hold(const hold_record& r) {
	return "FLARE_STANDBY_HOLD 1\npartition " + detail::u64s(static_cast<uint64_t>(r.partition))
		+ "\nreason " + detail::dashed(r.reason) + "\nkind " + detail::dashed(r.kind)
		+ "\nsince_unix " + detail::u64s(static_cast<uint64_t>(r.since_unix))
		+ "\nepoch " + detail::dashed(r.epoch) + "\nincarnation " + detail::dashed(r.incarnation)
		+ "\nmaster_id " + detail::dashed(r.master_id) + "\ncursor " + detail::u64s(r.cursor)
		+ "\nsource " + detail::dashed(r.source) + "\nend\n";
}

inline int parse_hold(const std::string& text, hold_record& out) {
	static const char* const keys[] = { "partition", "reason", "kind", "since_unix", "epoch", "incarnation", "master_id", "cursor", "source" };
	std::map<std::string, std::string> kv;
	if (detail::parse_record(text, "FLARE_STANDBY_HOLD", keys, 9, kv) < 0) {
		return -1;
	}
	uint64_t p = 0, t = 0, c = 0;
	if (!detail::num(kv, "partition", p) || !detail::num(kv, "since_unix", t) || !detail::num(kv, "cursor", c) || p > 1000000
			|| kv["reason"] == "-") {
		return -1;
	}
	hold_record r;
	r.partition = static_cast<int>(p);
	r.reason = kv["reason"];
	r.kind = detail::undashed(kv["kind"]);
	r.since_unix = static_cast<int64_t>(t);
	r.epoch = detail::undashed(kv["epoch"]);
	r.incarnation = detail::undashed(kv["incarnation"]);
	r.master_id = detail::undashed(kv["master_id"]);
	r.cursor = c;
	r.source = detail::undashed(kv["source"]);
	out = r;
	return 0;
}

/**
 *	The user's request to initialize (re-seed) ONE partition's copy. Written by `flared --wal-standby-reset`; the
 *	follower acts on it and removes it only when the new snapshot is proven, so a crash in between does not lose
 *	the request. The reason is required.
 */
struct reset_request {
	int			partition;
	int64_t		requested_unix;
	std::string	requested_by;
	std::string	reason;
	reset_request(): partition(-1), requested_unix(0) {}
};

inline std::string format_reset(const reset_request& r) {
	return "FLARE_STANDBY_RESET 1\npartition " + detail::u64s(static_cast<uint64_t>(r.partition))
		+ "\nrequested_unix " + detail::u64s(static_cast<uint64_t>(r.requested_unix))
		+ "\nrequested_by " + detail::dashed(r.requested_by) + "\nreason " + detail::dashed(r.reason) + "\nend\n";
}

inline int parse_reset(const std::string& text, reset_request& out) {
	static const char* const keys[] = { "partition", "requested_unix", "requested_by", "reason" };
	std::map<std::string, std::string> kv;
	if (detail::parse_record(text, "FLARE_STANDBY_RESET", keys, 4, kv) < 0) {
		return -1;
	}
	uint64_t p = 0, t = 0;
	if (!detail::num(kv, "partition", p) || !detail::num(kv, "requested_unix", t) || p > 1000000 || kv["reason"] == "-") {
		return -1;		// a reset without a reason is not a request
	}
	reset_request r;
	r.partition = static_cast<int>(p);
	r.requested_unix = static_cast<int64_t>(t);
	r.requested_by = detail::undashed(kv["requested_by"]);
	r.reason = kv["reason"];
	out = r;
	return 0;
}

/**
 *	What decides whether a verdict to re-seed may be carried out by the follower on its own.
 *	  latch_set           the first-seed latch exists (or could not be read), or the durable state already
 *	                      shows a seed was started (an upgrade of a directory that predates the latch)
 *	  copy_empty          the database holds nothing: no applied position, no key
 *	  first_seed_running  THIS process wrote the latch and has not yet proven that seed: a retry of the same
 *	                      first seed (the source was busy, the transfer broke) is not a new decision
 *	  reset_requested     the user asked for this partition to be initialized (STANDBY_RESET_REQUEST)
 *	  ever_proven         a seed was proven in this data directory (see ever_proven()); TRUE unless it is shown
 *	                      that none was, so the default holds
 */
struct seed_gate {
	bool	latch_set;
	bool	copy_empty;
	bool	first_seed_running;
	bool	reset_requested;
	bool	ever_proven;
	seed_gate(): latch_set(true), copy_empty(false), first_seed_running(false), reset_requested(false), ever_proven(true) {}
};

/**
 *	The class of a hold, for alerts and for the reader. Reasons are the verdicts' own (a "detail/reason" form
 *	from the identity judge is matched on its last part).
 */
inline std::string hold_kind(const std::string& reason, bool planned_tail_read = false) {
	std::string r = reason;
	const size_t sl = r.rfind('/');
	if (sl != std::string::npos) {
		r = r.substr(sl + 1);
	}
	static const char* const receipt[] = { "receipt_incomplete", "binding_mismatch", "old_last_unknown", "behind_old_last",
		"ahead_of_old_last", "successor_not_caught_up", "not_durable", "not_completed", "next_unknown", "gap", "overlap",
		"continue_refused", "wait_limit:next_unknown", NULL };
	for (size_t i = 0; receipt[i] != NULL; i++) {
		if (r.compare(0, strlen(receipt[i]), receipt[i]) == 0) return "receipt_mismatch";
	}
	if (r == "not_continued" || r == "no_evidence" || r == "wait_limit:no_evidence" || r == "wait_limit:not_continued") {
		// the old master's tail was read to its end first: the switch was planned, only its history was not continued
		return planned_tail_read ? "planned_switch_not_continued" : "unplanned_failover";
	}
	if (r.compare(0, 10, "wait_limit") == 0 || r == "same_epoch_other_copy" || r == "follower_identity" || r == "unobservable"
			|| r.compare(0, 9, "identity_") == 0) {
		return "source_identity";
	}
	if (r == "lsn_purged" || r == "lsn_ahead" || r == "cursor_unservable") {
		return "cursor_unservable";
	}
	if (r.compare(0, 17, "seed_spool_replay") == 0) {
		// the copy applied a verified prefix of the spool and the rest could not be applied (concurrent seed, design §6.2)
		return "seed_spool_replay";
	}
	if (r.compare(0, 10, "wire_fault") == 0 || r.compare(0, 16, "unprovable_limit") == 0) {
		return "wire_fault";
	}
	if (r == "interrupted_snapshot" || r == "no_state" || r == "state_incomplete" || r.compare(0, 6, "local_") == 0
			|| r == "cursor_below_seed" || r.compare(0, 19, "request_not_allowed") == 0) {
		return "local_record";
	}
	return "other";
}

/**
 *	The one place a verdict to re-seed meets the standby's policy. Anything that is not `act_reseed` passes
 *	through. A re-seed is carried out only when
 *	  - the user asked for it (reset_requested): reason "user_reset", or
 *	  - it is the first seed: no latch, an empty copy (the database's size alone never decides: a latch that is
 *	    set, or unreadable, means a seed was started once), or the retry of this process's own first seed, or its
 *	    resume after a restart (latch set, but no seed was ever proven in this directory: ever_proven).
 *	Everything else is HOLD_COPY: the copy is kept and nothing is applied until the user resets it.
 */
inline verdict apply_seed_policy(const verdict& v, const seed_gate& g) {
	if (v.act != act_reseed) {
		return v;
	}
	if (g.reset_requested) {
		return verdict(act_reseed, "user_reset");
	}
	if (g.first_seed_running) {
		return verdict(act_reseed, "first_seed_retry");
	}
	if (!g.latch_set && g.copy_empty) {
		return verdict(act_reseed, "first_seed");
	}
	if (g.latch_set && !g.ever_proven) {
		// a restart during the FIRST seed: no copy of this directory was ever proven, so nothing is protected
		// by a hold; the seed is carried out again (the reason it replaces is logged by the caller)
		return verdict(act_reseed, "first_seed_resume");
	}
	return verdict(act_hold, v.reason);
}
// }}}

// {{{ seed progress
/**
 *	How far the seed of one partition is, for STANDBY_STATUS and the metrics. The stages are the ones the seed has:
 *	  transfer         the checkpoint's files are received into the staging directory (received/total bytes live)
 *	  verify           the staged copy is opened and its identity checked, the source is probed again
 *	  restore          the commit: the staged copy is installed as the live one (the restore batch, the switch)
 *	  count            the exact curr_items scan of the installed copy (can take minutes on a large copy)
 *	  follow-catchup   the copy is proven; the follower applies the WAL tail until it is at the source's position
 *	  none             no seed in progress (the live numbers are 0)
 *	A transfer or a stage that fails ends the seed: every live number goes back to 0 and the stage to none.
 *	Rate and time left are derived by the reader; the status line prints them over the last kRateWindowS seconds.
 */
struct seed_progress {
	static const int kRateWindowS = 60;
	std::string	stage;					// "" = none
	uint64_t	received;				// bytes of the transfer so far
	uint64_t	total;					// the checkpoint's size from the snapshot header (0 = not named)
	int64_t		started_unix;			// the seed began (0 = none)
	int64_t		stage_started_unix;
	std::vector<std::pair<int64_t, uint64_t> >	samples;	// (unix, received) within the rate window
	seed_progress(): received(0), total(0), started_unix(0), stage_started_unix(0) {}

	void begin(int64_t now) {
		*this = seed_progress();
		stage = "transfer";
		started_unix = now;
		stage_started_unix = now;
	}
	void set_stage(const std::string& name, int64_t now) {
		if (stage.empty()) {
			return;			// no seed is running: a late callback does not start one
		}
		if (stage != name) {
			stage = name;
			stage_started_unix = now;
		}
	}
	void note_bytes(uint64_t got, uint64_t of, int64_t now) {
		if (stage != "transfer") {
			return;
		}
		received = got;
		if (of > 0) {
			total = of;
		}
		samples.push_back(std::make_pair(now, got));
		while (samples.size() > 2 && samples[1].first < now - kRateWindowS) {
			samples.erase(samples.begin());
		}
	}
	void end() { *this = seed_progress(); }
	bool active() const { return !stage.empty(); }

	/** bytes per second over the last kRateWindowS seconds (0 = unknown or not transferring) */
	uint64_t rate_bps(int64_t now) const {
		if (stage != "transfer" || samples.size() < 2) {
			return 0;
		}
		size_t first = 0;
		while (first + 1 < samples.size() && samples[first].first < now - kRateWindowS) {
			first++;
		}
		const std::pair<int64_t, uint64_t>& a = samples[first];
		const std::pair<int64_t, uint64_t>& b = samples[samples.size() - 1];
		// the bytes moved in the window are divided by the time up to NOW, not up to the last sample: a transfer
		// that stalls shows a falling rate, and once its last sample is older than the window the rate is 0 and
		// the ETA unknown (the last sample alone is left, a == b)
		if (b.first <= a.first || b.second < a.second || now - kRateWindowS > b.first) {
			return 0;
		}
		const int64_t span = (now > b.first ? now : b.first) - a.first;
		return (b.second - a.second) / static_cast<uint64_t>(span);
	}
	/** whole percent of the transfer (-1 = the total is not known) */
	long long percent() const {
		if (total == 0) {
			return -1;
		}
		return static_cast<long long>((received >= total ? total : received) * 100 / total);
	}
	/** seconds the transfer still needs at the current rate (-1 = unknown) */
	long long eta_seconds(int64_t now) const {
		const uint64_t r = rate_bps(now);
		if (r == 0 || total == 0) {
			return -1;
		}
		return received >= total ? 0 : static_cast<long long>((total - received) / r);
	}
};
// }}}

// {{{ status line
struct partition_status {
	int			partition;
	std::string	phase;				// starting|seeding|following|retry|reseed_wait|stopped
	std::string	source;				// host:port
	std::string	epoch, incarnation, master_id;	// the identity followed
	uint64_t	cursor;
	uint64_t	source_latest;		// the source's position at last_contact
	int64_t		last_contact_unix;	// the last reply that named the source's identity
	int64_t		behind_since_unix;	// 0 = caught up at the last contact
	uint64_t	snapshots;			// taken by this process
	uint64_t	snapshot_bytes;		// size of the copy after the last one
	uint64_t	snapshot_last_ms;
	int64_t		snapshot_last_unix;
	std::string	failclosed_reason;	// the last time the follower stopped applying
	int64_t		failclosed_unix;
	uint64_t	failclosed_count;
	std::string	last_error;
	uint64_t	continued_count;	// switches to a continued chain (a planned handover that needed no snapshot)
	int64_t		continued_unix;
	std::string	continued_hid;
	bool		dial;				// mode = dial: the extra status fields are written
	int64_t		last_hello_unix;	// the last hello that was adopted
	std::string	connected_from;		// the master's address of the adopted connection
	// HOLD_COPY (STANDBY-RESEED-POLICY)
	bool		hold;				// the copy is kept untouched and nothing is applied until the user resets it
	std::string	hold_reason;
	std::string	hold_kind;
	int64_t		hold_since_unix;
	bool		latch_set;			// a first seed was started in this data directory (never cleared)
	int64_t		caught_up_unix;		// the last time the cursor was confirmed at the source's position (0 = never)
	int64_t		progress_unix;		// the last time the cursor moved (0 = never in this process)
	bool		reset_pending;		// the user asked for an initialization that is not finished
	uint64_t	reset_count;		// initializations finished in this data directory (read back from STANDBY_RESET_LOG at start)
	int64_t		reset_unix;
	std::string	reset_reason;
	// TAIL DRAIN (mode = dial; standby_retire_policy.h)
	uint64_t	retire_drained;		// old master sessions read to their S, applied durably and acknowledged
	int64_t		retire_drained_unix;
	uint64_t	retire_last_s;		// the S of the last one
	uint64_t	retire_holds;		// new masters' hellos held (repl_dial_wait)
	uint64_t	retire_hold_timeouts;	// holds that ended by the limit (the old session was dropped, the hello adopted)
	unsigned	retire_holding;		// 1 while a hello is held
	seed_progress	seed;			// the seed in progress (stage none when there is none)
	// CONCURRENT SEED (the reader and its spool; all 0 when no concurrent seed ran or runs)
	bool		spool_active;			// a spool exists for this partition (transfer or replay)
	uint64_t	spool_bytes;			// segment bytes on disk plus the group in memory
	uint64_t	spool_full_ms;			// total time the reader did not ask because the spool was full
	uint64_t	spool_reader_lag_s;		// seconds since the reader last saw itself at the source's head (0 = at it now)
	uint64_t	spool_replay_bytes;		// after the commit: spool bytes still to be applied
	std::map<std::string, uint64_t>	seed_aborted;	// seed_aborted_total{reason}: concurrent-seed attempts that ended, by reason
	partition_status(): partition(-1), cursor(0), source_latest(0), last_contact_unix(0), behind_since_unix(0),
		snapshots(0), snapshot_bytes(0), snapshot_last_ms(0), snapshot_last_unix(0), failclosed_unix(0), failclosed_count(0), continued_count(0), continued_unix(0), dial(false), last_hello_unix(0),
		hold(false), hold_since_unix(0), latch_set(false), caught_up_unix(0), progress_unix(0), reset_pending(false), reset_count(0), reset_unix(0),
		retire_drained(0), retire_drained_unix(0), retire_last_s(0), retire_holds(0), retire_hold_timeouts(0), retire_holding(0),
		spool_active(false), spool_bytes(0), spool_full_ms(0), spool_reader_lag_s(0), spool_replay_bytes(0) {}
};

/**
 *	How long the data the source holds may be ahead of this copy, in seconds: the time since the copy was last
 *	confirmed at the source's position. LSNs are not time, so this is the RPO estimate an alert uses; the LSN
 *	difference is the supporting number. -1 = never confirmed in this process.
 */
inline long long rpo_estimate_seconds(const partition_status& s, int64_t now_unix) {
	// a held copy counts from the hold's start and from nothing else: that time is persisted, and a confirmation
	// seen later in this process (against a source of another line) must not move the base, or the estimate would
	// shrink (and differ before and after a restart). Not held: from the last confirmation.
	const int64_t since = (s.hold && s.hold_since_unix > 0) ? s.hold_since_unix : s.caught_up_unix;
	if (since <= 0) {
		return -1;
	}
	return now_unix >= since ? (long long)(now_unix - since) : 0;
}

/** Seconds since the cursor last moved; a held copy that this process never saw move counts from the hold. -1 = unknown. */
inline long long progress_age_seconds(const partition_status& s, int64_t now_unix) {
	const int64_t since = s.progress_unix > 0 ? s.progress_unix : (s.hold ? s.hold_since_unix : 0);
	return since > 0 && now_unix >= since ? (long long)(now_unix - since) : -1;
}

/**
 *	One `key=value` line per partition (also the content of STANDBY_STATUS).
 *	lag_lsn is the source's position at the last contact minus the cursor;
 *	lag_seconds is how long the follower has been behind (0 = caught up);
 *	contact_age_seconds is the time since the last contact (-1 = never).
 */
inline std::string format_status(const partition_status& s, int64_t now_unix) {
	char b[3072];
	const uint64_t lag = s.source_latest > s.cursor ? s.source_latest - s.cursor : 0;
	const long long lag_s = (s.behind_since_unix > 0 && now_unix >= s.behind_since_unix) ? (long long)(now_unix - s.behind_since_unix) : 0;
	const long long age = s.last_contact_unix > 0 ? (long long)(now_unix - s.last_contact_unix) : -1;
	const char* dash = "-";
	const std::string reason = detail::token(s.failclosed_reason);
	const std::string error = detail::token(s.last_error);
	const std::string continued_hid = detail::token(s.continued_hid);
	const std::string hold_reason = detail::token(s.hold_reason);
	const std::string hold_kind = detail::token(s.hold_kind);
	const std::string reset_reason = detail::token(s.reset_reason);
	snprintf(b, sizeof(b),
		"standby partition=%d phase=%s source=%s epoch=%s incarnation=%s master_id=%s cursor=%llu source_latest=%llu "
		"lag_lsn=%llu lag_seconds=%lld contact_age_seconds=%lld snapshots=%llu snapshot_bytes=%llu snapshot_last_ms=%llu "
		"snapshot_last_unix=%lld failclosed_count=%llu failclosed_reason=%s failclosed_unix=%lld last_error=%s "
		"continued_count=%llu continued_unix=%lld continued_hid=%s hold=%d hold_reason=%s hold_kind=%s hold_since_unix=%lld "
		"latch=%d progress_age_seconds=%lld rpo_estimate_seconds=%lld reset_pending=%d reset_count=%llu reset_unix=%lld reset_reason=%s",
		s.partition, s.phase.empty() ? dash : s.phase.c_str(), s.source.empty() ? dash : s.source.c_str(),
		s.epoch.empty() ? dash : s.epoch.c_str(), s.incarnation.empty() ? dash : s.incarnation.c_str(),
		s.master_id.empty() ? dash : s.master_id.c_str(),
		(unsigned long long)s.cursor, (unsigned long long)s.source_latest,
		(unsigned long long)lag, lag_s, age, (unsigned long long)s.snapshots, (unsigned long long)s.snapshot_bytes,
		(unsigned long long)s.snapshot_last_ms, (long long)s.snapshot_last_unix, (unsigned long long)s.failclosed_count,
		reason.empty() ? dash : reason.c_str(), (long long)s.failclosed_unix,
		error.empty() ? dash : error.c_str(),
		(unsigned long long)s.continued_count, (long long)s.continued_unix,
		continued_hid.empty() ? dash : continued_hid.c_str(),
		s.hold ? 1 : 0, hold_reason.empty() ? dash : hold_reason.c_str(), hold_kind.empty() ? dash : hold_kind.c_str(),
		(long long)s.hold_since_unix, s.latch_set ? 1 : 0,
		progress_age_seconds(s, now_unix),
		rpo_estimate_seconds(s, now_unix), s.reset_pending ? 1 : 0, (unsigned long long)s.reset_count, (long long)s.reset_unix,
		reset_reason.empty() ? dash : reset_reason.c_str());
	std::string out = b;
	{
		// the seed's progress: stage, bytes (live during the transfer), the percent, MB/s over the last minute, the time left
		char d[512];
		const seed_progress& sp = s.seed;
		snprintf(d, sizeof(d), " seed_stage=%s seed_received_bytes=%llu seed_total_bytes=%llu seed_started_unix=%lld seed_stage_started_unix=%lld "
			"seed_percent=%lld seed_rate_mb_s=%.1f seed_eta_seconds=%lld",
			sp.stage.empty() ? "none" : sp.stage.c_str(), (unsigned long long)sp.received, (unsigned long long)sp.total,
			(long long)sp.started_unix, (long long)sp.stage_started_unix, sp.percent(),
			static_cast<double>(sp.rate_bps(now_unix)) / 1048576.0, sp.eta_seconds(now_unix));
		out += d;
	}
	if (s.spool_active || !s.seed_aborted.empty()) {
		// the concurrent seed: appended only when a spool exists or an attempt ended, so the line of a serial seed is unchanged
		char d[512];
		snprintf(d, sizeof(d), " spool_bytes=%llu spool_full_seconds=%llu reader_lag_seconds=%llu spool_replay_bytes=%llu seed_aborted=",
			(unsigned long long)s.spool_bytes, (unsigned long long)(s.spool_full_ms / 1000), (unsigned long long)s.spool_reader_lag_s,
			(unsigned long long)s.spool_replay_bytes);
		out += d;
		if (s.seed_aborted.empty()) {
			out += "-";
		} else {
			bool first = true;
			for (std::map<std::string, uint64_t>::const_iterator it = s.seed_aborted.begin(); it != s.seed_aborted.end(); ++it) {
				out += (first ? "" : ",") + detail::token(it->first) + ":" + detail::u64s(it->second);
				first = false;
			}
		}
	}
	if (s.dial) {
		// reverse dial: how the master reached this standby (appended: the pull line is unchanged)
		char d[512];
		const std::string from = detail::token(s.connected_from);
		snprintf(d, sizeof(d), " mode=dial last_hello_unix=%lld connected_from=%s", (long long)s.last_hello_unix, from.empty() ? dash : from.c_str());
		out += d;
		snprintf(d, sizeof(d), " retire_drained=%llu retire_drained_unix=%lld retire_last_s=%llu retire_holds=%llu retire_hold_timeouts=%llu retire_holding=%u",
			(unsigned long long)s.retire_drained, (long long)s.retire_drained_unix, (unsigned long long)s.retire_last_s,
			(unsigned long long)s.retire_holds, (unsigned long long)s.retire_hold_timeouts, s.retire_holding);
		out += d;
	}
	return out;
}
// }}}

/**
 *	The same state as Prometheus text exposition (the textfile-collector format), one partition. The standby has no
 *	socket of its own: this file is what its host's metrics agent reads (docs/WAL_STANDBY_FOLLOW.md "metrics").
 *	flare_standby_hold is 1 while the copy is held; the `kind` label is the class (hold_kind) and `reason` the verdict.
 *	Every series carries `partition`.
 */
inline std::string format_metrics(const partition_status& s, int64_t now_unix) {
	char p[32];
	snprintf(p, sizeof(p), "%d", s.partition);
	const std::string L = std::string("{partition=\"") + p + "\"}";
	std::string o;
	char b[512];
	const uint64_t lag = s.source_latest > s.cursor ? s.source_latest - s.cursor : 0;
	const long long age = s.last_contact_unix > 0 ? (long long)(now_unix - s.last_contact_unix) : -1;
	const long long prog = progress_age_seconds(s, now_unix);
	const long long hold_age = s.hold && s.hold_since_unix > 0 && now_unix >= s.hold_since_unix ? (long long)(now_unix - s.hold_since_unix) : 0;
	struct { const char* name; const char* help; const char* type; } defs[] = {
		{ "flare_standby_hold", "1 while the copy is held (kept untouched, nothing applied) until the user resets it", "gauge" },
		{ "flare_standby_hold_seconds", "seconds since the hold began (0 when not held)", "gauge" },
		{ "flare_standby_latch", "1 once a first seed was started in this data directory", "gauge" },
		{ "flare_standby_reset_pending", "1 while a user initialization request is not finished", "gauge" },
		{ "flare_standby_resets_total", "initializations finished by this process", "counter" },
		{ "flare_standby_cursor_lsn", "the applied position", "gauge" },
		{ "flare_standby_source_lsn", "the source's position at the last contact", "gauge" },
		{ "flare_standby_lag_lsn", "source_lsn - cursor_lsn (not a time)", "gauge" },
		{ "flare_standby_last_contact_age_seconds", "seconds since the last reply of the source (-1 = never)", "gauge" },
		{ "flare_standby_last_progress_age_seconds", "seconds since the cursor last moved (-1 = unknown; a held copy counts from the hold)", "gauge" },
		{ "flare_standby_rpo_estimate_seconds", "seconds since the copy was last confirmed at the source's position (-1 = unknown; a held copy counts from the hold)", "gauge" },
		{ "flare_standby_snapshots_total", "snapshots taken by this process", "counter" },
		{ "flare_standby_continued_total", "planned handovers continued without a snapshot", "counter" },
		{ "flare_standby_failclosed_total", "times the follower stopped applying", "counter" },
	};
	const std::string vals[] = {
		s.hold ? "1" : "0", detail::u64s((uint64_t)hold_age), s.latch_set ? "1" : "0", s.reset_pending ? "1" : "0",
		detail::u64s(s.reset_count), detail::u64s(s.cursor), detail::u64s(s.source_latest), detail::u64s(lag),
		(age < 0 ? std::string("-1") : detail::u64s((uint64_t)age)), (prog < 0 ? std::string("-1") : detail::u64s((uint64_t)prog)),
		(rpo_estimate_seconds(s, now_unix) < 0 ? std::string("-1") : detail::u64s((uint64_t)rpo_estimate_seconds(s, now_unix))),
		detail::u64s(s.snapshots), detail::u64s(s.continued_count), detail::u64s(s.failclosed_count),
	};
	for (size_t i = 0; i < sizeof(defs) / sizeof(defs[0]); i++) {
		snprintf(b, sizeof(b), "# HELP %s %s\n# TYPE %s %s\n", defs[i].name, defs[i].help, defs[i].name, defs[i].type);
		o += b;
		o += std::string(defs[i].name) + L + " " + vals[i] + "\n";
	}
	{
		// the seed in progress: the live bytes, the stage as one 0/1 series per stage. Rate and time left are the reader's
		// (rate(flare_standby_seed_received_bytes[1m]), (total - received) / rate).
		const seed_progress& sp = s.seed;
		struct { const char* name; const char* help; std::string val; } sd[] = {
			{ "flare_standby_seed_received_bytes", "bytes of the snapshot received so far (0 when no seed is running)", detail::u64s(sp.received) },
			{ "flare_standby_seed_total_bytes", "the snapshot's size named by the source (0 = not named or no seed)", detail::u64s(sp.total) },
			{ "flare_standby_seed_started_seconds", "unix time the seed in progress began (0 = none)", detail::u64s((uint64_t)sp.started_unix) },
			{ "flare_standby_seed_stage_started_seconds", "unix time the current seed stage began (0 = none)", detail::u64s((uint64_t)sp.stage_started_unix) },
		};
		for (size_t i = 0; i < sizeof(sd) / sizeof(sd[0]); i++) {
			snprintf(b, sizeof(b), "# HELP %s %s\n# TYPE %s gauge\n", sd[i].name, sd[i].help, sd[i].name);
			o += b;
			o += std::string(sd[i].name) + L + " " + sd[i].val + "\n";
		}
		o += "# HELP flare_standby_seed_stage 1 for the stage the seed is in (none when no seed is running)\n# TYPE flare_standby_seed_stage gauge\n";
		const char* const stages[] = { "none", "transfer", "verify", "restore", "count", "spool-replay", "follow-catchup" };
		const std::string cur = sp.stage.empty() ? std::string("none") : sp.stage;
		for (size_t i = 0; i < sizeof(stages) / sizeof(stages[0]); i++) {
			o += std::string("flare_standby_seed_stage{partition=\"") + p + "\",stage=\"" + stages[i] + "\"} " + (cur == stages[i] ? "1" : "0") + "\n";
		}
	}
	if (s.spool_active || !s.seed_aborted.empty()) {
		struct { const char* name; const char* help; const char* type; std::string val; } sp[] = {
			{ "flare_standby_seed_spool_bytes", "bytes of the WAL spool of a concurrent seed (disk plus the group in memory)", "gauge", detail::u64s(s.spool_bytes) },
			{ "flare_standby_seed_spool_full_seconds", "seconds the WAL reader did not ask because the spool was full", "counter", detail::u64s(s.spool_full_ms / 1000) },
			{ "flare_standby_seed_reader_lag_seconds", "seconds since the WAL reader last saw itself at the source's head (0 = at it now)", "gauge", detail::u64s(s.spool_reader_lag_s) },
			{ "flare_standby_seed_spool_replay_bytes", "spool bytes still to be applied after the commit", "gauge", detail::u64s(s.spool_replay_bytes) },
		};
		for (size_t i = 0; i < sizeof(sp) / sizeof(sp[0]); i++) {
			snprintf(b, sizeof(b), "# HELP %s %s\n# TYPE %s %s\n", sp[i].name, sp[i].help, sp[i].name, sp[i].type);
			o += b;
			o += std::string(sp[i].name) + L + " " + sp[i].val + "\n";
		}
		o += "# HELP flare_standby_seed_aborted_total concurrent-seed attempts that ended, by reason\n# TYPE flare_standby_seed_aborted_total counter\n";
		for (std::map<std::string, uint64_t>::const_iterator it = s.seed_aborted.begin(); it != s.seed_aborted.end(); ++it) {
			std::string reason = detail::token(it->first);
			for (size_t i = 0; i < reason.size(); i++) {
				if (reason[i] == '"' || reason[i] == '\\') reason[i] = '_';
			}
			o += std::string("flare_standby_seed_aborted_total{partition=\"") + p + "\",reason=\"" + reason + "\"} " + detail::u64s(it->second) + "\n";
		}
	}
	if (s.hold) {
		// the class and the reason as labels of one series: an alert groups by kind, a reader sees the reason
		const std::string kind = s.hold_kind.empty() ? std::string("other") : detail::token(s.hold_kind);
		std::string reason = detail::token(s.hold_reason);
		for (size_t i = 0; i < reason.size(); i++) {
			if (reason[i] == '"' || reason[i] == '\\') reason[i] = '_';
		}
		o += "# HELP flare_standby_hold_info why the copy is held\n# TYPE flare_standby_hold_info gauge\n";
		o += std::string("flare_standby_hold_info{partition=\"") + p + "\",kind=\"" + kind + "\",reason=\"" + reason + "\"} 1\n";
	}
	if (s.dial) {
		// the tail drain: how a planned handover reached this standby (dial mode only)
		struct { const char* name; const char* help; const char* type; std::string val; } rd[] = {
			{ "flare_standby_retire_drained_total", "old master sessions read to their last position S, applied durably and acknowledged", "counter", detail::u64s(s.retire_drained) },
			{ "flare_standby_retire_holds_total", "new master hellos held until the old session was read to its end", "counter", detail::u64s(s.retire_holds) },
			{ "flare_standby_retire_hold_timeouts_total", "holds that ended by the limit (the old tail was not completed)", "counter", detail::u64s(s.retire_hold_timeouts) },
			{ "flare_standby_retire_holding", "1 while a new master's hello is held", "gauge", detail::u64s(s.retire_holding) },
		};
		for (size_t i = 0; i < sizeof(rd) / sizeof(rd[0]); i++) {
			snprintf(b, sizeof(b), "# HELP %s %s\n# TYPE %s %s\n", rd[i].name, rd[i].help, rd[i].name, rd[i].type);
			o += b;
			o += std::string(rd[i].name) + L + " " + rd[i].val + "\n";
		}
	}
	return o;
}

}	// namespace wal_standby
}	// namespace flare
}	// namespace gree

#endif	// WAL_STANDBY_POLICY_H
