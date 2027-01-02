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
 *	test_seed_wal_spool.cc
 *
 *	The receiver library of a concurrent seed (docs/design-concurrent-seed.md §9.1, PR 2):
 *	wire tokens, the capacity formulas, the spool-mode reply parser (seam rules S1-S3, CRC),
 *	the reader thread (groups, durable head, caps, pause/resume, purge probe, restart with a
 *	spool on disk, cleanup) and the replay onto a staged copy.
 *
 *	The source behind the reader is the REAL repl_sync_wal server of a real storage_rocksdb,
 *	reached through a fake connection that can also tamper with the reply, so the reader is
 *	tested against the bytes a master really sends.
 */
#include <cppcutter.h>

#include <app.h>
#include <storage_rocksdb.h>
#include <op_repl_sync_wal.h>
#include <seed_wal_spool.h>
#include <rebuild_seed.h>
#include <op_repl_snapshot.h>
#include <wal_archive.h>
#include <util.h>
#include "connection_iostream.h"
#include <connection_tcp.h>

#include <dirent.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <poll.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#include <functional>
#include <thread>
#include <stdexcept>
#include <sstream>
#include <boost/lexical_cast.hpp>
#include <rocksdb/write_batch.h>

using namespace std;
using namespace gree::flare;
using namespace gree::flare::seed_spool;

namespace test_seed_wal_spool {
	const char src_dir[] = "tmp_seedspool_src";
	const char live_dir[] = "tmp_seedspool_live";
	const char spool_dir[] = "tmp_seedspool_dir";
	const char meminfo_file[] = "tmp_seedspool_meminfo";

	void setup() {
		stats_object = new stats();
		stats_object->update_timestamp();
		cut_remove_path(src_dir, NULL);
		cut_remove_path(live_dir, NULL);
		cut_remove_path(spool_dir, NULL);
		cut_remove_path(meminfo_file, NULL);
	}

	void teardown() {
		cut_remove_path(src_dir, NULL);
		cut_remove_path(live_dir, NULL);
		cut_remove_path(spool_dir, NULL);
		cut_remove_path(meminfo_file, NULL);
		delete stats_object;
		stats_object = NULL;
	}
}

namespace {

using namespace test_seed_wal_spool;

struct serving_sync_wal : public op_repl_sync_wal {
	serving_sync_wal(shared_connection c, storage* st): op_repl_sync_wal(c, st) { }
	using op_repl_sync_wal::_parse_text_server_parameters;
	using op_repl_sync_wal::_run_server;
};

storage_rocksdb* make_rocksdb(const char* dir) {
	mkdir(dir, 0700);
	storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024);
	s->open();
	return s;
}

void drop_rocksdb(storage_rocksdb*& s, const char* dir) {
	if (s) {
		s->close();
		delete s;
		s = NULL;
	}
	cut_remove_path(dir, NULL);
}

int set_key(storage* s, const string& key, const string& value) {
	storage::entry e;
	e.key = key;
	e.flag = 0;
	e.expire = 0;
	e.version = 0;
	e.size = value.size();
	shared_byte data(new uint8_t[value.size()]);
	memcpy(data.get(), value.data(), value.size());
	e.data = data;
	storage::result r;
	return s->set(e, r, 0);
}

int get_key(storage* s, const string& key, string& out) {
	storage::entry e;
	e.key = key;
	storage::result r;
	int rc = s->get(e, r, 0);
	if (rc < 0 || r == storage::result_not_found) {
		return -1;
	}
	out.assign(reinterpret_cast<const char*>(e.data.get()), e.size);
	return 0;
}

int64_t mono_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

bool wait_until(std::function<bool()> f, int timeout_ms) {
	const int64_t end = mono_ms() + timeout_ms;
	while (mono_ms() < end) {
		if (f()) {
			return true;
		}
		usleep(5000);
	}
	return f();
}

string num(uint64_t v) {
	return boost::lexical_cast<string>(v);
}

// {{{ the source: a real storage behind a connection that can be tampered with
struct fake_server {
	storage_rocksdb*	src;
	pthread_mutex_t		mu;
	vector<string>		requests;
	int					connects;
	// reply rewriting: (index of the request, request, the real reply) -> the reply the reader sees
	std::function<string(int, const string&, const string&)>	tamper;
	// a request this returns true for gets no reply at all (the connection is cut)
	std::function<bool(int, const string&)>						cut;
	// a request this returns true for is not even forwarded to the real server
	std::function<bool(int)>									refuse_connect;
	// the tokens this stand-in of the serve side registered as live serves (see serve())
	vector<string>		opened;
	fake_server(storage_rocksdb* s): src(s), connects(0) { pthread_mutex_init(&this->mu, NULL); }
	~fake_server() {
		for (size_t i = 0; i < this->opened.size(); i++) {
			this->src->seed_attach_close(this->opened[i]);
		}
		pthread_mutex_destroy(&this->mu);
	}
	size_t request_count() {
		pthread_mutex_lock(&this->mu);
		const size_t n = this->requests.size();
		pthread_mutex_unlock(&this->mu);
		return n;
	}
	vector<string> log() {
		pthread_mutex_lock(&this->mu);
		vector<string> v = this->requests;
		pthread_mutex_unlock(&this->mu);
		return v;
	}
	// the real server's reply to a request line ("repl_sync_wal <lsn> ...")
	string serve(const string& req) {
		const size_t sp = req.find(' ');
		const string params = sp == string::npos ? string("\r\n") : req.substr(sp);
		// The master answers a reader whose token names no live serve with seed_unknown. These tests serve a WAL
		// from a bare storage, so the token the reader sends stands for the serve of its seed: registered here, with
		// the checkpoint sequence the reader names first, as the master does when it serves the snapshot. The attach
		// pin it takes is released by that first slice (lsn == cp_seq), or at the end of the stand-in.
		{
			string tok;
			const size_t at = params.find(" seed ");
			if (at != string::npos) {
				tok = params.substr(at + 6);
				tok = tok.substr(0, tok.find_first_of(" \r\n"));
			}
			if (!tok.empty() && !this->src->seed_attach_known(tok)) {
				if (this->src->seed_attach_open(tok) == 0) {
					this->src->seed_attach_set_seq(tok, strtoull(params.c_str(), NULL, 10));
					this->opened.push_back(tok);
				}
			}
		}
		shared_connection c(new connection_sstream(params));
		serving_sync_wal op(c, this->src);
		if (op._parse_text_server_parameters() != 0) {
			return "SERVER_ERROR bad_request\r\n";
		}
		op._run_server();
		return static_cast<connection_sstream*>(c.get())->get_output();
	}
};

// A connection that reads from a buffer and, unlike a string stream, fails at its end as a socket does.
class buffer_conn : public connection {
public:
	buffer_conn(const string& in): _in(in), _pos(0), _closed(false) { }
	virtual int open() { return 0; }
	virtual int close() { this->_closed = true; return 0; }
	virtual bool is_available() const { return !this->_closed; }
	virtual int read(char** p, int expect_len, bool readline, bool& actual) {
		actual = false;
		return readline ? this->readline(p) : this->readsize(expect_len, p);
	}
	virtual int readline(char** p) {
		if (this->_closed) {
			return -1;
		}
		const size_t nl = this->_in.find('\n', this->_pos);
		if (nl == string::npos) {
			return -1;
		}
		const size_t n = nl - this->_pos + 1;
		char* b = new char[n + 1];
		memcpy(b, this->_in.data() + this->_pos, n);
		b[n] = 0;
		this->_pos = nl + 1;
		*p = b;
		return static_cast<int>(n);
	}
	virtual int readsize(int expect_len, char** p) {
		if (this->_closed || this->_pos + expect_len > this->_in.size()) {
			return -1;
		}
		char* b = new char[expect_len + 1];
		memcpy(b, this->_in.data() + this->_pos, expect_len);
		b[expect_len] = 0;
		this->_pos += expect_len;
		*p = b;
		return expect_len;
	}
	virtual int push_back(const char*, int) { return 0; }
	virtual int write(const char*, int bufsiz, bool = false) { return bufsiz; }
	virtual int writeline(const char* p) { return this->write(p, strlen(p)); }
protected:
	string	_in;
	size_t	_pos;
	bool	_closed;
};

class fake_conn : public buffer_conn {
public:
	fake_conn(fake_server* s): buffer_conn(""), _s(s), _dead(false) { }
	virtual int open() {
		pthread_mutex_lock(&this->_s->mu);
		const int n = this->_s->connects++;
		pthread_mutex_unlock(&this->_s->mu);
		if (this->_s->refuse_connect && this->_s->refuse_connect(n)) {
			return -1;
		}
		return 0;
	}
	virtual int readline(char** p) { return this->_dead ? -1 : buffer_conn::readline(p); }
	virtual int readsize(int n, char** p) { return this->_dead ? -1 : buffer_conn::readsize(n, p); }
	virtual int write(const char* p, int bufsiz, bool = false) {
		if (this->_closed) {
			return -1;
		}
		string req(p, bufsiz);
		int idx;
		pthread_mutex_lock(&this->_s->mu);
		idx = static_cast<int>(this->_s->requests.size());
		this->_s->requests.push_back(req);
		pthread_mutex_unlock(&this->_s->mu);
		if (this->_s->cut && this->_s->cut(idx, req)) {
			this->_dead = true;
			return bufsiz;
		}
		string reply = this->_s->serve(req);
		if (this->_s->tamper) {
			reply = this->_s->tamper(idx, req, reply);
		}
		this->_in = reply;
		this->_pos = 0;
		return bufsiz;
	}
private:
	fake_server*	_s;
	bool			_dead;
};

connection_factory factory_for(fake_server* s) {
	return [s]() -> shared_connection { return shared_connection(new fake_conn(s)); };
}
// }}}

// A source with a checkpoint sequence and n later writes, and a staged copy at the checkpoint.
struct fixture {
	storage_rocksdb*	src;
	storage_rocksdb*	live;
	storage_rocksdb*	stg;
	string				epoch, mid, inc, stg_inc;
	uint64_t			cp;
	fixture(): src(NULL), live(NULL), stg(NULL), cp(0) { }
	~fixture();
private:
	// a copy would close the same stores twice
	fixture(const fixture&);
	fixture& operator=(const fixture&);
};

void fixture_open(fixture& f, bool with_staging) {
	f.src = make_rocksdb(src_dir);
	set_key(f.src, "seed", "x");
	f.cp = f.src->get_latest_sequence_number();
	f.epoch = f.src->get_source_epoch();
	f.mid = f.src->get_master_id();
	f.inc = f.src->get_incarnation();
	if (with_staging) {
		f.live = make_rocksdb(live_dir);
		static int attempt = 0;
		char attempt_name[32];
		snprintf(attempt_name, sizeof(attempt_name), "spoolfx%d", ++attempt);
		f.stg = f.live->open_staging(attempt_name, false);
		cut_assert_not_null(f.stg);
		cut_assert_equal_int(0, f.stg->adopt_history(f.mid, f.epoch, f.cp));
		f.stg_inc = f.stg->get_incarnation();
	}
}

void fixture_close(fixture& f) {
	drop_rocksdb(f.src, src_dir);
	drop_rocksdb(f.live, live_dir);
	f.stg = NULL;
}

// an assertion that throws must not leave a store open on the directory of the next test
fixture::~fixture() {
	fixture_close(*this);
}

void write_keys(fixture& f, int from, int n, size_t value_size = 64) {
	const string v(value_size, 'v');
	for (int i = from; i < from + n; i++) {
		char k[32];
		snprintf(k, sizeof(k), "w%08d", i);
		cut_assert_equal_int(0, set_key(f.src, k, v));
	}
}

config base_config(const fixture& f) {
	config c;
	c.dir = spool_dir;
	c.token = "0123456789abcdef0123456789abcdef";
	c.cp_seq = f.cp;
	c.id.epoch = f.epoch;
	c.id.master_id = f.mid;
	c.poll_ms = 10;
	c.probe_ms = 40;
	c.retry_ms = 5;
	c.recheck_ms = 10;
	c.group_ms = 50;
	c.max_bps = 0;
	c.slice_batches = 4;		// a slice is a few batches, so a group is cut by its bytes between slices
	return c;
}

// a hand-made reply of the source (for the parser tests that need a stream no real server would send)
string batch_bytes(int puts) {
	rocksdb::WriteBatch wb;
	for (int i = 0; i < puts; i++) {
		wb.Put("k" + num(i), "value" + num(i));
	}
	return wb.Data();
}

struct scripted_batch {
	uint64_t	lsn;
	string		data;
	int64_t		crc_delta;
	scripted_batch(uint64_t l, const string& d, int64_t cd = 0): lsn(l), data(d), crc_delta(cd) { }
};

string scripted_reply(const string& epoch, uint64_t latest, const string& inc, const string& mid,
		const vector<scripted_batch>& batches, bool more = false, bool with_end = true) {
	string out = "EPOCH " + epoch + " " + num(latest) + " " + inc + " " + mid + "\r\n";
	for (size_t i = 0; i < batches.size(); i++) {
		const uint32_t crc = util::crc32(0, reinterpret_cast<const uint8_t*>(batches[i].data.data()), batches[i].data.size());
		out += "LSN " + num(batches[i].lsn) + "\r\n";
		out += "BATCH " + num(batches[i].data.size()) + " " + num(static_cast<uint32_t>(crc + batches[i].crc_delta)) + "\r\n";
		out += batches[i].data;
		out += "\r\n";
	}
	if (more) {
		out += "MORE\r\n";
	}
	if (with_end) {
		out += "END\r\n";
	}
	return out;
}

slice parse(const string& reply, wal_archive::identity& id, uint64_t position) {
	shared_connection c(new buffer_conn(reply));
	return read_slice(c, id, position);
}

wal_archive::identity ident(const string& inc = "inc1") {
	wal_archive::identity id;
	id.incarnation = inc;
	id.epoch = "ep1";
	id.master_id = "mid1";
	return id;
}

vector<string> spool_files(const string& dir) {
	vector<string> n;
	seed_wal_spool::list_segments(dir, n);
	return n;
}

uint64_t dir_bytes(const string& dir) {
	uint64_t total = 0;
	vector<string> n = spool_files(dir);
	for (size_t i = 0; i < n.size(); i++) {
		struct stat st;
		if (stat((dir + "/" + n[i]).c_str(), &st) == 0) {
			total += st.st_size;
		}
	}
	return total;
}

// all the records of a spool, in order
vector<wal_archive::record> read_spool(const string& dir, string& err) {
	vector<wal_archive::record> all;
	vector<string> n = spool_files(dir);
	for (size_t i = 0; i < n.size(); i++) {
		wal_archive::identity id;
		vector<wal_archive::record> r;
		if (wal_archive::read_segment(dir + "/" + n[i], id, r, err) < 0) {
			return all;
		}
		all.insert(all.end(), r.begin(), r.end());
	}
	return all;
}


// {{{ fake cgroup trees (the readers take a root path, so no test touches the real /sys/fs/cgroup)
const char cg_root[] = "tmp_seedspool_cg";
const char cg_proc[] = "tmp_seedspool_proc_cgroup";

void cg_rm() {
	cut_remove_path(cg_root, NULL);
	cut_remove_path(cg_proc, NULL);
}

void cg_mkdirs(const string& rel) {
	string cur = cg_root;
	mkdir(cur.c_str(), 0700);
	size_t i = 0;
	while (i < rel.size()) {
		size_t j = rel.find('/', i);
		if (j == string::npos) {
			j = rel.size();
		}
		if (j > i) {
			cur += "/" + rel.substr(i, j - i);
			mkdir(cur.c_str(), 0700);
		}
		i = j + 1;
	}
}

void cg_put(const string& rel_dir, const string& name, const string& value) {
	cg_mkdirs(rel_dir);
	// no cutter assertion here: the reader thread calls this through the space seam
	FILE* f = fopen((string(cg_root) + rel_dir + "/" + name).c_str(), "w");
	if (f != NULL) {
		fputs(value.c_str(), f);
		fclose(f);
	}
}

void cg_proc_write(const string& text) {
	FILE* f = fopen(cg_proc, "w");
	cut_assert_not_null(f);
	fputs(text.c_str(), f);
	fclose(f);
}

string cgnum(uint64_t v) {
	char b[32];
	snprintf(b, sizeof(b), "%llu\n", (unsigned long long)v);
	return b;
}

// a RAM-backed space_info built as probe_space builds it, from a meminfo value and the fake cgroup tree
space_info ram_space(uint64_t mem_available, uint64_t tmpfs_free) {
	space_info s;
	s.ok = true;
	s.ram_backed = true;
	s.mem_available = mem_available;
	s.free_bytes = tmpfs_free;
	if (mem_available == 0) {
		s.unreadable = kReasonRamMeminfoUnreadable;
	}
	const cgroup_result g = cgroup_room(cg_proc, cg_root);
	if (!g.ok) {
		if (s.unreadable.empty()) {
			s.unreadable = kReasonRamCgroupUnreadable;
		}
	} else {
		s.cgroup_limited = g.limited;
		s.cgroup_room = g.room;
	}
	if (!s.unreadable.empty()) {
		s.free_bytes = 0;
	} else {
		s.free_bytes = std::min(s.free_bytes, s.mem_available);
		if (s.cgroup_limited) {
			s.free_bytes = std::min(s.free_bytes, s.cgroup_room);
		}
	}
	return s;
}
// }}}

}	// namespace

