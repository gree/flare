/**
 *	left_fence_marker.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, section 4.1): the LEFT_FENCE marker in
 *	data_dir, OUTSIDE the DB. It is durable (tmp + fsync + rename + fsync of the directory) before the
 *	fence answer leaves, so "fenced and answered" without a marker cannot exist.
 *
 *		state = pending      P0 done (the window is about to fence this copy), nothing fenced yet
 *		state = fenced       F4: L is decided and durable, the copy accepts no write
 *		state = hold:<why>   sticky; no automatic way out (stage 2)
 *
 *	The text is `key value` lines with the SHA-256 of everything before it as the last line (`crc`): a
 *	torn or edited file is `invalid`, never `absent`. A file that exists but cannot be read is `unreadable`.
 */
#ifndef	LEFT_FENCE_MARKER_H
#define	LEFT_FENCE_MARKER_H

#include <stdint.h>
#include <string>

using namespace std;

namespace gree {
namespace flare {
namespace left_fence {

static const char* const kFile = "LEFT_FENCE";

struct marker {
	uint64_t version;
	string state;				// pending | fenced | hold:<reason>
	string hid;
	uint64_t partition;
	uint64_t gen;				// the window generation (the leader's)
	uint64_t leader_epoch;
	uint64_t map_version;		// H0's
	string from_epoch;			// E
	uint64_t last_lsn;			// L (0 while pending)
	string copy_id;				// the old master's own, with the generation
	string master_id;
	string incarnation;
	string succ_master_id;		// H0's binding of the successor
	string succ_incarnation;
	string succ_copy_id;
	marker(): version(1), partition(0), gen(0), leader_epoch(0), map_version(0), last_lsn(0) {}
};

enum status {
	absent = 0,
	valid,
	invalid,		// readable, but not a marker of this version / the digest does not match / a field is bad
	unreadable,		// exists, but could not be read (I/O error, too large)
};

string serialize(const marker& m);
bool parse(const string& text, marker& m, string& why);
// read the marker of a data dir; `why` says what is wrong for invalid / unreadable
status read(const string& data_dir, marker& m, string& why);
// tmp file + fsync + rename + fsync(dir)
int write(const string& data_dir, const marker& m);
// unlink + fsync(dir); 0 when it is gone (also when it was absent)
int remove(const string& data_dir);
// TEST SEAM (unit tests only): write() fails with `err` after `after` successful calls (-1 = off)
void set_write_fault_for_test(int err, int after_n_writes);

inline bool is_hold(const string& state) { return state.compare(0, 5, "hold:") == 0 && state.size() > 5; }
inline bool state_ok(const string& state) { return state == "pending" || state == "fenced" || is_hold(state); }

}	// namespace left_fence
}	// namespace flare
}	// namespace gree

#endif	// LEFT_FENCE_MARKER_H
