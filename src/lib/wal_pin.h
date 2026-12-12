/**
 *	wal_pin.h
 *
 *	WAL retention across an ordered handover (docs/design-handover-history-
 *	continuation.md, 5th/6th revision). The new master keeps every WAL file
 *	from S on until every prepared follower has caught up past S, a deadline
 *	passes, or free space falls below a floor.
 *
 *	The intent lives OUTSIDE the DB, in data_dir/WAL_PIN, so it is read
 *	before DB::Open: the cleanup RocksDB does while opening would otherwise
 *	run before an intent inside the DB could be read. A marker that exists
 *	but cannot be read or judged is never treated as absent (fail closed).
 *
 *	Owners (docs/design-old-master-continuation.md section 7.2): besides the pin the successor holds
 *	for its prepared replicas (the "follower" owner, format v1, 120 s, unchanged in every byte), the
 *	marker can carry ONE owner of the old master, `left:<copy_id>`, in a v2 marker. The old master's
 *	owner has its own lease (renewable) and an absolute hard cap written from the time it was taken;
 *	both come from the reviewed constants (left_limits.h), not from wal_pin_max_ms. A marker is v2
 *	only while an old master owner exists; the replica-only pin is still written as v1.
 */
#ifndef	WAL_PIN_H
#define	WAL_PIN_H

#include <stdint.h>
#include <string>

#include "copy_switch_fs.h"

using namespace std;

namespace gree {
namespace flare {
namespace wal_pin {

static const char* const kFile = "WAL_PIN";
// The WAL options of a pinned open: every obsolete WAL file is archived and
// kept (TTL 10 years, no size cap), and log files are never recycled (a
// recycled file overwrites what GetUpdatesSince must still read).
static const uint64_t kKeepAllTtlSeconds = 315360000ULL;
static const uint64_t kKeepAllSizeLimitMb = 0;

struct pin {
	string hid;
	uint64_t seq;
	uint64_t deadline_ms;	// wall clock (epoch ms), the effective (capped) one
	// the deadline the pin was requested with, before the cap (0 = unknown,
	// a marker written before this field): a retry of the same request
	// after a restart is recognised as the same pin
	uint64_t requested_deadline_ms;
	pin(): seq(0), deadline_ms(0), requested_deadline_ms(0) {}
};

enum state {
	state_absent = 0,	// no marker
	state_valid,		// a readable marker whose deadline has not passed
	state_expired,		// a readable marker whose deadline has passed
	state_invalid,		// a marker that exists but cannot be read or judged
};

const char* state_name(state s);

string serialize(const pin& p);
bool parse(const string& text, pin& p, string& why);

/**
 *	Decide from what was read. `now_ms` 0 = the clock could not be read.
 *	`max_pin_ms` is the configured pin limit: a deadline further ahead than
 *	twice that is not believed (the clock went back, or the marker is wrong)
 *	and the marker is invalid, not valid for an unknown time.
 */
state decide(copy_fs::file_status st, const string& content, uint64_t now_ms, uint64_t max_pin_ms,
		pin& out, string& why);

// ---- the old master's owner (v2 marker) -----------------------------------------------------------

struct left_owner {
	string copy_id;				// the old master's copy id (with the generation): the owner is left:<copy_id>
	string hid;					// the window the pin was taken for
	uint64_t seq;				// S (informational: pin keeps every archived WAL file, seq is not a floor)
	uint64_t created_ms;		// wall clock when the owner was taken
	uint64_t lease_deadline_ms;	// short, renewed by an authenticated confirm / renewal
	uint64_t cap_ms;			// ABSOLUTE: created_ms + the hard cap. A renewal never passes it
	left_owner(): seq(0), created_ms(0), lease_deadline_ms(0), cap_ms(0) {}
};

// what a marker holds: the follower owner (v1 pin) and / or the old master's owner
struct marker {
	bool has_pin;
	pin p;
	bool has_left;
	left_owner l;
	marker(): has_pin(false), has_left(false) {}
};

enum owner_state {
	owner_valid = 0,		// believed and not past min(lease deadline, cap)
	owner_expired,			// believed, and the lease or the cap has passed
	owner_not_believed,		// the marker claims more than the constants allow, or a time makes no sense
};

/**
 *	Judge the old master's owner alone, with its own limits (`lease_ms`, `hard_cap_ms`, the reviewed
 *	constants). Not believed (this owner only; the marker as a whole and the other owner are not
 *	affected):
 *	  - cap_ms < created_ms, or cap_ms - created_ms > hard_cap_ms (the marker claims a cap longer than
 *	    the constant: a marker cannot extend itself),
 *	  - lease_deadline_ms further than 2 * lease_ms ahead of now.
 *	The effective deadline is min(lease_deadline_ms, cap_ms). `now_ms` 0 = clock unreadable (not believed).
 *	The follower owner keeps wal_pin::decide with wal_pin_max_ms, untouched.
 */
owner_state decide_left(const left_owner& o, uint64_t now_ms, uint64_t lease_ms, uint64_t hard_cap_ms, string& why);

// the lease after a renewal at `now_ms`: min(now + lease, cap_ms). A renewal never shortens a lease
// that is already longer, and never passes the cap.
uint64_t renewed_lease(const left_owner& o, uint64_t now_ms, uint64_t lease_ms);

// v1 text (byte for byte serialize(pin)) when there is no old master owner, v2 otherwise
string serialize_marker(const marker& m);
// v1 or v2. Unknown version, duplicate / unknown lines, no owner at all, malformed numbers: false
bool parse_marker(const string& text, marker& m, string& why);

struct marker_result {
	state overall;				// absent / valid / expired / invalid, of the whole marker
	state follower;				// the follower owner: absent when the marker has none
	owner_state left_state;		// meaningful when marker.has_left
	marker m;
	string why;
	marker_result(): overall(state_absent), follower(state_absent), left_state(owner_valid) {}
};

/**
 *	The marker as it is on disk now: both owners judged separately. `overall` is invalid when the file
 *	cannot be read or parsed (fail closed, keep every WAL), valid when any owner is valid, expired when
 *	owners exist and none is valid.
 */
marker_result read_marker(const string& data_dir, uint64_t now_ms, uint64_t max_pin_ms,
		uint64_t lease_ms, uint64_t hard_cap_ms);
// tmp file + fsync + rename + fsync(dir)
int write_marker(const string& data_dir, const marker& m);

// The marker as it is on disk now (read + decide).
state read(const string& data_dir, uint64_t now_ms, uint64_t max_pin_ms, pin& out, string& why);
// tmp file + fsync + rename + fsync(dir)
int write(const string& data_dir, const pin& p);
// unlink + fsync(dir); 0 when it is gone (also when it was absent)
int remove(const string& data_dir);
// TEST SEAM (unit tests only): remove() fails with `err` at the unlink
// (`after_unlink` false) or at the directory fsync after it (true); 0 clears
void set_remove_fault_for_test(int err, bool after_unlink = false);

uint64_t now_ms();

}	// namespace wal_pin
}	// namespace flare
}	// namespace gree

#endif	// WAL_PIN_H