namespace test_seed_wal_spool {

// {{{ wire
void test_wire_request_golden() {
	cut_assert_equal_string("repl_sync_wal 100 mid ep 1000 16777216 seed abc\r\n",
		format_wal_request(100, "mid", "ep", 1000, 16777216, "abc").c_str());
	// no token: the request is exactly the one of today's followers
	cut_assert_equal_string("repl_sync_wal 100 mid ep 1000 16777216\r\n",
		format_wal_request(100, "mid", "ep", 1000, 16777216, "").c_str());
	cut_assert_equal_string(" seed abc", snapshot_offer_suffix("abc").c_str());
}

void test_wire_token_is_unique_hex() {
	const string a = make_token(), b = make_token();
	cppcut_assert_equal(static_cast<size_t>(32), a.size());
	cppcut_assert_equal(static_cast<size_t>(32), b.size());
	cut_assert_true(a != b);
	for (size_t i = 0; i < a.size(); i++) {
		cut_assert_true(isxdigit(static_cast<unsigned char>(a[i])) != 0);
	}
}

void test_wire_snapshot_header_both_generations() {
	snapshot_header h;
	// today's master (no capability): the receiver runs the serial seed
	cut_assert_equal_int(0, parse_snapshot_header("SNAPSHOT 1234 mid-1 17", h));
	cppcut_assert_equal(static_cast<uint64_t>(1234), h.cp_seq);
	cut_assert_equal_string("mid-1", h.master_id.c_str());
	cppcut_assert_equal(static_cast<uint64_t>(17), h.nfiles);
	cut_assert_false(h.has_seed);
	// a new master: the capability and the files' size
	snapshot_header g;
	cut_assert_equal_int(0, parse_snapshot_header("SNAPSHOT 1234 mid-1 17 seed tok 987654321", g));
	cut_assert_true(g.has_seed);
	cut_assert_equal_string("tok", g.token.c_str());
	cppcut_assert_equal(static_cast<uint64_t>(987654321), g.total_bytes);
	// unknown trailing tokens of a later generation are ignored, the header still parses
	snapshot_header k;
	cut_assert_equal_int(0, parse_snapshot_header("SNAPSHOT 1 m 2 future x y z", k));
	cut_assert_false(k.has_seed);
	// the capability without its size is not the capability
	snapshot_header n;
	cut_assert_equal_int(0, parse_snapshot_header("SNAPSHOT 1 m 2 seed tok", n));
	cut_assert_false(n.has_seed);
	cut_assert_equal_int(-1, parse_snapshot_header("FILE a 1 2", h));
	cut_assert_equal_int(-1, parse_snapshot_header("SNAPSHOT x m 2", h));
}

void test_server_answers_a_live_token_as_without_it() {
	// the real server parses the request with the trailing `seed <token>` and, for a token that names a live serve
	// (registered by the stand-in), answers as without it
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 3);
	fake_server srv(f.src);
	const string with = srv.serve(format_wal_request(f.cp, f.mid, f.epoch, 100, 1 << 20, "0123456789abcdef0123456789abcdef"));
	const string without = srv.serve(format_wal_request(f.cp, f.mid, f.epoch, 100, 1 << 20, ""));
	cut_assert_true(with.find("EPOCH ") == 0);
	cppcut_assert_equal(without, with);
	// a token that is not 32 hex characters is refused, not ignored
	cut_assert_true(srv.serve(format_wal_request(f.cp, f.mid, f.epoch, 100, 1 << 20, "tok")).find("SERVER_ERROR seed_token_invalid") == 0);
}
// }}}

// {{{ capacity formulas
void test_capacity_auto_cap_disk() {
	const uint64_t GiB = 1ULL << 30;
	// min(free - S - floor, 25 % of the device, 256 GiB)
	cppcut_assert_equal(60 * GiB, auto_cap_disk(100 * GiB, 30 * GiB, 10 * GiB, 1000 * GiB));
	cppcut_assert_equal(25 * GiB, auto_cap_disk(100 * GiB, 30 * GiB, 10 * GiB, 100 * GiB));
	cppcut_assert_equal(256 * GiB, auto_cap_disk(4000 * GiB, 30 * GiB, 10 * GiB, 100000 * GiB));
	cppcut_assert_equal(static_cast<uint64_t>(0), auto_cap_disk(20 * GiB, 30 * GiB, 10 * GiB, 1000 * GiB));
	cppcut_assert_equal(static_cast<uint64_t>(0), auto_cap_disk(40 * GiB, 30 * GiB, 10 * GiB, 1000 * GiB));
}

void test_capacity_auto_cap_ram() {
	const uint64_t GiB = 1ULL << 30;
	// RAM-backed: 10 % of MemAvailable, or the configured value when that is smaller
	cppcut_assert_equal(3 * GiB, auto_cap_ram(30 * GiB, 0));
	cppcut_assert_equal(2 * GiB, auto_cap_ram(30 * GiB, 2 * GiB));
	cppcut_assert_equal(3 * GiB, auto_cap_ram(30 * GiB, 8 * GiB));
	cppcut_assert_equal(static_cast<uint64_t>(0), auto_cap_ram(0, 2 * GiB));
}

void test_capacity_spool_min_formula() {
	const uint64_t GiB = 1ULL << 30;
	// max(1 GiB, 2 x rate x (transfer + 600 s)); the issue's figures: 750 writes/s x 715 B = 0.54 MB/s, 51 min of transfer
	cppcut_assert_equal(GiB, spool_min_bytes(0, 0));
	cppcut_assert_equal(GiB, spool_min_bytes(100 * 1024, 60));
	const double rate = 750.0 * 715.0;
	const uint64_t want = static_cast<uint64_t>(2.0 * rate * (51 * 60 + 600));
	cppcut_assert_equal(want, spool_min_bytes(rate, 51 * 60));
	cut_assert_true(want > GiB);
	// 7500 writes/s at 10x data: the order of the design's 141 GB at the large end, within the 2x margin
	cut_assert_true(spool_min_bytes(7500.0 * 715.0, 5.6 * 3600) > 100 * GiB);
	cppcut_assert_equal(static_cast<uint64_t>(~0ULL), spool_min_bytes(1e18, 1e9));
}

void test_capacity_precheck() {
	const uint64_t GiB = 1ULL << 30;
	cut_assert_true(precheck_ok(100 * GiB, 50 * GiB, 20 * GiB, 10 * GiB));
	cut_assert_true(precheck_ok(80 * GiB, 50 * GiB, 20 * GiB, 10 * GiB));
	cut_assert_false(precheck_ok(80 * GiB - 1, 50 * GiB, 20 * GiB, 10 * GiB));
	cut_assert_false(precheck_ok(10 * GiB, ~0ULL, 20 * GiB, 10 * GiB));
}

void test_capacity_effective_cap_follows_the_medium() {
	const uint64_t MiB = 1ULL << 20;
	// room on the medium above the reserve: the configured cap rules
	cppcut_assert_equal(100 * MiB, effective_cap(100 * MiB, 10 * MiB, 1000 * MiB, 50 * MiB));
	// the medium has less: used + (free - reserve)
	cppcut_assert_equal(10 * MiB + 40 * MiB, effective_cap(100 * MiB, 10 * MiB, 90 * MiB, 50 * MiB));
	// the medium is at the reserve: the cap is what is held (the reader pauses, nothing is dropped)
	cppcut_assert_equal(10 * MiB, effective_cap(100 * MiB, 10 * MiB, 50 * MiB, 50 * MiB));
	cppcut_assert_equal(10 * MiB, effective_cap(100 * MiB, 10 * MiB, 0, 50 * MiB));
	// no configured cap (0): only the medium limits
	cppcut_assert_equal(10 * MiB + 5 * MiB, effective_cap(0, 10 * MiB, 55 * MiB, 50 * MiB));
	// a cap below what is held is never below it
	cppcut_assert_equal(10 * MiB, effective_cap(1 * MiB, 10 * MiB, 1000 * MiB, 0));
}

void test_capacity_converged_bound() {
	const uint64_t MiB = 1ULL << 20;
	cut_assert_true(converged(4 * MiB, 0));
	cut_assert_false(converged(4 * MiB + 1, 0));
	// 2 s of the observed rate when that is more than 4 MiB (5 MiB/s -> 10 MiB)
	cut_assert_true(converged(10 * MiB, 5.0 * MiB));
	cut_assert_false(converged(10 * MiB + 1, 5.0 * MiB));
}

void test_capacity_meminfo_and_medium() {
	cppcut_assert_equal(static_cast<uint64_t>(123456) * 1024,
		parse_mem_available("MemTotal:  1 kB\nMemFree: 2 kB\nMemAvailable:   123456 kB\nBuffers: 1 kB\n"));
	cppcut_assert_equal(static_cast<uint64_t>(0), parse_mem_available("MemTotal: 1 kB\n"));
	cppcut_assert_equal(static_cast<uint64_t>(0), parse_mem_available("MemAvailable: x kB\n"));
	FILE* fp = fopen(meminfo_file, "w");
	fputs("MemAvailable:   2048 kB\n", fp);
	fclose(fp);
	mkdir(spool_dir, 0700);
	space_info s = probe_space(spool_dir, meminfo_file);
	cut_assert_true(s.ok);
	cppcut_assert_equal(static_cast<uint64_t>(2048) * 1024, s.mem_available);
	if (s.ram_backed) {
		// the medium is memory: the smaller of tmpfs free and MemAvailable
		cut_assert_true(s.free_bytes <= 2048ULL * 1024);
	} else {
		cut_assert_true(s.device_bytes > 0);
	}
	// a RAM-backed medium (tmpfs of the machine), if there is one
	struct stat st;
	if (stat("/dev/shm", &st) == 0) {
		space_info r = probe_space("/dev/shm", meminfo_file);
		if (r.ok && r.ram_backed) {
			cut_assert_true(r.free_bytes <= 2048ULL * 1024);
		}
	}
	cut_assert_false(probe_space("/no/such/dir/at/all", meminfo_file).ok);
}

// {{{ the cgroup bound of a RAM-backed spool
void test_cgroup_limit_below_host_memory_sets_the_room_and_the_cap() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	cg_proc_write("0::/pod\n");
	cg_put("/pod", "memory.max", cgnum(20 * GiB));
	cg_put("/pod", "memory.current", cgnum(5 * GiB));
	cgroup_result g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cut_assert_true(g.limited);
	// limit - current - margin; the margin is max(10 % of the limit, 1 GiB) = 2 GiB
	cppcut_assert_equal(2 * GiB, cgroup_margin(20 * GiB));
	cppcut_assert_equal(1 * GiB, cgroup_margin(3 * GiB));
	cppcut_assert_equal(13 * GiB, g.room);
	// the host has 64 GiB available: the cap follows the cgroup (a tenth of 13 GiB), not the host (a tenth of 64)
	cppcut_assert_equal(13 * GiB / 10, auto_cap_ram(64 * GiB, 0, g.room));
	cppcut_assert_equal(64 * GiB / 10, auto_cap_ram(64 * GiB, 0));
	cppcut_assert_equal(1 * GiB, auto_cap_ram(64 * GiB, 1 * GiB, g.room));
	// the room is what the medium reports, whatever the host and the tmpfs have
	space_info s = ram_space(64 * GiB, 64 * GiB);
	cut_assert_true(s.unreadable.empty());
	cppcut_assert_equal(13 * GiB, s.free_bytes);
	// the cgroup moves (memory.current is read again each time): the same bound, lower
	cg_put("/pod", "memory.current", cgnum(15 * GiB));
	cppcut_assert_equal(3 * GiB, ram_space(64 * GiB, 64 * GiB).free_bytes);
	// the host has less than the cgroup: the host value
	cppcut_assert_equal(2 * GiB, ram_space(2 * GiB, 64 * GiB).free_bytes);
	cg_rm();
}

void test_cgroup_current_inside_the_margin_is_room_zero() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	cg_proc_write("0::/pod\n");
	cg_put("/pod", "memory.max", cgnum(20 * GiB));
	cg_put("/pod", "memory.current", cgnum(18 * GiB));		// exactly the margin left
	cgroup_result g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cppcut_assert_equal(static_cast<uint64_t>(0), g.room);
	cg_put("/pod", "memory.current", cgnum(19 * GiB));		// inside the margin
	cppcut_assert_equal(static_cast<uint64_t>(0), cgroup_room(cg_proc, cg_root).room);
	cg_put("/pod", "memory.current", cgnum(25 * GiB));		// above the limit
	cppcut_assert_equal(static_cast<uint64_t>(0), cgroup_room(cg_proc, cg_root).room);
	cppcut_assert_equal(static_cast<uint64_t>(0), auto_cap_ram(64 * GiB, 0, 0));
	cg_rm();
}

void test_cgroup_leaf_max_takes_the_parents_bound() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	cg_proc_write("0::/kube/pod/ctr\n");
	cg_put("/kube/pod/ctr", "memory.max", "max\n");
	cg_put("/kube/pod/ctr", "memory.current", cgnum(1 * GiB));
	cg_put("/kube/pod", "memory.max", cgnum(10 * GiB));
	cg_put("/kube/pod", "memory.current", cgnum(2 * GiB));
	cg_put("/kube", "memory.max", "max\n");
	cg_put("/kube", "memory.current", cgnum(3 * GiB));
	cgroup_result g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cut_assert_true(g.limited);
	cppcut_assert_equal(7 * GiB, g.room);		// 10 - 2 - max(1, 1)
	// a looser limit at the leaf does not widen the parent's
	cg_put("/kube/pod/ctr", "memory.max", cgnum(100 * GiB));
	cppcut_assert_equal(7 * GiB, cgroup_room(cg_proc, cg_root).room);
	// and a tighter one narrows it
	cg_put("/kube/pod/ctr", "memory.max", cgnum(4 * GiB));
	cppcut_assert_equal(static_cast<uint64_t>(2 * GiB), cgroup_room(cg_proc, cg_root).room);		// 4 - 1 - 1
	// no limit anywhere (the top cgroup of a host has no memory.max): no cgroup bound
	cg_put("/kube/pod/ctr", "memory.max", "max\n");
	cg_put("/kube/pod", "memory.max", "max\n");
	g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cut_assert_false(g.limited);
	cppcut_assert_equal(static_cast<uint64_t>(~0ULL), g.room);
	cppcut_assert_equal(64 * GiB, ram_space(64 * GiB, 64 * GiB).free_bytes);
	cg_rm();
}

void test_cgroup_unreadable_files_fail_closed() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	// no /proc/self/cgroup
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	cg_proc_write("0::/pod\n");
	// no memory.max at the leaf
	cg_mkdirs("/pod");
	cgroup_result g = cgroup_room(cg_proc, cg_root);
	cut_assert_false(g.ok);
	cppcut_assert_equal(static_cast<uint64_t>(0), g.room);
	// memory.max not a number
	cg_put("/pod", "memory.max", "junk\n");
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	// a limit without memory.current
	cg_put("/pod", "memory.max", cgnum(20 * GiB));
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	cg_put("/pod", "memory.current", "x\n");
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	cg_put("/pod", "memory.current", cgnum(1 * GiB));
	cut_assert_true(cgroup_room(cg_proc, cg_root).ok);
	// an ancestor under the root whose memory.max is missing
	cg_proc_write("0::/a/b\n");
	cg_put("/a/b", "memory.max", "max\n");
	cg_mkdirs("/a");
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	// an unreadable file for a RAM medium: room 0 with the cgroup reason; MemAvailable unreadable: its own reason
	space_info s = ram_space(64 * GiB, 64 * GiB);
	cppcut_assert_equal(string(kReasonRamCgroupUnreadable), s.unreadable);
	cppcut_assert_equal(static_cast<uint64_t>(0), s.free_bytes);
	cg_put("/a", "memory.max", "max\n");
	cut_assert_true(ram_space(64 * GiB, 64 * GiB).unreadable.empty());
	s = ram_space(0, 64 * GiB);
	cppcut_assert_equal(string(kReasonRamMeminfoUnreadable), s.unreadable);
	cppcut_assert_equal(static_cast<uint64_t>(0), s.free_bytes);
	cg_rm();
}

void test_cgroup_v1_files_follow_the_same_rules() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	cg_proc_write("12:cpu,cpuacct:/pod\n7:memory:/kube/pod\n");
	cg_put("/memory/kube/pod", "memory.limit_in_bytes", cgnum(10 * GiB));
	cg_put("/memory/kube/pod", "memory.usage_in_bytes", cgnum(2 * GiB));
	cg_put("/memory/kube", "memory.limit_in_bytes", "9223372036854771712\n");		// the parent has no limit
	cgroup_result g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cut_assert_true(g.limited);
	cppcut_assert_equal(7 * GiB, g.room);
	// the parent's limit when the leaf has none (v1 writes "no limit" as a huge number)
	cg_put("/memory/kube/pod", "memory.limit_in_bytes", "9223372036854771712\n");
	cg_put("/memory/kube", "memory.limit_in_bytes", cgnum(5 * GiB));
	cg_put("/memory/kube", "memory.usage_in_bytes", cgnum(1 * GiB));
	g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cppcut_assert_equal(3 * GiB, g.room);
	// unreadable usage
	cg_put("/memory/kube", "memory.usage_in_bytes", "z\n");
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	// the memory controller mounted at the root itself (a container with only that mount)
	cg_rm();
	cg_proc_write("4:memory:/\n");
	cg_put("", "memory.limit_in_bytes", cgnum(8 * GiB));
	cg_put("", "memory.usage_in_bytes", cgnum(1 * GiB));
	g = cgroup_room(cg_proc, cg_root);
	cut_assert_true(g.ok);
	cppcut_assert_equal(6 * GiB, g.room);
	// v1 files that are not there at all
	cg_rm();
	cg_proc_write("4:memory:/gone\n");
	cut_assert_false(cgroup_room(cg_proc, cg_root).ok);
	cg_rm();
}

