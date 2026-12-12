/**
 *	left_guard.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, section 4.2): INV-LG. A copy that
 *	carries evidence of having been an old master is refused a write, a Master role, a self-master map
 *	and a local read by flared itself, whatever the operator, the map or the successor say. Pure
 *	functions: the classification of what the copy's disk holds (open, O2..O4) and the table of what each
 *	state refuses at each check point. The storage and the cluster call them; no I/O here.
 *
 *	The evidence (all of it local; nothing external ever clears or sets it):
 *	  G1  the LEFT_FENCE marker in data_dir (left_fence_marker.h)
 *	  G2  the copy state record `__flare_repl_copy_state` with kind left_pending (copy_state.h) and the
 *	      detail key `__flare_repl_left_pending`
 *	  G4  an evidence medium that cannot be read, or whose digest / crc does not match
 *	  (G3, the successor's record naming this copy, is a diagnostic only and is not an input here)
 */
#ifndef	LEFT_GUARD_H
#define	LEFT_GUARD_H

#include <stdint.h>
#include <string>

using namespace std;

namespace gree {
namespace flare {
namespace left_guard {

enum state {
	st_undecided = 0,	// before the open decided: everything is refused
	st_ok,				// no evidence (or only a healthy copy state record)
	st_broken,			// evidence that does not fit together, or cannot be read
	st_unknown,			// a non-empty copy with no copy state record (reader stage only, see kEnforceMissingRecord)
	st_fenced,			// marker `fenced`, fits the record: the copy is a fenced old master
	st_hold,			// marker `hold:*` (sticky)
};

const char* state_name(state s);

/**
 *	STAGE 1 IS THE WRITER STAGE: a non-empty copy without a copy state record is NOT `unknown` yet.
 *	Every copy is given its record at its next role / identity transition first (migration, design 4.2.1a:
 *	writer version, then V15, then the reader version). Flipping this constant is the reader stage
 *	and is a reviewed change of its own; classify() takes it as an argument so both behaviours are tested.
 */
static const bool kEnforceMissingRecord = false;

enum evidence {
	ev_absent = 0,
	ev_valid,
	ev_invalid,			// read, but its digest / crc / form is wrong
	ev_unreadable,		// exists, could not be read
};

struct marker_in {
	evidence st;
	string state;		// pending | fenced | hold:<why>   (valid only)
	string hid;
	string copy_id;
	string epoch;
	marker_in(): st(ev_absent) {}
};

struct record_in {
	evidence st;
	string kind;		// replica | serving | left_pending   (valid only)
	string copy_id;
	string epoch;
	string hid;
	record_in(): st(ev_absent) {}
};

struct pending_in {		// `__flare_repl_left_pending` (P0's detail)
	evidence st;
	string hid;
	string copy_id;
	string epoch;
	pending_in(): st(ev_absent) {}
};

struct inputs {
	marker_in marker;
	record_in record;
	pending_in pending;
	bool db_empty;				// no key at all in the default family
	bool copy_id_file_present;	// data_dir/.../COPY_ID exists
	bool enforce_missing_record;
	// A RESTORED marker is in the copy: its files were put there from a backup checkpoint and it is given a NEW identity by
	// this very open. What the checkpoint carries of the copy state record and of a window's detail key belongs to the copy it
	// was taken from, so neither is evidence about this one. A LEFT_FENCE marker in data_dir still is.
	bool restored_copy;
	// This copy's own identity is not proven on a non-empty DB (a source absent or unreadable, or the two disagree), and a copy state
	// record or a detail key was found and therefore not taken as evidence: nothing may call the copy ok on that. The marker still counts.
	bool identity_unprovable_evidence;
	string identity_reason;
	inputs(): db_empty(true), copy_id_file_present(false), enforce_missing_record(kEnforceMissingRecord), restored_copy(false), identity_unprovable_evidence(false) {}
};

struct decision {
	state st;
	string why;
	bool record_missing_tolerated;	// writer stage: a non-empty copy without a record is let through
	decision(): st(st_undecided), record_missing_tolerated(false) {}
};

/**
 *	What the disk says. The order of the rules is the design's:
 *	  1. an evidence medium that cannot be read, or whose digest does not fit  -> broken  (G4, fail closed)
 *	  2. a left_pending record: the marker, the detail key and the record must name the same window and
 *	     copy; pending at open (the window ended or the process died before F4) -> broken; fenced -> fenced;
 *	     hold -> hold. A left record with no / another marker -> broken
 *	  3. a serving / replica record: any marker, or a detail key, is a contradiction -> broken
 *	  4. no record: a marker or a detail key -> broken; an empty DB without a COPY_ID -> ok (a new copy);
 *	     a non-empty copy -> unknown when the reader stage enforces, ok (tolerated) in the writer stage
 */
decision classify(const inputs& in);

// ---- what each state refuses, at each check point ---------------------------------------------------------

enum point {
	pt_role_master = 0,		// an operator role assignment to Master, or a boot shift into it
	pt_promote,				// a promotion (history_on_promotion, advance_source_epoch("promotion"))
	pt_map_self_master,		// a node map that makes this node the master / active of its partition (V1' included)
	pt_user_write,			// a client write
	pt_internal_write,		// any DB write of flared's own (storage-layer gate)
	pt_local_read,			// a client read served from the local copy
};

const char* point_name(point p);

/**
 *	"" = allowed. Otherwise the refusal, `left_fenced_refused:<why>` when the copy is (being) fenced and
 *	`left_guard_refused:<state>:<why>` for every other state. `fence_started` is the in-memory flag F1 sets.
 *	R-NR2: while fence_started / fenced / hold, nothing here consults a clock, a generation, a nonce or
 *	the order messages arrived in.
 */
string refuse(state s, bool fence_started, const string& why, point p);

}	// namespace left_guard
}	// namespace flare
}	// namespace gree

#endif	// LEFT_GUARD_H
