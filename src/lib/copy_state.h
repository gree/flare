/**
 *	copy_state.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, section 4.2.1a): the copy state
 *	record `__flare_repl_copy_state`, a POSITIVE record every copy carries. Pure functions, no I/O.
 *
 *		v1 <copy_id> <kind> <E|-> <gen> <hid|-> <seq_before> <n_ops> <digest>
 *		kind in { replica | serving | left_pending }
 *		digest = hex SHA-256 over the canonical encoding (left_digest.h, kind "flare/copy_state/v1")
 *
 *	Every role / fence transition writes it in the SAME synced WriteBatch as the transition's own
 *	effect, so "serving" and "left_pending" can never both be visible. `seq_before` is the latest
 *	sequence number read just before the batch, `n_ops` the number of operations in it: a DB whose
 *	latest sequence is below seq_before + n_ops was rolled back past the record (-> broken).
 *	`gen` is the record's own generation (it moves on every transition of this copy).
 *
 *	The record is not replicated (a reserved key: the WAL decoder drops it) and a snapshot swap / staged
 *	switch rewrites it for the new copy (storage_rocksdb.cc).
 */
#ifndef	COPY_STATE_H
#define	COPY_STATE_H

#include <stdint.h>
#include <stdlib.h>
#include <string>
#include <sstream>

#include "left_digest.h"

using namespace std;

namespace gree {
namespace flare {
namespace copy_state {

static const char* const kKindReplica = "replica";
static const char* const kKindServing = "serving";
static const char* const kKindLeftPending = "left_pending";

struct record {
	string copy_id;			// with the copy generation
	string kind;
	string epoch;			// E ("" = none yet)
	uint64_t gen;			// the record's own generation
	string hid;				// the window ("" = none)
	uint64_t seq_before;
	uint64_t n_ops;
	record(): gen(0), seq_before(0), n_ops(0) {}
};

inline bool is_left_kind(const string& kind) {
	return kind == kKindLeftPending;
}

inline bool known_kind(const string& kind) {
	return kind == kKindReplica || kind == kKindServing || kind == kKindLeftPending;
}

inline string digest_hex(const record& r) {
	left_digest::copy_state_input in;
	in.copy_id = r.copy_id;
	in.kind = r.kind;
	in.epoch = r.epoch;
	in.gen = r.gen;
	in.hid = r.hid.empty() ? string("-") : r.hid;
	in.seq_before = r.seq_before;
	in.n_ops = r.n_ops;
	return left_digest::to_hex(left_digest::copy_state(in));
}

inline string serialize(const record& r) {
	ostringstream o;
	o << "v1 " << r.copy_id << " " << r.kind << " " << (r.epoch.empty() ? string("-") : r.epoch) << " " << r.gen
		<< " " << (r.hid.empty() ? string("-") : r.hid) << " " << r.seq_before << " " << r.n_ops << " " << digest_hex(r);
	return o.str();
}

/**
 *	Parse and verify. false = the text is not a record of this version or its digest does not match
 *	(`why` says which): the caller treats that as "broken", never as "absent".
 */
inline bool parse(const string& text, record& out, string& why) {
	istringstream in(text);
	string ver, epoch, hid, digest, extra;
	record r;
	in >> ver >> r.copy_id >> r.kind >> epoch >> r.gen >> hid >> r.seq_before >> r.n_ops >> digest;
	if (in.fail() || (in >> extra)) {
		why = "malformed";
		return false;
	}
	if (ver != "v1") {
		why = "unknown_version";
		return false;
	}
	if (!known_kind(r.kind) || r.copy_id.empty()) {
		why = "unknown_kind";
		return false;
	}
	r.epoch = epoch == "-" ? string("") : epoch;
	r.hid = hid == "-" ? string("") : hid;
	if (digest != digest_hex(r)) {
		why = "digest_mismatch";
		return false;
	}
	out = r;
	return true;
}

}	// namespace copy_state
}	// namespace flare
}	// namespace gree

#endif	// COPY_STATE_H