void test_cgroup_probe_space_on_a_ram_medium_and_a_disk_medium_unchanged() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	FILE* fp = fopen(meminfo_file, "w");
	fputs("MemAvailable:   67108864 kB\n", fp);		// 64 GiB
	fclose(fp);
	cg_proc_write("0::/pod\n");
	cg_put("/pod", "memory.max", cgnum(20 * GiB));
	cg_put("/pod", "memory.current", cgnum(5 * GiB));
	struct stat st;
	if (stat("/dev/shm", &st) == 0) {
		space_info r = probe_space("/dev/shm", meminfo_file, cg_proc, cg_root);
		if (r.ok && r.ram_backed) {
			cut_assert_true(r.unreadable.empty());
			cut_assert_true(r.cgroup_limited);
			cppcut_assert_equal(13 * GiB, r.cgroup_room);
			cut_assert_true(r.free_bytes <= 13 * GiB);
			// each way of not reading: room 0, a named reason, and the precheck refuses
			space_info u = probe_space("/dev/shm", "/no/such/meminfo", cg_proc, cg_root);
			cppcut_assert_equal(string(kReasonRamMeminfoUnreadable), u.unreadable);
			cppcut_assert_equal(static_cast<uint64_t>(0), u.free_bytes);
			string why;
			cut_assert_false(precheck_ok(u, 0, 0, 0, &why));
			cppcut_assert_equal(string(kReasonRamMeminfoUnreadable), why);
			u = probe_space("/dev/shm", meminfo_file, "/no/such/proc_cgroup", cg_root);
			cppcut_assert_equal(string(kReasonRamCgroupUnreadable), u.unreadable);
			cppcut_assert_equal(static_cast<uint64_t>(0), u.free_bytes);
			cut_assert_false(precheck_ok(u, 0, 0, 0, &why));
			cppcut_assert_equal(string(kReasonRamCgroupUnreadable), why);
		}
	}
	// a disk medium: statvfs only, the cgroup and meminfo files are not consulted
	mkdir(spool_dir, 0700);
	space_info d = probe_space(spool_dir, "/no/such/meminfo", "/no/such/proc_cgroup", "/no/such/root");
	if (d.ok && !d.ram_backed) {
		cut_assert_true(d.unreadable.empty());
		cut_assert_false(d.cgroup_limited);
		cut_assert_true(d.device_bytes > 0);
		struct statvfs vfs;
		cut_assert_equal_int(0, statvfs(spool_dir, &vfs));
		cut_assert_true(d.free_bytes > 0);
		cut_assert_true(precheck_ok(d, 0, 0, 0));
		cut_assert_true(precheck_ok(d, 0, 0, d.free_bytes));
		cut_assert_false(precheck_ok(d, 0, 0, d.free_bytes + 1));
	}
	// the precheck of a RAM space that was read is the plain one
	space_info ok = ram_space(64 * GiB, 64 * GiB);
	cut_assert_true(precheck_ok(ok, 1 * GiB, 1 * GiB, 1 * GiB));
	cut_assert_false(precheck_ok(ok, 10 * GiB, 3 * GiB, 1 * GiB));
	space_info bad;		// statvfs failed
	cut_assert_false(precheck_ok(bad, 0, 0, 0));
	cg_rm();
}
// }}}
// }}}

// {{{ the reply parser: seam S1-S2, identity S3, CRC S5
void test_slice_first_record_is_cp_plus_one() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	b.push_back(scripted_batch(102, batch_bytes(2)));		// count 2: the next starts at 104
	b.push_back(scripted_batch(104, batch_bytes(1)));
	slice s = parse(scripted_reply("ep1", 104, "inc1", "mid1", b, true), id, 100);
	cppcut_assert_equal(static_cast<int>(slice::ok), static_cast<int>(s.st));
	cppcut_assert_equal(static_cast<size_t>(3), s.records.size());
	cut_assert_true(s.more);
	cppcut_assert_equal(static_cast<uint64_t>(104), s.latest);
	cppcut_assert_equal(static_cast<uint64_t>(2), static_cast<uint64_t>(s.records[1].count));
	cppcut_assert_equal(static_cast<uint64_t>(104), s.records.back().last_lsn());
}

void test_slice_seam_gap_when_first_record_is_later() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(102, batch_bytes(1)));		// cp_seq + 2: the head of the range was purged
	slice s = parse(scripted_reply("ep1", 102, "inc1", "mid1", b), id, 100);
	cppcut_assert_equal(static_cast<int>(slice::abort_attempt), static_cast<int>(s.st));
	cut_assert_equal_string(kReasonSeamGap, s.reason.c_str());
	cut_assert_true(s.records.empty());
}

void test_slice_seam_overlap_when_first_record_is_at_the_checkpoint() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(100, batch_bytes(1)));		// a batch at cp_seq: the checkpoint is not at a batch boundary
	slice s = parse(scripted_reply("ep1", 100, "inc1", "mid1", b), id, 100);
	cppcut_assert_equal(static_cast<int>(slice::abort_attempt), static_cast<int>(s.st));
	cut_assert_equal_string(kReasonSeamOverlap, s.reason.c_str());
	// a straddling batch (starts before the position, ends after it) is the same
	vector<scripted_batch> c;
	c.push_back(scripted_batch(99, batch_bytes(3)));
	slice t = parse(scripted_reply("ep1", 101, "inc1", "mid1", c), id, 100);
	cut_assert_equal_string(kReasonSeamOverlap, t.reason.c_str());
}

void test_slice_hole_inside_a_slice_is_a_gap_and_keeps_nothing() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	b.push_back(scripted_batch(102, batch_bytes(2)));
	b.push_back(scripted_batch(105, batch_bytes(1)));		// 102 + 2 = 104 expected
	slice s = parse(scripted_reply("ep1", 105, "inc1", "mid1", b), id, 100);
	cppcut_assert_equal(static_cast<int>(slice::abort_attempt), static_cast<int>(s.st));
	cut_assert_equal_string(kReasonSeamGap, s.reason.c_str());
	cut_assert_true(s.records.empty());
	// a duplicate is an overlap
	vector<scripted_batch> d;
	d.push_back(scripted_batch(101, batch_bytes(1)));
	d.push_back(scripted_batch(101, batch_bytes(1)));
	slice t = parse(scripted_reply("ep1", 101, "inc1", "mid1", d), id, 100);
	cut_assert_equal_string(kReasonSeamOverlap, t.reason.c_str());
}

void test_slice_crc_flip_aborts() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	b.push_back(scripted_batch(102, batch_bytes(1), 1));
	slice s = parse(scripted_reply("ep1", 102, "inc1", "mid1", b), id, 100);
	cppcut_assert_equal(static_cast<int>(slice::abort_attempt), static_cast<int>(s.st));
	cut_assert_equal_string(kReasonCrc, s.reason.c_str());
	cut_assert_true(s.records.empty());
}

void test_slice_not_a_write_batch_aborts() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, string(40, 'z')));		// CRC-clean garbage
	slice s = parse(scripted_reply("ep1", 101, "inc1", "mid1", b), id, 100);
	cut_assert_equal_string(kReasonBadBatch, s.reason.c_str());
}

void test_slice_identity_is_strict() {
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	{	// another epoch
		wal_archive::identity id = ident();
		slice s = parse(scripted_reply("ep2", 101, "inc1", "mid1", b), id, 100);
		cut_assert_equal_string(kReasonEpochMismatch, s.reason.c_str());
	}
	{	// another incarnation than the one pinned
		wal_archive::identity id = ident();
		slice s = parse(scripted_reply("ep1", 101, "inc2", "mid1", b), id, 100);
		cut_assert_equal_string(kReasonSourceChanged, s.reason.c_str());
	}
	{	// another lineage
		wal_archive::identity id = ident();
		slice s = parse(scripted_reply("ep1", 101, "inc1", "mid2", b), id, 100);
		cut_assert_equal_string(kReasonSourceChanged, s.reason.c_str());
	}
	{	// an EPOCH line that does not name the copy and the lineage
		wal_archive::identity id = ident();
		string r = "EPOCH ep1 101\r\nEND\r\n";
		slice s = parse(r, id, 100);
		cut_assert_equal_string(kReasonNoIdentity, s.reason.c_str());
	}
	{	// a second EPOCH line
		wal_archive::identity id = ident();
		string r = scripted_reply("ep1", 101, "inc1", "mid1", b, false, false)
			+ "EPOCH ep1 101 inc1 mid1\r\nEND\r\n";
		slice s = parse(r, id, 100);
		cut_assert_equal_string(kReasonWireFault, s.reason.c_str());
	}
	{	// a reply with batches before any EPOCH line
		wal_archive::identity id = ident();
		string full = scripted_reply("ep1", 101, "inc1", "mid1", b);
		slice s = parse(full.substr(full.find("LSN")), id, 100);
		cut_assert_equal_string(kReasonWireFault, s.reason.c_str());
	}
	{	// END without EPOCH
		wal_archive::identity id = ident();
		slice s = parse("END\r\n", id, 100);
		cut_assert_equal_string(kReasonWireFault, s.reason.c_str());
	}
}

void test_slice_pins_the_incarnation_of_the_first_slice() {
	wal_archive::identity id = ident("");
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	slice s = parse(scripted_reply("ep1", 101, "incA", "mid1", b), id, 100);
	cppcut_assert_equal(static_cast<int>(slice::ok), static_cast<int>(s.st));
	cut_assert_equal_string("incA", id.incarnation.c_str());
	// from now on another incarnation is a change of source
	vector<scripted_batch> c;
	c.push_back(scripted_batch(102, batch_bytes(1)));
	slice t = parse(scripted_reply("ep1", 102, "incB", "mid1", c), id, 101);
	cut_assert_equal_string(kReasonSourceChanged, t.reason.c_str());
	// an aborted first reply pins nothing
	wal_archive::identity fresh = ident("");
	slice u = parse(scripted_reply("ep1", 101, "incC", "mid1", vector<scripted_batch>(1, scripted_batch(105, batch_bytes(1)))), fresh, 100);
	cut_assert_equal_string("", fresh.incarnation.c_str());
	cut_assert_equal_string(kReasonSeamGap, u.reason.c_str());
}

void test_slice_server_errors_are_named() {
	struct { const char* line; const char* reason; } cases[] = {
		{ "SERVER_ERROR lsn_purged\r\n", kReasonWalLost },
		{ "SERVER_ERROR lsn_ahead\r\n", kReasonLsnAhead },
		{ "SERVER_ERROR epoch_mismatch\r\n", kReasonEpochMismatch },
		{ "SERVER_ERROR master_id_mismatch xyz\r\n", kReasonSourceChanged },
		{ "SERVER_ERROR identity_changed\r\n", kReasonSourceChanged },
		{ "SERVER_ERROR seed_unknown\r\n", kReasonSeedUnknown },
		{ "SERVER_ERROR something_new\r\n", kReasonUnknownReply },
		{ "SERVER_ERROR\r\n", kReasonUnknownReply },
	};
	for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		wal_archive::identity id = ident();
		slice s = parse(cases[i].line, id, 100);
		cppcut_assert_equal(static_cast<int>(slice::abort_attempt), static_cast<int>(s.st));
		cut_assert_equal_string(cases[i].reason, s.reason.c_str());
	}
}

void test_slice_retiring_source_ends_the_seed() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	string r = scripted_reply("ep1", 101, "inc1", "mid1", b, false, false) + "TAIL_END 101\r\nEND\r\n";
	slice s = parse(r, id, 100);
	cppcut_assert_equal(static_cast<int>(slice::abort_attempt), static_cast<int>(s.st));
	cut_assert_equal_string(kReasonSourceRetired, s.reason.c_str());
}

void test_slice_source_behind_the_checkpoint_is_lsn_ahead() {
	wal_archive::identity id = ident();
	slice s = parse(scripted_reply("ep1", 90, "inc1", "mid1", vector<scripted_batch>()), id, 100);
	cut_assert_equal_string(kReasonLsnAhead, s.reason.c_str());
}

void test_slice_cut_connection_is_transport_and_keeps_nothing() {
	wal_archive::identity id = ident();
	vector<scripted_batch> b;
	b.push_back(scripted_batch(101, batch_bytes(1)));
	b.push_back(scripted_batch(102, batch_bytes(1)));
	const string full = scripted_reply("ep1", 102, "inc1", "mid1", b);
	// every cut point before END is a transport error with no record, never a partial result
	for (size_t cut = 0; cut + 5 < full.size(); cut += 7) {
		wal_archive::identity i2 = ident();
		slice s = parse(full.substr(0, cut), i2, 100);
		cppcut_assert_equal(static_cast<int>(slice::transport), static_cast<int>(s.st));
		cut_assert_true(s.records.empty());
	}
	slice ok = parse(full, id, 100);
	cppcut_assert_equal(static_cast<int>(slice::ok), static_cast<int>(ok.st));
}
// }}}

// {{{ the reader: segments, durable head, identity of the checkpoint
void test_reader_spools_the_wal_after_the_checkpoint() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 50);
	fake_server srv(f.src);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	const uint64_t latest = f.src->get_latest_sequence_number();
	cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest; }, 5000));
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
	cut_assert_false(sp.failed());
	// the first request carried the checkpoint sequence, the identity and the token
	const vector<string> log = srv.log();
	cut_assert_true(log.size() >= 1);
	cppcut_assert_equal(format_wal_request(f.cp, f.mid, f.epoch, c.slice_batches, c.slice_bytes, c.token), log[0]);
	sp.stop();
	// the spool is a directory of WAL archive segments: every record, in order, from cp_seq + 1
	string err;
	vector<wal_archive::record> r = read_spool(spool_dir, err);
	cppcut_assert_equal(string(""), err);
	cut_assert_true(!r.empty());
	cppcut_assert_equal(f.cp + 1, r.front().lsn);
	uint64_t next = f.cp + 1;
	for (size_t i = 0; i < r.size(); i++) {
		cppcut_assert_equal(next, r[i].lsn);
		next = r[i].last_lsn() + 1;
	}
	cppcut_assert_equal(latest + 1, next);
	// the identity is pinned, the incarnation included
	cut_assert_equal_string(f.inc.c_str(), sp.identity().incarnation.c_str());
	cut_assert_true(sp.checkpoint_matches(f.epoch, f.mid));
	cut_assert_false(sp.checkpoint_matches("other-epoch", f.mid));
	cut_assert_false(sp.checkpoint_matches(f.epoch, "other-master"));
	cut_assert_false(sp.checkpoint_matches("", ""));
}

// A BORROWED connection (the control connection a master dialed to a standby): the reader neither opens nor closes it,
// and every request/response of it is inside the caller's exchange lock (so a probe of the caller never interleaves).
void test_reader_on_a_borrowed_connection_is_opened_by_nobody_and_never_closed_and_runs_inside_the_lock() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 20, 100);
	fake_server srv(f.src);
	shared_connection shared(new fake_conn(&srv));
	int depth = 0, max_depth = 0, locks = 0, unlocks = 0;
	pthread_mutex_t m;
	pthread_mutex_init(&m, NULL);
	config c = base_config(f);
	c.borrowed = true;
	c.transport_retries = 0;
	c.exchange_lock = [&]() {
		pthread_mutex_lock(&m);
		locks++;
		depth++;
		if (depth > max_depth) max_depth = depth;
	};
	c.exchange_unlock = [&]() {
		depth--;
		unlocks++;
		pthread_mutex_unlock(&m);
	};
	seed_wal_spool sp(c, [shared]() { return shared; });
	cut_assert_equal_int(0, sp.start());
	const uint64_t latest = f.src->get_latest_sequence_number();
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
	sp.stop();
	cut_assert_false(sp.failed());
	// nobody opened it (the caller's session was open already) and the reader's stop did not close the caller's connection
	cppcut_assert_equal(0, srv.connects);
	cut_assert_true(shared->is_available());
	cppcut_assert_equal(1, max_depth);
	cut_assert_true(locks >= 1);
	cppcut_assert_equal(locks, unlocks);
	cppcut_assert_equal(static_cast<size_t>(locks), srv.request_count());
	pthread_mutex_destroy(&m);
}

// The reader's own connection is closed by the reader alone: stop() wakes a blocked read with a shutdown and never closes
// the connection from the stopping thread, so the reader's read, its buffers and its close never race a second close
// (kind E2E: "close() failed: Bad file descriptor" in the reader thread on every seed, once followed by the heap abort
// "corrupted size vs. prev_size" in the replacement flared).
class close_watch_conn : public fake_conn {
public:
	close_watch_conn(fake_server* s, pthread_t stopper, int* closes, int* by_stopper):
		fake_conn(s), _stopper(stopper), _closes(closes), _by_stopper(by_stopper) { }
	virtual int close() {
		__sync_fetch_and_add(this->_closes, 1);
		if (pthread_equal(pthread_self(), this->_stopper)) {
			__sync_fetch_and_add(this->_by_stopper, 1);
		}
		return fake_conn::close();
	}
private:
	pthread_t	_stopper;
	int*		_closes;
	int*		_by_stopper;
};

void test_stop_leaves_the_close_of_the_reader_s_own_connection_to_the_reader() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 20, 100);
	fake_server srv(f.src);
	int closes = 0, by_stopper = 0;
	const pthread_t me = pthread_self();
	config c = base_config(f);
	seed_wal_spool sp(c, [&]() -> shared_connection {
		return shared_connection(new close_watch_conn(&srv, me, &closes, &by_stopper));
	});
	cut_assert_equal_int(0, sp.start());
	const uint64_t latest = f.src->get_latest_sequence_number();
	// caught up: the reader holds its connection and waits for the next poll
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
	sp.stop();
	cut_assert_false(sp.failed());
	// the stopping thread closed nothing, and every connection the reader opened was closed once (by the reader)
	cppcut_assert_equal(0, by_stopper);
	cut_assert_true(srv.connects >= 1);
	cppcut_assert_equal(srv.connects, closes);
}

// A borrowed connection that breaks ends the attempt as source_lost at once (no reconnect: the session is the caller's).
void test_reader_on_a_borrowed_connection_that_breaks_fails_without_a_retry() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 20, 100);
	fake_server srv(f.src);
	srv.cut = [](int idx, const string&) { return idx >= 1; };
	shared_connection shared(new fake_conn(&srv));
	config c = base_config(f);
	c.borrowed = true;
	c.transport_retries = 0;
	c.slice_batches = 3;
	seed_wal_spool sp(c, [shared]() { return shared; });
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	sp.stop();
	cut_assert_true(sp.reason().compare(0, strlen(kReasonSourceLost), kReasonSourceLost) == 0);
	cppcut_assert_equal(0, srv.connects);
	cppcut_assert_equal(static_cast<size_t>(2), srv.request_count());
}

