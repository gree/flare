/**
 *	wal_pin.cc
 *
 *	See wal_pin.h.
 */
#include "wal_pin.h"

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <vector>
#include <sys/time.h>
#include <unistd.h>

#include "logger.h"

namespace gree {
namespace flare {
namespace wal_pin {

const char* state_name(state s) {
	switch (s) {
	case state_absent: return "none";
	case state_valid: return "active";
	case state_expired: return "expired";
	case state_invalid: return "invalid";
	}
	return "invalid";
}

string serialize(const pin& p) {
	ostringstream o;
	o << "v1 " << p.hid << " " << p.seq << " " << p.deadline_ms;
	if (p.requested_deadline_ms != 0) {
		o << " " << p.requested_deadline_ms;
	}
	o << "\n";
	return o.str();
}

namespace {
bool hid_ok(const string& h) {
	if (h.empty() || h.size() > 128) {
		return false;
	}
	for (size_t i = 0; i < h.size(); i++) {
		const char c = h[i];
		if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
				|| c == '.' || c == '_' || c == ':' || c == '-')) {
			return false;
		}
	}
	return true;
}

bool u64_of(const string& s, uint64_t& v) {
	if (s.empty() || s.size() > 20) {
		return false;
	}
	for (size_t i = 0; i < s.size(); i++) {
		if (s[i] < '0' || s[i] > '9') {
			return false;
		}
	}
	errno = 0;
	char* end = NULL;
	const unsigned long long x = strtoull(s.c_str(), &end, 10);
	if (errno != 0 || end == NULL || *end != '\0') {
		return false;
	}
	v = (uint64_t)x;
	return true;
}
}	// anonymous namespace

bool parse(const string& text, pin& p, string& why) {
	// one line "v1 <hid> <seq> <deadline_ms>", the newline optional
	// (copy_fs::read_small_file_status strips trailing line ends)
	string line = text;
	if (!line.empty() && line[line.size() - 1] == '\n') {
		line.erase(line.size() - 1);
	}
	if (line.empty() || line.find('\n') != string::npos || line.find('\r') != string::npos) {
		why = "not exactly one line";
		return false;
	}
	istringstream in(line);
	string ver, hid, seq, deadline, requested, extra;
	in >> ver >> hid >> seq >> deadline;
	// the requested deadline is optional (markers written before it)
	in >> requested;
	if (in >> extra) {
		why = "extra fields";
		return false;
	}
	if (ver != "v1") {
		why = "unknown version [" + ver + "]";
		return false;
	}
	if (!hid_ok(hid)) {
		why = "invalid handover id";
		return false;
	}
	pin r;
	r.hid = hid;
	if (!u64_of(seq, r.seq)) {
		why = "invalid sequence";
		return false;
	}
	if (!u64_of(deadline, r.deadline_ms) || r.deadline_ms == 0) {
		why = "invalid deadline";
		return false;
	}
	if (!requested.empty() && (!u64_of(requested, r.requested_deadline_ms) || r.requested_deadline_ms == 0)) {
		why = "invalid requested deadline";
		return false;
	}
	p = r;
	return true;
}

state decide(copy_fs::file_status st, const string& content, uint64_t now_ms, uint64_t max_pin_ms,
		pin& out, string& why) {
	if (st == copy_fs::file_absent) {
		why = "";
		return state_absent;
	}
	if (st != copy_fs::file_present) {
		why = "the marker exists but could not be read";
		return state_invalid;
	}
	pin p;
	string pwhy;
	if (!parse(content, p, pwhy)) {
		why = "malformed marker: " + pwhy;
		return state_invalid;
	}
	out = p;
	if (now_ms == 0) {
		why = "the clock could not be read: the deadline cannot be judged";
		return state_invalid;
	}
	if (max_pin_ms > 0 && p.deadline_ms > now_ms && p.deadline_ms - now_ms > 2 * max_pin_ms) {
		why = "the deadline is further ahead than twice the pin limit: the clock or the marker is not believed";
		return state_invalid;
	}
	if (p.deadline_ms <= now_ms) {
		why = "the deadline has passed";
		return state_expired;
	}
	why = "";
	return state_valid;
}

owner_state decide_left(const left_owner& o, uint64_t now_ms, uint64_t lease_ms, uint64_t hard_cap_ms, string& why) {
	if (now_ms == 0) {
		why = "the clock could not be read: the owner cannot be judged";
		return owner_not_believed;
	}
	if (o.cap_ms < o.created_ms || o.cap_ms - o.created_ms > hard_cap_ms) {
		why = "the marker claims a cap longer than the hard cap: the owner is not believed";
		return owner_not_believed;
	}
	if (lease_ms > 0 && o.lease_deadline_ms > now_ms && o.lease_deadline_ms - now_ms > 2 * lease_ms) {
		why = "the lease is further ahead than twice the lease limit: the clock or the marker is not believed";
		return owner_not_believed;
	}
	const uint64_t effective = o.lease_deadline_ms < o.cap_ms ? o.lease_deadline_ms : o.cap_ms;
	if (effective <= now_ms) {
		why = o.cap_ms <= now_ms ? "the hard cap has passed" : "the lease has passed";
		return owner_expired;
	}
	why = "";
	return owner_valid;
}

uint64_t renewed_lease(const left_owner& o, uint64_t now_ms, uint64_t lease_ms) {
	uint64_t next = now_ms + lease_ms;
	if (next > o.cap_ms) {
		next = o.cap_ms;
	}
	if (next < o.lease_deadline_ms) {
		next = o.lease_deadline_ms;
	}
	return next;
}

string serialize_marker(const marker& m) {
	if (!m.has_left) {
		return serialize(m.p);
	}
	ostringstream o;
	o << "v2\n";
	if (m.has_pin) {
		o << "pin " << m.p.hid << " " << m.p.seq << " " << m.p.deadline_ms;
		if (m.p.requested_deadline_ms != 0) {
			o << " " << m.p.requested_deadline_ms;
		}
		o << "\n";
	}
	o << "left " << m.l.copy_id << " " << m.l.hid << " " << m.l.seq << " " << m.l.created_ms << " "
		<< m.l.lease_deadline_ms << " " << m.l.cap_ms << "\n";
	return o.str();
}

bool parse_marker(const string& text, marker& m, string& why) {
	// v1: exactly the old format
	if (text.compare(0, 3, "v1 ") == 0 || text == "v1") {
		pin p;
		if (!parse(text, p, why)) {
			return false;
		}
		marker r;
		r.has_pin = true;
		r.p = p;
		m = r;
		return true;
	}
	string body = text;
	while (!body.empty() && (body[body.size() - 1] == '\n' || body[body.size() - 1] == '\r')) {
		body.erase(body.size() - 1);
	}
	if (body.find('\r') != string::npos) {
		why = "carriage return in the marker";
		return false;
	}
	vector<string> lines;
	{
		string cur;
		for (size_t i = 0; i < body.size(); i++) {
			if (body[i] == '\n') {
				lines.push_back(cur);
				cur.clear();
			} else {
				cur += body[i];
			}
		}
		lines.push_back(cur);
	}
	if (lines.empty() || lines[0] != "v2") {
		why = "unknown version [" + (lines.empty() ? string("") : lines[0].substr(0, 16)) + "]";
		return false;
	}
	marker r;
	for (size_t i = 1; i < lines.size(); i++) {
		istringstream in(lines[i]);
		string kind;
		in >> kind;
		if (kind == "pin") {
			if (r.has_pin) {
				why = "two follower pins";
				return false;
			}
			string hid, seq, deadline, requested, extra;
			in >> hid >> seq >> deadline >> requested;
			if (in >> extra) {
				why = "extra fields on the pin line";
				return false;
			}
			if (!hid_ok(hid)) {
				why = "invalid handover id";
				return false;
			}
			pin p;
			p.hid = hid;
			if (!u64_of(seq, p.seq) || !u64_of(deadline, p.deadline_ms) || p.deadline_ms == 0) {
				why = "invalid pin numbers";
				return false;
			}
			if (!requested.empty() && (!u64_of(requested, p.requested_deadline_ms) || p.requested_deadline_ms == 0)) {
				why = "invalid requested deadline";
				return false;
			}
			r.has_pin = true;
			r.p = p;
		} else if (kind == "left") {
			if (r.has_left) {
				why = "two old master owners";
				return false;
			}
			string copy_id, hid, seq, created, lease, cap, extra;
			in >> copy_id >> hid >> seq >> created >> lease >> cap;
			if (in >> extra) {
				why = "extra fields on the left line";
				return false;
			}
			left_owner l;
			if (!hid_ok(copy_id) || !hid_ok(hid)) {
				why = "invalid copy id or handover id";
				return false;
			}
			l.copy_id = copy_id;
			l.hid = hid;
			if (!u64_of(seq, l.seq) || !u64_of(created, l.created_ms) || !u64_of(lease, l.lease_deadline_ms)
					|| !u64_of(cap, l.cap_ms) || l.created_ms == 0 || l.lease_deadline_ms == 0 || l.cap_ms == 0) {
				why = "invalid owner numbers";
				return false;
			}
			r.has_left = true;
			r.l = l;
		} else {
			why = "unknown line [" + kind.substr(0, 16) + "]";
			return false;
		}
	}
	if (!r.has_left) {
		why = "a v2 marker without an old master owner";
		return false;
	}
	m = r;
	return true;
}

marker_result read_marker(const string& data_dir, uint64_t now_ms, uint64_t max_pin_ms,
		uint64_t lease_ms, uint64_t hard_cap_ms) {
	marker_result r;
	string content, err;
	const copy_fs::file_status st = copy_fs::read_small_file_status(data_dir + "/" + kFile, content, &err);
	if (st == copy_fs::file_absent) {
		return r;
	}
	if (st != copy_fs::file_present) {
		r.overall = state_invalid;
		r.follower = state_invalid;
		r.why = "the marker exists but could not be read" + (err.empty() ? string("") : " (" + err + ")");
		return r;
	}
	string pwhy;
	if (!parse_marker(content, r.m, pwhy)) {
		r.overall = state_invalid;
		r.follower = state_invalid;
		r.why = "malformed marker: " + pwhy;
		return r;
	}
	bool any_valid = false;
	bool any_invalid = false;
	if (r.m.has_pin) {
		// the follower owner keeps its own rule (wal_pin_max_ms, twice that is the most believed)
		pin dummy;
		string dwhy;
		r.follower = decide(copy_fs::file_present, serialize(r.m.p), now_ms, max_pin_ms, dummy, dwhy);
		if (r.follower == state_valid) any_valid = true;
		if (r.follower == state_invalid) any_invalid = true;
		if (!dwhy.empty()) r.why = dwhy;
	}
	if (r.m.has_left) {
		string lwhy;
		r.left_state = decide_left(r.m.l, now_ms, lease_ms, hard_cap_ms, lwhy);
		if (r.left_state == owner_valid) any_valid = true;
		if (!lwhy.empty()) r.why += (r.why.empty() ? "" : "; ") + string("left: ") + lwhy;
	}
	r.overall = any_invalid ? state_invalid : (any_valid ? state_valid : state_expired);
	return r;
}

int write_marker(const string& data_dir, const marker& m) {
	return copy_fs::write_file_durable(data_dir, kFile, serialize_marker(m));
}

state read(const string& data_dir, uint64_t now_ms, uint64_t max_pin_ms, pin& out, string& why) {
	string content, err;
	const copy_fs::file_status st = copy_fs::read_small_file_status(data_dir + "/" + kFile, content, &err);
	const state s = decide(st, content, now_ms, max_pin_ms, out, why);
	if (st == copy_fs::file_error && !err.empty()) {
		why += " (" + err + ")";
	}
	return s;
}

int write(const string& data_dir, const pin& p) {
	return copy_fs::write_file_durable(data_dir, kFile, serialize(p));
}

namespace {
int g_remove_fault = 0;
bool g_remove_fault_after_unlink = false;
}	// anonymous namespace

void set_remove_fault_for_test(int err, bool after_unlink) {
	g_remove_fault = err;
	g_remove_fault_after_unlink = after_unlink;
}

int remove(const string& data_dir) {
	const string path = data_dir + "/" + kFile;
	if (g_remove_fault != 0 && !g_remove_fault_after_unlink) {
		log_err("WAL_PIN: unlink [%s] failed: %s (injected)", path.c_str(), strerror(g_remove_fault));
		return -1;
	}
	if (::unlink(path.c_str()) != 0 && errno != ENOENT) {
		log_err("WAL_PIN: unlink [%s] failed: %s", path.c_str(), strerror(errno));
		return -1;
	}
	if (g_remove_fault != 0) {
		log_err("WAL_PIN: fsync of [%s] after the unlink failed: %s (injected)", data_dir.c_str(), strerror(g_remove_fault));
		return -1;
	}
	return copy_fs::fsync_dir(data_dir);
}

uint64_t now_ms() {
	struct timeval tv;
	if (gettimeofday(&tv, NULL) != 0) {
		return 0;
	}
	return (uint64_t)tv.tv_sec * 1000 + (uint64_t)tv.tv_usec / 1000;
}

}	// namespace wal_pin
}	// namespace flare
}	// namespace gree
