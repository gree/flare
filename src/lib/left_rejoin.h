/**
 *	left_rejoin.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, sections 5, 6, 6.2, 8): the PURE rules of
 *	the old master's rejoin and of the successor's confirmation. Nothing here reads a disk, a socket or a clock;
 *	the storage (storage_rocksdb_leftrejoin.cc) gathers the facts, calls these functions and acts on the answer.
 *
 *	  decide_left_copy   the decision table D0..D18 (section 5), evaluated top down, the first row that applies
 *	                     wins. `continue` is reached by exactly one combination of facts (tested by counting).
 *	  decide_confirm     what the SUCCESSOR checks before it answers `repl_left_confirm` (H4, sections 6 and 7.3)
 *	  check_grant        what the old master checks of a `left_rejoin_grant` line when it arrives (H3)
 *	  check_exit         what flared checks of a human's approval before a frozen copy may be discarded / rebuilt
 *	  rejoin_record      the H5 reserved key `__flare_repl_left_rejoin`, written in the install's batch
 *
 *	INERT: nothing calls these until the operator sends a grant, and it sends none while the constants
 *	(left_limits.h) are not approved. A copy without a LEFT_FENCE marker (every copy of an unmarked window) is
 *	`skip:not_eligible` at the first row.
 */
#ifndef	LEFT_REJOIN_H
#define	LEFT_REJOIN_H

#include <stdint.h>
#include <stdlib.h>
#include <string>
#include <sstream>

#include "left_digest.h"

using namespace std;