void test_reader_groups_by_bytes_and_by_age() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 40, 200);
	fake_server srv(f.src);
	{	// a small group: many segments, each a whole number of records, none over the bound by more than one record
		config c = base_config(f);
		c.group_bytes = 2000;
		c.group_ms = 60000;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		const uint64_t latest = f.src->get_latest_sequence_number();
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head >= latest - 4; }, 5000));
		sp.stop();
		cut_assert_true(sp.snapshot().segments_written > 3);
		cppcut_assert_equal(latest, sp.snapshot().durable_head);
		sp.cleanup();
	}
	{	// a big group but a short age: the group is cut by time
		fake_server srv(f.src);
		config c = base_config(f);
		c.group_bytes = 1ULL << 30;
		c.group_ms = 80;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		const uint64_t latest = f.src->get_latest_sequence_number();
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
		cut_assert_true(sp.snapshot().segments_written >= 1);
		// later writes are read without re-fetching what is not yet durable
		write_keys(f, 100, 5);
		const uint64_t latest2 = f.src->get_latest_sequence_number();
		cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest2; }, 5000));
		// the reader asks from its in-memory head: no request ever goes back to a position before an earlier one
		const vector<string> log = srv.log();
		uint64_t prev = 0;
		for (size_t i = 0; i < log.size(); i++) {
			const uint64_t at = strtoull(log[i].c_str() + strlen("repl_sync_wal "), NULL, 10);
			cut_assert_true(at >= prev);
			prev = at;
		}
		sp.stop();
		cppcut_assert_equal(latest2, sp.snapshot().durable_head);		// a stop writes what is whole in memory
	}
}

void test_reader_ignores_a_torn_tmp_and_lists_only_segments() {
	mkdir(spool_dir, 0700);
	FILE* fp = fopen((string(spool_dir) + "/00000000000000000101-00000000000000000102-0000000000001.wal.tmp").c_str(), "w");
	fputs("half a segment", fp);
	fclose(fp);
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
}

void test_reader_tails_the_source_while_it_keeps_writing() {
	fixture f;
	fixture_open(f, false);
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_ms = 30;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	for (int round = 0; round < 4; round++) {
		write_keys(f, round * 10, 10);
		const uint64_t latest = f.src->get_latest_sequence_number();
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
	}
	cut_assert_true(sp.snapshot().caught_up);
	cut_assert_false(sp.failed());
	sp.stop();
}

void test_reader_never_runs_over_the_ceiling_rate() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 30, 1000);
	fake_server srv(f.src);
	config c = base_config(f);
	c.slice_batches = 5;
	c.max_bps = 20000;		// ~30 KB of WAL: about 1.5 s
	seed_wal_spool sp(c, factory_for(&srv));
	const int64_t t0 = mono_ms();
	cut_assert_equal_int(0, sp.start());
	const uint64_t latest = f.src->get_latest_sequence_number();
	cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest; }, 15000));
	const int64_t took = mono_ms() - t0;
	const uint64_t bytes = sp.snapshot().wal_bytes;
	// the average rate stays within a slice of the ceiling
	cut_assert_true(static_cast<double>(bytes) / (took / 1000.0) <= 20000.0 * 1.6);
	sp.stop();
}
// }}}

// {{{ the reader: failure is named and complete
void test_reader_a_crc_flip_in_the_stream_aborts() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string& reply) -> string {
		// flip the last byte of the CRC of the 3rd batch
		size_t pos = 0;
		for (int i = 0; i < 3; i++) {
			pos = reply.find("BATCH ", pos + 1);
		}
		string r = reply;
		const size_t eol = r.find('\r', pos);
		r[eol - 1] = r[eol - 1] == '1' ? '2' : '1';
		return r;
	};
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonCrc, sp.reason().c_str());
	sp.stop();
	// nothing of the bad slice is in the spool
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
	cppcut_assert_equal(f.cp, sp.snapshot().head);
}

void test_reader_a_gap_in_the_stream_aborts() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string& reply) -> string {
		// drop the 2nd batch (LSN line, BATCH line, data, CRLF)
		size_t pos = 0;
		vector<size_t> lsn;
		while ((pos = reply.find("LSN ", pos)) != string::npos) {
			if (pos == 0 || reply[pos - 1] == '\n') lsn.push_back(pos);
			pos += 4;
		}
		return reply.substr(0, lsn[1]) + reply.substr(lsn[2]);
	};
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSeamGap, sp.reason().c_str());
	sp.stop();
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
}

void test_reader_the_head_is_gone_when_it_attaches_late() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string& reply) -> string {
		// the first batch is not served (the head of the range was purged before the reader attached) but the rest is
		size_t pos = 0;
		vector<size_t> lsn;
		while ((pos = reply.find("LSN ", pos)) != string::npos) {
			if (pos == 0 || reply[pos - 1] == '\n') lsn.push_back(pos);
			pos += 4;
		}
		return reply.substr(0, lsn[0]) + reply.substr(lsn[1]);
	};
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSeamGap, sp.reason().c_str());
	sp.stop();
}

void test_reader_identity_change_midstream_aborts() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 5);
	fake_server srv(f.src);
	srv.tamper = [&](int idx, const string&, const string& reply) -> string {
		if (idx < 2) {
			return reply;
		}
		string r = reply;
		const size_t p = r.find(f.inc);
		if (p != string::npos) {
			r.replace(p, f.inc.size(), "another-copy");
		}
		return r;
	};
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSourceChanged, sp.reason().c_str());
	sp.stop();
}

void test_reader_wrong_epoch_in_the_request_is_refused_by_the_source() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 5);
	fake_server srv(f.src);
	config c = base_config(f);
	c.id.epoch = "an-epoch-that-is-not-the-sources";
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_true(sp.reason() == kReasonEpochMismatch || sp.reason() == kReasonSourceChanged);
	sp.stop();
}

void test_reader_unknown_seed_and_lost_wal_and_retiring_are_named() {
	struct { const char* error; const char* reason; } cases[] = {
		{ "seed_unknown", kReasonSeedUnknown },
		{ "lsn_purged", kReasonWalLost },
		{ "lsn_ahead", kReasonLsnAhead },
	};
	for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		fixture f;
		fixture_open(f, false);
		write_keys(f, 0, 3);
		fake_server srv(f.src);
		const string err = cases[i].error;
		srv.tamper = [err](int, const string&, const string&) -> string { return "SERVER_ERROR " + err + "\r\n"; };
		config c = base_config(f);
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
		cut_assert_equal_string(cases[i].reason, sp.reason().c_str());
		sp.stop();
		fixture_close(f);
	}
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 3);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string& r) -> string { return r.substr(0, r.rfind("END")) + "TAIL_END 99\r\nEND\r\n"; };
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSourceRetired, sp.reason().c_str());
	sp.stop();
}

// The master's serve ends with its last snapshot byte and its token goes with it, while the reader still runs (the receiver's
// verification, commit and replay follow). A seed_unknown after a slice was served is that end, not a fault: the reader goes
// on with plain requests (no token) from its position, WITHOUT failing, until the owner stops it. Before the first slice the
// same answer still fails closed.
void test_reader_serve_ended_after_a_slice_continues_plain() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 30);
	fake_server srv(f.src);
	// the first request is served for real; the serve is over for every request that still names the token
	srv.tamper = [](int idx, const string& req, const string& reply) -> string {
		return idx >= 1 && req.find(" seed ") != string::npos ? string("SERVER_ERROR seed_unknown\r\n") : reply;
	};
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().head >= f.cp + 30; }, 5000));
	const uint64_t head1 = sp.snapshot().head;
	// the reader is still running, and takes what is written after the serve ended
	cut_assert_true(sp.running());
	cut_assert_false(sp.failed());
	write_keys(f, 100, 10);
	cut_assert_true(wait_until([&]() { return sp.snapshot().head > head1; }, 5000));
	cut_assert_true(sp.running());
	cut_assert_false(sp.failed());
	cut_assert_equal_string("", sp.reason().c_str());
	// no request after the refusal names the token
	const vector<string> log = srv.log();
	cut_assert_true(log.size() > 2);
	cut_assert_true(log[0].find(" seed ") != string::npos);
	cut_assert_true(log[log.size() - 1].find(" seed ") == string::npos);
	sp.stop();
	const spool_stats st = sp.snapshot();
	cppcut_assert_equal(st.head, st.durable_head);		// what was received is whole on disk
	fixture_close(f);
}

// After the serve ended the reader's plain requests keep the strict checks: a purged position or a changed source fails it.
void run_reader_after_serve_fails_closed(const char* answer, const char* want_reason) {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 30);
	fake_server srv(f.src);
	srv.tamper = [answer](int idx, const string& req, const string& reply) -> string {
		if (req.find(" seed ") != string::npos) {
			return idx >= 1 ? string("SERVER_ERROR seed_unknown\r\n") : reply;
		}
		return idx >= 4 ? string(answer) : reply;
	};
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(want_reason, sp.reason().c_str());
	// it did get past the end of the serve first
	cut_assert_true(sp.snapshot().slices >= 2);
	sp.stop();
	fixture_close(f);
}

void test_reader_after_serve_end_still_fails_closed_on_lsn_purged() {
	run_reader_after_serve_fails_closed("SERVER_ERROR lsn_purged\r\n", kReasonWalLost);
}

void test_reader_after_serve_end_still_fails_closed_on_identity_change() {
	run_reader_after_serve_fails_closed("SERVER_ERROR identity_changed\r\n", kReasonSourceChanged);
}

// a plain request that is answered seed_unknown is a fault, not another serve end (no endless retry)
void test_reader_plain_request_answered_seed_unknown_fails() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 30);
	fake_server srv(f.src);
	srv.tamper = [](int idx, const string&, const string& reply) -> string {
		return idx >= 1 ? string("SERVER_ERROR seed_unknown\r\n") : reply;
	};
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSeedUnknown, sp.reason().c_str());
	sp.stop();
	fixture_close(f);
}

void test_reader_unknown_seed_before_any_slice_still_fails_closed() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 5);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string&) -> string { return "SERVER_ERROR seed_unknown\r\n"; };
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSeedUnknown, sp.reason().c_str());
	sp.stop();
	fixture_close(f);
}

// ended_unattached() is exactly "seed_unknown before the first slice": that alone does not end a transfer. After a slice the
// same answer is the end of the serve (the reader goes on); every other failure stays a failure.
void test_reader_ended_unattached_only_for_seed_unknown_before_the_first_slice() {
	struct { const char* error; int served; bool failed; bool unattached; } cases[] = {
		{ "seed_unknown", 0, true, true },
		{ "seed_unknown", 1, false, false },
		{ "lsn_purged", 0, true, false },
		{ "epoch_mismatch", 0, true, false },
		{ "identity_changed", 0, true, false },
	};
	for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		fixture f;
		fixture_open(f, false);
		write_keys(f, 0, 30);
		fake_server srv(f.src);
		const string err = cases[i].error;
		const int served = cases[i].served;
		srv.tamper = [err, served](int idx, const string& req, const string& reply) -> string {
			return idx >= served && req.find(" seed ") != string::npos ? "SERVER_ERROR " + err + "\r\n" : reply;
		};
		config c = base_config(f);
		c.slice_batches = 5;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_false(sp.ended_unattached());
		cut_assert_equal_int(0, sp.start());
		if (cases[i].failed) {
			cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
		} else {
			cut_assert_true(wait_until([&]() { return sp.snapshot().head >= f.cp + 30; }, 5000));
			cut_assert_false(sp.failed());
		}
		cppcut_assert_equal(cases[i].unattached, sp.ended_unattached());
		cppcut_assert_equal(cases[i].failed && !cases[i].unattached, reader_ends_transfer(sp));
		sp.stop();
		fixture_close(f);
	}
}

void test_reader_reconnects_and_keeps_its_position_then_gives_up() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 20);
	fake_server srv(f.src);
	// the 2nd and the 3rd request lose their connection: the reader asks again from the same position
	srv.cut = [](int idx, const string&) -> bool { return idx == 1 || idx == 2; };
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	const uint64_t latest = f.src->get_latest_sequence_number();
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
	cut_assert_false(sp.failed());
	const vector<string> log = srv.log();
	cppcut_assert_equal(log[1].substr(0, log[1].find(" ", 15)), log[2].substr(0, log[2].find(" ", 15)));	// the same position again
	cut_assert_true(srv.connects >= 3);
	sp.stop();
	{
		string e0;
		cut_assert_true(read_spool(spool_dir, e0).size() > 0);
	}
	// the source never comes back: after transport_retries the attempt ends as source_lost
	fake_server dead(f.src);
	dead.refuse_connect = [](int) -> bool { return true; };
	config d = base_config(f);
	d.dir = string(spool_dir) + "_dead";
	d.transport_retries = 2;
	seed_wal_spool sd(d, factory_for(&dead));
	cut_assert_equal_int(0, sd.start());
	cut_assert_true(wait_until([&]() { return sd.failed(); }, 5000));
	cut_assert_true(sd.reason().find(kReasonSourceLost) == 0);
	cppcut_assert_equal(3, dead.connects);
	sd.cleanup();
	// and with no retries (the dial control connection) at the first loss
	fake_server dead0(f.src);
	dead0.refuse_connect = [](int) -> bool { return true; };
	config e = base_config(f);
	e.dir = string(spool_dir) + "_dead0";
	e.transport_retries = 0;
	seed_wal_spool se(e, factory_for(&dead0));
	cut_assert_equal_int(0, se.start());
	cut_assert_true(wait_until([&]() { return se.failed(); }, 5000));
	cppcut_assert_equal(1, dead0.connects);
	se.cleanup();
}

void test_reader_a_slow_spool_disk_aborts() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_ms = 20;
	c.max_lag_ms = 150;
	// the seam that slows the spool's fsync (the E2E seam of the design is this hook driven by a file)
	c.before_flush = []() { usleep(400000); };
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_equal_string(kReasonSpoolDiskSlow, sp.reason().c_str());
	sp.stop();
}

void test_reader_a_spool_write_error_aborts() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_ms = 20;
	c.before_flush = []() { if (system((string("rm -rf ") + spool_dir).c_str()) != 0) { } };		// the directory vanishes under the reader
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	cut_assert_true(sp.reason().find(kReasonSpoolIo) == 0);
	sp.stop();
}
// }}}

// {{{ the directory: fresh attempt, restart with a spool on disk, cleanup
void test_spool_fresh_attempt_removes_an_older_attempts_segments() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	{
		config c = base_config(f);
		c.group_bytes = 500;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == f.src->get_latest_sequence_number(); }, 5000));
		sp.stop();
	}
	cut_assert_true(spool_files(spool_dir).size() > 0);
	FILE* fp = fopen((string(spool_dir) + "/00000000000000000001-00000000000000000002-0000000000001.wal.tmp").c_str(), "w");
	fputs("torn", fp);
	fclose(fp);
	// a new attempt (a new cp_seq): nothing of the old spool survives
	write_keys(f, 100, 5);
	set_key(f.src, "cp2", "x");
	const uint64_t cp2 = f.src->get_latest_sequence_number();
	write_keys(f, 200, 3);
	config c = base_config(f);
	c.cp_seq = cp2;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == f.src->get_latest_sequence_number(); }, 5000));
	sp.stop();
	string err;
	vector<wal_archive::record> r = read_spool(spool_dir, err);
	cppcut_assert_equal(string(""), err);
	cppcut_assert_equal(cp2 + 1, r.front().lsn);
	DIR* d = opendir(spool_dir);
	struct dirent* e;
	while ((e = readdir(d)) != NULL) {
		cut_assert_true(string(e->d_name).find(".tmp") == string::npos);
	}
	closedir(d);
}

void test_spool_directory_that_is_not_ours_is_refused() {
	fixture f;
	fixture_open(f, false);
	fake_server srv(f.src);
	mkdir(spool_dir, 0700);
	FILE* fp = fopen((string(spool_dir) + "/precious.db").c_str(), "w");
	fputs("not a spool", fp);
	fclose(fp);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(-1, sp.start());
	cut_assert_equal_string(kReasonSpoolDirty, sp.reason().c_str());
	cut_assert_equal_int(0, access((string(spool_dir) + "/precious.db").c_str(), F_OK));
	// and cleanup never removes what it did not write
	sp.cleanup();
	cut_assert_equal_int(0, access((string(spool_dir) + "/precious.db").c_str(), F_OK));
}

void test_spool_restart_with_a_spool_on_disk_continues_from_its_head() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 30);
	fake_server srv(f.src);
	uint64_t head1 = 0;
	{
		config c = base_config(f);
		c.group_bytes = 1500;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == f.src->get_latest_sequence_number(); }, 5000));
		sp.stop();
		head1 = sp.snapshot().durable_head;
	}
	const size_t segments = spool_files(spool_dir).size();
	cut_assert_true(segments > 1);
	// the process restarts (a restart during the replay, §5.3b); the source has moved on
	write_keys(f, 100, 10);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv2(f.src);
	config c = base_config(f);
	c.resume = true;
	c.resume_from = f.cp;		// the copy's cursor: nothing applied yet
	seed_wal_spool sp(c, factory_for(&srv2));
	cut_assert_equal_int(0, sp.start());
	cppcut_assert_equal(head1, sp.snapshot().head);
	cut_assert_true(sp.snapshot().spool_bytes > 0);
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 5000));
	// the reader asked for the spool's head, not for the checkpoint again
	cppcut_assert_equal(format_wal_request(head1, f.mid, f.epoch, c.slice_batches, c.slice_bytes, c.token), srv2.log()[0]);
	sp.stop();
	string err;
	vector<wal_archive::record> r = read_spool(spool_dir, err);
	cppcut_assert_equal(string(""), err);
	uint64_t next = f.cp + 1;
	for (size_t i = 0; i < r.size(); i++) {
		cppcut_assert_equal(next, r[i].lsn);
		next = r[i].last_lsn() + 1;
	}
	cppcut_assert_equal(latest + 1, next);
}

