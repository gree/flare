/*
 * Flare
 * --------------
 * Copyright (C) 2008-2014 GREE, Inc.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 */
/**
 *	seed_wal_spool.cc
 *
 *	See seed_wal_spool.h and docs/design-concurrent-seed.md.
 */
#include "seed_wal_spool.h"

#include <dirent.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <memory>
#include <sstream>

#include <boost/lexical_cast.hpp>

#include <rocksdb/write_batch.h>

#include "connection_tcp.h"
#include "logger.h"
#include "op_repl_sync_wal.h"
#include "storage_rocksdb.h"
#include "util.h"

namespace gree {
namespace flare {
namespace seed_spool {

const char* const kReasonSeamGap = "seam_gap";
const char* const kReasonSeamOverlap = "seam_overlap";
const char* const kReasonCrc = "crc_mismatch";
const char* const kReasonBadBatch = "bad_batch";
const char* const kReasonSourceChanged = "source_changed";
const char* const kReasonEpochMismatch = "epoch_mismatch";
const char* const kReasonNoIdentity = "source_without_identity";
const char* const kReasonWireFault = "wire_fault";
const char* const kReasonWalLost = "seed_wal_lost";
const char* const kReasonLsnAhead = "lsn_ahead";
const char* const kReasonSeedUnknown = "seed_unknown";
const char* const kReasonSourceRetired = "source_retired";
const char* const kReasonSourceLost = "source_lost";
const char* const kReasonUnknownReply = "unknown_reply";
const char* const kReasonSpoolIo = "spool_io";
const char* const kReasonSpoolDiskSlow = "spool_disk_slow";
const char* const kReasonSpoolDirty = "spool_dirty";
const char* const kReasonCheckpointIdentity = "checkpoint_identity";
const char* const kReasonRamMeminfoUnreadable = "spool_ram_meminfo_unreadable";
const char* const kReasonRamCgroupUnreadable = "spool_ram_cgroup_unreadable";

const char* const seed_wal_spool::kSegmentSuffix = ".wal";

namespace {

const char* const kReasonSpoolCorrupt = "spool_corrupt";
const char* const kReasonApplyError = "apply_error";

int64_t mono_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

int64_t wall_us() {
	struct timeval tv;
	gettimeofday(&tv, NULL);
	return static_cast<int64_t>(tv.tv_sec) * 1000000 + tv.tv_usec;
}

vector<string> tokens(const string& line) {
	vector<string> out;
	std::istringstream in(line);
	string t;
	while (in >> t) {
		out.push_back(t);
	}
	return out;
}

template <typename T>
bool parse_number(const string& s, T& out) {
	if (s.empty() || s[0] == '-' || s[0] == '+') {
		return false;
	}
	try {
		out = boost::lexical_cast<T>(s);
	} catch (boost::bad_lexical_cast&) {
		return false;
	}
	return true;
}

bool read_line(shared_connection c, string& line) {
	char* p = NULL;
	if (c->readline(&p) < 0 || p == NULL) {
		return false;
	}
	line = p;
	delete[] p;
	while (!line.empty() && (line[line.size() - 1] == '\n' || line[line.size() - 1] == '\r')) {
		line.erase(line.size() - 1);
	}
	return true;
}

uint32_t crc_of(const string& data) {
	return util::crc32(0, reinterpret_cast<const uint8_t*>(data.data()), data.size());
}

// The sequence count of a raw WriteBatch; false when it is not one.
bool batch_count(const string& data, uint32_t& count) {
	if (data.size() < 12) {
		return false;
	}
	rocksdb::WriteBatch b(data);
	if (!storage_rocksdb::validate_batch_rep(b)) {
		return false;
	}
	count = b.Count();
	return count > 0;
}

// "<first>-<last>-<ms>.wal"
bool parse_segment_name(const string& name, uint64_t& first, uint64_t& last) {
	const size_t suf = strlen(seed_wal_spool::kSegmentSuffix);
	if (name.size() <= suf || name.compare(name.size() - suf, suf, seed_wal_spool::kSegmentSuffix) != 0) {
		return false;
	}
	const size_t d1 = name.find('-');
	if (d1 == string::npos) {
		return false;
	}
	const size_t d2 = name.find('-', d1 + 1);
	if (d2 == string::npos) {
		return false;
	}
	return parse_number(name.substr(0, d1), first) && parse_number(name.substr(d1 + 1, d2 - d1 - 1), last)
		&& first > 0 && last >= first;
}

bool fsync_dir(const string& dir) {
	int fd = open(dir.c_str(), O_RDONLY | O_DIRECTORY);
	if (fd < 0) {
		return false;
	}
	const bool ok = fsync(fd) == 0;
	close(fd);
	return ok;
}

uint64_t file_size(const string& path) {
	struct stat st;
	if (stat(path.c_str(), &st) != 0) {
		return 0;
	}
	return static_cast<uint64_t>(st.st_size);
}

}	// namespace

// {{{ wire tokens
string make_token() {
	unsigned char b[16];
	bool ok = false;
	int fd = open("/dev/urandom", O_RDONLY);
	if (fd >= 0) {
		ok = read(fd, b, sizeof(b)) == static_cast<ssize_t>(sizeof(b));
		close(fd);
	}
	if (!ok) {
		// no entropy source: the token only names an attach, it is not a credential, but keep it unique
		static unsigned long counter = 0;
		unsigned long long x = static_cast<unsigned long long>(wall_us()) ^ (static_cast<unsigned long long>(getpid()) << 40)
			^ (static_cast<unsigned long long>(__sync_add_and_fetch(&counter, 1)) << 20);
		for (size_t i = 0; i < sizeof(b); i++) {
			x = x * 6364136223846793005ULL + 1442695040888963407ULL;
			b[i] = static_cast<unsigned char>(x >> 33);
		}
	}
	static const char* const hex = "0123456789abcdef";
	string out;
	for (size_t i = 0; i < sizeof(b); i++) {
		out += hex[b[i] >> 4];
		out += hex[b[i] & 15];
	}
	return out;
}

string format_wal_request(uint64_t lsn, const string& master_id, const string& epoch,
		uint64_t max_batches, uint64_t max_bytes, const string& token) {
	std::ostringstream o;
	o << "repl_sync_wal " << lsn << " " << master_id << " " << (epoch.empty() ? string("-") : epoch) << " "
		<< max_batches << " " << max_bytes;
	if (!token.empty()) {
		o << " seed " << token;
	}
	o << "\r\n";
	return o.str();
}

string snapshot_offer_suffix(const string& token) {
	return " seed " + token;
}

int parse_snapshot_header(const string& line, snapshot_header& out) {
	vector<string> t = tokens(line);
	snapshot_header h;
	if (t.size() < 4 || t[0] != "SNAPSHOT" || !parse_number(t[1], h.cp_seq) || !parse_number(t[3], h.nfiles)) {
		return -1;
	}
	h.master_id = t[2];
	if (t.size() >= 7 && t[4] == "seed" && !t[5].empty() && parse_number(t[6], h.total_bytes)) {
		h.has_seed = true;
		h.token = t[5];
	}
	out = h;
	return 0;
}
// }}}

// {{{ capacity
uint64_t auto_cap_disk(uint64_t free_bytes, uint64_t total_files_bytes, uint64_t floor_bytes, uint64_t device_bytes) {
	const uint64_t need = total_files_bytes + floor_bytes;
	uint64_t cap = free_bytes > need ? free_bytes - need : 0;
	const uint64_t quarter = device_bytes / 4;
	if (device_bytes > 0 && quarter < cap) {
		cap = quarter;
	}
	const uint64_t kMax = 256ULL << 30;
	return cap < kMax ? cap : kMax;
}

uint64_t auto_cap_ram(uint64_t mem_available, uint64_t configured, uint64_t cgroup_room) {
	const uint64_t tenth = std::min(mem_available, cgroup_room) / 10;
	if (configured != 0 && configured < tenth) {
		return configured;
	}
	return tenth;
}

uint64_t spool_min_bytes(double wal_bytes_per_second, double estimated_transfer_s) {
	const uint64_t kFloor = 1ULL << 30;
	if (wal_bytes_per_second < 0) {
		wal_bytes_per_second = 0;
	}
	if (estimated_transfer_s < 0) {
		estimated_transfer_s = 0;
	}
	const double want = 2.0 * wal_bytes_per_second * (estimated_transfer_s + 600.0);
	if (want >= 1.8e19) {
		return ~0ULL;
	}
	const uint64_t w = static_cast<uint64_t>(want);
	return w > kFloor ? w : kFloor;
}

bool precheck_ok(uint64_t free_bytes, uint64_t total_files_bytes, uint64_t spool_min, uint64_t floor_bytes) {
	const uint64_t a = total_files_bytes + spool_min;
	if (a < total_files_bytes) {
		return false;
	}
	const uint64_t b = a + floor_bytes;
	if (b < a) {
		return false;
	}
	return free_bytes >= b;
}

uint64_t effective_cap(uint64_t cap, uint64_t used, uint64_t free_now, uint64_t reserve) {
	const uint64_t room = free_now > reserve ? free_now - reserve : 0;
	uint64_t lim = used + room;
	if (lim < used) {
		lim = ~0ULL;
	}
	uint64_t eff = (cap != 0 && cap < lim) ? cap : lim;
	return eff < used ? used : eff;
}

bool converged(uint64_t pending_bytes, double observed_bytes_per_second) {
	const double kMin = 4.0 * 1024 * 1024;
	double eps = 2.0 * (observed_bytes_per_second > 0 ? observed_bytes_per_second : 0);
	if (eps < kMin) {
		eps = kMin;
	}
	return static_cast<double>(pending_bytes) <= eps;
}

uint64_t parse_mem_available(const string& text) {
	std::istringstream in(text);
	string line;
	while (std::getline(in, line)) {
		if (line.compare(0, 13, "MemAvailable:") == 0) {
			vector<string> t = tokens(line.substr(13));
			uint64_t kb = 0;
			if (!t.empty() && parse_number(t[0], kb)) {
				return kb * 1024;
			}
			return 0;
		}
	}
	return 0;
}

namespace {

// The whole file, trailing whitespace removed; false when it cannot be opened or read.
bool read_small_file(const string& path, string& out) {
	FILE* f = fopen(path.c_str(), "r");
	if (f == NULL) {
		return false;
	}
	out.clear();
	char buf[4096];
	size_t n;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
		out.append(buf, n);
	}
	const bool bad = ferror(f) != 0;
	fclose(f);
	if (bad) {
		return false;
	}
	while (!out.empty() && isspace(static_cast<unsigned char>(out[out.size() - 1]))) {
		out.erase(out.size() - 1);
	}
	return true;
}

// A limit file: "max" -> unlimited (no_limit = true); a number; anything else (empty, junk) is unreadable.
// cgroup v1 writes "no limit" as a huge number (about 2^63): at or above 2^62 it is no limit either.
bool read_limit(const string& path, uint64_t& v, bool& no_limit) {
	string t;
	if (!read_small_file(path, t)) {
		return false;
	}
	no_limit = false;
	if (t == "max") {
		no_limit = true;
		return true;
	}
	if (!parse_number(t, v)) {
		return false;
	}
	if (v >= (1ULL << 62)) {
		no_limit = true;
	}
	return true;
}

bool read_usage(const string& path, uint64_t& v) {
	string t;
	return read_small_file(path, t) && parse_number(t, v);
}

string parent_of(const string& p) {
	const size_t i = p.rfind('/');
	return i == string::npos ? string() : p.substr(0, i);
}

// Walks from `leaf` up to `base` (the mount root of the hierarchy), taking the tightest room. `limit_name` and
// `usage_name` are the files of the version. The leaf must have a readable limit file (else the version is absent or the
// read fails); an ancestor below the root without one fails; the root itself may have none (the host's top cgroup).
cgroup_result walk_cgroup(const string& base, const string& rel, const char* limit_name, const char* usage_name, const char* ver) {
	cgroup_result r;
	string rel_path = rel;
	while (rel_path.size() > 1 && rel_path[rel_path.size() - 1] == '/') {
		rel_path.erase(rel_path.size() - 1);
	}
	if (rel_path == "/") {
		rel_path.clear();
	}
	bool first = true;
	for (;;) {
		const string dir = base + rel_path;
		uint64_t limit = 0;
		bool none = false;
		const string lf = dir + "/" + limit_name;
		if (!read_limit(lf, limit, none)) {
			if (!first && rel_path.empty() && access(lf.c_str(), F_OK) != 0 && errno == ENOENT) {
				break;		// the top cgroup of the host has no limit file: no bound there
			}
			r.ok = false;
			r.limited = false;
			r.room = 0;
			r.detail = lf;
			return r;
		}
		first = false;
		if (!none) {
			uint64_t cur = 0;
			const string uf = dir + "/" + usage_name;
			if (!read_usage(uf, cur)) {
				r.ok = false;
				r.limited = false;
				r.room = 0;
				r.detail = uf;
				return r;
			}
			const uint64_t margin = cgroup_margin(limit);
			const uint64_t used = cur + margin;
			const uint64_t room = (used >= cur && limit > used) ? limit - used : 0;
			if (!r.limited || room < r.room) {
				r.room = room;
				r.detail = string(ver) + " " + dir;
			}
			r.limited = true;
		}
		if (rel_path.empty()) {
			break;
		}
		rel_path = parent_of(rel_path);
	}
	r.ok = true;
	if (!r.limited) {
		r.room = ~0ULL;
		r.detail = string(ver) + " unbounded";
	}
	return r;
}

}	// namespace

uint64_t cgroup_margin(uint64_t limit_bytes) {
	const uint64_t kMin = 1ULL << 30;
	const uint64_t tenth = limit_bytes / 10;
	return tenth > kMin ? tenth : kMin;
}

cgroup_result cgroup_room(const string& proc_cgroup, const string& root) {
	cgroup_result r;
	string text;
	if (!read_small_file(proc_cgroup, text)) {
		r.room = 0;
		r.detail = proc_cgroup;
		return r;
	}
	string v2_path, v1_path;
	bool have_v2 = false, have_v1 = false;
	std::istringstream in(text);
	string line;
	while (std::getline(in, line)) {
		const size_t a = line.find(':');
		if (a == string::npos) {
			continue;
		}
		const size_t b = line.find(':', a + 1);
		if (b == string::npos) {
			continue;
		}
		const string controllers = line.substr(a + 1, b - a - 1);
		const string path = line.substr(b + 1);
		if (a == 1 && line[0] == '0' && controllers.empty()) {
			v2_path = path;
			have_v2 = true;
		} else {
			// v1: a comma separated list of controllers
			size_t i = 0;
			while (i <= controllers.size()) {
				size_t j = controllers.find(',', i);
				if (j == string::npos) {
					j = controllers.size();
				}
				const string c = controllers.substr(i, j - i);
				if (c == "memory" || c == "name=memory") {
					v1_path = path;
					have_v1 = true;
				}
				i = j + 1;
			}
		}
	}
	// v2 when its files are there; a v2 leaf that cannot be read is a failure (not a reason to look at v1)
	if (have_v2) {
		const string leaf = root + (v2_path == "/" ? string() : v2_path);
		if (access((leaf + "/memory.max").c_str(), F_OK) == 0 || access((leaf + "/memory.current").c_str(), F_OK) == 0
			|| !have_v1) {
			return walk_cgroup(root, v2_path, "memory.max", "memory.current", "v2");
		}
	}
	if (have_v1) {
		const string bases[2] = { root + "/memory", root };
		for (int i = 0; i < 2; i++) {
			const string leaf = bases[i] + (v1_path == "/" ? string() : v1_path);
			if (access((leaf + "/memory.limit_in_bytes").c_str(), F_OK) == 0) {
				return walk_cgroup(bases[i], v1_path, "memory.limit_in_bytes", "memory.usage_in_bytes", "v1");
			}
		}
		r.room = 0;
		r.detail = root + "/memory" + v1_path + "/memory.limit_in_bytes";
		return r;
	}
	r.room = 0;
	r.detail = proc_cgroup + " (no memory cgroup)";
	return r;
}

space_info probe_space(const string& path, const string& meminfo_path, const string& proc_cgroup, const string& cgroup_root) {
	space_info s;
	struct statvfs vfs;
	if (statvfs(path.c_str(), &vfs) != 0) {
		return s;
	}
	s.free_bytes = static_cast<uint64_t>(vfs.f_bavail) * vfs.f_frsize;
	s.device_bytes = static_cast<uint64_t>(vfs.f_blocks) * vfs.f_frsize;
	struct statfs fs;
	if (statfs(path.c_str(), &fs) == 0) {
		const unsigned long t = static_cast<unsigned long>(fs.f_type);
		s.ram_backed = (t == 0x01021994UL /* TMPFS_MAGIC */ || t == 0x858458f6UL /* RAMFS_MAGIC */);
	}
	// MemAvailable is informative for every medium; only a RAM-backed one depends on it
	string text;
	if (read_small_file(meminfo_path, text)) {
		s.mem_available = parse_mem_available(text);
	}
	if (s.ram_backed) {
		// The spool is memory, charged to the cgroup of the writer: the room is the smallest of the tmpfs free space,
		// what the host can still give and what the cgroup has left. Whatever cannot be read is room 0 (never grow).
		s.device_bytes = 0;
		if (s.mem_available == 0) {
			s.unreadable = kReasonRamMeminfoUnreadable;
			s.detail = meminfo_path;
		}
		const cgroup_result g = cgroup_room(proc_cgroup, cgroup_root);
		if (!g.ok) {
			if (s.unreadable.empty()) {
				s.unreadable = kReasonRamCgroupUnreadable;
				s.detail = g.detail;
			}
		} else {
			s.cgroup_limited = g.limited;
			s.cgroup_room = g.room;
		}
		if (!s.unreadable.empty()) {
			s.free_bytes = 0;
		} else {
			if (s.mem_available < s.free_bytes) {
				s.free_bytes = s.mem_available;
			}
			if (s.cgroup_limited && s.cgroup_room < s.free_bytes) {
				s.free_bytes = s.cgroup_room;
			}
		}
	}
	s.ok = true;
	return s;
}

bool precheck_ok(const space_info& s, uint64_t total_files_bytes, uint64_t spool_min, uint64_t floor_bytes, string* why) {
	if (!s.ok) {
		if (why != NULL) {
			*why = "space_unreadable";
		}
		return false;
	}
	if (s.ram_backed && !s.unreadable.empty()) {
		if (why != NULL) {
			*why = s.unreadable;
		}
		return false;
	}
	return precheck_ok(s.free_bytes, total_files_bytes, spool_min, floor_bytes);
}
// }}}

// {{{ one reply in spool mode
slice read_slice(shared_connection c, wal_archive::identity& id, uint64_t position) {
	slice out;
	out.st = slice::transport;
	bool saw_epoch = false;
	uint64_t next = position + 1;		// the sequence the next record must start at
	vector<wal_archive::record> got;
	uint64_t got_bytes = 0;
	// the incarnation is pinned from the first slice; until then it is whatever this reply names
	const bool pin_incarnation = id.incarnation.empty();
	string seen_incarnation;
	string line;
	int blank = 0;
	auto abort_with = [&](const char* reason) -> slice {
		out.st = slice::abort_attempt;
		out.reason = reason;
		out.records.clear();
		return out;
	};
	auto transport_with = [&](const char* reason) -> slice {
		out.st = slice::transport;
		out.reason = reason;
		out.records.clear();
		return out;
	};
	for (;;) {
		if (!read_line(c, line)) {
			return transport_with("connection_lost");
		}
		if (line == "END") {
			if (!saw_epoch) {
				return abort_with(kReasonWireFault);
			}
			if (pin_incarnation) {
				id.incarnation = seen_incarnation;
			}
			out.st = slice::ok;
			out.records.swap(got);
			out.bytes = got_bytes;
			return out;
		}
		if (line.compare(0, 12, "SERVER_ERROR") == 0) {
			vector<string> t = tokens(line.substr(12));
			const string r = t.empty() ? string("") : t[0];
			if (r == "lsn_purged") {
				return abort_with(kReasonWalLost);
			}
			if (r == "lsn_ahead") {
				return abort_with(kReasonLsnAhead);
			}
			if (r == "epoch_mismatch") {
				return abort_with(kReasonEpochMismatch);
			}
			if (r == "master_id_mismatch" || r == "identity_changed") {
				return abort_with(kReasonSourceChanged);
			}
			if (r == "seed_unknown") {
				return abort_with(kReasonSeedUnknown);
			}
			return abort_with(kReasonUnknownReply);
		}
		vector<string> t = tokens(line);
		if (t.empty()) {
			if (++blank > 16) {
				return abort_with(kReasonWireFault);		// a source that sends nothing but blank lines
			}
			continue;
		}
		if (t[0] == "EPOCH") {
			if (saw_epoch) {
				return abort_with(kReasonWireFault);
			}
			if (t.size() < 5) {
				return abort_with(kReasonNoIdentity);
			}
			uint64_t latest = 0;
			if (!parse_number(t[2], latest)) {
				return abort_with(kReasonWireFault);
			}
			if (t[1] != id.epoch) {
				return abort_with(kReasonEpochMismatch);
			}
			if ((!pin_incarnation && t[3] != id.incarnation) || t[4] != id.master_id) {
				return abort_with(kReasonSourceChanged);
			}
			if (latest < position) {
				// the source is behind what the checkpoint holds: it lost data or was rolled back
				return abort_with(kReasonLsnAhead);
			}
			seen_incarnation = t[3];
			out.latest = latest;
			saw_epoch = true;
			continue;
		}
		if (t[0] == "MORE") {
			out.more = true;
			continue;
		}
		if (t[0] == "TAIL_END") {
			return abort_with(kReasonSourceRetired);
		}
		if (t[0] != "LSN") {
			return abort_with(kReasonWireFault);
		}
		uint64_t lsn = 0;
		if (t.size() < 2 || !parse_number(t[1], lsn)) {
			return abort_with(kReasonWireFault);
		}
		if (!saw_epoch) {
			return abort_with(kReasonWireFault);
		}
		if (!read_line(c, line)) {
			return transport_with("connection_lost");
		}
		vector<string> b = tokens(line);
		size_t size = 0;
		uint32_t want_crc = 0;
		if (b.size() < 3 || b[0] != "BATCH" || !parse_number(b[1], size) || !parse_number(b[2], want_crc)
				|| size < op_repl_sync_wal::kMinWireBatchBytes || size > op_repl_sync_wal::kMaxWireBatchBytes) {
			return abort_with(kReasonWireFault);
		}
		char* data = NULL;
		if (c->readsize(static_cast<int>(size), &data) < 0 || data == NULL) {
			if (data) delete[] data;
			return transport_with("connection_lost");
		}
		wal_archive::record r;
		r.data.assign(data, size);
		delete[] data;
		if (!read_line(c, line)) {
			return transport_with("connection_lost");
		}
		if (crc_of(r.data) != want_crc) {
			return abort_with(kReasonCrc);
		}
		if (!batch_count(r.data, r.count)) {
			return abort_with(kReasonBadBatch);
		}
		r.lsn = lsn;
		r.time_us = wall_us();
		if (r.lsn != next) {
			// S1/S2. A batch the source should have skipped (it ends at or before the position) or that straddles it
			// is an overlap; one that starts after the position is a hole.
			return abort_with(r.lsn > next ? kReasonSeamGap : kReasonSeamOverlap);
		}
		next = r.last_lsn() + 1;
		got_bytes += r.data.size();
		got.push_back(r);
	}
}
// }}}

// {{{ the spool
struct seed_wal_spool::impl {
	config				cfg;
	connection_factory	factory;
	pthread_mutex_t		mu;
	pthread_cond_t		cv;
	pthread_t			thread;
	bool				started;
	bool				stop_req;
	bool				done;			// the reader thread has exited
	bool				failed;
	string				reason;
	wal_archive::identity	id;
	shared_connection	conn;			// guarded by mu; used and closed by the reader alone
	std::shared_ptr<socket_kick>	kick;	// guarded by mu, set and dropped with conn: what stop() wakes the reader with (none if borrowed)
	// spool state, guarded by mu
	uint64_t			head;
	uint64_t			durable_head;
	uint64_t			spool_bytes;
	vector<wal_archive::record>	group;
	uint64_t			group_bytes;
	int64_t				group_first_ms;
	uint64_t			wal_bytes;
	uint64_t			records;
	uint64_t			segments_written;
	uint64_t			slices;
	uint64_t			probes;
	uint64_t			paused_ms;
	bool				paused;
	string				pause_reason;
	bool				caught_up;
	bool				serve_ended = false;	// the source's serve ended under the attached reader (seed_unknown after a slice)
	int64_t				first_slice_ms;
	uint64_t			cap_in_force;
	uint64_t			last_lag_ms;

