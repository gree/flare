/**
 *	left_guard.cc
 *
 *	See left_guard.h.
 */
#include "left_guard.h"

namespace gree {
namespace flare {
namespace left_guard {

const char* state_name(state s) {
	switch (s) {
	case st_undecided: return "undecided";
	case st_ok: return "ok";
	case st_broken: return "broken";
	case st_unknown: return "unknown";
	case st_fenced: return "fenced";
	case st_hold: return "hold";
	}
	return "broken";
}

const char* point_name(point p) {
	switch (p) {
	case pt_role_master: return "role_master";
	case pt_promote: return "promote";
	case pt_map_self_master: return "map_self_master";
	case pt_user_write: return "user_write";
	case pt_internal_write: return "internal_write";
	case pt_local_read: return "local_read";
	}
	return "unknown";
}

namespace {
decision make(state s, const string& why) {
	decision d;
	d.st = s;
	d.why = why;
	return d;
}
}	// anonymous namespace

decision classify(const inputs& in) {
	const marker_in& m = in.marker;
	record_in r = in.record;
	pending_in p = in.pending;
	if (in.restored_copy) {
		// the checkpoint's own record and detail key are another copy's: not evidence (the open mints this copy's identity and
		// rewrites the record). Unreadable media stay evidence of the medium, a marker in data_dir stays evidence of data_dir.
		if (r.st == ev_valid || r.st == ev_invalid) r = record_in();
		if (p.st == ev_valid || p.st == ev_invalid) p = pending_in();
	}

	// 1. G4: a medium that cannot be read, or does not fit its own digest
	if (m.st == ev_unreadable) return make(st_broken, "marker_unreadable");
	if (r.st == ev_unreadable) return make(st_broken, "copy_state_unreadable");
	if (p.st == ev_unreadable) return make(st_broken, "left_pending_unreadable");
	if (m.st == ev_invalid) return make(st_broken, "marker_invalid");
	if (r.st == ev_invalid) return make(st_broken, "copy_state_invalid");
	if (p.st == ev_invalid) return make(st_broken, "left_pending_invalid");

	const bool has_marker = m.st == ev_valid;
	const bool has_pending = p.st == ev_valid;

	if (r.st == ev_valid) {
		if (r.kind == "left_pending") {
			// 2. the record says this copy was handed to a window: the marker and the detail key must agree with it
			if (!has_marker) return make(st_broken, "left_record_without_marker");
			if (!has_pending) return make(st_broken, "left_record_without_detail");
			if (m.hid != r.hid || m.copy_id != r.copy_id || m.hid != p.hid || m.copy_id != p.copy_id) {
				return make(st_broken, "left_evidence_mismatch");
			}
			if (m.epoch != r.epoch || p.epoch != r.epoch) {
				return make(st_broken, "left_evidence_epoch_mismatch");
			}
			if (m.state == "pending") return make(st_broken, "pending_marker_at_open");
			if (m.state == "fenced") return make(st_fenced, "fenced");
			if (m.state.compare(0, 5, "hold:") == 0) return make(st_hold, m.state);
			return make(st_broken, "marker_state_unknown");
		}
		// 3. a healthy kind has no marker and no detail key
		if (has_marker) return make(st_broken, "marker_with_" + r.kind);
		if (has_pending) return make(st_broken, "left_pending_key_with_" + r.kind);
		return make(st_ok, r.kind);
	}

	// 4. no record
	if (has_marker) return make(st_broken, "marker_without_copy_state");
	if (has_pending) return make(st_broken, "left_pending_key_without_copy_state");
	if (in.identity_unprovable_evidence && !in.restored_copy) {
		return make(st_unknown, "own_identity_unprovable:" + in.identity_reason);
	}
	if (in.db_empty && !in.copy_id_file_present) {
		return make(st_ok, "new_copy");
	}
	if (in.restored_copy) {
		return make(st_ok, "restored_copy");
	}
	if (in.enforce_missing_record) {
		return make(st_unknown, "copy_state_missing");
	}
	decision d = make(st_ok, "copy_state_missing_tolerated");
	d.record_missing_tolerated = true;
	return d;
}

string refuse(state s, bool fence_started, const string& why, point p) {
	if (s == st_ok && !fence_started) {
		return "";
	}
	const string pt = point_name(p);
	if (fence_started || s == st_fenced || s == st_hold) {
		return "left_fenced_refused:" + pt + ":" + (fence_started && s == st_ok ? string("fence_started") : (why.empty() ? string(state_name(s)) : why));
	}
	return string("left_guard_refused:") + state_name(s) + ":" + pt + (why.empty() ? string("") : ":" + why);
}

}	// namespace left_guard
}	// namespace flare
}	// namespace gree