void test_spool_restart_with_the_spool_gone_reads_from_the_cursor() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	const uint64_t cursor = f.src->get_latest_sequence_number();
	write_keys(f, 50, 5);
	fake_server srv(f.src);
	config c = base_config(f);
	c.resume = true;
	c.resume_from = cursor;		// the copy's cursor, the spool is gone
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == f.src->get_latest_sequence_number(); }, 5000));
	cppcut_assert_equal(format_wal_request(cursor, f.mid, f.epoch, c.slice_batches, c.slice_bytes, c.token), srv.log()[0]);
	sp.stop();
	string err;
	cppcut_assert_equal(cursor + 1, read_spool(spool_dir, err).front().lsn);
}

void test_spool_resume_refuses_a_hole_or_another_identity() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 30, 200);
	fake_server srv(f.src);
	{
		config c = base_config(f);
		c.group_bytes = 1500;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == f.src->get_latest_sequence_number(); }, 5000));
		sp.stop();
	}
	vector<string> names = spool_files(spool_dir);
	cut_assert_true(names.size() > 2);
	{	// another identity than the one the stream pins
		config c = base_config(f);
		c.resume = true;
		c.resume_from = f.cp;
		c.id.master_id = "somebody-else";
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(-1, sp.start());
		cut_assert_true(sp.reason().find("another identity") != string::npos);
	}
	{	// a hole: a middle segment is missing
		cut_assert_equal_int(0, unlink((string(spool_dir) + "/" + names[1]).c_str()));
		config c = base_config(f);
		c.resume = true;
		c.resume_from = f.cp;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(-1, sp.start());
		cut_assert_true(sp.reason().find("hole") != string::npos);
	}
	{	// a spool that starts after the copy's position
		config c = base_config(f);
		c.resume = true;
		c.resume_from = f.cp - 1;
		unlink((string(spool_dir) + "/" + names[0]).c_str());
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(-1, sp.start());
	}
}

void test_spool_cleanup_removes_the_attempt() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == f.src->get_latest_sequence_number(); }, 5000));
	cut_assert_equal_int(0, access(spool_dir, F_OK));
	sp.cleanup();
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	cppcut_assert_equal(static_cast<uint64_t>(0), sp.snapshot().spool_bytes);
}

void test_spool_stop_is_prompt_when_the_source_is_silent() {
	fixture f;
	fixture_open(f, false);
	fake_server srv(f.src);
	config c = base_config(f);
	c.poll_ms = 100000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().slices >= 1; }, 5000));
	const int64_t t0 = mono_ms();
	sp.stop();
	cut_assert_true(mono_ms() - t0 < 2000);
}
// }}}

// {{{ pressure: the spool fills, the reader pauses, nothing is dropped, a purge is found at once
// A spool whose cap is a few segments: it pauses, never drops, resumes when the replay frees space.
void test_pressure_spool_fills_pauses_and_resumes_after_the_replay() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 200, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 4000;
	c.cap_bytes = 30000;
	c.slice_batches = 10;
	c.probe_ms = 100000;		// no probe in this test: pausing means not asking
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 10000));
	// the reader asks for nothing while it is paused
	usleep(100000);
	const size_t asked = srv.request_count();
	const spool_stats p = sp.snapshot();
	usleep(300000);
	cppcut_assert_equal(asked, srv.request_count());
	cut_assert_true(sp.snapshot().paused_ms > 0);
	cut_assert_true(p.head < latest);
	// the cap is held to within one batch, and what is held is durable and contiguous
	cut_assert_true(p.spool_bytes + p.mem_bytes <= c.cap_bytes + 2000);
	cppcut_assert_equal(p.head, p.durable_head);
	// the live copy is untouched until the replay: the staging copy is at the checkpoint
	cppcut_assert_equal(f.cp, f.stg->get_repl_last_lsn());
	cut_assert_false(sp.failed());
	// the replay frees space; the reader resumes; at the end the copy has everything
	uint64_t rounds = 0;
	while (f.stg->get_repl_last_lsn() < latest && rounds++ < 200) {
		replay_result r = sp.replay_round(f.stg, f.stg_inc);
		cppcut_assert_equal(static_cast<int>(replay_result::progressed), static_cast<int>(r.st));
		cut_assert_false(sp.failed());
		usleep(20000);
	}
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	cut_assert_true(rounds > 1);
	cppcut_assert_equal(static_cast<uint32_t>(f.src->count() - 1), f.stg->count());
	for (int i = 0; i < 200; i += 17) {
		char k[32];
		snprintf(k, sizeof(k), "w%08d", i);
		string v;
		cut_assert_equal_int(0, get_key(f.stg, k, v));
		cppcut_assert_equal(string(300, 'v'), v);
	}
	cut_assert_true(wait_until([&]() { return sp.converged_at(f.stg->get_repl_last_lsn()); }, 5000));
	sp.stop();
}

// The reader is behind, the source purges its position: the pause finds out on the next probe, the attempt
// aborts while the transfer is still running, and the live copy is untouched.
void test_pressure_reader_behind_lsn_purged_is_found_during_the_pause() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 100, 300);
	fake_server srv(f.src);
	// the source answers lsn_purged to any request after the 8th (by then the reader is paused on a full spool: only probes ask) (its archive moved on while the reader was paused)
	srv.tamper = [](int idx, const string&, const string& reply) -> string {
		return idx >= 8 ? string("SERVER_ERROR lsn_purged\r\n") : reply;
	};
	config c = base_config(f);
	c.group_bytes = 4000;
	c.cap_bytes = 20000;
	c.slice_batches = 10;
	c.probe_ms = 60;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 10000));
	cut_assert_equal_string(kReasonWalLost, sp.reason().c_str());
	// it was found by a probe while paused (the reader was full when it asked)
	cut_assert_true(sp.snapshot().probes >= 1);
	cut_assert_true(sp.snapshot().paused_ms > 0);
	sp.stop();
	// the live copy is as it was
	cppcut_assert_equal(f.cp, f.stg->get_repl_last_lsn());
	cppcut_assert_equal(static_cast<uint32_t>(0), f.stg->count());
	// the attempt's spool goes with it
	sp.cleanup();
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
}

// The probe of a pause discards its answer: a healthy source gives the reader no record out of order or twice.
void test_pressure_probe_keeps_the_pause_and_the_position() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 100, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 4000;
	c.cap_bytes = 20000;
	c.probe_ms = 30;
	int keepalives = 0;
	c.keepalive = [&keepalives]() { keepalives++; };
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 10000));
	cut_assert_true(wait_until([&]() { return sp.snapshot().probes >= 3; }, 5000));
	const spool_stats p = sp.snapshot();
	cut_assert_false(sp.failed());
	cut_assert_true(keepalives >= 3);
	// the probes asked at the head, for one batch of at most one byte's worth
	const vector<string> log = srv.log();
	const string probe = format_wal_request(p.head, f.mid, f.epoch, 1, 1, c.token);
	size_t seen = 0;
	for (size_t i = 0; i < log.size(); i++) {
		if (log[i].find(" 1 1 seed ") != string::npos) {
			seen++;
			cppcut_assert_equal(probe.substr(0, probe.find(' ', 16)), log[i].substr(0, log[i].find(' ', 16)));
		}
	}
	cut_assert_true(seen >= 3);
	// no record was kept or counted for a probe
	cppcut_assert_equal(p.head, sp.snapshot().head);
	cppcut_assert_equal(p.wal_bytes, sp.snapshot().wal_bytes);
	// drain and compare: every record once, in order
	while (f.stg->get_repl_last_lsn() < latest) {
		replay_result r = sp.replay_round(f.stg, f.stg_inc);
		cppcut_assert_equal(static_cast<int>(replay_result::progressed), static_cast<int>(r.st));
		usleep(10000);
	}
	cppcut_assert_equal(static_cast<uint32_t>(f.src->count() - 1), f.stg->count());
	sp.stop();
}

// free space or MemAvailable is measured again while the reader runs: the cap in force follows the medium
void test_pressure_recheck_of_free_space_pauses_and_resumes() {
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 100, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	// the medium: a device of `device` bytes that the spool's own files fill, so free = device - what the spool holds on disk
	volatile uint64_t device = (100ULL << 20) + 6000;		// 6000 bytes above the reserve
	config c = base_config(f);
	c.group_bytes = 3000;
	c.probe_ms = 100000;
	c.recheck_ms = 10;
	c.slice_batches = 5;
	c.reserve = []() -> uint64_t { return 100ULL << 20; };
	c.space = [&device]() -> space_info {
		space_info s;
		s.ok = true;
		const uint64_t held = dir_bytes(spool_dir);
		s.free_bytes = device > held ? device - held : 0;
		return s;
	};
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 10000));
	const spool_stats p = sp.snapshot();
	cut_assert_true(p.head < latest);
	// the room above the reserve was filled, within the group in flight and one slice
	cut_assert_true(p.spool_bytes >= 6000);
	cut_assert_true(p.spool_bytes + p.mem_bytes <= 16000);		// and not the 37 KB of the whole WAL
	const size_t asked = srv.request_count();
	usleep(200000);
	cppcut_assert_equal(asked, srv.request_count());
	// the medium shrinks under what is held: the reader stays paused, nothing is dropped
	device = 50ULL << 20;
	usleep(100000);
	cut_assert_true(sp.snapshot().paused);
	cppcut_assert_equal(p.head, sp.snapshot().head);
	// the medium recovers: the reader resumes and finishes
	device = 1ULL << 40;
	cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest; }, 10000));
	cut_assert_false(sp.snapshot().paused);
	sp.stop();
	cppcut_assert_equal(latest, sp.snapshot().durable_head);
	string err;
	vector<wal_archive::record> r = read_spool(spool_dir, err);
	cppcut_assert_equal(string(""), err);
	uint64_t next = f.cp + 1;
	for (size_t i = 0; i < r.size(); i++) {
		cppcut_assert_equal(next, r[i].lsn);
		next = r[i].last_lsn() + 1;
	}
	cppcut_assert_equal(latest + 1, next);
}

// RAM-backed spool: the cap comes from MemAvailable, and the recheck follows MemAvailable
void test_pressure_ram_backed_spool_is_capped_by_memory() {
	const uint64_t MiB = 1ULL << 20;
	space_info s;
	s.ok = true;
	s.ram_backed = true;
	s.mem_available = 2000 * MiB;
	s.free_bytes = 2000 * MiB;
	// the auto cap at start is a tenth of MemAvailable, or the configured value if that is smaller
	cppcut_assert_equal(200 * MiB, auto_cap_ram(s.mem_available, 0));
	cppcut_assert_equal(64 * MiB, auto_cap_ram(s.mem_available, 64 * MiB));
	// then memory is taken by something else: with a 1 GiB reserve and 1.001 GiB available the spool may grow by 1 MiB only
	cppcut_assert_equal(10 * MiB + 1 * MiB, effective_cap(200 * MiB, 10 * MiB, 1025 * MiB, 1024 * MiB));
}

// the RAM-backed medium is bounded by the pod's cgroup: full -> pause, never drop; the room is read again each time
void test_pressure_cgroup_bounded_ram_spool_pauses_and_never_drops() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 100, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	// the pod's limit is 100 GiB (margin 10 GiB); the host has 1 TiB available. memory.current is the rest of the pod
	// (`other`) plus what the spool holds: a tmpfs file is charged to the pod.
	const uint64_t limit = 100 * GiB;
	const uint64_t margin = cgroup_margin(limit);
	volatile uint64_t other = limit - margin - 6000;		// 6000 bytes of room for the spool
	cg_proc_write("0::/pod\n");
	cg_put("/pod", "memory.max", cgnum(limit));
	config c = base_config(f);
	c.group_bytes = 3000;
	c.probe_ms = 100000;
	c.recheck_ms = 10;
	c.slice_batches = 5;
	c.space = [&other]() -> space_info {
		cg_put("/pod", "memory.current", cgnum(other + dir_bytes(spool_dir)));
		return ram_space(1024 * GiB, 1024 * GiB);
	};
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 10000));
	const spool_stats p = sp.snapshot();
	cut_assert_true(p.head < latest);
	cut_assert_true(p.spool_bytes >= 6000);
	cut_assert_true(p.spool_bytes + p.mem_bytes <= 16000);		// the cgroup's room, not the host's terabyte
	cut_assert_true(p.pause_reason.empty());
	const size_t asked = srv.request_count();
	usleep(200000);
	cppcut_assert_equal(asked, srv.request_count());
	// the rest of the pod grows into the margin: room 0, still paused, nothing dropped
	other = limit - margin + 1;
	usleep(100000);
	cut_assert_true(sp.snapshot().paused);
	cppcut_assert_equal(p.head, sp.snapshot().head);
	// the pod's memory is given back: the reader resumes and finishes
	other = 1 * GiB;
	cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest; }, 10000));
	sp.stop();
	cppcut_assert_equal(latest, sp.snapshot().durable_head);
	string err;
	vector<wal_archive::record> r = read_spool(spool_dir, err);
	cppcut_assert_equal(string(""), err);
	uint64_t next = f.cp + 1;
	for (size_t i = 0; i < r.size(); i++) {
		cppcut_assert_equal(next, r[i].lsn);
		next = r[i].last_lsn() + 1;
	}
	cppcut_assert_equal(latest + 1, next);
	cg_rm();
}

// a RAM medium whose room cannot be read: the reader never grows (room 0), the reason is named; it resumes when readable
void test_pressure_ram_room_unreadable_pauses_with_a_named_reason() {
	const uint64_t GiB = 1ULL << 30;
	cg_rm();
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 50, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	cg_proc_write("0::/pod\n");		// no memory.max yet: unreadable
	cg_mkdirs("/pod");
	config c = base_config(f);
	c.probe_ms = 100000;
	c.recheck_ms = 10;
	c.space = []() -> space_info { return ram_space(64 * GiB, 64 * GiB); };
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 10000));
	usleep(100000);
	spool_stats p = sp.snapshot();
	cut_assert_true(p.paused);
	cppcut_assert_equal(string(kReasonRamCgroupUnreadable), p.pause_reason);
	cppcut_assert_equal(f.cp, p.head);
	cppcut_assert_equal(static_cast<uint64_t>(0), p.spool_bytes + p.mem_bytes);
	cppcut_assert_equal(static_cast<uint64_t>(0), srv.request_count());
	cut_assert_false(sp.failed());
	// readable again: it goes on
	cg_put("/pod", "memory.max", "max\n");
	cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest; }, 10000));
	cut_assert_true(sp.snapshot().pause_reason.empty());
	sp.stop();
	cg_rm();
}
// }}}

// {{{ replay onto a staged copy
void test_replay_applies_the_spool_and_deletes_after_the_cursor_is_durable() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 150, 100);
	for (int i = 0; i < 10; i++) {
		char k[32];
		snprintf(k, sizeof(k), "w%08d", i * 3);
		storage::entry e;
		e.key = k;
		e.version = 0;
		storage::result r;
		cut_assert_equal_int(0, f.src->remove(e, r, storage::behavior_skip_version));
	}
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 5000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	const size_t segments = spool_files(spool_dir).size();
	cut_assert_true(segments > 2);
	cut_assert_true(sp.snapshot().spool_bytes > 0);
	replay_result r = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::progressed), static_cast<int>(r.st));
	cppcut_assert_equal(latest, r.cursor);
	cppcut_assert_equal(static_cast<uint64_t>(segments), r.segments);
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	// the count moved with the batches exactly as a live follower's would
	cppcut_assert_equal(f.src->count() - 1, f.stg->count());
	string v;
	cut_assert_equal_int(-1, get_key(f.stg, "w00000003", v));
	cut_assert_equal_int(0, get_key(f.stg, "w00000004", v));
	// segments are gone and the accounting followed
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
	cppcut_assert_equal(static_cast<uint64_t>(0), sp.snapshot().spool_bytes);
	// a second round has nothing to do
	replay_result r2 = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::progressed), static_cast<int>(r2.st));
	cppcut_assert_equal(static_cast<uint64_t>(0), r2.batches);
}

void test_replay_a_hole_between_segments_leaves_a_valid_prefix() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 60, 100);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 1200;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	vector<string> names = spool_files(spool_dir);
	cut_assert_true(names.size() >= 4);
	cut_assert_equal_int(0, unlink((string(spool_dir) + "/" + names[2]).c_str()));
	replay_result r = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::failed), static_cast<int>(r.st));
	cut_assert_equal_string(kReasonSeamGap, r.reason.c_str());
	// the first two segments are applied, the copy is valid up to its cursor and the later ones are untouched
	uint64_t f1 = 0, l1 = 0;
	sscanf(names[1].c_str(), "%llu-%llu", (unsigned long long*)&f1, (unsigned long long*)&l1);
	cppcut_assert_equal(l1, f.stg->get_repl_last_lsn());
	cppcut_assert_equal(l1, r.cursor);
	cppcut_assert_equal(static_cast<size_t>(names.size() - 3), spool_files(spool_dir).size());
}

void test_replay_a_bit_flip_on_the_spool_disk_is_an_abort_not_an_apply() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 30, 100);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 100000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	vector<string> names = spool_files(spool_dir);
	cppcut_assert_equal(static_cast<size_t>(1), names.size());
	const string path = string(spool_dir) + "/" + names[0];
	FILE* fp = fopen(path.c_str(), "r+b");
	fseek(fp, -200, SEEK_END);
	int ch = fgetc(fp);
	fseek(fp, -200, SEEK_END);
	fputc(ch ^ 0x40, fp);
	fclose(fp);
	replay_result r = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::failed), static_cast<int>(r.st));
	cut_assert_true(r.reason.find("spool_corrupt") == 0);
	// nothing of the damaged segment was applied, and it is still there for diagnosis
	cppcut_assert_equal(f.cp, f.stg->get_repl_last_lsn());
	cppcut_assert_equal(static_cast<uint32_t>(0), f.stg->count());
	cppcut_assert_equal(static_cast<size_t>(1), spool_files(spool_dir).size());
}

