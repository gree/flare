/**
 *	copy_discard_grant.h
 *
 *	The operator's word that THIS node's copy is redundant (docs/spec.md, "A
 *	redundant copy is discarded on the operator's word"). PURE rules (unit
 *	tested): a grant is bound to the pod (uid), the copy (id) and the cluster
 *	state (node map version), and is accepted only on a node that is neither a
 *	master nor an Active slave, whose rebuild waits for the operator's word
 *	(before its first capacity check) or is parked for room, and only for the
 *	attempt it was judged for, once, within a short life. flared checks
 *	every binding twice: when the grant arrives and again right before it
 *	deletes anything.
 */
#ifndef	COPY_DISCARD_GRANT_H
#define	COPY_DISCARD_GRANT_H

#include <stdint.h>
#include <time.h>
#include <string>
#include "copy_capacity.h"

namespace gree {
namespace flare {

/**
 *	A grant lives this long (monotonic ms, from the moment flared accepted it).
 *	Short on purpose: the operator judged "redundant" from reads of the other
 *	two copies a moment ago; an old judgement is not used.
 */
static const uint64_t kDiscardGrantTtlMs = 60000;

inline uint64_t discard_grant_now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000ULL + static_cast<uint64_t>(ts.tv_nsec) / 1000000ULL + 1;
}

struct discard_grant {
	std::string pod_uid;
	std::string copy_id;
	uint64_t map_version;
	// the staged-rebuild attempt the grant was judged for (stats
	// `rebuild_attempt`, counted when a rebuild passes its capacity check)
	uint64_t attempt;
	bool attempt_given;
	// monotonic ms when flared accepted it (0 = not stamped)
	uint64_t issued_ms;
	discard_grant(): map_version(0), attempt(0), attempt_given(false), issued_ms(0) {}
	bool empty() const { return copy_id.empty(); }
};

/**
 *	The one place a grant waits: set replaces, take returns it ONCE and
 *	empties the slot (a grant is never used twice). Pure; the owner locks.
 */
struct discard_grant_slot {
	discard_grant held;
	void set(const discard_grant& g) { held = g; }
	bool take(discard_grant& g) {
		g = held;
		held = discard_grant();
		return !g.empty();
	}
	void clear() { held = discard_grant(); }
};

struct discard_grant_facts {
	std::string own_pod_uid;		// FLARE_POD_UID ("" = not set)
	std::string own_copy_id;
	bool identity_consistent;
	uint64_t own_map_version;
	bool role_known;			// this node's assignment is known
	bool serving_or_master;			// master, or an Active slave
	bool quarantined;
	bool switch_unresolved;
	bool parked_no_space;			// only checked when the grant arrives
	bool awaiting_verdict;			// waiting for the operator before its first capacity check; only checked on arrival
	uint64_t rebuild_attempt;		// the staged-rebuild attempt counter now
	uint64_t now_ms;			// monotonic ms now
	discard_grant_facts(): identity_consistent(false), own_map_version(0), role_known(false),
		serving_or_master(true), quarantined(false), switch_unresolved(false), parked_no_space(false),
		awaiting_verdict(false), rebuild_attempt(0), now_ms(0) {}
};

/**
 *	"" = the grant holds; otherwise the reason it is refused (the part after
 *	"refused:" in the reply).
 */
inline std::string check_discard_grant(const discard_grant& g, const discard_grant_facts& f, bool at_arrival) {
	if (f.own_pod_uid.empty()) return "pod_uid_unknown";
	if (g.pod_uid != f.own_pod_uid) return "pod_changed";
	if (g.copy_id.empty() || g.copy_id.find_first_of(" \t\r\n/") != std::string::npos) return "malformed";
	if (!f.identity_consistent) return "identity_inconsistent";
	if (g.copy_id != f.own_copy_id) return "copy_changed";
	if (g.map_version != f.own_map_version) return "map_changed";
	if (!g.attempt_given) return "attempt_missing";
	if (g.attempt != f.rebuild_attempt) return "attempt_changed";
	if (!at_arrival) {
		// a grant not stamped, or stamped in the future, or older than its
		// lifetime is not used
		if (g.issued_ms == 0 || f.now_ms < g.issued_ms || f.now_ms - g.issued_ms > kDiscardGrantTtlMs) return "expired";
	}
	if (!f.role_known) return "role_unknown";
	if (f.serving_or_master) return "master_or_serving";
	if (f.quarantined) return "quarantined";
	if (f.switch_unresolved) return "switch_unresolved";
	if (at_arrival && !f.parked_no_space && !f.awaiting_verdict) return "not_waiting_for_verdict";
	return "";
}

/**
 *	The last check of a discard, made atomic with its commit point (the
 *	copy.discarded marker): hold() keeps out whatever could make the grant
 *	stale (a new node map: another copy lost, this node promoted), recheck()
 *	re-checks every binding of the grant under it ("" = still holds, else
 *	the reason), and release() lets maps in again once the marker is durable
 *	(or nothing was written). From the marker on, the copy is discarded and
 *	not promotable whatever happens; before it, nothing is deleted. The
 *	checks before hold() (capacity, file walk, test stops) take time and
 *	do not count.
 */
struct discard_commit_gate {
	virtual ~discard_commit_gate() {}
	virtual void hold() = 0;
	virtual std::string recheck() = 0;
	virtual void release() = 0;
};

/**
 *	Slack kept back for what the wipe-and-reopen itself takes (a new empty DB:
 *	WAL, manifest, memtable): the room the discard is expected to free is not
 *	counted to the last byte.
 */
static const uint64_t kDiscardReopenSlack = 8ULL * 1024 * 1024;

/**
 *	The room a discard can be counted on to free: only what is really
 *	released (reclaimable = allocated bytes of files nobody else links, never
 *	the logical size), less the reopen slack.
 */
inline int64_t room_after_discard(int64_t available, uint64_t reclaimable) {
	if (available < 0) return -1;
	const uint64_t r = reclaimable > kDiscardReopenSlack ? reclaimable - kDiscardReopenSlack : 0;
	return available + static_cast<int64_t>(r);
}

/**
 *	May the live copy be discarded? The SAME formula and the SAME source size
 *	as the check after the discard (decide_rebuild_capacity), run on the room
 *	the discard is expected to free. Only capacity_ok allows it; otherwise the
 *	copy is kept (the rebuild parks as before).
 */
inline capacity_verdict discard_makes_room(int64_t reserve, bool source_known, uint64_t source_bytes,
		int64_t available, uint64_t reclaimable, uint64_t& need, std::string& why) {
	return decide_rebuild_capacity(reserve, source_known, source_bytes,
		room_after_discard(available, reclaimable), need, why);
}

}	// namespace flare
}	// namespace gree

#endif	// COPY_DISCARD_GRANT_H
