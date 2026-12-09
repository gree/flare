/**
 *	chain_continuation.h
 *
 *	F1 (docs/design-wal-standby-chain.md): may an EXTERNAL follower (a flared
 *	outside the node map that pulls a partition master's WAL with
 *	repl_sync_wal) keep its copy when the master it follows changed?
 *
 *	It may only after a planned handover with history continuation, and only
 *	when everything below is verifiable from what the follower itself can
 *	read. Every other case stops the chain and the follower re-seeds with
 *	repl_snapshot (fail closed). This header holds the pure decision, so it
 *	can be unit-tested without a socket or a cluster; it reads nothing and
 *	changes nothing.
 */
#ifndef	CHAIN_CONTINUATION_H
#define	CHAIN_CONTINUATION_H

#include <stdint.h>
#include <string>

namespace gree {
namespace flare {

/**
 *	The follower's own chain: the identity its applied position belongs to
 *	(the EPOCH line it last followed) and that position, in that source's
 *	sequence space.
 */
struct chain_follower {
	std::string	epoch;			// history epoch (E)
	std::string	incarnation;	// physical copy of the master it followed
	std::string	master_id;		// lineage it followed
	uint64_t	applied_lsn;	// last LSN applied, in that source's space
	// the source refused the cursor (lsn_purged), or the cursor is above the
	// source's latest (lsn_ahead): the position cannot be served any more
	enum cursor_state { cursor_ok = 0, cursor_purged, cursor_ahead };
	cursor_state	cursor;
	chain_follower(): applied_lsn(0), cursor(cursor_ok) {}
};

/**
 *	What the follower read from the master that answers now: the first line
 *	of a repl_sync_wal reply ("EPOCH <epoch> <latest> <incarnation>
 *	<master_id>") and the `stats` reason of that epoch.
 */
struct chain_master_view {
	bool		complete;		// a full identity was read (else: Unknown)
	std::string	epoch;			// E'
	std::string	incarnation;
	std::string	master_id;
	std::string	epoch_reason;	// rocksdb_source_epoch_reason ("continued" only by a continuation commit)
	chain_master_view(): complete(false) {}
};

/**
 *	The continuation record the successor commits together with the new
 *	epoch (one durable batch, replicated in its WAL and readable through
 *	stats). Written by the successor's continuation commit and read through
 *	the repl_continuation probe (design-wal-standby-chain.md §4, §5).
 */
struct chain_evidence {
	bool		present;
	bool		durable;			// read from the committed record (the WAL batch / persisted key), not from memory or a grace window
	bool		completed;			// the planned handover completed (committed at V2); never set for abort / rollback
	std::string	from_epoch;			// E: the history left
	std::string	to_epoch;			// E': the history continued
	std::string	left_master_id;		// the lineage left
	std::string	left_incarnation;	// the physical copy of the old master
	std::string	master_id;			// the successor's lineage after the commit
	std::string	incarnation;		// the successor's physical copy
	uint64_t	seq;				// S: the successor's own sequence the continuation resumes after
	bool		has_old_last_lsn;
	uint64_t	old_last_lsn;		// the old master's last LSN at the barrier (in E's sequence space)
	bool		successor_caught_up;	// the successor held everything up to old_last_lsn when it committed
	bool		partition_ok;		// the record's hid names this follower's partition (another partition's record is never used; false unless set)
	// the receipt's own binding (STANDBY-RESEED-POLICY): a continuation is a receipt of ONE completed handover
	// attempt, not a plan. Both are false unless the producer proved them.
	std::string	hid;				// the handover attempt the record belongs to (the id minted for this attempt)
	bool		cluster_ok;			// the cluster the receipt comes from is the one this follower is bound to
	chain_evidence(): present(false), durable(false), completed(false), seq(0),
		has_old_last_lsn(false), old_last_lsn(0), successor_caught_up(false), partition_ok(false), cluster_ok(false) {}
};

/**
 *	The first batch of the new master's WAL that is above S. Unknown until
 *	the follower has read it.
 */
struct chain_next_batch {
	bool		known;
	uint64_t	base;			// sequence of its first record
	chain_next_batch(): known(false), base(0) {}
};

enum chain_decision {
	chain_continue_same = 0,	// the same chain: keep following
	chain_continue_successor,	// the continued chain: resume at evidence.seq on the new master
	chain_wait,					// cannot observe yet: keep the copy, stay put, retry (bounded by the caller)
	chain_reseed,				// the chain ends: stop and re-seed with repl_snapshot
};

enum chain_reason {
	reason_same_identity = 0,
	reason_unobservable,			// the master's identity was not read completely
	reason_follower_identity,		// the follower has no complete identity to compare
	reason_cursor_unservable,		// lsn_purged / lsn_ahead
	reason_same_epoch_other_copy,	// same epoch, other incarnation or master_id: a successor before its continuation commit, or a replaced copy (wait, bounded)
	reason_no_evidence,				// the identity changed and no continuation record was read
	reason_not_continued,			// the epoch changed for another reason (failover, new, bulk, seed, rebuild)
	reason_not_durable,
	reason_not_completed,			// abort / rollback / unfinished handover
	reason_binding_mismatch,		// the record does not name this follower's chain and this master
	reason_old_last_unknown,		// no old-master last LSN to compare the cursor with
	reason_behind_old_last,			// the follower had not applied up to the old master's last LSN
	reason_ahead_of_old_last,		// the follower claims more than the old master had
	reason_successor_not_caught_up,
	reason_receipt_incomplete,		// the receipt lacks a binding (cluster, partition, attempt id, S, the old last LSN): never continued
	reason_next_unknown,			// the first batch above S was not read yet
	reason_gap,						// the first batch above S starts after S+1
	reason_overlap,					// it starts at or below S (a position already used)
	reason_continued,
};

struct chain_result {
	chain_decision	decision;
	chain_reason	reason;
	chain_result(chain_decision d, chain_reason r): decision(d), reason(r) {}
};

inline const char* chain_reason_name(chain_reason r) {
	switch (r) {
	case reason_same_identity: return "same_identity";
	case reason_unobservable: return "unobservable";
	case reason_follower_identity: return "follower_identity";
	case reason_cursor_unservable: return "cursor_unservable";
	case reason_same_epoch_other_copy: return "same_epoch_other_copy";
	case reason_no_evidence: return "no_evidence";
	case reason_not_continued: return "not_continued";
	case reason_not_durable: return "not_durable";
	case reason_not_completed: return "not_completed";
	case reason_binding_mismatch: return "binding_mismatch";
	case reason_old_last_unknown: return "old_last_unknown";
	case reason_behind_old_last: return "behind_old_last";
	case reason_ahead_of_old_last: return "ahead_of_old_last";
	case reason_successor_not_caught_up: return "successor_not_caught_up";
	case reason_receipt_incomplete: return "receipt_incomplete";
	case reason_next_unknown: return "next_unknown";
	case reason_gap: return "gap";
	case reason_overlap: return "overlap";
	case reason_continued: return "continued";
	}
	return "?";
}

/**
 *	Pure decision; the rules are evaluated in this order and the first that
 *	applies wins (the decision table in the design document).
 *
 *	 1. The follower has no complete identity                  -> reseed
 *	 2. The master's identity was not read completely          -> wait
 *	 3. Identity (epoch, incarnation, master_id) is unchanged  -> same chain,
 *	    unless the cursor was purged / is ahead                -> reseed
 *	 4. Same epoch but another incarnation or master_id        -> wait
 *	    (bounded, then reseed): during a planned handover a pod that already
 *	    applied the promote map names the successor as master before the
 *	    successor commits its continued epoch; until it does, the successor
 *	    still reads the old epoch under its own copy's identity. A copy that
 *	    was really replaced keeps reading so and is re-seeded at the limit.
 *	 5. The epoch changed: continue only through the record
 *	    (present, durable, completed, reason "continued", bound to this
 *	    follower's chain and to this very master, old last LSN known and equal
 *	    to the follower's position, successor caught up) and only when the
 *	    first batch above S is exactly S+1 (not yet read: wait). Anything else
 *	    -> reseed. (The IO layer turns every `reseed` of an established copy
 *	    into HOLD_COPY: the copy is kept and nothing is applied until the user
 *	    resets it, wal_standby_policy.h apply_seed_policy.)
 */
inline chain_result decide_chain(const chain_follower& f, const chain_master_view& m,
		const chain_evidence& ev, const chain_next_batch& nb) {
	if (f.epoch.empty() || f.incarnation.empty() || f.master_id.empty()) {
		return chain_result(chain_reseed, reason_follower_identity);
	}
	if (!m.complete || m.epoch.empty() || m.incarnation.empty() || m.master_id.empty()) {
		return chain_result(chain_wait, reason_unobservable);
	}
	if (m.epoch == f.epoch) {
		if (m.incarnation != f.incarnation || m.master_id != f.master_id) {
			return chain_result(chain_wait, reason_same_epoch_other_copy);
		}
		if (f.cursor != chain_follower::cursor_ok) {
			return chain_result(chain_reseed, reason_cursor_unservable);
		}
		return chain_result(chain_continue_same, reason_same_identity);
	}
	// the epoch changed
	if (!ev.present) {
		return chain_result(chain_reseed,
			m.epoch_reason == "continued" ? reason_no_evidence : reason_not_continued);
	}
	if (m.epoch_reason != "continued") {
		return chain_result(chain_reseed, reason_not_continued);
	}
	if (!ev.durable) {
		return chain_result(chain_reseed, reason_not_durable);
	}
	if (!ev.completed) {
		return chain_result(chain_reseed, reason_not_completed);
	}
	// the receipt must name its cluster and its handover attempt and S (the partition, the identities and the old
	// master's last LSN are checked below)
	if (!ev.cluster_ok || ev.hid.empty() || ev.seq == 0) {
		return chain_result(chain_reseed, reason_receipt_incomplete);
	}
	if (!ev.partition_ok || ev.from_epoch.empty() || ev.to_epoch.empty() || ev.left_master_id.empty() || ev.left_incarnation.empty()
			|| ev.master_id.empty() || ev.incarnation.empty()
			|| ev.from_epoch != f.epoch || ev.left_master_id != f.master_id || ev.left_incarnation != f.incarnation
			|| ev.to_epoch != m.epoch || ev.master_id != m.master_id || ev.incarnation != m.incarnation
			|| ev.to_epoch == ev.from_epoch) {
		return chain_result(chain_reseed, reason_binding_mismatch);
	}
	if (!ev.has_old_last_lsn) {
		return chain_result(chain_reseed, reason_old_last_unknown);
	}
	if (f.applied_lsn < ev.old_last_lsn) {
		return chain_result(chain_reseed, reason_behind_old_last);
	}
	if (f.applied_lsn > ev.old_last_lsn) {
		return chain_result(chain_reseed, reason_ahead_of_old_last);
	}
	if (!ev.successor_caught_up) {
		return chain_result(chain_reseed, reason_successor_not_caught_up);
	}
	if (!nb.known) {
		return chain_result(chain_wait, reason_next_unknown);
	}
	if (nb.base > ev.seq + 1) {
		return chain_result(chain_reseed, reason_gap);
	}
	if (nb.base <= ev.seq) {
		return chain_result(chain_reseed, reason_overlap);
	}
	return chain_result(chain_continue_successor, reason_continued);
}

}	// namespace flare
}	// namespace gree

#endif	// CHAIN_CONTINUATION_H