namespace gree {
namespace flare {
namespace left_rejoin {

enum kind {
	k_skip = 0,		// not this feature's case: the existing path (epoch_mismatch -> rebuild); no alert
	k_wait,			// not observable yet: nothing is changed, retried
	k_hold,			// the evidence broke: nothing is written, sticky, only a human's approval gets out
	k_confirm,		// every read-only row held: ask the successor (and then re-decide under the lock)
	k_continue,		// D18: install
};

const char* kind_name(kind k);

struct decision {
	kind k;
	string reason;
	decision(): k(k_skip) {}
	decision(kind kk, const string& r): k(kk), reason(r) {}
	bool operator==(const decision& o) const { return k == o.k && reason == o.reason; }
};

// the old master's own guard state (left_guard.h state), as the table needs it
enum guard {
	g_ok = 0,			// no evidence of a window at all
	g_fenced,
	g_hold,				// marker hold:*  (sticky)
	g_broken,			// evidence that does not fit / cannot be read, or a state that is not decided
	g_unknown,
	g_undecided,
};

// what the probe (`repl_continuation <E> copy`) and `stats` of the master of the partition said
struct master_view {
	bool complete;			// epoch, incarnation, master_id (and copy_id) read in full
	bool stable;			// the identity read twice (before / after the record) was the same
	string epoch;			// E'
	string incarnation;
	string master_id;
	string copy_id;			// the master's copy id now ("" = it did not say)
	string epoch_reason;	// `continued` only after a continuation commit
	enum rec_state {
		rec_absent = 0,
		rec_unreadable,
		rec_other_from_epoch,	// the record's from_epoch is not this copy's epoch
		rec_stale,				// the record is not the master's (to_epoch / master_id / incarnation differ): a later switch
		rec_present,
	};
	rec_state rec;
	uint64_t latest;		// the master's latest sequence
	bool next_known;		// the first batch above S was read
	uint64_t next_base;
	master_view(): complete(false), stable(true), rec(rec_absent), latest(0), next_known(false), next_base(0) {}
};

// the successor's record (v2), as parsed from the probe; `check` is the result of the R-D checks against the
// raw items of this copy's marker ("" = holds, else `h2_field_mismatch:<item>` / `chain_broken:...` / ...)
struct record_view {
	bool v2;
	string hid;
	uint64_t partition;
	uint64_t gen;
	string from_epoch;
	string to_epoch;
	string master_id;
	string incarnation;
	string copy_id;			// copy_id'
	string left_copy_id;
	string left_master_id;
	string left_incarnation;
	uint64_t seq;			// S
	uint64_t last_lsn;		// L
	uint64_t committed_at_ms;
	string d2;
	string check;
	record_view(): v2(false), partition(0), gen(0), seq(0), last_lsn(0), committed_at_ms(0) {}
};

// the old master's marker (the durable LEFT_FENCE), what the window bound
struct marker_view {
	bool present;
	string state;			// pending | fenced | hold:<why>
	string hid;
	uint64_t partition;
	uint64_t last_lsn;
	string copy_id;
	marker_view(): present(false), partition(0), last_lsn(0) {}
};

// the operator's grant as it was accepted (check_grant) and what became of it
struct grant_view {
	bool present;
	bool consumed;			// an install of this grant happened (H5)
	bool revoked;
	string hid;
	string grant_id;
	string d2;
	string left_copy_id;
	uint64_t leader_epoch;
	uint64_t map_version;
	uint64_t expires_ms;
	grant_view(): present(false), consumed(false), revoked(false), leader_epoch(0), map_version(0), expires_ms(0) {}
};

// this copy
struct own_view {
	string copy_id;
	string master_id;
	string incarnation;
	string epoch;			// E
	bool identity_consistent;
	bool copy_unhealthy;	// copy_partial / rebuild in flight or parked / switch unresolved / quarantine / restored unverified / bulk pending
	uint64_t latest;		// latest_sequence_number
	bool boundary_known;	// L's batch boundary was examined
	bool l_is_boundary;
	int64_t assigned_partition;
	uint64_t marker_leader_epoch;
	own_view(): identity_consistent(false), copy_unhealthy(false), latest(0), boundary_known(false), l_is_boundary(false),
		assigned_partition(-1), marker_leader_epoch(0) {}
};

struct confirm_view {
	enum st_t { not_asked = 0, ok, refused };
	st_t st;
	string why;
	confirm_view(): st(not_asked) {}
};

struct lock_view {
	bool under_lock;		// the facts above were taken (again) inside the exclusive lock of the install
	bool changed;			// D2 / D8 / D12 differ from the first pass
	bool latch_expired;		// the confirm latch's deadline (this process's monotonic clock) has passed
	lock_view(): under_lock(false), changed(false), latch_expired(false) {}
};

struct inputs {
	bool slave_prepare;			// D0: the assignment of this node is Slave / Prepare
	guard gd;
	own_view own;
	master_view m;
	record_view rec;
	marker_view marker;
	grant_view grant;
	uint64_t now_ms;			// wall clock (grant expiry, committed_at)
	uint64_t wait_since_ms;		// when the grant wait began (0 = not started)
	uint64_t grant_wait_ms;
	uint64_t rejoin_max_ms;
	confirm_view confirm;
	lock_view lock;
	inputs(): slave_prepare(false), gd(g_ok), now_ms(0), wait_since_ms(0), grant_wait_ms(0), rejoin_max_ms(0) {}
};

/**
 *	THE DECISION TABLE (design 5). Top down; the first row that applies is the answer. The row number is in the
 *	reason for the rows that have several reasons only through the reason text itself (`Dn` is not printed).
 */
inline decision decide_left_copy(const inputs& in) {
	// D0
	if (!in.slave_prepare || in.gd == g_ok) {
		return decision(k_skip, "not_eligible");
	}
	// D1
	if (in.own.copy_unhealthy) {
		return decision(k_skip, "copy_unhealthy");
	}
	if (!in.own.identity_consistent) {
		return decision(k_hold, "copy_identity_inconsistent");
	}
	// D2
	if (in.m.complete && in.m.epoch == in.own.epoch && !in.own.epoch.empty()) {
		return decision(k_skip, "same_epoch");
	}
	// D3
	if (!in.m.complete || !in.m.stable || in.m.epoch.empty() || in.m.incarnation.empty() || in.m.master_id.empty()
			|| in.m.epoch_reason.empty()) {
		return decision(k_wait, "unobservable");
	}
	// D4
	if (in.m.epoch_reason != "continued") {
		return decision(k_skip, "not_continued");
	}
	// D5: the record that must be the master's own, for the history this copy left
	if (in.m.rec == master_view::rec_absent || in.m.rec == master_view::rec_unreadable) {
		// no record and no grant: this feature has nothing to say; a grant means the operator had one
		return in.grant.present ? decision(k_hold, "no_record") : decision(k_skip, "no_record");
	}
	if (in.m.rec == master_view::rec_other_from_epoch || in.m.rec == master_view::rec_stale) {
		return decision(k_hold, "re_switched");
	}
	if (in.rec.to_epoch != in.m.epoch || in.rec.master_id != in.m.master_id || in.rec.incarnation != in.m.incarnation
			|| in.rec.from_epoch != in.own.epoch || (in.rec.v2 && (in.m.copy_id.empty() || in.rec.copy_id != in.m.copy_id))) {
		return decision(k_hold, "re_switched");
	}
	// D6
	if (!in.rec.v2) {
		return decision(k_skip, "record_v1");
	}
	// D7
	if (!in.rec.check.empty()) {
		return decision(k_hold, in.rec.check);
	}
	if (in.rec.seq == 0 || in.rec.last_lsn == 0 || in.rec.to_epoch == in.rec.from_epoch) {
		return decision(k_hold, "bad_record");
	}
	// D8
	if (in.rec.left_copy_id != in.own.copy_id || in.rec.left_master_id != in.own.master_id
			|| in.rec.left_incarnation != in.own.incarnation) {
		return decision(k_hold, "identity_mismatch");
	}
	// D9
	if (in.gd == g_broken || in.gd == g_unknown || in.gd == g_undecided || !in.marker.present) {
		return decision(k_hold, "left_guard_broken");
	}
	if (in.gd == g_hold || in.marker.state.compare(0, 5, "hold:") == 0) {
		return decision(k_hold, "sticky_hold");
	}
	if (in.marker.state != "fenced") {
		return decision(k_hold, "no_left_fence");
	}
	if (in.rec.hid != in.marker.hid) {
		return decision(k_hold, "other_window");
	}
	if (in.own.assigned_partition < 0 || static_cast<uint64_t>(in.own.assigned_partition) != in.rec.partition
			|| in.marker.partition != in.rec.partition) {
		return decision(k_hold, "other_partition");
	}
	if (in.marker.last_lsn != in.rec.last_lsn || in.marker.copy_id != in.own.copy_id) {
		return decision(k_hold, "no_left_fence");
	}
	// D10: a grant that is not there, not whole, or not this record's. The wait is bounded; the HOLD after it is sticky.
	{
		const char* why = NULL;
		if (!in.grant.present || in.grant.consumed || in.grant.revoked) {
			why = "no_grant";
		} else if (in.now_ms != 0 && in.grant.expires_ms != 0 && in.now_ms >= in.grant.expires_ms) {
			why = "grant_expired";
		} else if (in.grant.hid != in.rec.hid || in.grant.leader_epoch != in.own.marker_leader_epoch
				|| in.grant.d2 != in.rec.d2 || in.grant.left_copy_id != in.own.copy_id) {
			why = "grant_mismatch";
		}
		if (why != NULL) {
			if (in.wait_since_ms != 0 && in.now_ms > in.wait_since_ms && in.now_ms - in.wait_since_ms >= in.grant_wait_ms) {
				return decision(k_hold, why);
			}
			return decision(k_wait, why);
		}
	}
	// D11
	if (in.now_ms > in.rec.committed_at_ms && in.now_ms - in.rec.committed_at_ms > in.rejoin_max_ms) {
		return decision(k_hold, "expired");
	}
	// D12
	if (in.own.latest != in.rec.last_lsn) {
		return decision(k_hold, in.own.latest < in.rec.last_lsn ? "behind_old_last" : "ahead_of_fence");
	}
	// D13
	if (!in.own.boundary_known || !in.own.l_is_boundary) {
		return decision(k_hold, "l_not_boundary");
	}
	// D14, D15 (a master that has nothing above S has nothing to read)
	if (in.m.latest < in.rec.seq) {
		return decision(k_hold, "wal_gap");
	}
	if (in.m.latest > in.rec.seq) {
		if (!in.m.next_known) {
			return decision(k_wait, "next_unknown");
		}
		if (in.m.next_base > in.rec.seq + 1) {
			return decision(k_hold, "wal_gap");
		}
		if (in.m.next_base <= in.rec.seq) {
			return decision(k_hold, "overlap");
		}
	}
	// D16
	if (in.confirm.st == confirm_view::not_asked) {
		return decision(k_confirm, "ask_confirm");
	}
	if (in.confirm.st == confirm_view::refused) {
		return decision(k_hold, "confirm_refused:" + in.confirm.why);
	}
	// D17: everything again inside the exclusive lock, and the latch's deadline
	if (!in.lock.under_lock) {
		return decision(k_confirm, "recheck_under_lock");
	}
	if (in.lock.changed) {
		return decision(k_hold, "changed_under_lock");
	}
	if (in.lock.latch_expired) {
		return decision(k_hold, "confirm_expired");
	}
	// D18
	return decision(k_continue, "continued");
}

inline const char* kind_name(kind k) {
	switch (k) {
	case k_skip: return "skip";
	case k_wait: return "wait";
	case k_hold: return "hold";
	case k_confirm: return "confirm";
	case k_continue: return "continue";
	}
	return "?";
}

// ---- the grant (H3) -----------------------------------------------------------------------------------------------

/**
 *	`history left_rejoin_grant <hid> <gen> <grant_id> <d2> <dg> <expires_ms> <leader_epoch> <map_version> <left_copy_id>`
 *	(the operator's line, OldMasterContinuation.leftRejoinGrantCmd). d2 and dg are hex. The grant is accepted when
 *	  - every word has the shape of what it is, and the lifetime has not passed,
 *	  - dg is the digest of d2 / grant_id / leader_epoch / map_version / expires_ms / left_copy_id / hid (recomputed
 *	    from these raw items; a digest handed over is never trusted by itself),
 *	  - it names THIS copy (left_copy_id, with its generation) and the window the marker binds (hid, gen, leader_epoch).
 *	"" = accepted; otherwise the reason (the part after `refused:`).
 */
struct grant_line {
	string hid;
	uint64_t gen;
	string grant_id;
	string d2;
	string dg;
	uint64_t expires_ms;
	uint64_t leader_epoch;
	uint64_t map_version;
	string left_copy_id;
	grant_line(): gen(0), expires_ms(0), leader_epoch(0), map_version(0) {}
};

inline bool hex64(const string& s) {
	return s.size() == 64 && s.find_first_not_of("0123456789abcdef") == string::npos;
}

inline string raw32(const string& hex) {
	string out;
	for (size_t i = 0; i + 1 < hex.size(); i += 2) {
		out += static_cast<char>(strtol(hex.substr(i, 2).c_str(), NULL, 16));
	}
	return out;
}

inline string grant_dg_hex(const grant_line& g) {
	left_digest::dg_input in;
	in.d2 = raw32(g.d2);
	in.grant_id = g.grant_id;
	in.leader_epoch = g.leader_epoch;
	in.map_version = g.map_version;
	in.expires_ms = g.expires_ms;
	in.left_copy_id = g.left_copy_id;
	in.hid = g.hid;
	return left_digest::to_hex(left_digest::dg(in));
}

struct grant_facts {
	string own_copy_id;
	bool marker_present;
	string marker_state;
	string marker_hid;
	uint64_t marker_gen;
	uint64_t marker_leader_epoch;
	uint64_t marker_map_version;
	uint64_t now_ms;
	uint64_t rejoin_max_ms;
	uint64_t clock_skew_ms;
	grant_facts(): marker_present(false), marker_gen(0), marker_leader_epoch(0), marker_map_version(0), now_ms(0),
		rejoin_max_ms(0), clock_skew_ms(0) {}
};

inline bool id_shape(const string& s) {
	if (s.empty() || s.size() > 160) return false;
	for (size_t i = 0; i < s.size(); i++) {
		const char c = s[i];
		if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == ':' || c == '-')) {
			return false;
		}
	}
	return true;
}

inline string check_grant(const grant_line& g, const grant_facts& f) {
	if (!id_shape(g.hid) || !id_shape(g.grant_id) || !id_shape(g.left_copy_id) || g.gen == 0 || g.leader_epoch == 0
			|| g.map_version == 0 || g.expires_ms == 0 || !hex64(g.d2) || !hex64(g.dg)) {
		return "malformed";
	}
	if (f.now_ms == 0) {
		return "clock";
	}
	if (g.dg != grant_dg_hex(g)) {
		return "dg_mismatch";
	}
	if (!f.marker_present || f.marker_state != "fenced") {
		return f.marker_present && f.marker_state.compare(0, 5, "hold:") == 0 ? "sticky_hold" : "not_fenced";
	}
	if (g.left_copy_id != f.own_copy_id) {
		return "copy_changed";
	}
	if (g.hid != f.marker_hid || g.gen != f.marker_gen || g.leader_epoch != f.marker_leader_epoch) {
		return "other_window";
	}
	if (g.map_version < f.marker_map_version) {
		return "map_version";
	}
	if (f.now_ms >= g.expires_ms) {
		return "expired";
	}
	// the lifetime is bounded by the rejoin bound counted from now (a grant that lives longer is not the operator's)
	if (f.rejoin_max_ms != 0 && g.expires_ms > f.now_ms + f.rejoin_max_ms + f.clock_skew_ms) {
		return "lifetime";
	}
	return "";
}

// ---- the successor's confirmation (H4, section 6 and 7.3) -----------------------------------------------------------

/**
 *	`repl_left_confirm <hid> <grant_id> <d2> <left_copy_id> <L>`. The successor answers ok only when all of this holds,
 *	checked in this order inside ONE section (the whole-lock shared + the pin lock), and the answer carries a nonce,
 *	the pin's lease, the latch's ttl and its latest sequence. Every refusal is a HOLD of the old master (D16) before
 *	anything of the old master was changed.
 */
struct confirm_facts {
	// the request
	string hid;
	string grant_id;
	string d2;
	string left_copy_id;
	uint64_t last_lsn;
	// the successor's own record (read from its DB) and what it is now
	bool record_present;
	bool record_v2;
	string rec_hid;
	string rec_d2;				// d2 recomputed from the record's items
	string rec_left_copy_id;
	uint64_t rec_last_lsn;
	uint64_t rec_seq;			// S
	string rec_to_epoch;
	string rec_master_id;
	string rec_incarnation;
	string rec_copy_id;
	bool record_consistent;		// d2 recomputed == d2 stored
	string epoch;				// the successor's epoch / identity now
	string master_id;
	string incarnation;
	string copy_id;
	bool is_master_of_record;	// this node serves the partition as master and has the same lineage (not itself fenced / frozen)
	bool handover_in_progress;	// a prepare / open / fence of ANOTHER window is on this node (or its own guard is not ok)
	bool latch_held_by_other;	// a live latch for another grant
	// the old master's pin owner
	bool pin_owner_present;
	bool pin_owner_valid;
	string pin_hid;
	string pin_copy_id;
	uint64_t pin_seq;
	bool pin_lost;
	// S+1
	bool next_known;
	uint64_t next_base;
	uint64_t latest;
	confirm_facts(): last_lsn(0), record_present(false), record_v2(false), rec_last_lsn(0), rec_seq(0), record_consistent(false),
		is_master_of_record(false), handover_in_progress(false), latch_held_by_other(false), pin_owner_present(false),
		pin_owner_valid(false), pin_seq(0), pin_lost(false), next_known(false), next_base(0), latest(0) {}
};

// "" = ok, else the reason (`confirm_refused:<reason>` on the old master's side)
inline string decide_confirm(const confirm_facts& f) {
	if (f.hid.empty() || f.grant_id.empty() || f.left_copy_id.empty() || f.last_lsn == 0 || !hex64(f.d2)) {
		return "malformed";
	}
	if (!f.record_present || !f.record_v2) {
		return "no_record";
	}
	if (!f.record_consistent) {
		return "record_inconsistent";
	}
	if (f.rec_hid != f.hid || f.rec_d2 != f.d2 || f.rec_left_copy_id != f.left_copy_id || f.rec_last_lsn != f.last_lsn) {
		return "grant_mismatch";
	}
	// the record is still the master's: epoch, lineage, process and copy unchanged (stale = a later switch)
	if (f.epoch != f.rec_to_epoch || f.master_id != f.rec_master_id || f.incarnation != f.rec_incarnation || f.copy_id != f.rec_copy_id) {
		return "stale";
	}
	if (!f.is_master_of_record) {
		return "not_master";
	}
	if (f.handover_in_progress) {
		return "handover_in_progress";
	}
	if (f.latch_held_by_other) {
		return "latch_busy";
	}
	if (!f.pin_owner_present || f.pin_lost) {
		return "pin_owner_missing";
	}
	if (!f.pin_owner_valid || f.pin_hid != f.rec_hid || f.pin_copy_id != f.left_copy_id || f.pin_seq > f.rec_seq) {
		return "pin_owner_invalid";
	}
	if (f.latest < f.rec_seq) {
		return "wal_gap";
	}
	if (f.latest > f.rec_seq) {
		if (!f.next_known) {
			return "next_unknown";
		}
		if (f.next_base != f.rec_seq + 1) {
			return "wal_gap";
		}
	}
	return "";
}

// ---- the H5 reserved key, written in the install's batch -----------------------------------------------------------

/**
 *	`v2 <hid> <grant_id> <d2> <E> <E'> <S> <L> <old copy_id> <new copy_id>`. It is the proof that the install happened
 *	(a second use of the same grant is `already`) and what an open of a copy that died inside the install settles from.
 */
struct rejoin_record {
	string hid;
	string grant_id;
	string d2;
	string from_epoch;
	string to_epoch;
	uint64_t seq;
	uint64_t last_lsn;
	string old_copy_id;
	string new_copy_id;
	rejoin_record(): seq(0), last_lsn(0) {}
};

inline string serialize_rejoin(const rejoin_record& r) {
	ostringstream o;
	o << "v2 " << r.hid << " " << r.grant_id << " " << r.d2 << " " << r.from_epoch << " " << r.to_epoch << " " << r.seq << " "
		<< r.last_lsn << " " << r.old_copy_id << " " << r.new_copy_id;
	return o.str();
}

inline bool parse_rejoin(const string& text, rejoin_record& out) {
	istringstream in(text);
	string ver, extra;
	rejoin_record r;
	in >> ver >> r.hid >> r.grant_id >> r.d2 >> r.from_epoch >> r.to_epoch >> r.seq >> r.last_lsn >> r.old_copy_id >> r.new_copy_id;
	if (in.fail() || (in >> extra) || ver != "v2" || r.hid.empty() || !hex64(r.d2) || r.from_epoch.empty() || r.to_epoch.empty()
			|| r.old_copy_id.empty() || r.new_copy_id.empty() || r.seq == 0) {
		return false;
	}
	out = r;
	return true;
}

// the copy id one generation on (`<uuid>:<n>` -> `<uuid>:<n+1>`); "" when it has no generation
inline string next_generation(const string& id) {
	const size_t c = id.rfind(':');
	if (c == string::npos || c + 1 >= id.size() || id.find_first_not_of("0123456789", c + 1) != string::npos) {
		return "";
	}
	return id.substr(0, c) + ":" + std::to_string(strtoull(id.c_str() + c + 1, NULL, 10) + 1);
}

// ---- a human's approval to discard / rebuild a frozen copy (section 8.2) --------------------------------------------

/**
 *	`history left_exit <approval_id> <operation> <pod_uid> <copy_id> <hid|-> <reason> <expires_ms>` is the operator relaying
 *	a FlareCopyDiscardApproval of the same type as the existing one: bound to the pod (uid), the copy, the window and the
 *	state the copy is frozen in, with a lifetime and used once. flared checks every binding itself; the operator's word is
 *	not enough. operation: `rebuild` (a staged rebuild: the copy is retained, a new copy of another copy id is built and
 *	switched in) or `discard` (the copy is discarded and rebuilt).
 */
struct exit_request {
	string approval_id;
	string operation;
	string pod_uid;
	string copy_id;
	string hid;			// "" = the copy has no window to name (a broken copy)
	string reason;		// the guard's state / marker state the approval was given for
	uint64_t expires_ms;
	exit_request(): expires_ms(0) {}
};

struct exit_facts {
	string own_pod_uid;			// FLARE_POD_UID ("" = not set)
	string own_copy_id;
	bool identity_consistent;
	string guard_state;			// left_guard::state_name
	string marker_state;		// "" = none
	string marker_hid;
	string record_hid;			// the copy state record's hid ("" = none)
	uint64_t now_ms;
	bool is_master;				// the assignment is Master (never)
	bool serving_active_slave;
	bool spent;					// this approval id was already used
	exit_facts(): identity_consistent(false), now_ms(0), is_master(false), serving_active_slave(false), spent(false) {}
};

inline string check_exit(const exit_request& r, const exit_facts& f) {
	if (!id_shape(r.approval_id) || (r.operation != "rebuild" && r.operation != "discard") || r.copy_id.empty()
			|| r.reason.empty() || r.expires_ms == 0) {
		return "malformed";
	}
	if (f.own_pod_uid.empty()) return "pod_uid_unknown";
	if (r.pod_uid != f.own_pod_uid) return "pod_changed";
	if (!f.identity_consistent && f.guard_state != "broken") return "identity_inconsistent";
	if (r.copy_id != f.own_copy_id) return "copy_changed";
	if (f.spent) return "spent";
	if (f.now_ms == 0) return "clock";
	if (f.now_ms >= r.expires_ms) return "expired";
	if (f.guard_state == "ok" || f.guard_state == "undecided") return "not_frozen";
	if (r.reason != f.guard_state && r.reason != f.marker_state) return "reason_mismatch";
	// the window the approval names is the one the copy's evidence names
	const string evidence_hid = !f.marker_hid.empty() ? f.marker_hid : f.record_hid;
	if (r.hid != evidence_hid && !(r.hid.empty() && evidence_hid.empty())) return "other_window";
	if (f.is_master || f.serving_active_slave) return "master_or_serving";
	return "";
}

}	// namespace left_rejoin
}	// namespace flare
}	// namespace gree

#endif	// LEFT_REJOIN_H
