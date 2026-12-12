/**
 *	left_limits.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, section 13.3): the limits of the
 *	feature are REVIEWED CONSTANTS compiled into the binary. There is no ini key, no command line
 *	option and no runtime setter: a value changes by a code change that goes through review and the
 *	user's approval. The replica pin's wal_pin_max_ms (120 s, storage_rocksdb.h) is NOT in this table
 *	and is not changed by it.
 *
 *	THE VALUES BELOW ARE PLACEHOLDERS. `reviewed` is false: they are NOT YET APPROVED. They come from
 *	the candidates in the design (section 7.2: lease 30 min, hard cap 6 h) and from nothing that was
 *	measured; the measurements (V8 write volume and apply speed, V9 fence fsync latency, V11 margins,
 *	V18 availability cost) have not been done. While `reviewed` is false:
 *	  - flared never treats a window as continuation-marked on its own (a mark comes only from the
 *	    operator, and the operator, stage 3, does not mark windows while the table it carries is not
 *	    reviewed);
 *	  - valid() is false, so a table that is partial, out of range or not reviewed counts as "no table".
 *	The only consumers in stage 1 are the old master's WAL pin owner (lease / hard cap, wal_pin.h)
 *	and the cutter tests.
 */
#ifndef	LEFT_LIMITS_H
#define	LEFT_LIMITS_H

#include <stdint.h>
#include <string>

using namespace std;

namespace gree {
namespace flare {
namespace left_limits {

struct table {
	// false = NOT YET APPROVED: the values are placeholders (see the header comment)
	bool reviewed;
	uint64_t left_pin_lease_ms;			// initial and renewed lease of the old master's pin owner
	uint64_t left_pin_hard_cap_ms;		// absolute cap from the time the owner was taken; renewals never pass it
	uint64_t left_rejoin_max_ms;		// record -> rejoin upper bound (must be <= left_pin_hard_cap_ms)
	uint64_t left_grant_wait_ms;		// stage 2
	uint64_t confirm_ttl_ms;			// stage 2
	uint64_t install_margin_ms;			// stage 2
	uint64_t clock_skew_ms;				// committed_at_ms upper bound slack
	uint64_t left_probe_deadline_ms;	// diagnostic probe only
	uint64_t max_pin_bytes;				// admission (stage 2)
	uint64_t a_min_bytes_per_sec;		// admission (stage 2)
};

// the table this binary ships (NOT YET APPROVED: reviewed == false)
inline const table& shipped() {
	static const table t = {
		false,					// reviewed: NOT YET APPROVED
		30ULL * 60 * 1000,		// left_pin_lease_ms: candidate 30 min, not measured
		6ULL * 3600 * 1000,		// left_pin_hard_cap_ms: candidate 6 h, not measured
		6ULL * 3600 * 1000,		// left_rejoin_max_ms: candidate 6 h
		10ULL * 60 * 1000,		// left_grant_wait_ms: candidate 10 min (stage 2)
		30ULL * 1000,			// confirm_ttl_ms: candidate 30 s (stage 2)
		10ULL * 1000,			// install_margin_ms: candidate 10 s (stage 2)
		60ULL * 1000,			// clock_skew_ms: candidate 60 s
		30ULL * 1000,			// left_probe_deadline_ms: candidate
		0,						// max_pin_bytes: unset
		0						// a_min_bytes_per_sec: unset
	};
	return t;
}

/**
 *	A table counts only when it is reviewed, every limit the stage uses is set and the orderings hold
 *	(`left_rejoin_max_ms <= left_pin_hard_cap_ms`, `left_pin_lease_ms <= left_pin_hard_cap_ms`).
 *	A partial or out-of-range table is treated like an unreviewed one: no part of it takes effect.
 */
inline bool valid(const table& t, string& why) {
	if (!t.reviewed) {
		why = "not reviewed";
		return false;
	}
	if (t.left_pin_lease_ms == 0 || t.left_pin_hard_cap_ms == 0 || t.left_rejoin_max_ms == 0
			|| t.left_grant_wait_ms == 0 || t.confirm_ttl_ms == 0 || t.install_margin_ms == 0
			|| t.clock_skew_ms == 0 || t.left_probe_deadline_ms == 0 || t.max_pin_bytes == 0
			|| t.a_min_bytes_per_sec == 0) {
		why = "a limit is not set";
		return false;
	}
	if (t.left_rejoin_max_ms > t.left_pin_hard_cap_ms) {
		why = "left_rejoin_max_ms exceeds left_pin_hard_cap_ms";
		return false;
	}
	if (t.left_pin_lease_ms > t.left_pin_hard_cap_ms) {
		why = "left_pin_lease_ms exceeds left_pin_hard_cap_ms";
		return false;
	}
	if (t.install_margin_ms >= t.confirm_ttl_ms) {
		why = "install_margin_ms must be smaller than confirm_ttl_ms";
		return false;
	}
	why = "";
	return true;
}

// true only when the shipped table is reviewed and valid: nothing in stage 1 may mark a window otherwise
inline bool continuation_approved() {
	string why;
	return valid(shipped(), why);
}

}	// namespace left_limits
}	// namespace flare
}	// namespace gree

#endif	// LEFT_LIMITS_H