void test_replay_a_segment_of_another_identity_is_refused() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 5);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	// rewrite the segment under another lineage
	vector<string> names = spool_files(spool_dir);
	wal_archive::identity id;
	vector<wal_archive::record> recs;
	string err;
	cut_assert_equal_int(0, wal_archive::read_segment(string(spool_dir) + "/" + names[0], id, recs, err));
	unlink((string(spool_dir) + "/" + names[0]).c_str());
	id.master_id = "another-lineage";
	string path;
	cut_assert_equal_int(0, wal_archive::write_segment(spool_dir, id, recs, 1, path, err));
	replay_result r = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::failed), static_cast<int>(r.st));
	cut_assert_equal_string(kReasonSourceChanged, r.reason.c_str());
	cppcut_assert_equal(f.cp, f.stg->get_repl_last_lsn());
}

void test_replay_resumes_in_the_middle_of_a_segment() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 40, 100);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 1ULL << 30;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	cppcut_assert_equal(static_cast<size_t>(1), spool_files(spool_dir).size());
	// the copy had applied the first 10 batches when the process died (the segment is still whole on disk)
	vector<pair<uint64_t, rocksdb::WriteBatch> > ups;
	cut_assert_equal_int(0, f.src->get_updates_since(f.cp, ups, 10, 0, NULL, f.cp));
	uint64_t ap = 0, sk = 0;
	storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
	cut_assert_equal_int(0, f.stg->apply_wal_batches(f.epoch, f.stg_inc, ups, ap, sk, why));
	const uint64_t mid = f.stg->get_repl_last_lsn();
	cut_assert_true(mid > f.cp && mid < latest);
	replay_result r = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::progressed), static_cast<int>(r.st));
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	cppcut_assert_equal(f.src->count() - 1, f.stg->count());
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
}

void test_replay_a_segment_at_or_below_the_cursor_is_dropped_once_the_cursor_is_durable() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 30, 100);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 1500;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	// the copy got everything by another path (the live follower after a hand-over of the spool)
	vector<pair<uint64_t, rocksdb::WriteBatch> > ups;
	cut_assert_equal_int(0, f.src->get_updates_since(f.cp, ups, 0, 0, NULL, f.cp));
	uint64_t ap = 0, sk = 0;
	storage_rocksdb::apply_outcome why = storage_rocksdb::apply_applied;
	cut_assert_equal_int(0, f.stg->apply_wal_batches(f.epoch, f.stg_inc, ups, ap, sk, why));
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	replay_result r = sp.replay_round(f.stg, f.stg_inc);
	cppcut_assert_equal(static_cast<int>(replay_result::progressed), static_cast<int>(r.st));
	cppcut_assert_equal(static_cast<uint64_t>(0), r.batches);		// nothing applied twice
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
	cppcut_assert_equal(f.src->count() - 1, f.stg->count());
}

void test_replay_refuses_another_copy_incarnation() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 5);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	replay_result r = sp.replay_round(f.stg, "an-incarnation-that-is-not-the-copys");
	cppcut_assert_equal(static_cast<int>(replay_result::failed), static_cast<int>(r.st));
	cut_assert_equal_string(kReasonSourceChanged, r.reason.c_str());
	cppcut_assert_equal(f.cp, f.stg->get_repl_last_lsn());
}
// }}}

// {{{ measurement: the spool's bytes per write, and the recheck, written into the PR
// A spool of single-key writes of `value` bytes: the bytes on disk per write, against the raw batch bytes and the
// design's 715 B per write.
void test_measure_spool_bytes_per_write() {
	const size_t sizes[] = { 16, 128, 512, 2048 };
	for (size_t s = 0; s < sizeof(sizes) / sizeof(sizes[0]); s++) {
		fixture f;
		fixture_open(f, false);
		const int n = 400;
		write_keys(f, 0, n, sizes[s]);
		const uint64_t latest = f.src->get_latest_sequence_number();
		fake_server srv(f.src);
		config c = base_config(f);
		c.group_bytes = 1ULL << 20;
		seed_wal_spool sp(c, factory_for(&srv));
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 20000));
		sp.stop();
		const spool_stats st = sp.snapshot();
		const uint64_t disk = dir_bytes(spool_dir);
		cppcut_assert_equal(disk, st.spool_bytes);
		const double raw_per = static_cast<double>(st.wal_bytes) / st.records;
		const double disk_per = static_cast<double>(disk) / st.records;
		const double seq_per = static_cast<double>(latest - f.cp) / st.records;
		printf("seed_spool_bench: value=%zu B  records=%llu  sequences/record=%.2f  raw batch=%.1f B/record  on disk=%.1f B/record  overhead=%.1f B/record (%.1f %%)  segments=%llu\n",
			sizes[s], (unsigned long long)st.records, seq_per, raw_per, disk_per, disk_per - raw_per,
			100.0 * (disk_per - raw_per) / raw_per, (unsigned long long)st.segments_written);
		// the record line (LSN count time size crc) and the segment header/trailer are small against the batch
		cut_assert_true(disk_per - raw_per < 80.0);
		cut_assert_true(disk_per >= raw_per);
		cut_assert_true(raw_per > static_cast<double>(sizes[s]));
		sp.cleanup();
		fixture_close(f);
	}
}

// What the reader's recheck costs and what it reacts to: the free-space probe of a directory, repeated.
void test_measure_recheck_cost_and_reaction() {
	mkdir(spool_dir, 0700);
	const int rounds = 2000;
	struct timespec a, b;
	clock_gettime(CLOCK_MONOTONIC, &a);
	uint64_t acc = 0;
	for (int i = 0; i < rounds; i++) {
		acc += probe_space(spool_dir).free_bytes;
	}
	clock_gettime(CLOCK_MONOTONIC, &b);
	const double us = ((b.tv_sec - a.tv_sec) * 1e9 + (b.tv_nsec - a.tv_nsec)) / 1e3 / rounds;
	printf("seed_spool_bench: probe_space (statvfs + statfs + /proc/meminfo) = %.1f us per recheck (%llu)\n", us, (unsigned long long)(acc & 1));
	// at the default recheck of 5 s this is far below 1e-4 of one core
	cut_assert_true(us < 5000.0);

	// the reaction: with a recheck of 10 ms the reader's cap follows a medium that shrinks, within about one recheck
	fixture f;
	fixture_open(f, false);
	write_keys(f, 0, 300, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	volatile uint64_t free_bytes = 1ULL << 30;
	config c = base_config(f);
	c.group_bytes = 3000;
	c.recheck_ms = 10;
	c.probe_ms = 100000;
	c.slice_batches = 2;
	c.max_bps = 200000;		// a slow reader, so the shrink lands in the middle
	c.space = [&free_bytes]() -> space_info { space_info s; s.ok = true; s.free_bytes = free_bytes; return s; };
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().head > f.cp + 20; }, 10000));
	const int64_t t0 = mono_ms();
	free_bytes = 0;
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 5000));
	const int64_t react = mono_ms() - t0;
	const uint64_t held = sp.snapshot().spool_bytes + sp.snapshot().mem_bytes;
	printf("seed_spool_bench: the medium went to 0 free: the reader paused after %lld ms (recheck 10 ms, slice <= 2 batches); %llu bytes held, none dropped\n",
		(long long)react, (unsigned long long)held);
	cut_assert_true(react < 1000);
	const uint64_t head = sp.snapshot().head;
	usleep(150000);
	cppcut_assert_equal(head, sp.snapshot().head);
	free_bytes = 1ULL << 30;
	cut_assert_true(wait_until([&]() { return sp.snapshot().head == latest; }, 20000));
	sp.stop();
}
// }}}

// {{{ the transfer's watcher (PR 3): a reader that fails closes the snapshot connection at once and the watcher ends
void test_watch_reader_failure_closes_the_snapshot_connection_at_once() {
	shared_connection snap(new buffer_conn(""));
	cut_assert_true(snap->is_available());
	int failed = 0;
	reader_watch w([&failed]() { return __atomic_load_n(&failed, __ATOMIC_SEQ_CST) != 0; }, [snap]() { snap->close(); }, 10);
	cut_assert_true(w.start());
	usleep(100000);
	cut_assert_false(w.fired());
	cut_assert_true(snap->is_available());
	const int64_t t0 = mono_ms();
	__atomic_store_n(&failed, 1, __ATOMIC_SEQ_CST);
	cut_assert_true(wait_until([&]() { return w.fired(); }, 2000));
	cut_assert_true(mono_ms() - t0 < 1000);
	cut_assert_false(snap->is_available());
	w.stop();
	w.stop();
}

void test_watch_stopped_before_a_failure_does_not_close_the_connection() {
	shared_connection snap(new buffer_conn(""));
	int failed = 0;
	reader_watch w([&failed]() { return __atomic_load_n(&failed, __ATOMIC_SEQ_CST) != 0; }, [snap]() { snap->close(); }, 10);
	cut_assert_true(w.start());
	w.stop();
	__atomic_store_n(&failed, 1, __ATOMIC_SEQ_CST);
	usleep(100000);
	cut_assert_false(w.fired());
	cut_assert_true(snap->is_available());
}

void test_watch_calls_the_abort_once() {
	int calls = 0;
	reader_watch w([]() { return true; }, [&calls]() { __atomic_add_fetch(&calls, 1, __ATOMIC_SEQ_CST); }, 5);
	cut_assert_true(w.start());
	cut_assert_true(wait_until([&]() { return w.fired(); }, 2000));
	usleep(100000);
	w.stop();
	cppcut_assert_equal(1, calls);
}
// }}}

// {{{ drive_replay: the in-cluster rebuild's replay loop (design §6.1 steps 3-4; PR 4)
// Replay rounds onto the staging copy while the reader runs; converged when the copy has what the reader had; the reader is stopped.
void test_drive_converges_and_stops_the_reader_with_an_empty_spool() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 120, 200);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 5000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	int notes = 0;
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; }, [&notes](const spool_stats&) { notes++; }, 5);
	cppcut_assert_equal(static_cast<int>(drive_result::converged), static_cast<int>(r.st));
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	cppcut_assert_equal(latest, r.cursor);
	cut_assert_true(notes >= 1);
	cut_assert_false(sp.running());
	cut_assert_false(sp.failed());
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());		// every segment deleted after its cursor was durable
	cppcut_assert_equal(static_cast<uint32_t>(f.src->count() - 1), f.stg->count());
	for (int i = 0; i < 120; i += 13) {
		char k[32];
		snprintf(k, sizeof(k), "w%08d", i);
		string v;
		cut_assert_equal_int(0, get_key(f.stg, k, v));
		cppcut_assert_equal(string(200, 'v'), v);
	}
}

// Under writes: a writer keeps going while the copy replays; the copy converges with the reader (within the bound) and holds
// a contiguous prefix: every key up to its cursor, none after.
void test_drive_converges_while_the_source_is_written() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 50, 200);
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 4000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	int stop_writer = 0;
	int written = 50;
	std::thread writer([&]() {
		while (!__atomic_load_n(&stop_writer, __ATOMIC_SEQ_CST) && written < 400) {
			char k[32];
			snprintf(k, sizeof(k), "w%08d", written);
			set_key(f.src, k, string(200, 'v'));
			written++;
			usleep(2000);
		}
	});
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; }, std::function<void(const spool_stats&)>(), 5);
	__atomic_store_n(&stop_writer, 1, __ATOMIC_SEQ_CST);
	writer.join();
	cppcut_assert_equal(static_cast<int>(drive_result::converged), static_cast<int>(r.st));
	const uint64_t cur = f.stg->get_repl_last_lsn();
	cut_assert_true(cur > f.cp);
	cut_assert_true(cur <= f.src->get_latest_sequence_number());
	// a contiguous prefix: the keys of sequences cp+1..cur (one key per sequence here), none beyond
	for (uint64_t q = f.cp + 1; q <= cur; q += 7) {
		char k[32];
		snprintf(k, sizeof(k), "w%08d", static_cast<int>(q - f.cp - 1));
		string v;
		cut_assert_equal_int(0, get_key(f.stg, k, v));
	}
	char nk[32];
	snprintf(nk, sizeof(nk), "w%08d", static_cast<int>(cur - f.cp));
	string nv;
	cut_assert_true(get_key(f.stg, nk, nv) != 0);
	cppcut_assert_equal(static_cast<size_t>(0), spool_files(spool_dir).size());
}

// A small cap: the reader pauses on a full spool, the replay frees it, the loop converges; nothing was dropped.
void test_drive_converges_through_a_full_spool() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 200, 300);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 4000;
	c.cap_bytes = 30000;
	c.slice_batches = 10;
	c.probe_ms = 100000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	// let the spool fill first, so the loop starts from a paused reader
	cut_assert_true(wait_until([&]() { return sp.snapshot().paused; }, 10000));
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; }, std::function<void(const spool_stats&)>(), 5);
	cppcut_assert_equal(static_cast<int>(drive_result::converged), static_cast<int>(r.st));
	cut_assert_true(r.rounds > 1);
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	cppcut_assert_equal(static_cast<uint32_t>(f.src->count() - 1), f.stg->count());
}

// The master's serve ended under the reader and a token-less request is refused too (seed_unknown twice): that is a fault of the
// reader: the loop fails with its reason and the reader is stopped.
void test_drive_a_reader_refused_after_the_serve_fails_the_loop() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 40);
	fake_server srv(f.src);
	srv.tamper = [](int idx, const string&, const string& reply) -> string {
		return idx == 0 ? reply : string("SERVER_ERROR seed_unknown\r\n");
	};
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; }, std::function<void(const spool_stats&)>(), 5);
	cppcut_assert_equal(static_cast<int>(drive_result::failed), static_cast<int>(r.st));
	cut_assert_true(!r.reason.empty());
	cut_assert_false(sp.running());
	cut_assert_true(f.stg->get_repl_last_lsn() < f.src->get_latest_sequence_number());
}

// A reader that ends quietly before convergence (here a stop() from outside, as a caller's cleanup would) is a failure
// (reader_ended): the only normal exit is converged.
void test_drive_a_quiet_reader_end_is_a_failure() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 40);
	fake_server srv(f.src);
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	int calls = 0;
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, [&]() { if (++calls == 1) { sp.stop(); } return false; },
		std::function<void(const spool_stats&)>(), 5);
	cppcut_assert_equal(static_cast<int>(drive_result::failed), static_cast<int>(r.st));
	cut_assert_true(r.reason.find("reader_ended") == 0);
	cut_assert_false(sp.running());
}

// An exception out of a round (here the note callback) still stops the reader: no thread is left polling the source.
void test_drive_an_exception_stops_the_reader() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 40);
	fake_server srv(f.src);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	bool thrown = false;
	try {
		drive_replay(sp, f.stg, f.stg_inc, []() { return false; },
			[](const spool_stats&) { throw std::runtime_error("boom"); }, 5);
	} catch (const std::runtime_error&) {
		thrown = true;
	}
	cut_assert_true(thrown);
	cut_assert_false(sp.running());
}

// The copy never catches up (the writer outruns a slow replay): the loop is bounded, abandons with a named reason and the
// reader is stopped.
void test_drive_that_never_converges_is_bounded_and_stops_the_reader() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 50, 200);
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 2000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	int stop_writer = 0;
	int written = 50;
	std::thread writer([&]() {
		while (!__atomic_load_n(&stop_writer, __ATOMIC_SEQ_CST)) {
			char k[32];
			snprintf(k, sizeof(k), "w%08d", written++);
			set_key(f.src, k, string(200, 'v'));
		}
	});
	// each round is slowed down, so the writer is always ahead
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; },
		[](const spool_stats&) { usleep(100000); }, 5, 400);
	__atomic_store_n(&stop_writer, 1, __ATOMIC_SEQ_CST);
	writer.join();
	cppcut_assert_equal(static_cast<int>(drive_result::abandoned), static_cast<int>(r.st));
	cut_assert_true(r.reason.find("replay_not_converging") == 0);
	cut_assert_false(sp.running());
}

// A reader that FAILED (the source purged its position) is never accepted quietly: the loop fails with the reader's reason.
void test_drive_a_failed_reader_fails_the_loop_with_its_reason() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 40);
	fake_server srv(f.src);
	srv.tamper = [](int idx, const string&, const string& reply) -> string {
		return idx >= 2 ? string("SERVER_ERROR lsn_purged\r\n") : reply;
	};
	config c = base_config(f);
	c.slice_batches = 5;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; }, std::function<void(const spool_stats&)>(), 5);
	cppcut_assert_equal(static_cast<int>(drive_result::failed), static_cast<int>(r.st));
	cut_assert_equal_string(kReasonWalLost, r.reason.c_str());
	cut_assert_false(sp.running());
}

// A damaged spool record on the receiver's disk fails the loop; the copy keeps a verified prefix only.
void test_drive_a_damaged_segment_fails_the_loop() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 30, 100);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	config c = base_config(f);
	c.group_bytes = 100000;
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.snapshot().durable_head == latest; }, 10000));
	sp.stop();
	vector<string> names = spool_files(spool_dir);
	cppcut_assert_equal(static_cast<size_t>(1), names.size());
	const string path = string(spool_dir) + "/" + names[0];
	FILE* fp = fopen(path.c_str(), "r+b");
	fseek(fp, -200, SEEK_END);
	int ch = fgetc(fp);
	fseek(fp, -200, SEEK_END);
	fputc(ch ^ 0x40, fp);
	fclose(fp);
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return false; }, std::function<void(const spool_stats&)>(), 5);
	cppcut_assert_equal(static_cast<int>(drive_result::failed), static_cast<int>(r.st));
	cut_assert_true(r.reason.find("spool_corrupt") == 0);
	cppcut_assert_equal(f.cp, f.stg->get_repl_last_lsn());
}

// The caller's stop (a shutdown) ends the loop between rounds; the reader is stopped by the loop itself.
void test_drive_stops_when_asked() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 20);
	fake_server srv(f.src);
	config c = base_config(f);
	seed_wal_spool sp(c, factory_for(&srv));
	cut_assert_equal_int(0, sp.start());
	drive_result r = drive_replay(sp, f.stg, f.stg_inc, []() { return true; }, std::function<void(const spool_stats&)>(), 5);
	cppcut_assert_equal(static_cast<int>(drive_result::stopped), static_cast<int>(r.st));
	cut_assert_false(sp.running());
	sp.stop();
	sp.cleanup();
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
}
// }}}

