/**
 *	left_fence_marker.cc
 *
 *	See left_fence_marker.h.
 */
#include "left_fence_marker.h"

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <unistd.h>

#include "copy_switch_fs.h"
#include "left_digest.h"
#include "logger.h"

namespace gree {
namespace flare {
namespace left_fence {

namespace {
int g_write_fault = 0;
int g_write_fault_after = -1;

string body_of(const marker& m) {
	ostringstream o;
	o << "v " << m.version << "\n"
		<< "state " << m.state << "\n"
		<< "hid " << m.hid << "\n"
		<< "partition " << m.partition << "\n"
		<< "gen " << m.gen << "\n"
		<< "leader_epoch " << m.leader_epoch << "\n"
		<< "map_version " << m.map_version << "\n"
		<< "from_epoch " << (m.from_epoch.empty() ? string("-") : m.from_epoch) << "\n"
		<< "last_lsn " << m.last_lsn << "\n"
		<< "copy_id " << m.copy_id << "\n"
		<< "master_id " << (m.master_id.empty() ? string("-") : m.master_id) << "\n"
		<< "incarnation " << (m.incarnation.empty() ? string("-") : m.incarnation) << "\n"
		<< "succ_master_id " << (m.succ_master_id.empty() ? string("-") : m.succ_master_id) << "\n"
		<< "succ_incarnation " << (m.succ_incarnation.empty() ? string("-") : m.succ_incarnation) << "\n"
		<< "succ_copy_id " << (m.succ_copy_id.empty() ? string("-") : m.succ_copy_id) << "\n";
	return o.str();
}

bool token_ok(const string& s) {
	if (s.empty() || s.size() > 256) {
		return false;
	}
	for (size_t i = 0; i < s.size(); i++) {
		const unsigned char c = static_cast<unsigned char>(s[i]);
		if (c <= ' ' || c == 0x7f) {
			return false;
		}
	}
	return true;
}

bool u64_of(const string& s, uint64_t& v) {
	if (s.empty() || s.size() > 20 || s.find_first_not_of("0123456789") != string::npos) {
		return false;
	}
	errno = 0;
	v = strtoull(s.c_str(), NULL, 10);
	return errno == 0;
}
}	// anonymous namespace

string serialize(const marker& m) {
	const string body = body_of(m);
	return body + "crc " + left_digest::to_hex(left_digest::sha256(body)) + "\n";
}

bool parse(const string& text, marker& out, string& why) {
	const size_t pos = text.rfind("crc ");
	if (pos == string::npos || (pos != 0 && text[pos - 1] != '\n')) {
		why = "no crc line";
		return false;
	}
	const string body = text.substr(0, pos);
	string crc = text.substr(pos + 4);
	while (!crc.empty() && (crc[crc.size() - 1] == '\n' || crc[crc.size() - 1] == '\r')) {
		crc.erase(crc.size() - 1);
	}
	if (crc != left_digest::to_hex(left_digest::sha256(body))) {
		why = "crc mismatch";
		return false;
	}
	marker m;
	istringstream in(body);
	string line;
	int seen = 0;
	while (getline(in, line)) {
		const size_t sp = line.find(' ');
		if (sp == string::npos) {
			why = "malformed line";
			return false;
		}
		const string k = line.substr(0, sp);
		const string v = line.substr(sp + 1);
		const string dash = v == "-" ? string("") : v;
		bool ok = token_ok(v);
		if (k == "v") ok = ok && u64_of(v, m.version);
		else if (k == "state") m.state = v;
		else if (k == "hid") m.hid = v;
		else if (k == "partition") ok = ok && u64_of(v, m.partition);
		else if (k == "gen") ok = ok && u64_of(v, m.gen);
		else if (k == "leader_epoch") ok = ok && u64_of(v, m.leader_epoch);
		else if (k == "map_version") ok = ok && u64_of(v, m.map_version);
		else if (k == "from_epoch") m.from_epoch = dash;
		else if (k == "last_lsn") ok = ok && u64_of(v, m.last_lsn);
		else if (k == "copy_id") m.copy_id = v;
		else if (k == "master_id") m.master_id = dash;
		else if (k == "incarnation") m.incarnation = dash;
		else if (k == "succ_master_id") m.succ_master_id = dash;
		else if (k == "succ_incarnation") m.succ_incarnation = dash;
		else if (k == "succ_copy_id") m.succ_copy_id = dash;
		else {
			why = "unknown key " + k.substr(0, 16);
			return false;
		}
		if (!ok) {
			why = "bad value for " + k;
			return false;
		}
		seen++;
	}
	if (seen != 15) {
		why = "missing or repeated fields";
		return false;
	}
	if (m.version != 1) {
		why = "unknown version";
		return false;
	}
	if (!state_ok(m.state) || m.hid.empty() || m.copy_id.empty()) {
		why = "bad state, hid or copy id";
		return false;
	}
	out = m;
	return true;
}

status read(const string& data_dir, marker& m, string& why) {
	string content, err;
	const copy_fs::file_status st = copy_fs::read_small_file_status(data_dir + "/" + kFile, content, &err);
	if (st == copy_fs::file_absent) {
		why = "";
		return absent;
	}
	if (st != copy_fs::file_present) {
		why = "the marker exists but could not be read" + (err.empty() ? string("") : " (" + err + ")");
		return unreadable;
	}
	// read_small_file_status strips trailing line ends: put the one the crc line ends with back
	if (!parse(content + "\n", m, why)) {
		return invalid;
	}
	return valid;
}

void set_write_fault_for_test(int err, int after_n_writes) {
	g_write_fault = err;
	g_write_fault_after = after_n_writes;
}

int write(const string& data_dir, const marker& m) {
	if (g_write_fault != 0) {
		if (g_write_fault_after <= 0) {
			log_err("LEFT_FENCE: write failed: %s (injected)", strerror(g_write_fault));
			return -1;
		}
		g_write_fault_after--;
	}
	return copy_fs::write_file_durable(data_dir, kFile, serialize(m));
}

int remove(const string& data_dir) {
	const string path = data_dir + "/" + kFile;
	if (::unlink(path.c_str()) != 0 && errno != ENOENT) {
		log_err("LEFT_FENCE: unlink [%s] failed: %s", path.c_str(), strerror(errno));
		return -1;
	}
	return copy_fs::fsync_dir(data_dir);
}

}	// namespace left_fence
}	// namespace flare
}	// namespace gree