	impl(const config& c, connection_factory f): cfg(c), factory(f), started(false), stop_req(false), done(false),
		failed(false), id(c.id), head(c.cp_seq), durable_head(c.cp_seq), spool_bytes(0), group_bytes(0),
		group_first_ms(0), wal_bytes(0), records(0), segments_written(0), slices(0), probes(0), paused_ms(0),
		paused(false), caught_up(false), first_slice_ms(0), cap_in_force(0), last_lag_ms(0) {
		pthread_mutex_init(&this->mu, NULL);
		pthread_condattr_t a;
		pthread_condattr_init(&a);
		pthread_condattr_setclock(&a, CLOCK_MONOTONIC);
		pthread_cond_init(&this->cv, &a);
		pthread_condattr_destroy(&a);
	}
	~impl() {
		pthread_cond_destroy(&this->cv);
		pthread_mutex_destroy(&this->mu);
	}

	// the reader's own connection is closed; a borrowed one (the control connection of a dial) is only let go
	void drop_conn_locked() {
		if (this->conn && !this->cfg.borrowed) {
			this->conn->close();
		}
		this->conn.reset();
		this->kick.reset();		// the duplicate closes here, or when the stop() that holds it returns
	}
	bool unattached_locked() const {
		return this->failed && this->reason == kReasonSeedUnknown && this->slices == 0 && !this->cfg.token.empty();
	}
	void fail_locked(const string& r) {
		if (!this->failed) {
			this->failed = true;
			this->reason = r;
			if (this->unattached_locked()) {
				log_notice("seed spool: the source's serve ended before the reader attached (%s): the reader stops", r.c_str());
			} else {
				log_warning("seed spool: attempt fails: %s (head %llu, durable %llu)", r.c_str(),
					(unsigned long long)this->head, (unsigned long long)this->durable_head);
			}
		}
		pthread_cond_broadcast(&this->cv);
	}
	void fail(const string& r) {
		pthread_mutex_lock(&this->mu);
		this->fail_locked(r);
		pthread_mutex_unlock(&this->mu);
	}
	// The master's serve ends (and with it the token's registry entry) as soon as its last snapshot byte is sent, while this
	// reader goes on: through the receiver's verification, the commit and the replay. A refusal `seed_unknown` after the reader
	// was attached (a slice was served) is that end, not a fault: the attach pin was released at the first slice, so the token
	// only labelled the reader. The reader switches to plain requests (no token) from its current position and goes on until
	// the owner stops it; the identity it pinned (epoch, master_id, incarnation) stays required and lsn_purged etc. still fail
	// closed. Before the first slice it fails closed (the attach never happened, so nothing guarantees the WAL from cp_seq),
	// and a seed_unknown to a request that already carried no token is a fault.
	// true = the reader goes on (the caller retries the same position). The mutex is held by the caller.
	bool serve_over_locked(const string& r) {
		if (r != kReasonSeedUnknown || this->slices == 0 || this->serve_ended) {
			return false;
		}
		this->serve_ended = true;
		log_notice("seed spool: the source's serve has ended (the token is no longer known): the reader continues with plain requests from %llu",
			(unsigned long long)this->head);
		return true;
	}
	// waits up to ms (woken early by stop or a replay freeing space); the mutex is held by the caller
	void wait_locked(int64_t ms) {
		if (ms <= 0) {
			return;
		}
		struct timespec ts;
		clock_gettime(CLOCK_MONOTONIC, &ts);
		ts.tv_sec += ms / 1000;
		ts.tv_nsec += (ms % 1000) * 1000000L;
		if (ts.tv_nsec >= 1000000000L) {
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
		pthread_cond_timedwait(&this->cv, &this->mu, &ts);
	}
	bool stopping() {
		pthread_mutex_lock(&this->mu);
		const bool s = this->stop_req || this->failed;
		pthread_mutex_unlock(&this->mu);
		return s;
	}

	int prepare(string& err);
	int scan_existing(string& err);
	// writes the in-memory group as one segment; the mutex is NOT held by the caller. false = failed (fail() is called).
	bool flush_group();
	void run();
	// one request on the current connection; returns the slice
	slice exchange(uint64_t from, uint64_t max_batches, uint64_t max_bytes);
	static void* entry(void* p) {
		static_cast<impl*>(p)->run();
		return NULL;
	}
};

int seed_wal_spool::impl::scan_existing(string& err) {
	vector<string> names;
	if (list_segments(this->cfg.dir, names) < 0) {
		err = "cannot list the spool";
		return -1;
	}
	uint64_t prev_last = 0;
	for (size_t i = 0; i < names.size(); i++) {
		uint64_t first = 0, last = 0;
		parse_segment_name(names[i], first, last);
		if (i > 0 && first != prev_last + 1) {
			err = "the spool has a hole before " + names[i];
			return -1;
		}
		wal_archive::identity sid;
		wal_archive::segment_reader rd;
		string e;
		if (rd.open(this->cfg.dir + "/" + names[i], sid, e) < 0) {
			err = names[i] + ": " + e;
			return -1;
		}
		rd.close();
		if (sid.epoch != this->id.epoch || sid.master_id != this->id.master_id
				|| (!this->id.incarnation.empty() && sid.incarnation != this->id.incarnation)) {
			err = names[i] + " is of another identity";
			return -1;
		}
		if (this->id.incarnation.empty()) {
			this->id.incarnation = sid.incarnation;
		}
		this->spool_bytes += file_size(this->cfg.dir + "/" + names[i]);
		prev_last = last;
	}
	uint64_t pos = this->cfg.resume_from > 0 ? this->cfg.resume_from : this->cfg.cp_seq;
	if (!names.empty()) {
		uint64_t first = 0, last = 0;
		parse_segment_name(names.front(), first, last);
		if (first > pos + 1) {
			err = "the spool starts after the copy's position";
			return -1;
		}
		parse_segment_name(names.back(), first, last);
		if (last > pos) {
			pos = last;
		}
		this->durable_head = pos;
	} else {
		this->durable_head = pos;
	}
	this->head = pos;
	return 0;
}

int seed_wal_spool::impl::prepare(string& err) {
	struct stat st;
	if (stat(this->cfg.dir.c_str(), &st) != 0) {
		if (mkdir(this->cfg.dir.c_str(), 0700) != 0 && errno != EEXIST) {
			err = string("mkdir ") + this->cfg.dir + ": " + strerror(errno);
			return -1;
		}
	} else if (!S_ISDIR(st.st_mode)) {
		err = this->cfg.dir + " is not a directory";
		return -1;
	}
	if (this->cfg.resume) {
		return this->scan_existing(err);
	}
	// A fresh attempt: nothing of an older attempt may be matched against this cp_seq. Only files that are this library's
	// own (segments and their .tmp) are removed; anything else means the directory is not ours.
	DIR* d = opendir(this->cfg.dir.c_str());
	if (d == NULL) {
		err = string("opendir ") + this->cfg.dir + ": " + strerror(errno);
		return -1;
	}
	vector<string> mine;
	bool dirty = false;
	struct dirent* e;
	while ((e = readdir(d)) != NULL) {
		const string n = e->d_name;
		if (n == "." || n == "..") {
			continue;
		}
		uint64_t a = 0, b = 0;
		const bool tmp = n.size() > 4 && n.compare(n.size() - 4, 4, ".tmp") == 0 && parse_segment_name(n.substr(0, n.size() - 4), a, b);
		if (tmp || parse_segment_name(n, a, b)) {
			mine.push_back(n);
		} else {
			dirty = true;
		}
	}
	closedir(d);
	if (dirty) {
		err = kReasonSpoolDirty;
		return -1;
	}
	for (size_t i = 0; i < mine.size(); i++) {
		unlink((this->cfg.dir + "/" + mine[i]).c_str());
	}
	if (!mine.empty()) {
		fsync_dir(this->cfg.dir);
	}
	this->head = this->cfg.cp_seq;
	this->durable_head = this->cfg.cp_seq;
	return 0;
}

bool seed_wal_spool::impl::flush_group() {
	pthread_mutex_lock(&this->mu);
	if (this->group.empty()) {
		pthread_mutex_unlock(&this->mu);
		return true;
	}
	vector<wal_archive::record> g;
	g.swap(this->group);
	const uint64_t gbytes = this->group_bytes;
	const int64_t first_ms = this->group_first_ms;
	wal_archive::identity id = this->id;
	pthread_mutex_unlock(&this->mu);

	if (this->cfg.before_flush) {
		this->cfg.before_flush();
	}
	string path, err;
	const int rc = wal_archive::write_segment(this->cfg.dir, id, g, wall_us() / 1000, path, err);
	const int64_t lag = mono_ms() - first_ms;

	pthread_mutex_lock(&this->mu);
	if (rc < 0) {
		// the group is lost with the attempt (it ends here); nothing was renamed
		this->group_bytes = 0;
		this->fail_locked(string(kReasonSpoolIo) + ": " + err);
		pthread_mutex_unlock(&this->mu);
		return false;
	}
	this->durable_head = g.back().last_lsn();
	this->spool_bytes += file_size(path);
	this->group_bytes -= gbytes;
	this->segments_written++;
	this->last_lag_ms = lag > 0 ? static_cast<uint64_t>(lag) : 0;
	if (this->cfg.max_lag_ms > 0 && lag > this->cfg.max_lag_ms) {
		// the segment is durable, but the disk cannot keep up with the WAL: no amount of waiting helps
		this->fail_locked(kReasonSpoolDiskSlow);
		pthread_mutex_unlock(&this->mu);
		return false;
	}
	pthread_mutex_unlock(&this->mu);
	return true;
}

slice seed_wal_spool::impl::exchange(uint64_t from, uint64_t max_batches, uint64_t max_bytes) {
	slice s;
	s.st = slice::transport;
	s.reason = "peer_unreachable";
	shared_connection c;
	pthread_mutex_lock(&this->mu);
	c = this->conn;
	pthread_mutex_unlock(&this->mu);
	if (!c) {
		c = this->factory();
		if (!c || (!this->cfg.borrowed && c->open() < 0)) {
			return s;
		}
		// The duplicate stop() shuts down is taken HERE, by the reader, before the connection is published and before its
		// first I/O: the connection closes its own socket on an I/O error, outside mu, so a number looked up later may
		// already be another socket's. No duplicate (out of descriptors): the connection is not used, since a read on it
		// could not be woken and stop() would wait out the read timeout. It counts as a failed open: the reader reconnects,
		// and ends as source_lost when the retries run out.
		std::shared_ptr<socket_kick> k;
		if (!this->cfg.borrowed && dynamic_cast<const connection_tcp*>(c.get()) != NULL) {
			k.reset(new socket_kick(c));
			if (!k->valid()) {
				c->close();
				s.reason = "socket_kick_unavailable";
				return s;
			}
		}
		pthread_mutex_lock(&this->mu);
		if (this->stop_req) {
			// stop() looked for a kick before this one existed
			pthread_mutex_unlock(&this->mu);
			if (!this->cfg.borrowed) {
				c->close();
			}
			s.reason = "stopped";
			return s;
		}
		this->conn = c;
		this->kick = k;
		pthread_mutex_unlock(&this->mu);
	}
	wal_archive::identity id;
	pthread_mutex_lock(&this->mu);
	id = this->id;
	pthread_mutex_unlock(&this->mu);
	pthread_mutex_lock(&this->mu);
	const string tok = this->serve_ended ? string() : this->cfg.token;
	pthread_mutex_unlock(&this->mu);
	const string req = format_wal_request(from, id.master_id, id.epoch, max_batches, max_bytes, tok);
	// a borrowed connection (the dial control connection) carries one request/response at a time, shared with the
	// caller's own requests: the caller's lock spans the write and the whole reply
	if (this->cfg.exchange_lock) {
		this->cfg.exchange_lock();
	}
	if (c->write(req.data(), static_cast<int>(req.size())) < 0) {
		if (this->cfg.exchange_unlock) {
			this->cfg.exchange_unlock();
		}
		s.reason = "write_failed";
		return s;
	}
	s = read_slice(c, id, from);
	if (this->cfg.exchange_unlock) {
		this->cfg.exchange_unlock();
	}
	if (s.st == slice::ok) {
		pthread_mutex_lock(&this->mu);
		if (this->id.incarnation.empty()) {
			this->id.incarnation = id.incarnation;
		}
		pthread_mutex_unlock(&this->mu);
	}
	return s;
}

void seed_wal_spool::impl::run() {
	int retries = 0;
	int64_t last_probe_ms = mono_ms();
	int64_t last_recheck_ms = 0;
	space_info space;
	// What the medium had at the last measurement and what the spool held then: between two measurements the free space
	// is that minus what the spool has taken since (and plus what the replay has given back), so a fast reader cannot
	// outrun a stale reading by a whole recheck interval.
	uint64_t base_free = 0, base_used = 0;
	bool rebase = false;
	int64_t pause_began_ms = 0;
	for (;;) {
		if (this->stopping()) {
			break;
		}
		const int64_t now = mono_ms();
		// 1. a due group becomes a segment
		pthread_mutex_lock(&this->mu);
		const bool due = !this->group.empty()
			&& (this->group_bytes >= this->cfg.group_bytes || now - this->group_first_ms >= this->cfg.group_ms);
		const bool lagging = !this->group.empty() && this->cfg.max_lag_ms > 0 && now - this->group_first_ms > this->cfg.max_lag_ms;
		pthread_mutex_unlock(&this->mu);
		if (lagging) {
			this->fail(kReasonSpoolDiskSlow);
			break;
		}
		if (due && !this->flush_group()) {
			break;
		}

		// 2. room: the static cap, lowered to what the medium has left (measured again every recheck_ms)
		if (last_recheck_ms == 0 || now - last_recheck_ms >= this->cfg.recheck_ms) {
			space = this->cfg.space ? this->cfg.space() : probe_space(this->cfg.dir, this->cfg.meminfo_path,
				this->cfg.proc_cgroup, this->cfg.cgroup_root);
			last_recheck_ms = now;
			rebase = true;
		}
		const uint64_t reserve = this->cfg.reserve ? this->cfg.reserve() : 0;
		pthread_mutex_lock(&this->mu);
		const uint64_t used = this->spool_bytes + this->group_bytes;
		if (rebase) {
			base_free = space.free_bytes;
			base_used = used;
			rebase = false;
		}
		uint64_t free_est = base_free;
		if (used >= base_used) {
			free_est = base_free > used - base_used ? base_free - (used - base_used) : 0;
		} else {
			free_est = base_free + (base_used - used);
		}
		// a RAM medium whose room cannot be read has room 0 (pause), whatever the last estimate was
		const bool ram_blind = space.ok && space.ram_backed && !space.unreadable.empty();
		if (ram_blind) {
			free_est = 0;
		}
		// an unreadable medium is not a license to fill it: keep the static cap only
		uint64_t eff = space.ok ? effective_cap(this->cfg.cap_bytes, used, free_est, reserve)
			: (this->cfg.cap_bytes != 0 ? std::max(this->cfg.cap_bytes, used) : ~0ULL);
		this->cap_in_force = eff;
		const bool full = used >= eff;
		const uint64_t room = full ? 0 : eff - used;
		uint64_t from = this->head;
		pthread_mutex_unlock(&this->mu);

		if (full) {
			// PAUSE, never drop. What is in memory is made durable first, so the durable head is the head.
			if (!this->flush_group()) {
				break;
			}
			pthread_mutex_lock(&this->mu);
			if (!this->paused) {
				this->paused = true;
				pause_began_ms = now;
				log_notice("seed spool: full (%llu bytes of %llu): the reader pauses at %llu",
					(unsigned long long)used, (unsigned long long)eff, (unsigned long long)this->head);
			}
			if (ram_blind) {
				if (this->pause_reason != space.unreadable) {
					log_notice("seed spool: the memory room cannot be read (%s: %s): room 0, the reader stays paused",
						space.unreadable.c_str(), space.detail.c_str());
				}
				this->pause_reason = space.unreadable;
			} else {
				this->pause_reason.clear();
			}
			const int64_t before = mono_ms();
			this->wait_locked(std::min<int64_t>(this->cfg.poll_ms, 1000));
			this->paused_ms += static_cast<uint64_t>(mono_ms() - before);
			from = this->head;
			pthread_mutex_unlock(&this->mu);
			if (mono_ms() - last_probe_ms >= this->cfg.probe_ms) {
				last_probe_ms = mono_ms();
				if (this->cfg.keepalive) {
					this->cfg.keepalive();
				}
				// the purge probe: one batch at the position, answer thrown away (never kept, never counted as WAL)
				slice p = this->exchange(from, 1, 1);
				pthread_mutex_lock(&this->mu);
				this->probes++;
				if (p.st == slice::abort_attempt && !this->serve_over_locked(p.reason)) {
					this->fail_locked(p.reason);
				}
				pthread_mutex_unlock(&this->mu);
				if (p.st == slice::transport) {
					pthread_mutex_lock(&this->mu);
					if (this->conn) {
						this->drop_conn_locked();
					}
					pthread_mutex_unlock(&this->mu);
				}
			}
			continue;
		}
		pthread_mutex_lock(&this->mu);
		if (this->paused) {
			this->paused = false;
			this->pause_reason.clear();
			log_notice("seed spool: the reader resumes at %llu after %lld ms", (unsigned long long)this->head,
				(long long)(mono_ms() - pause_began_ms));
		}
		pthread_mutex_unlock(&this->mu);

		// 3. ask
		const int64_t asked_ms = mono_ms();
		const uint64_t want = std::min<uint64_t>(this->cfg.slice_bytes != 0 ? this->cfg.slice_bytes : ~0ULL, std::max<uint64_t>(room, 1));
		slice s = this->exchange(from, this->cfg.slice_batches, want);
		if (s.st == slice::abort_attempt) {
			pthread_mutex_lock(&this->mu);
			if (this->serve_over_locked(s.reason)) {
				pthread_mutex_unlock(&this->mu);
				continue;		// the same position, now without the token
			}
			this->fail_locked(s.reason);
			pthread_mutex_unlock(&this->mu);
			break;
		}
		if (s.st == slice::transport) {
			pthread_mutex_lock(&this->mu);
			if (this->conn) {
				this->drop_conn_locked();
			}
			const bool over = ++retries > this->cfg.transport_retries;
			if (over) {
				this->fail_locked(string(kReasonSourceLost) + ": " + s.reason);
				pthread_mutex_unlock(&this->mu);
				break;
			}
			this->wait_locked(this->cfg.retry_ms);
			pthread_mutex_unlock(&this->mu);
			continue;
		}
		retries = 0;
		pthread_mutex_lock(&this->mu);
		if (this->first_slice_ms == 0) {
			this->first_slice_ms = asked_ms;
		}
		this->slices++;
		this->caught_up = !s.more;
		for (size_t i = 0; i < s.records.size(); i++) {
			if (this->group.empty()) {
				this->group_first_ms = mono_ms();
			}
			this->group_bytes += s.records[i].data.size();
			this->wal_bytes += s.records[i].data.size();
			this->records++;
			this->head = s.records[i].last_lsn();
			this->group.push_back(s.records[i]);
		}
		pthread_mutex_unlock(&this->mu);

		// 4. pace: the ceiling of seed-wal-reader-max-bps, and the poll when the source has nothing more
		int64_t sleep_ms = 0;
		if (this->cfg.max_bps > 0 && s.bytes > 0) {
			const int64_t need_ms = static_cast<int64_t>(s.bytes * 1000ULL / this->cfg.max_bps);
			const int64_t took = mono_ms() - asked_ms;
			if (need_ms > took) {
				sleep_ms = need_ms - took;
			}
		}
		if (!s.more && sleep_ms < this->cfg.poll_ms) {
			sleep_ms = this->cfg.poll_ms;
		}
		if (sleep_ms > 0) {
			pthread_mutex_lock(&this->mu);
			if (!this->stop_req && !this->failed) {
				this->wait_locked(sleep_ms);
			}
			pthread_mutex_unlock(&this->mu);
			if (!s.more && this->cfg.keepalive && mono_ms() - last_probe_ms >= this->cfg.probe_ms) {
				last_probe_ms = mono_ms();
				this->cfg.keepalive();
			}
		}
	}
	// a stop (not a failure) writes what is whole in memory, so the durable head is what was received
	pthread_mutex_lock(&this->mu);
	const bool ok = !this->failed;
	if (this->conn) {
		this->drop_conn_locked();
	}
	pthread_mutex_unlock(&this->mu);
	if (ok) {
		this->flush_group();
	}
	pthread_mutex_lock(&this->mu);
	this->done = true;
	this->paused = false;
	pthread_cond_broadcast(&this->cv);
	pthread_mutex_unlock(&this->mu);
}

seed_wal_spool::seed_wal_spool(const config& cfg, connection_factory factory): _p(new impl(cfg, factory)) {
}

seed_wal_spool::~seed_wal_spool() {
	this->stop();
	delete this->_p;
}

int seed_wal_spool::list_segments(const string& dir, vector<string>& names) {
	names.clear();
	DIR* d = opendir(dir.c_str());
	if (d == NULL) {
		return -1;
	}
	struct dirent* e;
	while ((e = readdir(d)) != NULL) {
		uint64_t a = 0, b = 0;
		const string n = e->d_name;
		if (parse_segment_name(n, a, b)) {
			names.push_back(n);
		}
	}
	closedir(d);
	std::sort(names.begin(), names.end());
	return 0;
}

int seed_wal_spool::start() {
	impl* p = this->_p;
	if (p->started) {
		return 0;
	}
	if (p->cfg.dir.empty() || p->cfg.id.epoch.empty() || p->cfg.id.master_id.empty() || p->cfg.cp_seq == 0) {
		p->fail("usage: dir, epoch, master_id and cp_seq are required");
		return -1;
	}
	string err;
	if (p->prepare(err) < 0) {
		p->fail(err);
		return -1;
	}
	if (pthread_create(&p->thread, NULL, &impl::entry, p) != 0) {
		p->fail("cannot start the reader thread");
		return -1;
	}
	p->started = true;
	return 0;
}

void seed_wal_spool::stop() {
	impl* p = this->_p;
	if (!p->started) {
		return;
	}
	// A read blocked on the source ends now, by a shutdown of the duplicate the reader took when it opened its connection:
	// the reader alone keeps its connection, its buffers and its close, and this thread never looks at the connection or
	// its socket number (the connection closes that itself on an I/O error, and the number is then free for any socket).
	// The reference taken here keeps the duplicate open while it is fired, whatever the reader drops meanwhile.
	std::shared_ptr<socket_kick> kick;
	pthread_mutex_lock(&p->mu);
	p->stop_req = true;
	kick = p->kick;
	pthread_cond_broadcast(&p->cv);
	pthread_mutex_unlock(&p->mu);
	if (kick) {
		kick->fire();
	}
	pthread_join(p->thread, NULL);
	p->started = false;
}

void seed_wal_spool::cleanup() {
	this->stop();
	impl* p = this->_p;
	vector<string> names;
	DIR* d = opendir(p->cfg.dir.c_str());
	if (d != NULL) {
		struct dirent* e;
		while ((e = readdir(d)) != NULL) {
			const string n = e->d_name;
			if (n != "." && n != "..") {
				names.push_back(n);
			}
		}
		closedir(d);
	}
	// only what the spool wrote: segments and their .tmp
	for (size_t i = 0; i < names.size(); i++) {
		uint64_t a = 0, b = 0;
		const bool tmp = names[i].size() > 4 && names[i].compare(names[i].size() - 4, 4, ".tmp") == 0
			&& parse_segment_name(names[i].substr(0, names[i].size() - 4), a, b);
		if (tmp || parse_segment_name(names[i], a, b)) {
			unlink((p->cfg.dir + "/" + names[i]).c_str());
		}
	}
	rmdir(p->cfg.dir.c_str());
	pthread_mutex_lock(&p->mu);
	p->spool_bytes = 0;
	p->group.clear();
	p->group_bytes = 0;
	pthread_mutex_unlock(&p->mu);
}

bool seed_wal_spool::failed() const {
	pthread_mutex_lock(&this->_p->mu);
	const bool f = this->_p->failed;
	pthread_mutex_unlock(&this->_p->mu);
	return f;
}

bool seed_wal_spool::ended_unattached() const {
	pthread_mutex_lock(&this->_p->mu);
	const bool u = this->_p->unattached_locked();
	pthread_mutex_unlock(&this->_p->mu);
	return u;
}

bool reader_ends_transfer(const seed_wal_spool& sp) {
	// a failure is final and no slice follows it, so the two questions agree
	return sp.failed() && !sp.ended_unattached();
}

string seed_wal_spool::reason() const {
	pthread_mutex_lock(&this->_p->mu);
	const string r = this->_p->reason;
	pthread_mutex_unlock(&this->_p->mu);
	return r;
}

bool seed_wal_spool::running() const {
	pthread_mutex_lock(&this->_p->mu);
	const bool r = this->_p->started && !this->_p->done;
	pthread_mutex_unlock(&this->_p->mu);
	return r;
}

spool_stats seed_wal_spool::snapshot() const {
	impl* p = this->_p;
	spool_stats s;
	pthread_mutex_lock(&p->mu);
	s.head = p->head;
	s.durable_head = p->durable_head;
	s.spool_bytes = p->spool_bytes;
	s.mem_bytes = p->group_bytes;
	s.wal_bytes = p->wal_bytes;
	s.records = p->records;
	s.segments_written = p->segments_written;
	s.slices = p->slices;
	s.probes = p->probes;
	s.paused_ms = p->paused_ms;
	s.paused = p->paused;
	s.pause_reason = p->pause_reason;
	s.caught_up = p->caught_up;
	s.cap_in_force = p->cap_in_force;
	s.last_lag_ms = p->last_lag_ms;
	if (p->first_slice_ms != 0) {
		const double el = (mono_ms() - p->first_slice_ms) / 1000.0;
		s.wal_bytes_per_second = el > 0 ? p->wal_bytes / el : 0;
	}
	pthread_mutex_unlock(&p->mu);
	return s;
}

wal_archive::identity seed_wal_spool::identity() const {
	pthread_mutex_lock(&this->_p->mu);
	wal_archive::identity i = this->_p->id;
	pthread_mutex_unlock(&this->_p->mu);
	return i;
}

bool seed_wal_spool::checkpoint_matches(const string& staged_epoch, const string& staged_master_id) const {
	const wal_archive::identity i = this->identity();
	return !staged_epoch.empty() && !staged_master_id.empty() && staged_epoch == i.epoch && staged_master_id == i.master_id;
}

bool seed_wal_spool::converged_at(uint64_t cursor) const {
	const spool_stats s = this->snapshot();
	if (!s.caught_up) {
		return false;
	}
	if (cursor >= s.head) {
		return true;
	}
	return converged(s.spool_bytes + s.mem_bytes, s.wal_bytes_per_second);
}

replay_result seed_wal_spool::replay_round(storage_rocksdb* stg, const string& incarnation, uint64_t follow_generation) {
	impl* p = this->_p;
	replay_result res;
	res.cursor = stg->get_repl_last_lsn();
	wal_archive::identity id = this->identity();
	// Only segments the reader has accounted for: it adds a segment to spool_bytes and moves the durable head under one
	// lock, after the rename, so a segment above the durable head may not be counted yet and must not be deleted yet.
	pthread_mutex_lock(&p->mu);
	const uint64_t accounted_to = p->durable_head;
	pthread_mutex_unlock(&p->mu);
	vector<string> names;
	if (list_segments(p->cfg.dir, names) < 0) {
		res.st = replay_result::failed;
		res.reason = string(kReasonSpoolIo) + ": cannot list the spool";
		return res;
	}
	auto drop = [&](const string& name) {
		const string path = p->cfg.dir + "/" + name;
		const uint64_t sz = file_size(path);
		unlink(path.c_str());
		fsync_dir(p->cfg.dir);
		pthread_mutex_lock(&p->mu);
		p->spool_bytes = p->spool_bytes > sz ? p->spool_bytes - sz : 0;
		pthread_cond_broadcast(&p->cv);		// the reader may be paused on a full spool
		pthread_mutex_unlock(&p->mu);
	};
	auto fail = [&](const string& why) {
		res.st = replay_result::failed;
		res.reason = why;
		res.cursor = stg->get_repl_last_lsn();
	};
	for (size_t i = 0; i < names.size(); i++) {
		uint64_t first = 0, last = 0;
		parse_segment_name(names[i], first, last);
		if (last > accounted_to) {
			break;		// the next round
		}
		uint64_t cursor = stg->get_repl_last_lsn();
		if (last <= cursor) {
			// covered: delete only after the cursor that covers it is durable
			if (stg->sync_wal_now() != 0) {
				fail(string(kReasonSpoolIo) + ": the copy's WAL could not be synced");
				return res;
			}
			drop(names[i]);
			res.segments++;
			continue;
		}
		if (first > cursor + 1) {
			fail(kReasonSeamGap);
			return res;
		}
		wal_archive::segment_reader rd;
		wal_archive::identity sid;
		string err;
		if (rd.open(p->cfg.dir + "/" + names[i], sid, err) < 0) {
			fail(string(kReasonSpoolCorrupt) + ": " + names[i] + ": " + err);
			return res;
		}
		if (sid.epoch != id.epoch || sid.master_id != id.master_id || (!id.incarnation.empty() && sid.incarnation != id.incarnation)) {
			fail(kReasonSourceChanged);
			return res;
		}
		vector<pair<uint64_t, rocksdb::WriteBatch> > group;
		size_t group_bytes = 0;
		uint64_t expect = cursor + 1;
		bool bad = false;
		string why;
		auto apply = [&]() -> bool {
			if (group.empty()) {
				return true;
			}
			uint64_t applied = 0, skipped = 0;
			storage_rocksdb::apply_outcome refusal = storage_rocksdb::apply_applied;
			const size_t n = group.size();
			const int rc = stg->apply_wal_batches(id.epoch, incarnation, group, applied, skipped, refusal, follow_generation);
			group.clear();
			group_bytes = 0;
			res.batches += n;
			res.applied += applied;
			if (rc < 0) {
				switch (refusal) {
				case storage_rocksdb::apply_refused_gap:
					why = kReasonSeamGap;
					break;
				case storage_rocksdb::apply_refused_session:
					why = kReasonEpochMismatch;
					break;
				case storage_rocksdb::apply_refused_incarnation:
					why = kReasonSourceChanged;
					break;
				default:
					why = string(kReasonApplyError) + ":" + boost::lexical_cast<string>(static_cast<int>(refusal));
					break;
				}
				return false;
			}
			return true;
		};
		for (;;) {
			wal_archive::record r;
			const int n = rd.next(r, err);
			if (n < 0) {
				// S5 again, on the receiver's disk: a bit flip is an abort, not an apply
				bad = true;
				why = string(kReasonSpoolCorrupt) + ": " + names[i] + ": " + err;
				break;
			}
			if (n == 0) {
				break;
			}
			if (r.last_lsn() <= cursor) {
				continue;		// the copy already holds it (a restart in the middle of a segment)
			}
			if (r.lsn != expect) {
				bad = true;
				why = r.lsn > expect ? kReasonSeamGap : kReasonSeamOverlap;
				break;
			}
			rocksdb::WriteBatch wb(r.data);
			group_bytes += r.data.size();
			group.push_back(std::make_pair(r.lsn, wb));
			expect = r.last_lsn() + 1;
			if (group.size() >= op_repl_sync_wal::kApplyGroupBatches || group_bytes >= op_repl_sync_wal::kApplyGroupBytes) {
				if (!apply()) {
					bad = true;
					break;
				}
			}
		}
		rd.close();
		if (!bad && !apply()) {
			bad = true;
		}
		if (bad) {
			// what was applied is a verified prefix; the copy keeps it
			fail(why);
			return res;
		}
		if (stg->get_repl_last_lsn() != last) {
			fail(string(kReasonSeamGap) + ": the segment " + names[i] + " did not end at its last sequence");
			return res;
		}
		if (stg->sync_wal_now() != 0) {
			fail(string(kReasonSpoolIo) + ": the copy's WAL could not be synced");
			return res;
		}
		drop(names[i]);
		res.segments++;
	}
	res.cursor = stg->get_repl_last_lsn();
	return res;
}
// }}}

// {{{ socket_kick
socket_kick::socket_kick(int sock): _fd(sock >= 0 ? fcntl(sock, F_DUPFD_CLOEXEC, 0) : -1) {
	if (sock >= 0 && this->_fd < 0) {
		log_warning("socket_kick: cannot duplicate socket %d: %s (%d)", sock, strerror(errno), errno);
	}
}

static int socket_of(const shared_connection& c) {
	const connection_tcp* t = dynamic_cast<const connection_tcp*>(c.get());
	return t != NULL ? t->get_sock() : -1;
}

socket_kick::socket_kick(const shared_connection& c): socket_kick(socket_of(c)) {
}

socket_kick::~socket_kick() {
	if (this->_fd >= 0) {
		::close(this->_fd);
	}
}

void socket_kick::fire() const {
	if (this->_fd >= 0) {
		::shutdown(this->_fd, SHUT_RDWR);
	}
}
// }}}

// {{{ reader_watch
reader_watch::reader_watch(std::function<bool()> failed, std::function<void()> on_fail, int poll_ms):
		_failed(failed), _on_fail(on_fail), _poll_ms(poll_ms > 0 ? poll_ms : 1), _running(false), _stop(0), _fired(0) {
}

reader_watch::~reader_watch() {
	this->stop();
}

void* reader_watch::_run(void* a) {
	reader_watch* w = static_cast<reader_watch*>(a);
	while (!__atomic_load_n(&w->_stop, __ATOMIC_SEQ_CST)) {
		if (w->_failed && w->_failed()) {
			__atomic_store_n(&w->_fired, 1, __ATOMIC_SEQ_CST);
			if (w->_on_fail) {
				w->_on_fail();
			}
			break;
		}
		usleep(static_cast<useconds_t>(w->_poll_ms) * 1000);
	}
	return NULL;
}

bool reader_watch::start() {
	if (!this->_running) {
		this->_running = pthread_create(&this->_th, NULL, &reader_watch::_run, this) == 0;
	}
	return this->_running;
}

void reader_watch::stop() {
	if (this->_running) {
		__atomic_store_n(&this->_stop, 1, __ATOMIC_SEQ_CST);
		pthread_join(this->_th, NULL);
		this->_running = false;
	}
}

bool reader_watch::fired() const {
	return __atomic_load_n(&this->_fired, __ATOMIC_SEQ_CST) != 0;
}
// }}}

// {{{ drive_replay
namespace {
// The reader never ends by itself: whatever way drive_replay leaves (a return of any status or an exception out of a round),
// the reader is stopped here. stop() is idempotent.
struct reader_stop_guard {
	seed_wal_spool& sp;
	explicit reader_stop_guard(seed_wal_spool& s): sp(s) {}
	~reader_stop_guard() { sp.stop(); }
};
uint64_t drive_now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}
}

drive_result drive_replay(seed_wal_spool& sp, storage_rocksdb* stg, const string& incarnation,
		std::function<bool()> stop, std::function<void(const spool_stats&)> note, int idle_ms, uint64_t max_ms) {
	reader_stop_guard guard(sp);
	drive_result out;
	uint64_t idle = 0;
	bool ended = false;
	string ended_reason;
	const uint64_t started_ms = drive_now_ms();
	auto report = [&]() {
		if (note) {
			note(sp.snapshot());
		}
	};
	for (;;) {
		if (stop && stop()) {
			out.st = drive_result::stopped;
			out.cursor = stg->get_repl_last_lsn();
			return out;
		}
		if (max_ms > 0 && drive_now_ms() - started_ms > max_ms) {
			// writes outrun the replay: the live copy is kept, the caller abandons the attempt
			out.st = drive_result::abandoned;
			out.reason = "replay_not_converging: the copy did not catch up with the reader within " + boost::lexical_cast<string>(max_ms) + " ms";
			out.cursor = stg->get_repl_last_lsn();
			return out;
		}
		// asked BEFORE the round: what the reader made durable up to here is applied by this round, so a reader that
		// ended is judged only after its last segment has been consumed
		if (!ended && (sp.failed() || !sp.running())) {
			ended = true;
			ended_reason = sp.reason();
		}
		const replay_result rr = sp.replay_round(stg, incarnation, 0);
		out.rounds++;
		out.cursor = rr.cursor;
		report();
		if (rr.st == replay_result::failed) {
			out.st = drive_result::failed;
			out.reason = rr.reason;
			return out;
		}
		const bool progressed = rr.segments > 0 || rr.applied > 0;
		if (ended) {
			if (progressed) {
				continue;		// more durable segments may be left
			}
			if (sp.failed()) {
				// a reader that FAILED (a purged position, another history, a spool I/O error) is never quietly accepted
				out.st = drive_result::failed;
				out.reason = ended_reason.empty() ? sp.reason() : ended_reason;
				return out;
			}
			// the reader only ends by a stop() or a failure; a quiet end before convergence is a failure too
			out.st = drive_result::failed;
			out.reason = "reader_ended: " + (ended_reason.empty() ? string("the reader stopped before the copy converged") : ended_reason);
			return out;
		}
		if (sp.converged_at(stg->get_repl_last_lsn())) {
			sp.stop();		// the group in memory becomes a segment (or the reader had failed meanwhile: judged below)
			for (;;) {
				const replay_result last = sp.replay_round(stg, incarnation, 0);
				out.rounds++;
				out.cursor = last.cursor;
				report();
				if (last.st == replay_result::failed) {
					out.st = drive_result::failed;
					out.reason = last.reason;
					return out;
				}
				if (last.segments == 0 && last.applied == 0) {
					break;
				}
			}
			if (sp.failed()) {
				out.st = drive_result::failed;
				out.reason = sp.reason();
				return out;
			}
			out.st = drive_result::converged;
			out.cursor = stg->get_repl_last_lsn();
			return out;
		}
		if (!progressed) {
			idle++;
			usleep(static_cast<useconds_t>(idle < 5 ? idle_ms : idle_ms * 4) * 1000);
		} else {
			idle = 0;
		}
	}
}
// }}}

}	// namespace seed_spool
}	// namespace flare
}	// namespace gree