// {{{ rebuild_seed: the in-cluster glue (offer, header capability, reader, precheck, abort accounting, cleanup)
struct seed_log {
	vector<string>	aborted;
	int				publishes;
	bool			active;
	uint64_t		last_bytes;
	seed_log(): publishes(0), active(false), last_bytes(0) {}
};

rebuild_seed::params seed_params(fixture& f, fake_server& srv, seed_log& lg, uint64_t free_bytes = 100ULL << 30) {
	rebuild_seed::params p;
	p.spool_dir = spool_dir;
	p.base_dir = ".";
	p.epoch = f.epoch;
	p.master_id = f.mid;
	p.max_bps = 0;
	p.floor_bytes = 1ULL << 20;
	p.factory = factory_for(&srv);
	p.probe = [free_bytes](const string&) {
		space_info si;
		si.ok = true;
		si.free_bytes = free_bytes;
		si.device_bytes = free_bytes * 2;
		return si;
	};
	p.publish = [&lg](bool a, uint64_t b, uint64_t) { lg.publishes++; lg.active = a; lg.last_bytes = b; };
	p.aborted = [&lg](const string& r) { lg.aborted.push_back(r); };
	return p;
}

op_repl_snapshot::seed_header capability(fixture& f, uint64_t total = 1ULL << 20) {
	op_repl_snapshot::seed_header h;
	h.cp_seq = f.cp;
	h.master_id = f.mid;
	h.nfiles = 3;
	h.has_seed = true;
	h.token = "0123456789abcdef0123456789abcdef";
	h.total_bytes = total;
	return h;
}

// An old master answers the plain header: no reader, no spool, nothing published; the rebuild is the serial one.
void test_rebuild_seed_old_master_is_the_serial_rebuild() {
	fixture f;
	fixture_open(f, true);
	fake_server srv(f.src);
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	op_repl_snapshot::seed_header h;
	h.cp_seq = f.cp;
	h.master_id = f.mid;
	string why;
	cut_assert_true(rs.on_header(h, why));
	cut_assert_false(rs.concurrent());
	cut_assert_true(rs.spool() == NULL);
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	string r;
	cut_assert_false(rs.reader_failed(r));
	cut_assert_true(rs.on_first_file(why));
	cppcut_assert_equal(0, lg.publishes);
	rs.end();
	cppcut_assert_equal(0, lg.publishes);
}

// The capability: the reader starts, the copy is replayed to convergence, the attempt's end removes the spool and clears the numbers.
void test_rebuild_seed_capability_starts_the_reader_replays_and_cleans_up() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 60, 150);
	const uint64_t latest = f.src->get_latest_sequence_number();
	fake_server srv(f.src);
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	string why;
	cut_assert_true(rs.on_header(capability(f), why));
	cut_assert_true(rs.concurrent());
	cut_assert_true(rs.spool() != NULL);
	cppcut_assert_equal(f.cp, rs.cp_seq());
	cut_assert_true(lg.active);
	cut_assert_true(rs.on_first_file(why));
	rs.on_progress(1000);
	cut_assert_true(rs.checkpoint_matches(f.epoch, f.mid));
	cut_assert_false(rs.checkpoint_matches("another-epoch", f.mid));
	cut_assert_false(rs.checkpoint_matches(f.epoch, "another-master"));
	rs.transfer_done();
	const seed_spool::drive_result r = rs.replay(f.stg, f.stg_inc, []() { return false; });
	cppcut_assert_equal(static_cast<int>(drive_result::converged), static_cast<int>(r.st));
	cppcut_assert_equal(latest, f.stg->get_repl_last_lsn());
	rs.end();
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	cut_assert_false(lg.active);
	cppcut_assert_equal(static_cast<uint64_t>(0), lg.last_bytes);
	cut_assert_true(lg.aborted.empty());
	cut_assert_false(rs.concurrent());
}

// Every abandon path ends the attempt through the destructor: the reader is stopped and the spool directory is gone.
void test_rebuild_seed_destructor_removes_the_spool() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 10);
	fake_server srv(f.src);
	seed_log lg;
	{
		rebuild_seed rs(seed_params(f, srv, lg));
		string why;
		cut_assert_true(rs.on_header(capability(f), why));
		cut_assert_true(wait_until([&]() { return rs.spool()->snapshot().head > f.cp; }, 5000));
		rs.spool()->stop();		// the group in memory becomes a segment
		cut_assert_true(spool_files(spool_dir).size() >= 1);
	}
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	cut_assert_false(lg.active);
}

void test_rebuild_seed_another_lineage_in_the_header_is_refused() {
	fixture f;
	fixture_open(f, true);
	fake_server srv(f.src);
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	op_repl_snapshot::seed_header h = capability(f);
	h.master_id = "another-lineage";
	string why;
	cut_assert_false(rs.on_header(h, why));
	cut_assert_equal_string(kReasonSourceChanged, why.c_str());
	cut_assert_equal_string(kReasonSourceChanged, rs.refused().c_str());
	cut_assert_false(rs.concurrent());
	string r;
	cut_assert_true(rs.reader_failed(r));
	cut_assert_equal_string(kReasonSourceChanged, r.c_str());
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
}

// No room for a spool beside the files (a RAM-backed medium whose cgroup has no room left beyond its margin): the transfer
// is not refused. No reader starts, no spool stays, nothing counts as aborted: the rebuild is the serial one.
void test_rebuild_seed_no_room_at_the_header_is_the_serial_rebuild() {
	fixture f;
	fixture_open(f, true);
	fake_server srv(f.src);
	seed_log lg;
	rebuild_seed::params p = seed_params(f, srv, lg);
	p.probe = [](const string&) {
		space_info si;
		si.ok = true;
		si.ram_backed = true;
		si.mem_available = 8ULL << 30;
		si.cgroup_limited = true;
		si.cgroup_room = 0;
		si.free_bytes = 0;
		return si;
	};
	rebuild_seed rs(p);
	string why;
	cut_assert_true(rs.on_header(capability(f, 8ULL << 20), why));
	cut_assert_false(rs.concurrent());
	cut_assert_true(rs.spool() == NULL);
	cut_assert_equal_string("", rs.refused().c_str());
	string r;
	cut_assert_false(rs.reader_failed(r));
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	cut_assert_true(rs.on_first_file(why));
	rs.transfer_done();
	rs.note_aborted("x");
	cut_assert_true(lg.aborted.empty());
	cut_assert_true(srv.log().empty());
}

// The precheck at the first file measures again: the medium shrank (another writer), the files and the spool no longer fit.
// The reader stops and the spool goes; the transfer goes on.
void test_rebuild_seed_first_file_precheck_failing_returns_to_the_serial_rebuild() {
	fixture f;
	fixture_open(f, true);
	fake_server srv(f.src);
	seed_log lg;
	uint64_t free_now = 100ULL << 30;
	rebuild_seed::params p = seed_params(f, srv, lg);
	p.probe = [&free_now](const string&) {
		space_info si;
		si.ok = true;
		si.free_bytes = free_now;
		si.device_bytes = 200ULL << 30;
		return si;
	};
	rebuild_seed rs(p);
	string why;
	cut_assert_true(rs.on_header(capability(f, 10ULL << 20), why));
	cut_assert_true(rs.concurrent());
	free_now = 5ULL << 20;		// less than the files (10 MiB) + the spool minimum (1 GiB) + the floor
	cut_assert_true(rs.on_first_file(why));
	cut_assert_false(rs.concurrent());
	cut_assert_true(rs.spool() == NULL);
	cut_assert_equal_string("", rs.refused().c_str());
	string r;
	cut_assert_false(rs.reader_failed(r));
	cut_assert_false(lg.active);
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	rs.note_aborted("x");
	cut_assert_true(lg.aborted.empty());
}

// The refusal can also arrive only during the replay: the copy is left at the checkpoint and the attempt goes on serially.
void test_rebuild_seed_an_unattached_end_found_by_the_replay_is_the_serial_rebuild() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 20);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string&) -> string { return "SERVER_ERROR seed_unknown\r\n"; };
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	string why;
	cut_assert_true(rs.on_header(capability(f), why));
	const uint64_t cursor = f.stg->get_repl_last_lsn();
	const seed_spool::drive_result dr = rs.replay(f.stg, f.stg_inc, []() { return false; });
	cppcut_assert_equal(static_cast<int>(drive_result::converged), static_cast<int>(dr.st));
	cppcut_assert_equal(cursor, f.stg->get_repl_last_lsn());
	cut_assert_false(rs.concurrent());
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	cut_assert_true(lg.aborted.empty());
}

// A reader that fails (the source purged its position) is reported with its named reason; the abort is counted once, by
// the part of the reason before ':'.
void test_rebuild_seed_a_failed_reader_is_reported_and_counted_once() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 20);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string&) -> string { return "SERVER_ERROR lsn_purged\r\n"; };
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	string why;
	cut_assert_true(rs.on_header(capability(f), why));
	cut_assert_true(wait_until([&]() { string r; return rs.reader_failed(r); }, 5000));
	string r;
	cut_assert_true(rs.reader_failed(r));
	cut_assert_equal_string(kReasonWalLost, r.c_str());
	rs.note_aborted(r + ": detail");
	rs.note_aborted("another");
	cppcut_assert_equal(static_cast<size_t>(1), lg.aborted.size());
	cut_assert_equal_string(kReasonWalLost, lg.aborted[0].c_str());
	// and the replay loop fails with the same reason
	const seed_spool::drive_result dr = rs.replay(f.stg, f.stg_inc, []() { return false; });
	cppcut_assert_equal(static_cast<int>(drive_result::failed), static_cast<int>(dr.st));
	cut_assert_equal_string(kReasonWalLost, dr.reason.c_str());
	rs.end();
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
}
// }}}

// {{{ socket_kick (review of 8da3236c, P1): the watcher shuts the snapshot socket down through a duplicate and never touches
// the receiving connection — a close from the watcher thread freed the read buffer the receiver was reading
int open_fds() {
	int n = 0;
	DIR* d = opendir("/proc/self/fd");
	if (d == NULL) {
		return -1;
	}
	while (readdir(d) != NULL) {
		n++;
	}
	closedir(d);
	return n;
}

struct kick_pair {
	int peer;
	shared_connection conn;		// the receiver's side: a real socket, read with a long read timeout
	kick_pair(): peer(-1) {
		int sv[2];
		cut_assert_equal_int(0, socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
		struct sockaddr_un a;
		memset(&a, 0, sizeof(a));
		a.sun_family = AF_UNIX;
		connection_tcp* t = new connection_tcp(sv[0], a);
		t->set_read_timeout(20000);
		conn = shared_connection(t);
		peer = sv[1];
	}
	~kick_pair() {
		if (peer >= 0) {
			close(peer);
		}
	}
};

struct kick_reader {
	shared_connection conn;
	int lines;
	int rc;
	int done;
	int64_t ended_ms;
	pthread_t th;
	explicit kick_reader(shared_connection c): conn(c), lines(0), rc(0), done(0), ended_ms(0) {}
	static void* run(void* a) {
		kick_reader* r = static_cast<kick_reader*>(a);
		for (;;) {
			char* p = NULL;
			const int n = r->conn->readline(&p);
			if (n <= 0) {
				r->rc = n;
				break;
			}
			delete[] p;
			__atomic_add_fetch(&r->lines, 1, __ATOMIC_SEQ_CST);
		}
		r->ended_ms = mono_ms();
		__atomic_store_n(&r->done, 1, __ATOMIC_SEQ_CST);
		return NULL;
	}
};

struct kick_writer {
	int fd;
	int stop;
	pthread_t th;
	explicit kick_writer(int f): fd(f), stop(0) {}
	static void* run(void* a) {
		kick_writer* w = static_cast<kick_writer*>(a);
		const string line(1000, 'x');
		const string msg = line + "\r\n";
		while (!__atomic_load_n(&w->stop, __ATOMIC_SEQ_CST)) {
			if (send(w->fd, msg.data(), msg.size(), MSG_NOSIGNAL) < 0) {
				break;
			}
		}
		return NULL;
	}
};

// The reader is blocked in a read (nothing arrives): a failure ends it at once, not at the 20 s read timeout; the receiver's
// connection stays its own (still open until it closes it, once); the duplicate is closed when the watcher is stopped.
void test_kick_ends_a_blocked_read_and_leaves_the_connection_to_its_owner() {
	const int fds0 = open_fds();
	{
		kick_pair kp;
		kick_reader r(kp.conn);
		cut_assert_equal_int(0, pthread_create(&r.th, NULL, &kick_reader::run, &r));
		std::shared_ptr<socket_kick> k(new socket_kick(kp.conn));
		cut_assert_true(k->valid());
		int failed = 0;
		reader_watch* w = new reader_watch([&failed]() { return __atomic_load_n(&failed, __ATOMIC_SEQ_CST) != 0; }, [k]() { k->fire(); }, 10);
		cut_assert_true(w->start());
		usleep(200000);
		cut_assert_false(__atomic_load_n(&r.done, __ATOMIC_SEQ_CST) != 0);
		const int64_t t0 = mono_ms();
		__atomic_store_n(&failed, 1, __ATOMIC_SEQ_CST);
		cut_assert_true(wait_until([&]() { return __atomic_load_n(&r.done, __ATOMIC_SEQ_CST) != 0; }, 5000));
		pthread_join(r.th, NULL);
		cut_assert_true(r.ended_ms - t0 < 2000);
		cut_assert_true(r.rc <= 0);
		cut_assert_true(w->fired());
		// the receiver's own read saw the end and closed its connection in its own thread (the watcher never touches it:
		// test_kick_fire_leaves_the_connection_to_its_owner); a later close by the owner is harmless
		delete w;
		k.reset();
		cppcut_assert_equal(0, kp.conn->close());
		cut_assert_false(kp.conn->is_available());
	}
	cppcut_assert_equal(fds0, open_fds());
}

// The reader is receiving (the peer streams lines without pause): a failure ends the receive at once, with what had arrived.
void test_kick_ends_a_receive_in_progress() {
	const int fds0 = open_fds();
	{
		kick_pair kp;
		kick_reader r(kp.conn);
		kick_writer wr(kp.peer);
		cut_assert_equal_int(0, pthread_create(&wr.th, NULL, &kick_writer::run, &wr));
		cut_assert_equal_int(0, pthread_create(&r.th, NULL, &kick_reader::run, &r));
		std::shared_ptr<socket_kick> k(new socket_kick(kp.conn));
		int failed = 0;
		reader_watch w([&failed]() { return __atomic_load_n(&failed, __ATOMIC_SEQ_CST) != 0; }, [k]() { k->fire(); }, 10);
		cut_assert_true(w.start());
		cut_assert_true(wait_until([&]() { return __atomic_load_n(&r.lines, __ATOMIC_SEQ_CST) > 100; }, 5000));
		const int64_t t0 = mono_ms();
		__atomic_store_n(&failed, 1, __ATOMIC_SEQ_CST);
		const bool ended = wait_until([&]() { return __atomic_load_n(&r.done, __ATOMIC_SEQ_CST) != 0; }, 5000);
		__atomic_store_n(&wr.stop, 1, __ATOMIC_SEQ_CST);
		pthread_join(wr.th, NULL);
		cut_assert_true(ended);
		pthread_join(r.th, NULL);
		cut_assert_true(r.ended_ms - t0 < 2000);
		cut_assert_true(r.lines > 100);
		w.stop();
		k.reset();
		kp.conn->close();
	}
	cppcut_assert_equal(fds0, open_fds());
}

// The kick is stopped before any failure: nothing is shut down, the connection still carries data, and the duplicate is gone.
void test_kick_unfired_leaves_the_socket_working() {
	const int fds0 = open_fds();
	{
		kick_pair kp;
		{
			socket_kick k(kp.conn);
			cut_assert_true(k.valid());
		}
		const string msg = "after\r\n";
		cppcut_assert_equal(static_cast<ssize_t>(msg.size()), send(kp.peer, msg.data(), msg.size(), MSG_NOSIGNAL));
		char* p = NULL;
		cut_assert_true(kp.conn->readline(&p) > 0);
		cppcut_assert_equal(string("after\n"), string(p));
		delete[] p;
		kp.conn->close();
	}
	cppcut_assert_equal(fds0, open_fds());
}

// Firing changes nothing of the connection object (its socket number, buffers and state stay the owner's): only the owner's
// next read sees the end, in the owner's thread.
void test_kick_fire_leaves_the_connection_to_its_owner() {
	const int fds0 = open_fds();
	{
		kick_pair kp;
		{
			socket_kick k(kp.conn);
			cut_assert_true(k.valid());
			k.fire();
			cut_assert_true(kp.conn->is_available());
		}
		cut_assert_true(kp.conn->is_available());
		char* p = NULL;
		const int64_t t0 = mono_ms();
		cut_assert_true(kp.conn->readline(&p) <= 0);
		cut_assert_true(mono_ms() - t0 < 2000);
		kp.conn->close();
	}
	cppcut_assert_equal(fds0, open_fds());
}

// A connection that is not a socket gives no kick (the watcher is then not started; the check between files remains).
void test_kick_is_not_valid_without_a_socket() {
	shared_connection c(new buffer_conn(""));
	socket_kick k(c);
	cut_assert_false(k.valid());
	k.fire();
	cut_assert_true(c->is_available());
	socket_kick none(-1);
	cut_assert_false(none.valid());
}

// The rebuild's transfer watcher: a reader that fails ends a read blocked on the snapshot socket at once, so the transfer
// does not run on; the connection stays open for the receiver to close.
void test_rebuild_seed_a_failed_reader_ends_the_snapshot_read() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 20);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string&) -> string { return "SERVER_ERROR lsn_purged\r\n"; };
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	kick_pair kp;
	kick_reader r(kp.conn);
	cut_assert_equal_int(0, pthread_create(&r.th, NULL, &kick_reader::run, &r));
	// attach() needs an op_repl_snapshot; the watcher is started by on_header on the socket of the connection given to attach
	op_repl_snapshot sp(kp.conn, f.src);
	rs.attach(&sp, kp.conn);
	string why;
	cut_assert_true(rs.on_header(capability(f), why));
	const bool ended = wait_until([&]() { return __atomic_load_n(&r.done, __ATOMIC_SEQ_CST) != 0; }, 5000);
	if (!ended) {
		shutdown(kp.peer, SHUT_RDWR);	// unblock the reader so the test fails instead of hanging
	}
	pthread_join(r.th, NULL);
	cut_assert_true(ended);
	rs.transfer_done();
	kp.conn->close();
	rs.end();
}
// The serve of a small snapshot ends before the reader's first request: the reader's failure does not end the transfer (the
// snapshot socket is not shut down) and, the files being in, the rebuild goes on serially.
void test_rebuild_seed_an_unattached_end_leaves_the_transfer_alone() {
	fixture f;
	fixture_open(f, true);
	write_keys(f, 0, 20);
	fake_server srv(f.src);
	srv.tamper = [](int, const string&, const string&) -> string { return "SERVER_ERROR seed_unknown\r\n"; };
	seed_log lg;
	rebuild_seed rs(seed_params(f, srv, lg));
	kick_pair kp;
	kick_reader r(kp.conn);
	cut_assert_equal_int(0, pthread_create(&r.th, NULL, &kick_reader::run, &r));
	op_repl_snapshot sp(kp.conn, f.src);
	rs.attach(&sp, kp.conn);
	string why;
	cut_assert_true(rs.on_header(capability(f), why));
	cut_assert_true(wait_until([&]() { return rs.spool()->failed(); }, 5000));
	usleep(500000);		// several polls of the watcher
	const bool kicked = __atomic_load_n(&r.done, __ATOMIC_SEQ_CST) != 0;
	string reason;
	const bool failed = rs.reader_failed(reason);
	shutdown(kp.peer, SHUT_RDWR);	// ends the reading thread
	pthread_join(r.th, NULL);
	cut_assert_false(kicked);
	cut_assert_false(failed);
	rs.transfer_done();
	cut_assert_false(rs.concurrent());
	cut_assert_true(rs.spool() == NULL);
	cut_assert_false(lg.active);
	cut_assert_equal_int(-1, access(spool_dir, F_OK));
	rs.note_aborted("x");
	cut_assert_true(lg.aborted.empty());
	kp.conn->close();
}
// }}}

// {{{ "busy space": the source has no room for a concurrent seed, so the rebuild goes back to the serial one
// One in-cluster transfer as _staged_rebuild runs it (offer, request, reply, transfer_done), against a source that answers
// `reply`. Returns the request the source got.
string offered_transfer(fixture& f, fake_server& srv, const string& reply, const string& master_id, const string& epoch) {
	shared_connection c(new connection_sstream(reply));
	op_repl_snapshot sp(c, f.stg);
	seed_log lg;
	rebuild_seed::params p = seed_params(f, srv, lg);
	p.master_id = master_id;
	p.epoch = epoch;
	p.memory = f.stg;
	rebuild_seed rs(p);
	rs.attach(&sp, c);
	cut_assert_equal_int(-1, sp.run_client());
	rs.transfer_done(sp.is_busy_space());
	return static_cast<connection_sstream*>(c.get())->get_output();
}

bool offers_token(const string& request) {
	return request.find(" seed ") != string::npos;
}

uint64_t refused_for_space(storage_rocksdb* s) {
	storage_rocksdb::seed_receive_stats st;
	s->get_seed_receive_stats(st);
	return st.aborted["source_no_space"];
}

void test_busy_space_is_told_apart_from_busy() {
	fixture f;
	fixture_open(f, true);
	{
		shared_connection c(new connection_sstream("SERVER_ERROR busy space\r\n"));
		op_repl_snapshot sp(c, f.stg);
		cut_assert_equal_int(-1, sp.run_client());
		cut_assert_true(sp.is_busy());
		cut_assert_true(sp.is_busy_space());
	}
	{
		shared_connection c(new connection_sstream("SERVER_ERROR busy\r\n"));
		op_repl_snapshot sp(c, f.stg);
		cut_assert_equal_int(-1, sp.run_client());
		cut_assert_true(sp.is_busy());
		cut_assert_false(sp.is_busy_space());
	}
}

void test_rebuild_seed_busy_space_ends_the_offer_to_that_source() {
	fixture f;
	fixture_open(f, true);
	fake_server srv(f.src);
	cut_assert_true(offers_token(offered_transfer(f, srv, "SERVER_ERROR busy space\r\n", f.mid, f.epoch)));
	cppcut_assert_equal(static_cast<uint64_t>(1), refused_for_space(f.stg));
	// every later attempt at the same source is the serial one, whatever it is answered
	cut_assert_false(offers_token(offered_transfer(f, srv, "SERVER_ERROR busy\r\n", f.mid, f.epoch)));
	cut_assert_false(offers_token(offered_transfer(f, srv, "SERVER_ERROR busy\r\n", f.mid, f.epoch)));
	cppcut_assert_equal(static_cast<uint64_t>(1), refused_for_space(f.stg));
}

void test_rebuild_seed_plain_busy_keeps_the_offer() {
	fixture f;
	fixture_open(f, true);
	fake_server srv(f.src);
	cut_assert_true(offers_token(offered_transfer(f, srv, "SERVER_ERROR busy\r\n", f.mid, f.epoch)));
	cut_assert_true(offers_token(offered_transfer(f, srv, "SERVER_ERROR busy\r\n", f.mid, f.epoch)));
	cppcut_assert_equal(static_cast<uint64_t>(0), refused_for_space(f.stg));
}

void test_seed_space_refusal_is_cleared_by_success_and_by_another_source() {
	fixture f;
	fixture_open(f, true);
	f.stg->note_seed_space_refusal("m1", "e1");
	cut_assert_false(f.stg->seed_offer_allowed("m1", "e1"));
	// a completed reconstruction
	f.stg->clear_seed_space_refusal();
	cut_assert_true(f.stg->seed_offer_allowed("m1", "e1"));
	// another epoch: offered, and the record of the old history is gone
	f.stg->note_seed_space_refusal("m1", "e1");
	cut_assert_false(f.stg->seed_offer_allowed("m1", "e1"));
	cut_assert_true(f.stg->seed_offer_allowed("m1", "e2"));
	cut_assert_true(f.stg->seed_offer_allowed("m1", "e1"));
	// another lineage
	f.stg->note_seed_space_refusal("m1", "e1");
	cut_assert_true(f.stg->seed_offer_allowed("m2", "e1"));
	cut_assert_true(f.stg->seed_offer_allowed("m1", "e1"));
}
// }}}

// {{{ the reader's stop on REAL sockets (review of 1ec7fe12, P1): the TCP connection closes its own socket on an I/O error,
// so a stop() that looks the number up may duplicate, and shut down, whatever socket has taken that number meanwhile
// a source on 127.0.0.1 that reads each connection's request line and then does what `on_request` says (default: nothing)
struct tcp_source {
	int									lfd;
	int									port;
	std::function<void(int, int)>		on_request;		// (index of the connection, its socket)
	int									requests;		// request lines received
	int									quit;
	vector<int>							fds;
	pthread_t							th;
	bool								started;
	tcp_source(): lfd(-1), port(0), requests(0), quit(0), started(false) { }
	~tcp_source() {
		__atomic_store_n(&this->quit, 1, __ATOMIC_SEQ_CST);
		if (this->started) {
			pthread_join(this->th, NULL);
		}
		for (size_t i = 0; i < this->fds.size(); i++) {
			if (this->fds[i] >= 0) {
				close(this->fds[i]);
			}
		}
		if (this->lfd >= 0) {
			close(this->lfd);
		}
	}
	void start() {
		this->lfd = socket(AF_INET, SOCK_STREAM, 0);
		cut_assert_true(this->lfd >= 0);
		struct sockaddr_in a;
		memset(&a, 0, sizeof(a));
		a.sin_family = AF_INET;
		a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		cut_assert_equal_int(0, bind(this->lfd, reinterpret_cast<struct sockaddr*>(&a), sizeof(a)));
		cut_assert_equal_int(0, listen(this->lfd, 16));
		socklen_t len = sizeof(a);
		cut_assert_equal_int(0, getsockname(this->lfd, reinterpret_cast<struct sockaddr*>(&a), &len));
		this->port = ntohs(a.sin_port);
		cut_assert_equal_int(0, pthread_create(&this->th, NULL, &tcp_source::run, this));
		this->started = true;
	}
	int request_count() {
		return __atomic_load_n(&this->requests, __ATOMIC_SEQ_CST);
	}
	static void* run(void* p) {
		tcp_source* s = static_cast<tcp_source*>(p);
		vector<bool> got;
		while (!__atomic_load_n(&s->quit, __ATOMIC_SEQ_CST)) {
			vector<struct pollfd> pf;
			struct pollfd l = { s->lfd, POLLIN, 0 };
			pf.push_back(l);
			for (size_t i = 0; i < s->fds.size(); i++) {
				struct pollfd c = { got[i] ? -1 : s->fds[i], POLLIN, 0 };
				pf.push_back(c);
			}
			if (poll(&pf[0], pf.size(), 10) <= 0) {
				continue;
			}
			for (size_t i = 0; i < s->fds.size(); i++) {
				if (pf[i + 1].revents == 0) {
					continue;
				}
				char b[512];
				const ssize_t n = recv(s->fds[i], b, sizeof(b), 0);
				if (n <= 0) {
					got[i] = true;
				} else if (memchr(b, '\n', n) != NULL) {
					got[i] = true;
					__atomic_add_fetch(&s->requests, 1, __ATOMIC_SEQ_CST);
					if (s->on_request) {
						s->on_request(static_cast<int>(i), s->fds[i]);
					}
				}
			}
			if (pf[0].revents & POLLIN) {
				const int c = accept(s->lfd, NULL, NULL);
				if (c >= 0) {
					s->fds.push_back(c);
					got.push_back(false);
				}
			}
		}
		return NULL;
	}
};

// a connection of the reader to `port`, with a read timeout far longer than what a stop may take
shared_connection tcp_reader_conn(connection_tcp* t) {
	t->set_read_timeout(20000);
	t->set_connect_timeout_ms(3000);
	return shared_connection(t);
}

bool is_shut(int fd) {
	struct pollfd p = { fd, POLLRDHUP, 0 };
	return poll(&p, 1, 0) > 0 && (p.revents & (POLLRDHUP | POLLHUP)) != 0;
}

// what the reader's thread did inside its read
struct reuse_state {
	int		number;		// the descriptor number the reader's connection had
	int		peer;		// the other end of the unrelated socket that now has that number
	int		original;	// the test's own descriptor of the reader's socket
	int		reused;		// set once the number is taken
	int		kicked;		// stop() shut down one of the two sockets
	reuse_state(): number(-1), peer(-1), original(-1), reused(0), kicked(0) { }
};

// At its first receive the connection is put where connection_tcp::close() is between ::close() and `_sock = -1` (an I/O
// error of the reader): the socket's number is gone from the connection and an unrelated socket has it. It stays there until
// stop() has shut a socket down, then the read fails as on a reset.
class reusing_conn : public connection_tcp {
public:
	reusing_conn(int port, reuse_state* s): connection_tcp("127.0.0.1", port), _s(s) { }
protected:
	virtual ssize_t _sys_read(char* buf, size_t len) {
		if (__atomic_load_n(&this->_s->reused, __ATOMIC_SEQ_CST)) {
			return connection_tcp::_sys_read(buf, len);
		}
		int sv[2];
		if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
			return connection_tcp::_sys_read(buf, len);
		}
		this->_s->original = fcntl(this->_sock, F_DUPFD_CLOEXEC, 0);
		this->_s->number = this->_sock;
		this->_s->peer = sv[1];
		dup2(sv[0], this->_sock);		// closes the reader's socket number and gives it to the unrelated socket at once
		::close(sv[0]);
		__atomic_store_n(&this->_s->reused, 1, __ATOMIC_SEQ_CST);
		for (int i = 0; i < 2000; i++) {
			if (is_shut(this->_s->original) || is_shut(this->_s->number)) {
				__atomic_store_n(&this->_s->kicked, 1, __ATOMIC_SEQ_CST);
				break;
			}
			usleep(5000);
		}
		this->_sock = -1;		// the number is the unrelated socket's: the connection must not close it
		errno = ECONNRESET;
		return -1;
	}
private:
	reuse_state*	_s;
};

void test_stop_does_not_shut_down_a_socket_that_took_the_number_of_the_reader_s_closed_one() {
	fixture f;
	fixture_open(f, false);
	tcp_source src;
	src.on_request = [](int, int fd) { send(fd, "E", 1, MSG_NOSIGNAL); };	// something to receive
	src.start();
	reuse_state st;
	config c = base_config(f);
	const int port = src.port;
	seed_wal_spool sp(c, [&st, port]() { return tcp_reader_conn(new reusing_conn(port, &st)); });
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return __atomic_load_n(&st.reused, __ATOMIC_SEQ_CST) != 0; }, 5000));
	sp.stop();
	cut_assert_true(st.kicked != 0);
	// the unrelated socket still carries data both ways
	char b = 0;
	const ssize_t sent = send(st.number, "a", 1, MSG_NOSIGNAL);
	const ssize_t got = recv(st.peer, &b, 1, MSG_DONTWAIT);
	const ssize_t sent_back = send(st.peer, "b", 1, MSG_NOSIGNAL);
	const ssize_t got_back = recv(st.number, &b, 1, MSG_DONTWAIT);
	close(st.number);
	close(st.peer);
	close(st.original);
	cppcut_assert_equal(static_cast<ssize_t>(1), sent);
	cppcut_assert_equal(static_cast<ssize_t>(1), got);
	cppcut_assert_equal(static_cast<ssize_t>(1), sent_back);
	cppcut_assert_equal(static_cast<ssize_t>(1), got_back);
}

// The source closes the first connection (an I/O error of the reader, which closes its socket itself and reconnects) and
// never answers on the second: stop() ends that blocked read at once, and no descriptor of either connection is left open.
void test_stop_ends_a_blocked_read_of_the_connection_opened_after_the_source_closed_one() {
	fixture f;
	fixture_open(f, false);
	const int fds0 = open_fds();
	{
		tcp_source src;
		src.on_request = [](int idx, int fd) {
			if (idx == 0) {
				shutdown(fd, SHUT_RDWR);
			}
		};
		src.start();
		config c = base_config(f);
		const int port = src.port;
		seed_wal_spool sp(c, [port]() { return tcp_reader_conn(new connection_tcp("127.0.0.1", port)); });
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return src.request_count() == 2; }, 5000));
		usleep(200000);		// into the poll of the reply
		const int64_t t0 = mono_ms();
		sp.stop();
		cut_assert_true(mono_ms() - t0 < 2000);
		cut_assert_false(sp.failed());
	}
	cppcut_assert_equal(fds0, open_fds());
}

// The source closes each connection while the reader is stopped: whichever comes first, the stop returns at once and
// leaves no descriptor behind.
void test_stop_while_the_source_closes_the_connection() {
	fixture f;
	fixture_open(f, false);
	const int fds0 = open_fds();
	for (int i = 0; i < 50; i++) {
		int closing = 0;		// outlives the source's thread
		tcp_source src;
		src.on_request = [&closing](int, int fd) {
			shutdown(fd, SHUT_RDWR);
			__atomic_store_n(&closing, 1, __ATOMIC_SEQ_CST);
		};
		src.start();
		config c = base_config(f);
		c.transport_retries = 1000;
		c.retry_ms = 0;
		const int port = src.port;
		seed_wal_spool sp(c, [port]() { return tcp_reader_conn(new connection_tcp("127.0.0.1", port)); });
		cut_assert_equal_int(0, sp.start());
		cut_assert_true(wait_until([&]() { return __atomic_load_n(&closing, __ATOMIC_SEQ_CST) != 0; }, 5000));
		usleep(i * 20);
		const int64_t t0 = mono_ms();
		sp.stop();
		cut_assert_true(mono_ms() - t0 < 2000);
		cut_assert_false(sp.failed());
	}
	cppcut_assert_equal(fds0, open_fds());
}

// a connection whose socket cannot be duplicated (fcntl answers EBADF for the number it names after the open)
class undupable_conn : public connection_tcp {
public:
	undupable_conn(int port, int* writes): connection_tcp("127.0.0.1", port), _writes(writes) { }
	virtual int open() {
		const int r = connection_tcp::open();
		if (r == 0) {
			::close(this->_sock);
			this->_sock = 1 << 29;
		}
		return r;
	}
	virtual int write(const char* p, int n, bool buffered = false) {
		__atomic_add_fetch(this->_writes, 1, __ATOMIC_SEQ_CST);
		return connection_tcp::write(p, n, buffered);
	}
	virtual int close() {
		this->_sock = -1;		// already closed in open()
		return 0;
	}
private:
	int*	_writes;
};

// A connection stop() could not wake is not used: no I/O on it, a reconnect, and after the retries source_lost by name.
void test_reader_does_no_io_on_a_connection_it_cannot_kick() {
	fixture f;
	fixture_open(f, false);
	tcp_source src;
	src.start();
	int writes = 0;
	config c = base_config(f);
	c.transport_retries = 2;
	const int port = src.port;
	seed_wal_spool sp(c, [port, &writes]() { return tcp_reader_conn(new undupable_conn(port, &writes)); });
	cut_assert_equal_int(0, sp.start());
	cut_assert_true(wait_until([&]() { return sp.failed(); }, 5000));
	sp.stop();
	cut_assert_equal_string((string(kReasonSourceLost) + ": socket_kick_unavailable").c_str(), sp.reason().c_str());
	cppcut_assert_equal(0, writes);
}
// }}}

}	// namespace test_seed_wal_spool
