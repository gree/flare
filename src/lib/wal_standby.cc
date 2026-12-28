/**
 *	wal_standby.cc
 *
 *	implementation of `flared --wal-standby-follow` (see wal_standby.h and
 *	docs/WAL_STANDBY_FOLLOW.md). The rules are in wal_standby_policy.h; this file
 *	is the IO around them.
 */
#include "wal_standby.h"

#include <errno.h>
#include <pthread.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <memory>

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>

#include <dirent.h>
#include <fstream>
#include <algorithm>
#include <functional>
#include <set>
#include <sstream>

#include <boost/lexical_cast.hpp>

#include "app.h"
#include "connection_tcp.h"
#include "copy_switch_fs.h"
#include "logger.h"
#include "op_repl_snapshot.h"
#include "op_repl_snapshot_push.h"
#include "op_repl_sync_wal.h"
#include "seed_wal_spool.h"
#include "stats.h"
#include "storage_rocksdb.h"
#include "util.h"
#include "wal_standby_dial_slot.h"

namespace gree {
namespace flare {
namespace wal_standby {

namespace {

int64_t now_unix() {
	return static_cast<int64_t>(time(NULL));
}

uint64_t now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + static_cast<uint64_t>(ts.tv_nsec) / 1000000;
}

// A connection with a connect deadline and a read timeout: a source that
// vanished without a RST, or that accepts and never answers, must not hold an
// attempt.
shared_connection bounded_connection(const std::string& host, int port, int connect_ms, int read_ms) {
	connection_tcp* t = new connection_tcp(host, port);
	t->set_connect_timeout_ms(connect_ms);
	t->set_connect_retry_limit(1);
	t->set_read_timeout(read_ms);
	return shared_connection(t);
}

// One request on an OPEN connection, the reply's lines up to END (at most 100000). false when
// the connection or the reply is not whole. The whole-request deadline is cleared again: on a
// connection that goes on (the reverse dial's control connection) it would otherwise apply to
// every later read.
bool ask_lines_on(const shared_connection& c, int read_ms, const char* request, std::vector<std::string>& lines) {
	lines.clear();
	connection_tcp* t = dynamic_cast<connection_tcp*>(c.get());
	if (t != NULL) {
		t->set_deadline_from_now(read_ms + 3000);
	}
	struct deadline_clear {
		connection_tcp* t;
		~deadline_clear() { if (t != NULL) t->clear_deadlines(); }
	} clear = { t };
	if (c->write(request, strlen(request)) < 0) {
		return false;
	}
	for (int i = 0; i < 100000; i++) {
		char* p = NULL;
		if (c->readline(&p) < 0) {
			return false;
		}
		std::string line(p);
		delete[] p;
		while (!line.empty() && (line[line.size() - 1] == '\n' || line[line.size() - 1] == '\r')) {
			line.erase(line.size() - 1);
		}
		if (line == "END") {
			return true;
		}
		// a command the server does not know (ERROR) or refuses has no END:
		// it is an answer, and not a whole one
		if (line == "ERROR" || line.compare(0, 12, "SERVER_ERROR") == 0 || line.compare(0, 12, "CLIENT_ERROR") == 0) {
			return false;
		}
		lines.push_back(line);
	}
	return false;
}

// One request on a NEW connection (pull mode): see ask_lines_on.
bool ask_lines(const std::string& host, int port, int connect_ms, int read_ms, const char* request,
		std::vector<std::string>& lines) {
	lines.clear();
	connection_tcp* t = new connection_tcp(host, port);
	t->set_connect_timeout_ms(connect_ms);
	t->set_connect_retry_limit(1);
	t->set_read_timeout(read_ms);
	shared_connection c(t);
	if (c->open() < 0) {
		return false;
	}
	return ask_lines_on(c, read_ms, request, lines);
}

// A request and its replies, wherever the connection comes from: a new connection to the master
// (pull) or the control connection the master dialed (reverse dial).
typedef std::function<bool (const char*, std::vector<std::string>&)> asker;

int mkdir_p(const std::string& path) {
	std::string cur;
	for (size_t i = 0; i <= path.size(); i++) {
		if (i == path.size() || path[i] == '/') {
			if (!cur.empty() && mkdir(cur.c_str(), 0700) != 0 && errno != EEXIST) {
				return -1;
			}
		}
		if (i < path.size()) {
			cur += path[i];
		}
	}
	struct stat sb;
	return (stat(path.c_str(), &sb) == 0 && S_ISDIR(sb.st_mode)) ? 0 : -1;
}

// A flag one thread raises and another reads. volatile orders nothing between
// threads (a data race in C++), so every access goes through these.
void flag_set(int* f) { __atomic_store_n(f, 1, __ATOMIC_SEQ_CST); }
bool flag_get(const int* f) { return __atomic_load_n(f, __ATOMIC_SEQ_CST) != 0; }

}	// namespace

// {{{ classification
slice_class classify_slice(int client_result, const std::string& wire_fault, std::string& detail) {
	detail.clear();
	if (client_result == op_repl_sync_wal::client_transport_error || client_result == op_repl_sync_wal::client_protocol_error) {
		// strict follow reports every content fault as client_wire_fault, so a
		// bare protocol error is the stream breaking: reconnect, keep the position
		return sc_transport;
	}
	switch (client_result) {
	case op_repl_sync_wal::client_success:
		return sc_ok;
	case op_repl_sync_wal::client_lsn_purged:
		return sc_cursor_purged;
	case op_repl_sync_wal::client_lsn_ahead:
		return sc_cursor_ahead;
	case op_repl_sync_wal::client_epoch_mismatch:
		detail = "epoch_mismatch";
		return sc_identity_changed;
	case op_repl_sync_wal::client_master_id_mismatch:
		detail = "master_id_mismatch";
		return sc_identity_changed;
	case op_repl_sync_wal::client_no_epoch:
		detail = "source_has_no_epoch";
		return sc_identity_changed;
	case op_repl_sync_wal::client_source_changed:
		detail = "source_copy_changed";
		return sc_identity_changed;
	case op_repl_sync_wal::client_wire_fault:
		detail = wire_fault.empty() ? std::string("unspecified") : wire_fault;
		return sc_wire_fault;
	case op_repl_sync_wal::client_unknown_reply:
		detail = wire_fault.empty() ? std::string("unknown_reply") : wire_fault;
		return sc_unprovable;
	case op_repl_sync_wal::client_not_supported:
		detail = "not_supported";
		return sc_unprovable;
	case op_repl_sync_wal::client_apply_error:
		detail = "apply_refused";
		return sc_unprovable;
	default:
		detail = "server_error";
		return sc_unprovable;
	}
}
// }}}

// {{{ the source
namespace {
bool probe_via(const asker& ask, source_identity& out) {
	out = source_identity();
	std::vector<std::string> lines;
	if (!ask("stats\r\n", lines)) {
		return false;
	}
	bool e = false, i = false, m = false;
	for (size_t k = 0; k < lines.size(); k++) {
		if (lines[k].compare(0, 5, "STAT ") != 0) {
			continue;
		}
		const std::string rest = lines[k].substr(5);
		const size_t sp = rest.find(' ');
		if (sp == std::string::npos) {
			continue;
		}
		const std::string key = rest.substr(0, sp);
		const std::string value = rest.substr(sp + 1);
		if (key == "rocksdb_source_epoch") { out.epoch = value; e = !value.empty(); }
		else if (key == "rocksdb_incarnation") { out.incarnation = value; i = !value.empty(); }
		else if (key == "rocksdb_master_id") { out.master_id = value; m = !value.empty(); }
		else if (key == "rocksdb_source_epoch_reason") { out.epoch_reason = value; }
	}
	out.complete = e && i && m;
	return true;
}
}	// namespace

bool probe_source(const std::string& host, int port, int connect_ms, int read_ms, source_identity& out) {
	return probe_via([&](const char* req, std::vector<std::string>& lines) {
		return ask_lines(host, port, connect_ms, read_ms, req, lines);
	}, out);
}

bool find_master(const config& c, const partition_config& p, std::string& host, int& port, std::string& why) {
	if (!p.source.empty()) {
		if (!split_host_port(p.source, host, port)) {
			why = "bad_source";
			return false;
		}
		return true;
	}
	why = "discovery_unreachable";
	for (size_t i = 0; i < c.discovery.size(); i++) {
		std::string h;
		int pt = 0;
		if (!split_host_port(c.discovery[i], h, pt)) {
			continue;
		}
		std::vector<std::string> lines;
		if (!ask_lines(h, pt, c.connect_timeout_ms, c.read_timeout_ms, "stats nodes\r\n", lines)) {
			continue;
		}
		std::string w;
		if (parse_stats_nodes(lines, p.partition, host, port, w)) {
			return true;
		}
		why = w;
	}
	return false;
}
// }}}

// {{{ F1: the repl_continuation probe (docs/design-wal-standby-chain.md §4)
namespace {

// slices of the old chain's tail fetched from the old master after a planned
// switch (each bounded by max_batches / max_response_bytes); the tail is one
// poll interval of writes, so a few are plenty
const int kTailCatchUpSlices = 8;

/**
 *	Reads the continuation record the new master stored with its continuation
 *	commit. Only when the master's epoch reason says `continued`, and only
 *	with the follower's REAL epoch (the probe never answers for an empty
 *	one). The reply's identity must be the one `stats` just gave: another
 *	master or another copy answering is no evidence.
 */
class probe_evidence_source : public evidence_source {
public:
	probe_evidence_source(const asker& ask, int partition, bool cluster_ok): _ask(ask), _partition(partition), _cluster_ok(cluster_ok) {}
	virtual bool read(const chain_follower& f, const chain_master_view& m, chain_evidence& ev, chain_next_batch& nb) {
		this->_reply = probe_reply();
		if (!m.complete || m.epoch_reason != "continued" || f.epoch.empty() || f.epoch == "-" || m.epoch == f.epoch) {
			return false;
		}
		std::vector<std::string> lines;
		const std::string req = "repl_continuation " + f.epoch + "\r\n";
		if (!this->_ask(req.c_str(), lines)) {
			return false;
		}
		probe_reply r;
		if (!parse_probe_reply(lines, r) || r.epoch != m.epoch || r.incarnation != m.incarnation || r.master_id != m.master_id) {
			return false;
		}
		evidence_of_probe(r, this->_partition, ev, nb, this->_cluster_ok);
		if (!ev.present) {
			return false;
		}
		this->_reply = r;
		return true;
	}
	const probe_reply& reply() const { return this->_reply; }
private:
	asker		_ask;
	int			_partition;
	bool		_cluster_ok;
	probe_reply	_reply;
};

}	// namespace
// }}}

// {{{ reverse dial: the sessions the master opens (design: STANDBY-REVERSE-DIAL, docs/WAL_STANDBY_FOLLOW.md)
namespace {

// TEST SEAM (FLARE_TEST_STANDBY_COMMIT_BARRIER_FILE, never set in production): holds the snapshot
// commit at `point` ("before_lock": staging and the final check are done, the critical section is
// not entered; "in_lock": inside it) while the file exists and its first word is `point`. The held
// state is announced by <file>.reached.<point>. Anything else (no variable, no file, another word)
// does not wait.
void test_commit_barrier(const char* point) {
	const char* f = getenv("FLARE_TEST_STANDBY_COMMIT_BARRIER_FILE");
	if (f == NULL || *f == '\0') {
		return;
	}
	bool announced = false;
	for (int i = 0; i < 6000; i++) {
		std::ifstream in(f);
		std::string word;
		if (!in || !(in >> word) || word != point) {
			return;
		}
		if (!announced) {
			announced = true;
			std::ofstream mark((std::string(f) + ".reached." + point).c_str());
			mark << "reached\n";
			log_warning("TEST SEAM: the snapshot commit is held at %s (FLARE_TEST_STANDBY_COMMIT_BARRIER_FILE)", point);
		}
		usleep(100 * 1000);
	}
}

// The listening socket and what it accepts: the first line of a connection says what it is (design 3, 4.1).
class dial_listener {
public:
	dial_listener(const config& c, int* stopping): _c(c), _stopping(stopping), _fd(-1), _thread_started(false), _handlers(0) {
		dial::parse_allow_from(c.allow_from, this->_allow, this->_err);
		for (size_t i = 0; i < c.partitions.size(); i++) {
			this->_partitions.insert(c.partitions[i].partition);
		}
		pthread_mutex_init(&this->_mu, NULL);
	}
	~dial_listener() {
		if (this->_fd >= 0) {
			::close(this->_fd);
		}
		pthread_mutex_destroy(&this->_mu);
	}

	void add_slot(int partition, dial_slot* slot) { this->_slots[partition] = slot; }

	bool start(std::string& err) {
		std::string host;
		int port = 0;
		if (!split_host_port(this->_c.listen, host, port)) {
			err = "listen is not host:port";
			return false;
		}
		struct sockaddr_in addr;
		memset(&addr, 0, sizeof(addr));
		addr.sin_family = AF_INET;
		addr.sin_port = htons(static_cast<uint16_t>(port));
		if (host == "*" || host.empty()) {
			addr.sin_addr.s_addr = htonl(INADDR_ANY);
		} else if (inet_pton(AF_INET, host.c_str(), &addr.sin_addr) != 1) {
			err = "listen needs an IPv4 address (or *)";
			return false;
		}
		this->_fd = socket(AF_INET, SOCK_STREAM, 0);
		if (this->_fd < 0) {
			err = std::string("socket: ") + util::strerror(errno);
			return false;
		}
		int on = 1;
		setsockopt(this->_fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
		if (bind(this->_fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0 || listen(this->_fd, 16) != 0) {
			err = std::string("cannot listen on ") + this->_c.listen + ": " + util::strerror(errno);
			::close(this->_fd);
			this->_fd = -1;
			return false;
		}
		this->_thread_started = pthread_create(&this->_thread, NULL, &dial_listener::_entry, this) == 0;
		if (!this->_thread_started) {
			err = "cannot start the listener thread";
			return false;
		}
		return true;
	}

	void join() {
		if (this->_thread_started) {
			pthread_join(this->_thread, NULL);
			this->_thread_started = false;
		}
		// the handlers are short (a hello is read within a deadline): wait for the last ones
		for (int i = 0; i < 200; i++) {
			pthread_mutex_lock(&this->_mu);
			const int n = this->_handlers;
			pthread_mutex_unlock(&this->_mu);
			if (n == 0) {
				break;
			}
			usleep(50 * 1000);
		}
	}

private:
	const config&					_c;
	int*							_stopping;
	int								_fd;
	pthread_t						_thread;
	bool							_thread_started;
	std::vector<dial::cidr>			_allow;
	std::string						_err;
	std::set<int>					_partitions;
	std::map<int, dial_slot*>		_slots;
	pthread_mutex_t					_mu;
	int								_handlers;		// under _mu

	static const int kMaxHandlers = 64;
	static const int kHelloReadMs = 5000;

	struct handler_arg {
		dial_listener*			self;
		shared_connection_tcp	conn;
		std::string				from;
	};

	static void* _entry(void* self) {
		static_cast<dial_listener*>(self)->_loop();
		return NULL;
	}
	static void* _handle_entry(void* a) {
		handler_arg* h = static_cast<handler_arg*>(a);
		h->self->_handle(h->conn, h->from);
		pthread_mutex_lock(&h->self->_mu);
		h->self->_handlers--;
		pthread_mutex_unlock(&h->self->_mu);
		delete h;
		return NULL;
	}

	// the hellos held for an old session's tail are judged at every poll (hold limit, a closed peer, a gone session)
	void _tick_slots(bool stopping) {
		const uint64_t now = now_ms();
		for (std::map<int, dial_slot*>::iterator i = this->_slots.begin(); i != this->_slots.end(); ++i) {
			i->second->tick(now, stopping);
		}
	}

	void _loop() {
		while (!flag_get(this->_stopping)) {
			this->_tick_slots(false);
			struct pollfd pfd;
			pfd.fd = this->_fd;
			pfd.events = POLLIN;
			pfd.revents = 0;
			if (poll(&pfd, 1, 200) <= 0 || (pfd.revents & POLLIN) == 0) {
				continue;
			}
			struct sockaddr_in peer;
			socklen_t len = sizeof(peer);
			const int sock = accept(this->_fd, reinterpret_cast<struct sockaddr*>(&peer), &len);
			if (sock < 0) {
				continue;
			}
			char ip[INET_ADDRSTRLEN] = "";
			inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof(ip));
			const std::string from = std::string(ip) + ":" + boost::lexical_cast<std::string>(ntohs(peer.sin_port));
			// allow_from first: a source outside it is closed before anything is read from it
			if (!dial::allowed(this->_allow, ntohl(peer.sin_addr.s_addr))) {
				log_warning("reverse dial: connection from %s refused (outside allow_from)", from.c_str());
				::close(sock);
				continue;
			}
			pthread_mutex_lock(&this->_mu);
			const bool busy = this->_handlers >= kMaxHandlers;
			if (!busy) {
				this->_handlers++;
			}
			pthread_mutex_unlock(&this->_mu);
			if (busy) {
				log_warning("reverse dial: connection from %s refused (too many connections waiting for their hello)", from.c_str());
				::close(sock);
				continue;
			}
			handler_arg* a = new handler_arg();
			a->self = this;
			a->conn.reset(new connection_tcp(sock, peer));
			a->from = from;
			pthread_t t;
			pthread_attr_t attr;
			pthread_attr_init(&attr);
			pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
			if (pthread_create(&t, &attr, &dial_listener::_handle_entry, a) != 0) {
				pthread_mutex_lock(&this->_mu);
				this->_handlers--;
				pthread_mutex_unlock(&this->_mu);
				delete a;
				::close(sock);
			}
			pthread_attr_destroy(&attr);
		}
		// stopping: a held hello is closed, nothing is adopted any more
		this->_tick_slots(true);
	}

	// the first line of an accepted connection
	void _handle(const shared_connection_tcp& conn, const std::string& from) {
		conn->set_read_timeout(kHelloReadMs);
		conn->set_deadline_from_now(kHelloReadMs);
		char* p = NULL;
		if (conn->readline(&p) < 0 || p == NULL) {
			log_warning("reverse dial: nothing usable from %s within %d ms: closed", from.c_str(), kHelloReadMs);
			conn->close();
			return;
		}
		std::string line(p);
		delete[] p;
		while (!line.empty() && (line[line.size() - 1] == '\n' || line[line.size() - 1] == '\r')) {
			line.erase(line.size() - 1);
		}
		conn->clear_deadlines();
		if (line.compare(0, 19, "repl_dial_snapshot ") == 0) {
			this->_handle_snapshot(conn, from, line);
			return;
		}
		dial::hello h;
		const dial::hello_verdict hv = dial::check_hello(line, this->_partitions, this->_c.cluster_id, h);
		if (hv != dial::hello_ok) {
			log_warning("reverse dial: hello from %s refused (%s)", from.c_str(), dial::hello_verdict_name(hv));
			if (hv == dial::hello_unknown_partition) {
				// the master of another partition (one process per partition on this host): it is told, so that it
				// does not count this process as its failed standby. The line is best effort; the close is the refusal.
				conn->writeline(dial::format_hello_unserved().c_str());
			}
			conn->close();
			return;
		}
		std::map<int, dial_slot*>::iterator it = this->_slots.find(h.partition);
		if (it == this->_slots.end()) {
			conn->close();
			return;
		}
		shared_dial_session s(new dial_session());
		s->conn = conn;
		s->hello = h;
		s->from = from;
		s->at = now_unix();
		conn->set_read_timeout(this->_c.read_timeout_ms);
		set_keepalive(conn->get_sock());
		std::string why;
		const dial_slot::adopt_result ar = it->second->adopt(s, this->_c.commit_lock_timeout_ms, why);
		if (ar == dial_slot::adopt_refused) {
			log_warning("reverse dial: hello of partition %d from %s not adopted (%s): closed", h.partition, from.c_str(), why.c_str());
			conn->close();
			return;
		}
		if (ar == dial_slot::adopt_held) {
			// answered repl_dial_wait: the connection stays with the slot until the old session is read to its end (at most retire_drain_timeout_ms)
			log_notice("reverse dial: partition %d: the hello from %s (epoch %s, incarnation %s, master_id %s) is held until the old master's tail is read (at most %d ms)",
				h.partition, from.c_str(), h.id.epoch.c_str(), h.id.incarnation.c_str(), h.id.master_id.c_str(), this->_c.retire_drain_timeout_ms);
			return;
		}
		log_notice("reverse dial: partition %d adopted from %s (session %llu, epoch %s, incarnation %s, master_id %s)", h.partition, from.c_str(),
			(unsigned long long)s->gen, h.id.epoch.c_str(), h.id.incarnation.c_str(), h.id.master_id.c_str());
	}

	void _handle_snapshot(const shared_connection_tcp& conn, const std::string& from, const std::string& line) {
		dial::snapshot_hello sh;
		if (!dial::parse_snapshot_hello(line, sh)) {
			log_warning("reverse dial: snapshot hello from %s refused (bad_syntax)", from.c_str());
			conn->close();
			return;
		}
		std::map<int, dial_slot*>::iterator it = this->_slots.find(sh.base.partition);
		if (it == this->_slots.end()) {
			log_warning("reverse dial: snapshot hello from %s refused (unknown_partition)", from.c_str());
			conn->close();
			return;
		}
		conn->set_read_timeout(this->_c.read_timeout_ms);
		const dial::snapshot_verdict v = it->second->offer_snapshot(sh, this->_c.cluster_id, conn);
		if (v != dial::snapshot_accept) {
			log_warning("reverse dial: snapshot connection of partition %d from %s refused (%s)", sh.base.partition, from.c_str(),
				dial::snapshot_verdict_name(v));
			conn->close();
			return;
		}
		log_notice("reverse dial: snapshot connection of partition %d from %s accepted (session %llu, attempt %s)", sh.base.partition, from.c_str(),
			(unsigned long long)sh.session_gen, sh.attempt_id.c_str());
	}

	static void set_keepalive(int sock) {
		if (sock < 0) {
			return;
		}
		int on = 1;
		setsockopt(sock, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof(on));
		int idle = 30, intvl = 10, cnt = 3;
		setsockopt(sock, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
		setsockopt(sock, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
		setsockopt(sock, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
	}
};

}	// namespace
// }}}

// {{{ one partition
namespace {

class partition_runner {
public:
	partition_runner(const config& c, const partition_config& p, int* stopping, dial_slot* slot = NULL):
			_c(c), _p(p), _stopping(stopping), _slot(slot), _rdb(NULL), _fatal(0), _loaded(0), _last_seed_unix(0), _backoff_ms(c.retry_initial_ms),
			_unprovable(0), _waits(0), _planned_tail_s(0), _latch_set(false), _ever_proven(true), _first_seed_running(false), _held(false), _reset_pending(false), _thread_started(false), _cache_port(0), _cache_at_ms(0), _chain_port(0) {
		pthread_mutex_init(&this->_mu, NULL);
		pthread_mutex_init(&this->_ctl_mu, NULL);
		this->_behind_since_ms = 0;
		this->_st.partition = p.partition;
		this->_st.phase = "starting";
		this->_st.dial = slot != NULL;
		if (slot != NULL) {
			slot->set_adopted_hook(&partition_runner::_adopted_hook, this);
		}
	}
	~partition_runner() {
		delete this->_rdb;
		pthread_mutex_destroy(&this->_ctl_mu);
		pthread_mutex_destroy(&this->_mu);
	}

	// opens the directory and the database; false = fatal
	bool open() {
		if (mkdir_p(this->_p.data_dir) < 0) {
			log_err("partition %d: cannot create the data directory %s: %s", this->_p.partition, this->_p.data_dir.c_str(), util::strerror(errno));
			return false;
		}
		this->_rdb = new storage_rocksdb(this->_p.data_dir, 32, 1024, this->_c.block_cache_mb, this->_c.write_buffer_mb, 2,
			3600, 1024, this->_c.sync_writes);
		if (this->_rdb->open() < 0) {
			log_err("partition %d: cannot open the database in %s", this->_p.partition, this->_p.data_dir.c_str());
			return false;
		}
		return true;
	}

	void start() {
		this->_thread_started = pthread_create(&this->_thread, NULL, &partition_runner::_entry, this) == 0;
		if (!this->_thread_started) {
			flag_set(&this->_fatal);
			log_err("partition %d: cannot start its thread", this->_p.partition);
		}
	}
	void join() {
		if (this->_thread_started) {
			pthread_join(this->_thread, NULL);
			this->_thread_started = false;
		}
	}
	bool fatal() const { return flag_get(&this->_fatal); }
	// the state, the latch and the hold are read: only now is the status the copy's (before it, a hold would show as 0)
	bool loaded() const { return flag_get(&this->_loaded); }

	partition_status status() {
		pthread_mutex_lock(&this->_mu);
		partition_status s = this->_st;
		pthread_mutex_unlock(&this->_mu);
		if (this->_slot != NULL) {
			this->_slot->hold_stats(s.retire_holds, s.retire_hold_timeouts, s.retire_holding);
			this->_slot->drained_stats(s.retire_drained, s.retire_drained_unix, s.retire_last_s);
		}
		return s;
	}
	const partition_config& config_of() const { return this->_p; }

private:
	const config&			_c;
	partition_config		_p;
	int*					_stopping;		// shared with the main thread: flag_get / flag_set only
	dial_slot*				_slot;			// reverse dial: the connection the master dialed (NULL = pull)
	storage_rocksdb*		_rdb;
	int						_fatal;			// set by the worker, read by the main thread: flag_get / flag_set only
	int						_loaded;		// the same: the files next to the database are read
	state_record			_state;
	seed_space_refusal		_seed_space;	// the worker thread only
	int64_t					_last_seed_unix;
	int						_backoff_ms;
	unsigned				_unprovable;
	unsigned				_waits;
	identity_wait_timer		_waits_since;		// when this run of identity waits began (monotonic clock)
	uint64_t				_planned_tail_s;	// S of the last planned switch's tail read to its end and acknowledged (0 = none)
	// HOLD_COPY (STANDBY-RESEED-POLICY)
	bool					_latch_set;				// STANDBY_LATCH exists (or could not be read), or the state shows a seed was started
	bool					_ever_proven;			// a seed was proven in this directory (STANDBY_PROVEN, see ever_proven()); unknown = true
	bool					_first_seed_running;	// this process wrote the latch and has not yet proven that seed
	bool					_held;
	bool					_reset_ignored = false;
	hold_record				_hold;
	bool					_reset_pending;
	reset_request			_reset;
	pthread_t				_thread;
	bool					_thread_started;
	pthread_mutex_t			_mu;
	partition_status		_st;
	std::string				_last_source;
	// the master found by discovery is kept for a few seconds: a request every
	// poll interval must not become a `stats nodes` every poll interval
	std::string				_cache_host;
	int						_cache_port;
	uint64_t				_cache_at_ms;
	// the source of the last whole slice of this chain: after a planned
	// switch it is the old master, which still holds the chain's tail
	std::string				_chain_host;
	int						_chain_port;
	pthread_mutex_t			_ctl_mu;			// dial: one request/response at a time on the control connection (the reader's slice, a probe)
	uint64_t				_behind_since_ms;	// concurrent seed: since when the reader has not been at the source's head (0 = at it)

	static void* _entry(void* self) {
		static_cast<partition_runner*>(self)->_run();
		return NULL;
	}

	// the listener thread adopted a hello of this partition
	static void _adopted_hook(void* self, const dial_session& s) {
		partition_runner* r = static_cast<partition_runner*>(self);
		pthread_mutex_lock(&r->_mu);
		r->_st.last_hello_unix = s.at;
		r->_st.connected_from = s.from;
		pthread_mutex_unlock(&r->_mu);
	}

	bool _stop() const { return flag_get(this->_stopping) || flag_get(&this->_fatal); }

	void _sleep_ms(int ms) {
		for (int left = ms; left > 0 && !this->_stop(); left -= 50) {
			usleep((left < 50 ? left : 50) * 1000);
		}
	}
	void _backoff() {
		this->_sleep_ms(this->_backoff_ms);
		this->_backoff_ms = this->_backoff_ms * 2 > this->_c.retry_max_ms ? this->_c.retry_max_ms : this->_backoff_ms * 2;
	}
	void _backoff_reset() { this->_backoff_ms = this->_c.retry_initial_ms; }

	void _set_phase(const char* phase) {
		pthread_mutex_lock(&this->_mu);
		this->_st.phase = phase;
		pthread_mutex_unlock(&this->_mu);
	}
	// {{{ the seed's progress (STANDBY_STATUS, metrics): begun when the transfer starts, ended by a failure or
	// by the follower reaching the source's position after the copy is proven
	void _seed_stage(const char* name) {
		pthread_mutex_lock(&this->_mu);
		this->_st.seed.set_stage(name, now_unix());
		pthread_mutex_unlock(&this->_mu);
	}
	void _seed_bytes(uint64_t got, uint64_t total) {
		pthread_mutex_lock(&this->_mu);
		this->_st.seed.note_bytes(got, total, now_unix());
		pthread_mutex_unlock(&this->_mu);
	}
	// the live scope of one seed attempt: the stage hook of the storage and the progress callback of the
	// transfer report into the status; a seed that does not end proven resets every live number
	struct seed_scope {
		partition_runner*	f;
		bool		proven;
		explicit seed_scope(partition_runner* f_): f(f_), proven(false) {
			pthread_mutex_lock(&f->_mu);
			f->_st.seed.begin(now_unix());
			pthread_mutex_unlock(&f->_mu);
			f->_rdb->set_install_stage_hook([f_](const char* n) { f_->_seed_stage(n); });
		}
		~seed_scope() {
			f->_rdb->set_install_stage_hook(boost::function<void (const char*)>());
			if (proven) {
				f->_seed_stage("follow-catchup");
			} else {
				pthread_mutex_lock(&f->_mu);
				f->_st.seed.end();
				pthread_mutex_unlock(&f->_mu);
			}
		}
	};
	// }}}
	void _set_error(const std::string& e) {
		pthread_mutex_lock(&this->_mu);
		this->_st.last_error = e;
		pthread_mutex_unlock(&this->_mu);
	}
	void _note_failclosed(const std::string& reason) {
		pthread_mutex_lock(&this->_mu);
		this->_st.failclosed_reason = reason;
		this->_st.failclosed_unix = now_unix();
		this->_st.failclosed_count++;
		pthread_mutex_unlock(&this->_mu);
		log_warning("partition %d: FAIL CLOSED (%s): nothing more is applied until a new snapshot is proven", this->_p.partition, reason.c_str());
	}
	void _publish_identity() {
		pthread_mutex_lock(&this->_mu);
		this->_st.epoch = this->_state.epoch;
		this->_st.incarnation = this->_state.incarnation;
		this->_st.master_id = this->_state.master_id;
		this->_st.cursor = this->_rdb->get_repl_last_lsn();
		pthread_mutex_unlock(&this->_mu);
		if (this->_slot != NULL) {
			// the history the copy is on: a master of it is never refused as one this standby has left (a rollback after the tail was acked)
			dial::identity id;
			id.epoch = this->_state.epoch;
			id.incarnation = this->_state.incarnation;
			id.master_id = this->_state.master_id;
			this->_slot->set_copy_identity(id);
		}
	}
	void _go_fatal(const std::string& why) {
		log_err("partition %d: FATAL: %s", this->_p.partition, why.c_str());
		this->_set_error("fatal: " + why);
		flag_set(&this->_fatal);
	}

	// {{{ the durable record
	bool _load_state() {
		const std::string path = this->_p.data_dir + "/" + kStateFileName;
		std::ifstream f(path.c_str());
		this->_state = state_record();
		if (!f) {
			return true;			// absent: no record
		}
		std::stringstream ss;
		ss << f.rdbuf();
		state_record r;
		if (parse_state(ss.str(), r) < 0) {
			log_warning("partition %d: %s is not trustworthy -> the copy is re-seeded", this->_p.partition, path.c_str());
			return true;			// untrusted: the same as none
		}
		if (r.partition != this->_p.partition) {
			log_warning("partition %d: %s belongs to partition %d -> the copy is re-seeded", this->_p.partition, path.c_str(), r.partition);
			return true;
		}
		this->_state = r;
		return true;
	}
	bool _store_state(const state_record& r) {
		if (copy_fs::write_file_durable(this->_p.data_dir, kStateFileName, format_state(r)) != 0) {
			this->_go_fatal(std::string("cannot write ") + kStateFileName);
			return false;
		}
		this->_state = r;
		return true;
	}
	local_view _local() {
		local_view l;
		l.state = this->_state;
		l.epoch = this->_rdb->get_source_epoch();
		l.master_id = this->_rdb->get_master_id();
		l.incarnation = this->_rdb->get_incarnation();
		l.cursor = this->_rdb->get_repl_last_lsn();
		return l;
	}
	// }}}

	// {{{ HOLD_COPY: the latch, the hold, the user's reset (all next to the database, never in it)
	std::string _file(const char* name) const { return this->_p.data_dir + "/" + name; }
	static bool _read_file(const std::string& path, std::string& out) {
		std::ifstream f(path.c_str());
		if (!f) {
			return false;
		}
		std::stringstream ss;
		ss << f.rdbuf();
		out = ss.str();
		return true;
	}
	// absent only for ENOENT; a file that is there but cannot be read (EACCES, EIO, ...) is unknown
	static file_read _probe_file(const std::string& path, std::string& out) {
		std::ifstream f(path.c_str());
		if (!f) {
			return errno == ENOENT ? file_absent : file_unknown;
		}
		std::stringstream ss;
		ss << f.rdbuf();
		if (f.bad()) {
			return file_unknown;
		}
		out = ss.str();
		return file_present;
	}
	void _remove_file(const char* name) {
		const std::string path = this->_file(name);
		if (unlink(path.c_str()) < 0 && errno != ENOENT) {
			this->_go_fatal(std::string("cannot remove ") + name);
		}
	}
	void _load_latch() {
		std::string text;
		const file_read latch = _probe_file(this->_file(kLatchFileName), text);
		const bool exists = latch != file_absent;
		const bool state_started = this->_state.phase != state_record::phase_none;
		bool readable = false;
		this->_latch_set = latch_is_set(exists, latch == file_present ? text : std::string(), this->_p.partition, state_started, &readable);
		if (latch == file_unknown) {
			log_warning("partition %d: %s cannot be read -> read as SET and as possibly proven (no automatic seed)", this->_p.partition, kLatchFileName);
		} else if (exists && !readable) {
			// a latch that cannot be read is NOT an absent latch
			log_warning("partition %d: %s is not trustworthy -> read as SET (no automatic seed)", this->_p.partition, kLatchFileName);
		} else if (!exists && this->_latch_set) {
			// a directory that predates the latch: it was seeded. The backfilled latch says so (origin backfill):
			// it is never "never proven"
			this->_write_latch(false);
		}
		std::string ptext;
		const file_read proven = _probe_file(this->_file(kProvenFileName), ptext);
		if (proven == file_unknown) {
			log_warning("partition %d: %s cannot be read -> read as proven (HOLD)", this->_p.partition, kProvenFileName);
		}
		this->_ever_proven = ever_proven(latch, text, this->_p.partition, this->_state.phase == state_record::phase_following, proven, state_started);
		if (this->_latch_set && !this->_ever_proven) {
			log_notice("partition %d: no seed was ever proven in this directory (%s): a restart during the first seed resumes it", this->_p.partition, kLatchFileName);
		}
		if (this->_ever_proven && proven == file_absent && this->_state.phase == state_record::phase_following) {
			this->_write_proven();		// a crash fell between the state and the record
		}
		pthread_mutex_lock(&this->_mu);
		this->_st.latch_set = this->_latch_set;
		pthread_mutex_unlock(&this->_mu);
	}
	bool _write_proven() {
		proven_record r;
		r.partition = this->_p.partition;
		r.proven_unix = now_unix();
		if (copy_fs::write_file_durable(this->_p.data_dir, kProvenFileName, format_proven(r)) != 0) {
			this->_go_fatal(std::string("cannot write ") + kProvenFileName);
			return false;
		}
		this->_ever_proven = true;
		return true;
	}
	// own_first_seed: written by this directory's first seed (_begin_seed); false = backfilled for a directory that had a state
	bool _write_latch(bool own_first_seed) {
		latch_record l;
		l.own_first_seed = own_first_seed;
		l.partition = this->_p.partition;
		l.first_seed_unix = now_unix();
		if (copy_fs::write_file_durable(this->_p.data_dir, kLatchFileName, format_latch(l)) != 0) {
			this->_go_fatal(std::string("cannot write ") + kLatchFileName);
			return false;
		}
		return true;
	}
	// before the first snapshot of this directory is asked for: the latch goes down durably FIRST
	bool _begin_seed() {
		if (this->_latch_set) {
			return true;
		}
		if (!this->_write_latch(true)) {
			return false;
		}
		this->_latch_set = true;
		this->_first_seed_running = true;
		pthread_mutex_lock(&this->_mu);
		this->_st.latch_set = true;
		pthread_mutex_unlock(&this->_mu);
		log_notice("partition %d: the first seed starts: %s is written, this directory is never seeded automatically again", this->_p.partition, kLatchFileName);
		return true;
	}
	// the finished resets are on disk (STANDBY_RESET_LOG): a restart does not make them 0
	void _load_reset_log() {
		std::string text;
		_read_file(this->_file(kResetLogFileName), text);
		const reset_log_summary r = summarize_reset_log(text, this->_p.partition);
		pthread_mutex_lock(&this->_mu);
		this->_st.reset_count = r.count;
		this->_st.reset_unix = r.last_done_unix;
		if (r.count > 0 && r.last_reason != "-") {
			this->_st.reset_reason = r.last_reason;
		}
		pthread_mutex_unlock(&this->_mu);
	}
	void _load_hold() {
		this->_held = false;
		std::string text;
		if (!_read_file(this->_file(kHoldFileName), text)) {
			return;
		}
		hold_record h;
		if (parse_hold(text, h) < 0 || h.partition != this->_p.partition) {
			// an unreadable hold is a hold: the copy is not touched
			h = hold_record();
			h.partition = this->_p.partition;
			h.reason = "hold_record_unreadable";
			h.kind = "local_record";
			h.since_unix = now_unix();
			log_warning("partition %d: %s is not trustworthy -> the copy stays held", this->_p.partition, kHoldFileName);
		} else if (this->_state.phase == state_record::phase_following && this->_state.seeded_unix >= h.since_unix) {
			// seeded again after the hold began (the reset finished, the process stopped before it removed the file)
			log_notice("partition %d: a stale %s (the copy was seeded after the hold began) is removed", this->_p.partition, kHoldFileName);
			this->_remove_file(kHoldFileName);
			return;
		}
		this->_held = true;
		this->_hold = h;
		this->_publish_hold();
		log_notice("partition %d: HOLD_COPY restored from %s (%s, kind %s, since %lld, cursor %llu): nothing is applied until the user's reset", this->_p.partition,
			kHoldFileName, h.reason.c_str(), h.kind.c_str(), (long long)h.since_unix, (unsigned long long)h.cursor);
	}
	void _publish_hold() {
		pthread_mutex_lock(&this->_mu);
		this->_st.hold = this->_held;
		this->_st.hold_reason = this->_held ? this->_hold.reason : std::string();
		this->_st.hold_kind = this->_held ? this->_hold.kind : std::string();
		this->_st.hold_since_unix = this->_held ? this->_hold.since_unix : 0;
		this->_st.reset_pending = this->_reset_pending;
		pthread_mutex_unlock(&this->_mu);
	}
	// HOLD_COPY: nothing of the copy is touched, nothing is applied, the reason is recorded (and survives a restart)
	void _enter_hold(const std::string& reason, const local_view& lv) {
		hold_record h;
		h.partition = this->_p.partition;
		h.reason = reason;
		// a hold right after a planned switch's tail was read to S (the copy still at S) is a planned switch whose
		// history was not continued, not a crash or a failover
		h.kind = hold_kind(reason, this->_planned_tail_s > 0 && lv.cursor == this->_planned_tail_s);
		h.since_unix = now_unix();
		h.epoch = lv.state.epoch.empty() ? lv.epoch : lv.state.epoch;
		h.incarnation = lv.state.incarnation;
		h.master_id = lv.state.master_id.empty() ? lv.master_id : lv.state.master_id;
		h.cursor = lv.cursor;
		h.source = this->_last_source;
		if (copy_fs::write_file_durable(this->_p.data_dir, kHoldFileName, format_hold(h)) != 0) {
			this->_go_fatal(std::string("cannot write ") + kHoldFileName);
			return;
		}
		this->_held = true;
		this->_hold = h;
		this->_unprovable = 0;
		this->_waits = 0;
		this->_note_failclosed(reason);
		this->_publish_hold();
		this->_set_phase("hold");
		log_err("partition %d: HOLD_COPY (%s, kind %s): the copy (cursor %llu, epoch %s, master_id %s) is kept untouched, nothing is applied and no snapshot is taken; "
			"the user's `flared --wal-standby-reset` is the only way out", this->_p.partition, reason.c_str(), h.kind.c_str(),
			(unsigned long long)lv.cursor, h.epoch.c_str(), h.master_id.c_str());
	}
	// a new request file (written by `flared --wal-standby-reset`) or one left by a restart
	void _poll_reset() {
		if (this->_reset_pending) {
			return;
		}
		std::string text;
		if (!_read_file(this->_file(kResetFileName), text)) {
			return;
		}
		reset_request r;
		if (parse_reset(text, r) < 0 || r.partition != this->_p.partition) {
			// not a request (no reason, torn, another partition's): ignored and said so; the file is left for the user
			if (!this->_reset_ignored) {
				log_warning("partition %d: %s is not a valid request for this partition (reason required): ignored", this->_p.partition, kResetFileName);
				this->_reset_ignored = true;
			}
			return;
		}
		this->_reset_ignored = false;
		this->_reset = r;
		this->_reset_pending = true;
		pthread_mutex_lock(&this->_mu);
		this->_st.reset_reason = r.reason;
		pthread_mutex_unlock(&this->_mu);
		this->_publish_hold();
		log_notice("partition %d: the user's reset is requested by %s: %s", this->_p.partition, r.requested_by.c_str(), r.reason.c_str());
	}
	seed_gate _gate() {
		seed_gate g;
		g.latch_set = this->_latch_set;
		g.copy_empty = this->_rdb->get_repl_last_lsn() == 0 && this->_rdb->count() == 0;
		g.first_seed_running = this->_first_seed_running;
		g.ever_proven = this->_ever_proven;
		g.reset_requested = this->_reset_pending;
		return g;
	}
	// the new copy is proven (STANDBY_STATE is `following`): the first seed is over, a hold is lifted, a reset is done
	void _after_seed_proven() {
		// the record that a seed was proven goes down durably BEFORE anything relies on it (a restart resumes a
		// first seed only while this record is absent)
		if (!this->_write_proven()) {
			return;
		}
		this->_seed_space.clear();
		this->_first_seed_running = false;
		const bool was_held = this->_held;
		const hold_record before = this->_hold;
		if (was_held) {
			this->_held = false;
			this->_remove_file(kHoldFileName);
		}
		const int64_t now = now_unix();
		if (this->_reset_pending) {
			std::string log_text;
			_read_file(this->_file(kResetLogFileName), log_text);
			char b[1024];
			snprintf(b, sizeof(b), "reset partition=%d requested_unix=%lld requested_by=%s done_unix=%lld reason=%s was_held=%d held_reason=%s held_cursor=%llu cursor=%llu\n",
				this->_p.partition, (long long)this->_reset.requested_unix, detail::dashed(this->_reset.requested_by).c_str(), (long long)now,
				detail::dashed(this->_reset.reason).c_str(), was_held ? 1 : 0, was_held ? detail::dashed(before.reason).c_str() : "-",
				(unsigned long long)(was_held ? before.cursor : 0), (unsigned long long)this->_rdb->get_repl_last_lsn());
			copy_fs::write_file_durable(this->_p.data_dir, kResetLogFileName, log_text + b);
			this->_remove_file(kResetFileName);
			this->_reset_pending = false;
			pthread_mutex_lock(&this->_mu);
			this->_st.reset_count++;
			this->_st.reset_unix = now;
			pthread_mutex_unlock(&this->_mu);
			log_notice("partition %d: the user's reset is done (%s): a new copy at cursor %llu", this->_p.partition, this->_reset.reason.c_str(),
				(unsigned long long)this->_rdb->get_repl_last_lsn());
		}
		pthread_mutex_lock(&this->_mu);
		this->_st.caught_up_unix = now;
		this->_st.progress_unix = now;
		pthread_mutex_unlock(&this->_mu);
		this->_publish_hold();
	}
	// }}}

	void _run() {
		this->_load_state();
		this->_load_latch();
		this->_load_hold();
		this->_load_reset_log();
		this->_poll_reset();
		this->_last_seed_unix = this->_state.seeded_unix;
		// the spool the record names survives (a restart during the replay resumes from it); every other one is of an
		// attempt that did not reach its commit
		this->_purge_spools(this->_state.phase == state_record::phase_following ? this->_state.spool : std::string());
		this->_publish_identity();
		if (this->_held) {
			// from the first status on: a held copy shows phase hold and hold 1 at once, not after a hello
			this->_set_phase("hold");
		}
		flag_set(&this->_loaded);
		while (!this->_stop()) {
			this->_poll_reset();
			local_view lv = this->_local();
			{
				// a switch reached the database but not the state file (design §7-6)
				state_record advanced;
				if (reconcile_state(lv, this->_rdb->get_standby_continuation(), advanced)) {
					log_notice("partition %d: the state file is advanced to the chain the database already switched to (%s -> %s)",
						this->_p.partition, lv.state.epoch.c_str(), advanced.epoch.c_str());
					if (!this->_store_state(advanced)) {
						break;
					}
					this->_publish_identity();
					lv = this->_local();
				}
			}
			if (this->_reset_pending) {
				// the user asked for it: the one way a copy is replaced (a seed that fails or is interrupted is tried again,
				// the request stays until the new copy is proven)
				if (!this->_seed("user_reset")) {
					this->_set_phase("retry");
					this->_backoff();
				}
				continue;
			}
			if (this->_held) {
				this->_set_phase("hold");
				this->_sleep_ms(500);
				continue;
			}
			const verdict raw = check_local(lv);
			if (raw.act == act_follow && !lv.state.spool.empty()) {
				// restart during the replay of a concurrent seed (§5.3b): the durable spool is applied first
				this->_resume_spool(lv);
				continue;
			}
			if (raw.act == act_reseed) {
				const verdict v = apply_seed_policy(raw, this->_gate());
				if (v.act == act_hold) {
					this->_enter_hold(v.reason, lv);
					continue;
				}
				if (v.reason == "first_seed_resume") {
					log_notice("partition %d: the first seed is resumed on its own (%s replaced): no seed was ever proven in this directory",
						this->_p.partition, raw.reason.c_str());
				}
				if (!this->_seed(v.reason)) {
					this->_set_phase("retry");
					this->_backoff();
				}
				continue;
			}
			this->_follow_once(lv);
		}
		this->_set_phase("stopped");
	}

	// {{{ concurrent seed (docs/design-concurrent-seed.md §1.3, §2, §3, §6.2; PR 3)
	// While the snapshot files arrive a second stream reads the WAL after the checkpoint into a spool next to the copy. After
	// the commit the spool is replayed onto the copy with the reader still running, and when it has caught up the normal
	// follower takes over. A master that does not answer the offer with the capability gets the classic serial seed.
	static uint64_t _seed_floor_bytes() { return 1ULL << 30; }

	// how the reader reaches the source: its own connection (pull) or the control connection the master dialed (dial)
	struct reader_io {
		seed_spool::connection_factory	factory;
		bool							borrowed;
		std::function<void()>			lock;
		std::function<void()>			unlock;
		std::function<void()>			keepalive;
		int								retries;
		reader_io(): borrowed(false), retries(3) {}
	};
	// one concurrent seed attempt: the offer, the reader and its spool directory
	struct seed_attempt {
		partition_runner*			f;
		std::string					token;
		std::string					dir;
		seed_spool::seed_wal_spool*	spool;
		bool						concurrent;		// the capability was seen and the reader runs
		bool						keep;			// the directory stays (a restart resumes from it)
		uint64_t					total_bytes;
		uint64_t					received;		// snapshot bytes so far (the progress callback)
		bool						same_device;	// the spool shares the device of the snapshot files
		std::string					reason;			// the named reason this attempt ended with ("" = none)
		// The watcher: a reader that fails ends the transfer AT ONCE (the seed fails while the files still arrive), not at the
		// next check between files: it shuts down the snapshot socket through `kick`, which ends a read blocked on a throttled
		// stream. The receiver alone closes the connection; stop_watch joins the watcher before it does.
		std::shared_ptr<seed_spool::socket_kick>	kick;
		std::unique_ptr<seed_spool::reader_watch>	watch;
		explicit seed_attempt(partition_runner* f_): f(f_), spool(NULL), concurrent(false), keep(false), total_bytes(0), received(0),
			same_device(true) {}
		void start_watch() {
			if (!watch && spool != NULL && kick && kick->valid()) {
				seed_spool::seed_wal_spool* sp = spool;
				std::shared_ptr<seed_spool::socket_kick> k = kick;
				watch.reset(new seed_spool::reader_watch([sp]() { return seed_spool::reader_ends_transfer(*sp); }, [k]() { k->fire(); }));
				if (!watch->start()) {
					watch.reset();
				}
			}
		}
		// joins the watcher, then closes the duplicate: the receiver's close that follows is the socket's last
		void stop_watch() {
			if (watch) {
				watch->stop();
				watch.reset();
			}
			kick.reset();
		}
		// The concurrent seed is not used: the reader and its spool go and the seed is the classic serial one (the follower
		// reads on from the checkpoint). Not a failure of the seed, so it is logged and not counted in seed_aborted.
		void serial(const std::string& why) {
			log_notice("partition %d: seed: %s: back to the classic serial seed", f->_p.partition, why.c_str());
			stop_watch();
			if (spool != NULL) {
				spool->stop();
				delete spool;
				spool = NULL;
			}
			if (!dir.empty() && copy_fs::dir_exists(dir)) {
				copy_fs::remove_tree_path(dir);
			}
			if (concurrent) {
				concurrent = false;
				f->_spool_ended();
			}
		}
		~seed_attempt() {
			stop_watch();
			if (spool != NULL) {
				spool->stop();
				delete spool;
				spool = NULL;
			}
			if (!keep && !dir.empty() && copy_fs::dir_exists(dir)) {
				copy_fs::remove_tree_path(dir);
			}
			if (concurrent) {
				f->_spool_ended();
			}
		}
	private:
		seed_attempt(const seed_attempt&);
		seed_attempt& operator=(const seed_attempt&);
	};

	std::string _spool_base() const {
		return this->_c.seed_spool_dir.empty() ? this->_p.data_dir : this->_c.seed_spool_dir;
	}
	std::string _spool_prefix() const {
		return this->_c.seed_spool_dir.empty() ? std::string("seed-spool-")
			: "p" + boost::lexical_cast<std::string>(this->_p.partition) + "-seed-spool-";
	}
	std::string _spool_path(const std::string& attempt) const {
		return this->_spool_base() + "/" + this->_spool_prefix() + attempt;
	}
	// every spool directory of this partition except `keep_attempt`'s: a seed starts from nothing, nothing of an older
	// cp_seq may survive (§3 S6)
	void _purge_spools(const std::string& keep_attempt) {
		const std::string base = this->_spool_base();
		const std::string prefix = this->_spool_prefix();
		DIR* d = opendir(base.c_str());
		if (d == NULL) {
			return;
		}
		std::vector<std::string> doomed;
		struct dirent* e;
		while ((e = readdir(d)) != NULL) {
			const std::string n = e->d_name;
			if (n.compare(0, prefix.size(), prefix) == 0 && n.size() > prefix.size()
					&& (keep_attempt.empty() || n != prefix + keep_attempt)) {
				doomed.push_back(base + "/" + n);
			}
		}
		closedir(d);
		for (size_t i = 0; i < doomed.size(); i++) {
			log_notice("partition %d: the spool %s of an earlier attempt is removed", this->_p.partition, doomed[i].c_str());
			copy_fs::remove_tree_path(doomed[i]);
		}
	}
	void _spool_ended() {
		pthread_mutex_lock(&this->_mu);
		this->_st.spool_active = false;
		this->_st.spool_bytes = 0;
		this->_st.spool_replay_bytes = 0;
		this->_st.spool_reader_lag_s = 0;
		pthread_mutex_unlock(&this->_mu);
		this->_behind_since_ms = 0;
	}
	// the reader's numbers into the status (called from the transfer's progress callback and the replay loop)
	void _note_spool(seed_attempt& sa, bool replaying) {
		if (sa.spool == NULL) {
			return;
		}
		const seed_spool::spool_stats s = sa.spool->snapshot();
		const uint64_t now = now_ms();
		if (s.caught_up) {
			this->_behind_since_ms = 0;
		} else if (this->_behind_since_ms == 0) {
			this->_behind_since_ms = now;
		}
		pthread_mutex_lock(&this->_mu);
		this->_st.spool_active = true;
		this->_st.spool_bytes = s.spool_bytes + s.mem_bytes;
		this->_st.spool_full_ms = s.paused_ms;
		this->_st.spool_reader_lag_s = this->_behind_since_ms == 0 ? 0 : (now - this->_behind_since_ms) / 1000;
		this->_st.spool_replay_bytes = replaying ? s.spool_bytes + s.mem_bytes : 0;
		pthread_mutex_unlock(&this->_mu);
	}
	// A concurrent attempt that ended without a proven handoff: counted by its named reason (the part before ':')
	void _seed_aborted(seed_attempt& sa, const std::string& full_reason) {
		if (!sa.concurrent || !sa.reason.empty()) {
			return;
		}
		std::string r = full_reason;
		const size_t c = r.find(':');
		if (c != std::string::npos) {
			r = r.substr(0, c);
		}
		sa.reason = r;
		pthread_mutex_lock(&this->_mu);
		this->_st.seed_aborted[r]++;
		pthread_mutex_unlock(&this->_mu);
		log_warning("partition %d: the concurrent seed ends: %s", this->_p.partition, full_reason.c_str());
	}

	reader_io _pull_io(const std::string& host, int port) {
		reader_io io;
		const int connect_ms = this->_c.connect_timeout_ms, read_ms = this->_c.read_timeout_ms;
		io.factory = [host, port, connect_ms, read_ms]() { return bounded_connection(host, port, connect_ms, read_ms); };
		io.borrowed = false;
		io.retries = 3;
		return io;
	}
	// the control connection the master dialed: one request/response at a time, shared with _probe_dial
	reader_io _dial_io(const shared_dial_session& sess) {
		reader_io io;
		const int read_ms = this->_c.read_timeout_ms;
		io.factory = [sess]() { return shared_connection(sess->conn); };
		io.borrowed = true;
		io.retries = 0;
		io.lock = [this, sess, read_ms]() {
			pthread_mutex_lock(&this->_ctl_mu);
			sess->conn->set_deadline_from_now(read_ms + 3000);
		};
		io.unlock = [this, sess]() {
			sess->conn->clear_deadlines();
			pthread_mutex_unlock(&this->_ctl_mu);
		};
		io.keepalive = [this, sess]() {
			source_identity t;
			this->_probe_dial(sess, t);		// a `stats` is a request: the session is not idle
		};
		return io;
	}

	seed_spool::config _spool_config(const seed_attempt& sa, const reader_io& io, const wal_archive::identity& id, uint64_t cp_seq) {
		seed_spool::config cfg;
		cfg.dir = sa.dir;
		cfg.token = sa.token;
		cfg.cp_seq = cp_seq;
		cfg.id = id;
		cfg.max_lag_ms = static_cast<int64_t>(this->_c.seed_spool_max_lag_s) * 1000;
		cfg.max_bps = this->_c.seed_reader_max_bps;
		cfg.poll_ms = std::max(50, this->_c.poll_interval_ms);
		cfg.transport_retries = io.retries;
		cfg.borrowed = io.borrowed;
		cfg.exchange_lock = io.lock;
		cfg.exchange_unlock = io.unlock;
		cfg.keepalive = io.keepalive;
		// test seam (inert unless the variable is set): the spool's fsync is slowed by the number of milliseconds in the file,
		// a long value stands for a reader that stops (docs/design-concurrent-seed.md §9.2: C4)
		const char* slow = getenv("FLARE_TEST_SEED_SPOOL_SLOW_FILE");
		if (slow != NULL && *slow != '\0') {
			const std::string file = slow;
			cfg.before_flush = [file]() {
				std::ifstream f(file.c_str());
				long long ms = 0;
				if (f && (f >> ms) && ms > 0) {
					for (long long left = ms; left > 0; left -= 100) {
						usleep(static_cast<useconds_t>(std::min<long long>(left, 100)) * 1000);
					}
				}
			};
		}
		return cfg;
	}
	// test seam (inert unless the variable is set): the replay waits while the file exists, so a test can restart the
	// process during the replay (C6)
	static bool _replay_barrier_up() {
		const char* f = getenv("FLARE_TEST_SEED_REPLAY_BARRIER_FILE");
		return f != NULL && *f != '\0' && access(f, F_OK) == 0;
	}

	// The offer on the snapshot request and, on the header's capability, the reader (§1.2). `before` is the identity probed
	// before the seed: the stream must carry it (S3).
	void _seed_offer(op_repl_snapshot* sp, seed_attempt* sa, const std::string& attempt, const source_identity& before, const reader_io& io) {
		if (!this->_c.seed_concurrent_wal) {
			log_notice("partition %d: seed: seed_concurrent_wal = off: the classic serial seed", this->_p.partition);
			return;
		}
		if (!this->_seed_space.offer_allowed(before.master_id, before.epoch)) {
			log_notice("partition %d: seed: the source had no room for a concurrent seed (busy space; master_id %s, epoch %s): no seed token, the classic serial seed",
				this->_p.partition, before.master_id.c_str(), before.epoch.c_str());
			return;
		}
		sa->token = seed_spool::make_token();
		sa->dir = this->_spool_path(attempt);
		sp->set_seed_offer(sa->token);
		const uint64_t floor = _seed_floor_bytes();
		sp->set_header_hook([this, sa, before, io, floor](const op_repl_snapshot::seed_header& h, std::string& why) -> bool {
			if (!h.has_seed) {
				log_notice("partition %d: seed: master has no concurrent WAL: the classic serial seed", this->_p.partition);
				return true;
			}
			if (h.master_id != before.master_id) {
				why = seed_spool::kReasonSourceChanged;
				return false;
			}
			if (mkdir_p(this->_spool_base()) < 0) {
				sa->serial("cannot create " + this->_spool_base());
				return true;
			}
			sa->total_bytes = h.total_bytes;
			sa->same_device = this->_c.seed_spool_dir.empty() || copy_fs::same_device(this->_c.seed_spool_dir, this->_p.data_dir);
			wal_archive::identity id;
			id.epoch = before.epoch;
			id.incarnation = before.incarnation;
			id.master_id = before.master_id;
			seed_spool::config cfg = this->_spool_config(*sa, io, id, h.cp_seq);
			cfg.token = h.token;
			const seed_spool::space_info si = seed_spool::probe_space(this->_spool_base());
			uint64_t cap = this->_c.seed_spool_max_bytes;
			if (si.ram_backed) {
				cap = seed_spool::auto_cap_ram(si.mem_available, cap, si.cgroup_room);
			} else if (cap == 0) {
				cap = seed_spool::auto_cap_disk(si.free_bytes, sa->same_device ? h.total_bytes : 0, floor, si.device_bytes);
			}
			if (cap == 0) {
				sa->serial("no room for the WAL spool beside the snapshot (" + (si.unreadable.empty() ? std::string("free ")
					+ boost::lexical_cast<std::string>(si.free_bytes) : si.unreadable) + ")");
				return true;
			}
			cfg.cap_bytes = cap;
			const bool same = sa->same_device;
			cfg.reserve = [sa, floor, same]() -> uint64_t {
				const uint64_t got = __atomic_load_n(&sa->received, __ATOMIC_SEQ_CST);
				return floor + (same && sa->total_bytes > got ? sa->total_bytes - got : 0);
			};
			sa->spool = new seed_spool::seed_wal_spool(cfg, io.factory);
			if (sa->spool->start() < 0) {
				sa->serial("the WAL reader cannot start: " + sa->spool->reason());
				return true;
			}
			sa->concurrent = true;
			sa->start_watch();
			log_notice("partition %d: seed: master serves the concurrent WAL (checkpoint %llu, %llu bytes): the reader starts, spool %s, cap %llu",
				this->_p.partition, (unsigned long long)h.cp_seq, (unsigned long long)h.total_bytes, sa->dir.c_str(), (unsigned long long)cap);
			return true;
		});
		// the precheck of space before the first byte (§2.4 rule 1): the first slices have measured the WAL rate
		sp->set_first_file_hook([this, sa, floor](std::string&) -> bool {
			if (!sa->concurrent) {
				return true;
			}
			const seed_spool::spool_stats st = sa->spool->snapshot();
			const double rate = this->_c.snapshot_bwlimit_kbps > 0 ? this->_c.snapshot_bwlimit_kbps * 1024.0 : 50.0 * 1048576.0;
			const uint64_t spool_min = seed_spool::spool_min_bytes(st.wal_bytes_per_second, static_cast<double>(sa->total_bytes) / rate);
			std::string w;
			bool ok;
			if (sa->same_device) {
				ok = seed_spool::precheck_ok(seed_spool::probe_space(this->_spool_base()), sa->total_bytes, spool_min, floor, &w);
			} else {
				ok = seed_spool::precheck_ok(seed_spool::probe_space(this->_spool_base()), 0, spool_min, floor, &w)
					&& seed_spool::precheck_ok(seed_spool::probe_space(this->_p.data_dir), sa->total_bytes, 0, floor, &w);
			}
			// a reader that has already failed for another reason keeps its failure: the seed ends with it
			if (!ok && !seed_spool::reader_ends_transfer(*sa->spool)) {
				sa->serial("no room: " + (w.empty() ? std::string("the files and the WAL spool do not fit") : w));
			}
			return true;
		});
	}
	// The source refused the offer for lack of space: waiting does not make room, so the next attempts at it offer no token.
	// Without a token there is nothing to record (a serve that does not attach is not admitted on space).
	void _note_seed_space_refusal(const seed_attempt& sa, const source_identity& before) {
		if (sa.token.empty()) {
			return;
		}
		this->_seed_space.note(before.master_id, before.epoch);
		pthread_mutex_lock(&this->_mu);
		this->_st.seed_aborted["source_no_space"]++;
		pthread_mutex_unlock(&this->_mu);
		log_warning("partition %d: the concurrent seed is given up: the source has no room for it (busy space; master_id %s, epoch %s): the next attempts offer no seed token "
			"(the classic serial seed) until a seed is proven or the source changes", this->_p.partition, before.master_id.c_str(), before.epoch.c_str());
	}
	// the transfer's watch: an ended reader ends the transfer at once (the seed fails while the files still arrive)
	bool _reader_alive(seed_attempt* sa, std::string& w) {
		if (sa->spool != NULL && seed_spool::reader_ends_transfer(*sa->spool)) {
			w = "seed reader: " + sa->spool->reason();
			return false;
		}
		return true;
	}

	// After the commit: replay the spool onto the copy while the reader runs; when the replay has caught up with the reader,
	// stop it and hand over to the follower (§6.2). `rec` is the durable `following` record (carrying spool=). true = the spool
	// is drained and the record no longer names it; false = stopping, or the copy was held (the record no longer names it).
	bool _spool_drain(seed_attempt& sa, state_record rec) {
		this->_seed_stage("spool-replay");
		this->_set_phase("following");
		bool reader_ended = false;
		std::string reader_reason;
		uint64_t idle_rounds = 0;
		for (;;) {
			if (this->_stop()) {
				sa.keep = true;		// a restart resumes from the spool
				return false;
			}
			while (_replay_barrier_up() && !this->_stop()) {
				this->_note_spool(sa, true);
				usleep(100000);
			}
			if (this->_stop()) {
				sa.keep = true;
				return false;
			}
			if (!reader_ended && (sa.spool->failed() || !sa.spool->running())) {
				reader_ended = true;
				reader_reason = sa.spool->reason();
			}
			const seed_spool::replay_result rr = sa.spool->replay_round(this->_rdb, this->_rdb->get_incarnation(), 0);
			this->_note_spool(sa, true);
			pthread_mutex_lock(&this->_mu);
			this->_st.cursor = rr.cursor;
			if (rr.applied > 0) {
				this->_st.progress_unix = now_unix();
			}
			pthread_mutex_unlock(&this->_mu);
			if (rr.st == seed_spool::replay_result::failed) {
				return this->_spool_hold(sa, rec, rr.reason);
			}
			const bool progressed = rr.segments > 0 || rr.applied > 0;
			if (reader_ended) {
				if (progressed) {
					continue;		// more durable segments may be left
				}
				// the reader is over (the source went away, purged the position, switched): what is durable is applied. The
				// copy is proven and valid to its cursor; the follower asks the source from there and judges it as it always did.
				if (sa.spool->ended_unattached()) {
					// the reader's first request was answered only after the transfer: not a failure of the seed
					log_notice("partition %d: seed: the source's serve ended before the WAL reader attached: back to the classic serial seed, the follower continues from %llu",
						this->_p.partition, (unsigned long long)rr.cursor);
					return this->_spool_handoff(sa, rec);
				}
				if (!reader_reason.empty()) {
					this->_seed_aborted(sa, reader_reason);
				}
				log_warning("partition %d: the WAL reader ended during the replay (%s): the copy holds the spool up to %llu; the follower continues from there",
					this->_p.partition, reader_reason.empty() ? "stopped" : reader_reason.c_str(), (unsigned long long)rr.cursor);
				return this->_spool_handoff(sa, rec);
			}
			if (sa.spool->converged_at(this->_rdb->get_repl_last_lsn())) {
				sa.spool->stop();		// the group in memory becomes a segment
				for (;;) {
					const seed_spool::replay_result last = sa.spool->replay_round(this->_rdb, this->_rdb->get_incarnation(), 0);
					this->_note_spool(sa, true);
					if (last.st == seed_spool::replay_result::failed) {
						return this->_spool_hold(sa, rec, last.reason);
					}
					if (last.segments == 0 && last.applied == 0) {
						break;
					}
				}
				return this->_spool_handoff(sa, rec);
			}
			if (!progressed) {
				idle_rounds++;
				this->_sleep_ms(idle_rounds < 5 ? 50 : 200);
			} else {
				idle_rounds = 0;
			}
		}
	}
	// the record no longer names the spool; the directory goes with `sa`
	bool _spool_handoff(seed_attempt& sa, state_record rec) {
		sa.spool->stop();
		sa.spool->cleanup();
		rec.spool.clear();
		if (!this->_store_state(rec)) {
			sa.keep = true;
			return false;
		}
		this->_publish_identity();
		log_notice("partition %d: the spool is replayed: cursor %llu; the follower takes over", this->_p.partition,
			(unsigned long long)this->_rdb->get_repl_last_lsn());
		return true;
	}
	// A failure of the replay itself (a refusal, a CRC mismatch on a spool record, a gap): the copy applied a verified
	// prefix and is HELD with the named reason (the standby never re-seeds by itself).
	bool _spool_hold(seed_attempt& sa, state_record rec, const std::string& reason) {
		this->_seed_aborted(sa, reason);
		sa.spool->stop();
		sa.keep = true;			// left for diagnosis until the next seed or start removes it
		rec.spool.clear();
		if (!this->_store_state(rec)) {
			return false;
		}
		this->_enter_hold("seed_spool_replay:" + reason, this->_local());
		return false;
	}

	// A restart while the record names a spool (§5.3b): the durable segments above the cursor are applied first (the master may
	// already have purged them), the reader asks for what is newer. true = handled (the record no longer names it) or stopping.
	void _resume_spool(const local_view& lv) {
		state_record rec = lv.state;
		const std::string attempt = rec.spool;
		seed_attempt sa(this);
		sa.dir = this->_spool_path(attempt);
		if (!copy_fs::dir_exists(sa.dir)) {
			log_warning("partition %d: the spool %s named by the record is gone: the follower continues from the cursor %llu", this->_p.partition,
				sa.dir.c_str(), (unsigned long long)lv.cursor);
			rec.spool.clear();
			this->_store_state(rec);
			return;
		}
		reader_io io;
		if (this->_slot != NULL) {
			shared_dial_session sess = this->_slot->session();
			if (!sess || !sess->conn->is_available()) {
				// no connection yet: the durable segments are applied without a reader, the follower asks the master after
				io.factory = []() { return shared_connection(); };
				io.retries = 0;
			} else {
				io = this->_dial_io(sess);
			}
		} else {
			std::string host, why;
			int port = 0;
			if (this->_master(host, port, why)) {
				io = this->_pull_io(host, port);
			} else {
				io.factory = []() { return shared_connection(); };
				io.retries = 0;
			}
		}
		wal_archive::identity id;
		id.epoch = rec.epoch;
		id.incarnation = rec.incarnation;
		id.master_id = rec.master_id;
		seed_spool::config cfg = this->_spool_config(sa, io, id, rec.seed_seq);
		cfg.token.clear();			// the serve of the old token is long over: a plain reader of the follower's kind
		cfg.resume = true;
		cfg.resume_from = lv.cursor;
		const seed_spool::space_info si = seed_spool::probe_space(this->_spool_base());
		cfg.cap_bytes = this->_c.seed_spool_max_bytes;
		if (si.ram_backed) {
			cfg.cap_bytes = seed_spool::auto_cap_ram(si.mem_available, cfg.cap_bytes, si.cgroup_room);
		}
		sa.spool = new seed_spool::seed_wal_spool(cfg, io.factory);
		if (sa.spool->start() < 0) {
			// a spool that cannot be trusted is not applied (S5, S6); the follower reads the same WAL from the master
			log_warning("partition %d: the spool %s cannot be resumed (%s): nothing of it is applied; the follower continues from the cursor %llu",
				this->_p.partition, sa.dir.c_str(), sa.spool->reason().c_str(), (unsigned long long)lv.cursor);
			sa.concurrent = true;
			this->_seed_aborted(sa, sa.spool->reason());
			rec.spool.clear();
			this->_store_state(rec);
			return;
		}
		sa.concurrent = true;
		sa.keep = false;
		log_notice("partition %d: restart during the replay: the spool %s is resumed at cursor %llu", this->_p.partition, sa.dir.c_str(),
			(unsigned long long)lv.cursor);
		this->_spool_drain(sa, rec);
	}
	// }}}

	// {{{ seed (repl_snapshot)
	bool _seed(const std::string& cause) {
		if (this->_slot != NULL) {
			return this->_seed_dial(cause);
		}
		// at least reseed_min_interval_s between two snapshots of one partition
		while (!this->_stop() && this->_last_seed_unix > 0
				&& now_unix() < this->_last_seed_unix + this->_c.reseed_min_interval_s) {
			this->_set_phase("reseed_wait");
			this->_sleep_ms(500);
		}
		if (this->_stop()) {
			return false;
		}
		this->_set_phase("seeding");
		std::string host, why;
		int port = 0;
		if (!find_master(this->_c, this->_p, host, port, why)) {
			this->_set_error("seed: master not found: " + why);
			log_warning("partition %d: seed (%s) waits: the master is not known now (%s)", this->_p.partition, cause.c_str(), why.c_str());
			return false;
		}
		const std::string source = host + ":" + boost::lexical_cast<std::string>(port);
		source_identity before;
		if (!probe_source(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms, before) || !before.complete) {
			this->_set_error("seed: " + source + " did not name its identity");
			log_warning("partition %d: seed (%s) waits: %s did not name its identity (epoch, incarnation, master_id)", this->_p.partition, cause.c_str(), source.c_str());
			return false;
		}
		// The record goes down BEFORE the directory is touched: from here until
		// the snapshot is proven, a restart holds the copy instead of continuing (and never seeds on its own).
		if (!this->_begin_seed()) {
			return false;
		}
		state_record seeding = this->_state;
		seeding.phase = state_record::phase_seeding;
		seeding.partition = this->_p.partition;
		seeding.attempt = storage_rocksdb::new_attempt_id();
		seeding.source = source;
		seeding.seeded_unix = now_unix();
		seeding.epoch.clear();
		seeding.incarnation.clear();
		seeding.master_id.clear();
		seeding.local_incarnation.clear();
		seeding.seed_seq = 0;
		seeding.spool.clear();
		if (!this->_store_state(seeding)) {
			return false;
		}
		this->_last_seed_unix = seeding.seeded_unix;
		seed_scope scope(this);
		log_notice("partition %d: seed from %s (cause %s): epoch %s, incarnation %s, master_id %s", this->_p.partition, source.c_str(),
			cause.c_str(), before.epoch.c_str(), before.incarnation.c_str(), before.master_id.c_str());

		const uint64_t t0 = now_ms();
		// nothing of an earlier attempt's spool may be matched against this checkpoint (§3 S6)
		this->_purge_spools("");
		shared_connection c(bounded_connection(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms));
		if (c->open() < 0) {
			this->_set_error("seed: cannot connect to " + source);
			return false;
		}
		// receive into staging: nothing of the live copy is touched until the commit below
		std::string staging;
		if (this->_rdb->prepare_snapshot_staging(staging) < 0) {
			this->_set_error("seed: cannot prepare the staging directory");
			return false;
		}
		struct staging_guard {
			storage_rocksdb* rdb;
			std::string dir;
			bool armed;
			~staging_guard() { if (armed) rdb->remove_snapshot_staging(dir); }
		} sguard = { this->_rdb, staging, true };
		seed_attempt sa(this);
		sa.kick.reset(new seed_spool::socket_kick(c));
		op_repl_snapshot* sp = new op_repl_snapshot(c, this->_rdb);
		sp->set_receive_dir(staging);
		sp->set_progress([this, &sa](uint64_t got, uint64_t total) {
			__atomic_store_n(&sa.received, got, __ATOMIC_SEQ_CST);
			this->_seed_bytes(got, total);
			this->_note_spool(sa, false);
		});
		if (this->_c.snapshot_bwlimit_kbps > 0) {
			sp->set_bwlimit(static_cast<uint64_t>(this->_c.snapshot_bwlimit_kbps));
		}
		this->_seed_offer(sp, &sa, seeding.attempt, before, this->_pull_io(host, port));
		// a stop request ends the transfer between files (the swap never starts), and so does a reader that has failed
		sp->set_space_watch([this, &sa](std::string& w) -> bool {
			if (this->_stop()) {
				w = "stopping";
				return false;
			}
			return this->_reader_alive(&sa, w);
		});
		const int rc = sp->run_client();
		const bool busy = sp->is_busy();
		const bool busy_space = sp->is_busy_space();
		const uint64_t seq = sp->get_received_seq();
		const int64_t carried = sp->get_received_count();
		delete sp;
		sa.stop_watch();
		c->close();
		if (rc == 0 && sa.spool != NULL && sa.spool->ended_unattached()) {
			sa.serial("the source's serve ended before the WAL reader attached");
		}
		if (rc == 0 && sa.spool != NULL && sa.spool->failed()) {
			this->_seed_aborted(sa, sa.spool->reason());
			this->_set_error("seed: the WAL reader failed (" + sa.spool->reason() + ")");
			return false;
		}
		if (rc != 0) {
			if (busy_space) {
				this->_note_seed_space_refusal(sa, before);
			}
			if (sa.spool != NULL && seed_spool::reader_ends_transfer(*sa.spool)) {
				this->_seed_aborted(sa, sa.spool->reason());
				this->_set_error("seed: aborted (" + sa.spool->reason() + ")");
			} else {
				this->_seed_aborted(sa, "transfer_failed");
				this->_set_error(busy_space ? "seed: the source has no room for a concurrent seed (busy space)"
						: busy ? "seed: the source is serving another snapshot (busy)" : "seed: the snapshot transfer failed");
			}
			log_warning("partition %d: seed from %s %s; the copy in %s is NOT continued (record: seeding)", this->_p.partition,
				source.c_str(), busy_space ? "has no room" : busy ? "is busy" : "failed", this->_p.data_dir.c_str());
			return false;
		}
		// staging checks (the live copy is still untouched): the staged copy opens and carries the probed history, and (S4) the
		// history of the WAL stream
		std::string staged_epoch, staged_master;
		if (this->_rdb->verify_staged_snapshot(staging, &staged_epoch, &staged_master) < 0) {
			this->_seed_aborted(sa, "staged_verify");
			this->_set_error("seed: the staged snapshot failed verification");
			return false;
		}
		if (staged_epoch != before.epoch || staged_master != before.master_id
				|| (sa.concurrent && !sa.spool->checkpoint_matches(staged_epoch, staged_master))) {
			this->_seed_aborted(sa, seed_spool::kReasonCheckpointIdentity);
			this->_set_error("seed: the snapshot is not of the probed history");
			log_err("partition %d: the staged snapshot carries epoch %s / lineage %s, not the probed %s / %s -> not accepted", this->_p.partition,
				staged_epoch.c_str(), staged_master.c_str(), before.epoch.c_str(), before.master_id.c_str());
			return false;
		}
		source_identity after;
		if (!probe_source(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms, after) || !after.same_as(before)) {
			this->_seed_aborted(sa, seed_spool::kReasonSourceChanged);
			this->_set_error("seed: the source changed during the snapshot");
			log_err("partition %d: the source's identity changed (or could not be read) while the snapshot was taken -> not accepted", this->_p.partition);
			return false;
		}
		// the commit: sentinel, verified checkpoint, cursor = the checkpoint's exact sequence (the reader keeps running)
		sguard.armed = false;			// the commit renames the staging directory (or removes it itself)
		if (this->_rdb->commit_staged_snapshot(staging, seq, carried) < 0) {
			sguard.armed = true;
			this->_seed_aborted(sa, "commit_failed");
			this->_set_error("seed: the snapshot commit failed");
			return false;
		}
		// now prove it is the source we probed
		const std::string got_epoch = this->_rdb->get_source_epoch();
		const std::string got_master = this->_rdb->get_master_id();
		const std::string got_local = this->_rdb->get_incarnation();
		const uint64_t cursor = this->_rdb->get_repl_last_lsn();
		if (cursor == 0 || got_local.empty() || got_epoch != before.epoch || got_master != before.master_id) {
			this->_seed_aborted(sa, seed_spool::kReasonCheckpointIdentity);
			this->_set_error("seed: the snapshot is not of the probed history");
			log_err("partition %d: the snapshot carries epoch %s / lineage %s at %llu, not the probed %s / %s -> not accepted", this->_p.partition,
				got_epoch.c_str(), got_master.c_str(), (unsigned long long)cursor, before.epoch.c_str(), before.master_id.c_str());
			return false;
		}
		if (seq != 0 && seq != cursor) {
			this->_seed_aborted(sa, seed_spool::kReasonCheckpointIdentity);
			this->_set_error("seed: the cursor is not the checkpoint's sequence");
			log_err("partition %d: the cursor %llu is not the checkpoint's sequence %llu -> not accepted", this->_p.partition,
				(unsigned long long)cursor, (unsigned long long)seq);
			return false;
		}
		state_record following = seeding;
		following.phase = state_record::phase_following;
		following.epoch = before.epoch;
		following.incarnation = before.incarnation;
		following.master_id = before.master_id;
		following.local_incarnation = got_local;
		following.seed_seq = cursor;
		following.seed_count = seeding.seed_count + 1;
		following.attempt.clear();
		// a concurrent seed: the record names the spool in the same atomic write that makes the copy `following`
		// (§6.2.2); a restart before the replay is drained resumes from it
		following.spool = sa.concurrent ? seeding.attempt : std::string();
		if (!this->_store_state(following)) {
			return false;
		}
		sa.keep = sa.concurrent;
		this->_after_seed_proven();
		const uint64_t ms = now_ms() - t0;
		pthread_mutex_lock(&this->_mu);
		this->_st.snapshots++;
		this->_st.snapshot_bytes = this->_rdb->local_copy_bytes();
		this->_st.snapshot_last_ms = ms;
		this->_st.snapshot_last_unix = now_unix();
		this->_st.source = source;
		this->_st.last_error.clear();
		this->_st.source_latest = cursor;
		this->_st.behind_since_unix = 0;
		pthread_mutex_unlock(&this->_mu);
		this->_publish_identity();
		this->_unprovable = 0;
		this->_waits = 0;
		this->_backoff_reset();
		log_notice("partition %d: SEEDED from %s in %llu ms: %llu bytes, cursor %llu, epoch %s, incarnation %s, master_id %s", this->_p.partition,
			source.c_str(), (unsigned long long)ms, (unsigned long long)this->_rdb->local_copy_bytes(), (unsigned long long)cursor,
			before.epoch.c_str(), before.incarnation.c_str(), before.master_id.c_str());
		if (sa.concurrent) {
			// the copy is proven and at the checkpoint; the spool is replayed onto it with the reader still running, and the
			// follower takes over a few seconds behind the source (a held or stopped replay is handled inside)
			this->_spool_drain(sa, following);
		}
		scope.proven = true;
		return true;
	}
	// }}}

	// {{{ seed over the reverse dial (design 4, 4.1, 4.2)
	// The same seed as above, with the transport the master chose: the control connection it dialed
	// carries `stats` and `repl_snapshot_request`, the snapshot arrives on a second connection the master
	// dials for this attempt. The transfer lands in staging (no lock), is verified and checked against the
	// probed history there, and only the commit - token check, then sentinel, directory swap, synced
	// batch, STANDBY_STATE - runs under the partition's fencing lock.
	bool _seed_dial(const std::string& cause) {
		while (!this->_stop() && this->_last_seed_unix > 0
				&& now_unix() < this->_last_seed_unix + this->_c.reseed_min_interval_s) {
			this->_set_phase("reseed_wait");
			this->_sleep_ms(500);
		}
		if (this->_stop()) {
			return false;
		}
		this->_set_phase("seeding");
		shared_dial_session sess = this->_slot->session();
		if (!sess || !sess->conn->is_available()) {
			this->_set_error("seed: no connection from the master");
			log_warning("partition %d: seed (%s) waits: the master has not connected", this->_p.partition, cause.c_str());
			return false;
		}
		const std::string source = sess->from;
		source_identity before;
		if (!this->_probe_dial(sess, before) || !before.complete) {
			this->_set_error("seed: " + source + " did not name its identity");
			log_warning("partition %d: seed (%s) waits: %s did not name its identity (epoch, incarnation, master_id)", this->_p.partition, cause.c_str(), source.c_str());
			this->_slot->drop(sess);
			return false;
		}
		if (!same_identity(sess->hello.id, before)) {
			this->_set_error("seed: the master's identity changed since its hello");
			log_warning("partition %d: seed (%s): the master's identity is not the one it named in its hello: the connection is closed, the master connects again", this->_p.partition, cause.c_str());
			this->_slot->drop(sess);
			return false;
		}
		// The record goes down BEFORE the directory is touched (as in pull mode)
		if (!this->_begin_seed()) {
			return false;
		}
		state_record seeding = this->_state;
		seeding.phase = state_record::phase_seeding;
		seeding.partition = this->_p.partition;
		seeding.attempt = storage_rocksdb::new_attempt_id();
		seeding.source = source;
		seeding.seeded_unix = now_unix();
		seeding.epoch.clear();
		seeding.incarnation.clear();
		seeding.master_id.clear();
		seeding.local_incarnation.clear();
		seeding.seed_seq = 0;
		seeding.spool.clear();
		if (!this->_store_state(seeding)) {
			return false;
		}
		this->_last_seed_unix = seeding.seeded_unix;
		seed_scope scope(this);
		this->_purge_spools("");		// nothing of an earlier attempt's spool may be matched against this checkpoint (§3 S6)
		log_notice("partition %d: seed from %s (cause %s, reverse dial, session %llu): epoch %s, incarnation %s, master_id %s", this->_p.partition, source.c_str(),
			cause.c_str(), (unsigned long long)sess->gen, before.epoch.c_str(), before.incarnation.c_str(), before.master_id.c_str());

		const uint64_t t0 = now_ms();
		uint64_t gen = 0;
		std::string attempt;
		if (!this->_slot->begin_attempt(gen, attempt) || gen != sess->gen) {
			this->_slot->end_attempt();
			this->_set_error("seed: the master's session changed");
			return false;
		}
		struct attempt_guard {
			dial_slot* s;
			~attempt_guard() { s->end_attempt(); }
		} guard = { this->_slot };

		// 1. ask the master (over the connection it dialed) to open the snapshot connection
		dial::snapshot_request req;
		req.partition = this->_p.partition;
		req.session_gen = gen;
		req.attempt_id = attempt;
		{
			const std::string line = dial::format_snapshot_request(req) + "\r\n";
			connection_tcp* t = sess->conn.get();
			t->set_deadline_from_now(this->_c.read_timeout_ms + 3000);
			bool ok = sess->conn->write(line.c_str(), line.size()) >= 0;
			char* reply = NULL;
			std::string r;
			if (ok && sess->conn->readline(&reply) >= 0 && reply != NULL) {
				r = reply;
				delete[] reply;
			} else {
				ok = false;
			}
			t->clear_deadlines();
			while (!r.empty() && (r[r.size() - 1] == '\n' || r[r.size() - 1] == '\r')) {
				r.erase(r.size() - 1);
			}
			if (!ok) {
				this->_set_error("seed: the master did not answer the snapshot request");
				this->_slot->drop(sess);
				return false;
			}
			if (r != "OK") {
				this->_set_error("seed: the master refused the snapshot request (" + r + ")");
				log_warning("partition %d: the master refused the snapshot request: %s", this->_p.partition, r.c_str());
				return false;
			}
		}
		// 2. the master's connection for this attempt (accepted by the listener only if it matches the session and the attempt)
		shared_connection_tcp snap = this->_slot->wait_snapshot(this->_c.snapshot_connect_wait_ms, this->_stopping, gen, attempt);
		if (!snap) {
			this->_set_error("seed: the master did not open the snapshot connection");
			log_warning("partition %d: no snapshot connection of attempt %s arrived within %d ms", this->_p.partition, attempt.c_str(), this->_c.snapshot_connect_wait_ms);
			return false;
		}
		// 3. receive into staging: no lock, nothing of the live copy is touched
		std::string staging;
		if (this->_rdb->prepare_snapshot_staging(staging) < 0) {
			snap->close();
			this->_set_error("seed: cannot prepare the staging directory");
			return false;
		}
		struct staging_guard {
			storage_rocksdb* rdb;
			std::string dir;
			bool armed;
			~staging_guard() { if (armed) rdb->remove_snapshot_staging(dir); }
		} sguard = { this->_rdb, staging, true };
		seed_attempt sa(this);
		sa.kick.reset(new seed_spool::socket_kick(snap->get_sock()));
		op_repl_snapshot* sp = new op_repl_snapshot(shared_connection(snap), this->_rdb);
		sp->set_receive_dir(staging);
		sp->set_progress([this, &sa](uint64_t got, uint64_t total) {
			__atomic_store_n(&sa.received, got, __ATOMIC_SEQ_CST);
			this->_seed_bytes(got, total);
			this->_note_spool(sa, false);
		});
		if (this->_c.snapshot_bwlimit_kbps > 0) {
			sp->set_bwlimit(static_cast<uint64_t>(this->_c.snapshot_bwlimit_kbps));
		}
		// the WAL reader runs on the control connection the master dialed (§1.3), serialised with the probes
		this->_seed_offer(sp, &sa, seeding.attempt, before, this->_dial_io(sess));
		dial_slot* slot = this->_slot;
		sp->set_space_watch([this, slot, gen, attempt, &sa](std::string& w) -> bool {
			if (this->_stop()) {
				w = "stopping";
				return false;
			}
			if (!slot->gate().attempt_is(gen, attempt)) {
				w = "superseded";
				return false;
			}
			return this->_reader_alive(&sa, w);
		});
		const int rc = sp->run_client();
		const bool busy = sp->is_busy();
		const bool busy_space = sp->is_busy_space();
		const uint64_t seq = sp->get_received_seq();
		const int64_t carried = sp->get_received_count();
		delete sp;
		sa.stop_watch();
		snap->close();
		if (rc == 0 && sa.spool != NULL && sa.spool->ended_unattached()) {
			sa.serial("the source's serve ended before the WAL reader attached");
		}
		if (sa.spool != NULL && seed_spool::reader_ends_transfer(*sa.spool)) {
			// the reader ended (the position was purged, the source changed or retired, the spool is full of a slow disk ...):
			// the seed fails now, while the files were still arriving, and nothing is committed
			const std::string why = sa.spool->reason();
			this->_seed_aborted(sa, why);
			this->_set_error("seed: aborted (" + why + ")");
			if (why.compare(0, strlen(seed_spool::kReasonSourceLost), seed_spool::kReasonSourceLost) == 0
					|| why.compare(0, strlen(seed_spool::kReasonWireFault), seed_spool::kReasonWireFault) == 0
					|| why.compare(0, strlen(seed_spool::kReasonUnknownReply), seed_spool::kReasonUnknownReply) == 0) {
				this->_slot->drop(sess);		// the control connection may carry an unread reply: the master dials again
			}
			return false;
		}
		if (rc != 0) {
			if (busy_space) {
				this->_note_seed_space_refusal(sa, before);
			}
			this->_seed_aborted(sa, "transfer_failed");
			this->_set_error(busy_space ? "seed: the source has no room for a concurrent seed (busy space)"
					: busy ? "seed: the source is serving another snapshot (busy)" : "seed: the snapshot transfer failed");
			log_warning("partition %d: seed from %s %s; the copy in %s is NOT continued (record: seeding)", this->_p.partition,
				source.c_str(), busy_space ? "has no room" : busy ? "is busy" : "failed", this->_p.data_dir.c_str());
			return false;
		}
		// 4. staging checks (still no lock): the staged copy opens, carries the probed history
		std::string staged_epoch, staged_master;
		if (this->_rdb->verify_staged_snapshot(staging, &staged_epoch, &staged_master) < 0) {
			this->_seed_aborted(sa, "staged_verify");
			this->_set_error("seed: the staged snapshot failed verification");
			return false;
		}
		if (staged_epoch != before.epoch || staged_master != before.master_id
				|| (sa.concurrent && !sa.spool->checkpoint_matches(staged_epoch, staged_master))) {
			this->_seed_aborted(sa, seed_spool::kReasonCheckpointIdentity);
			this->_set_error("seed: the snapshot is not of the probed history");
			log_err("partition %d: the staged snapshot carries epoch %s / lineage %s, not the probed %s / %s -> not accepted", this->_p.partition,
				staged_epoch.c_str(), staged_master.c_str(), before.epoch.c_str(), before.master_id.c_str());
			return false;
		}
		// 5. the final check: the master that sent it is still the one adopted, with the identity probed
		source_identity after;
		if (this->_slot->session() != sess || !this->_probe_dial(sess, after) || !after.same_as(before)) {
			this->_seed_aborted(sa, seed_spool::kReasonSourceChanged);
			this->_set_error("seed: the source changed during the snapshot");
			log_err("partition %d: the source's identity changed (or could not be read) while the snapshot was taken -> not accepted", this->_p.partition);
			return false;
		}
		test_commit_barrier("before_lock");
		// 6. the commit, under the fencing lock: the token first, then the swap and the state
		this->_slot->gate().lock_for_commit();
		struct unlock_guard {
			dial::fencing_gate* g;
			bool held;
			void release() { if (held) { held = false; g->unlock(); } }
			~unlock_guard() { release(); }
		} lock = { &this->_slot->gate(), true };
		if (!this->_slot->gate().token_is(gen, attempt)) {
			this->_seed_aborted(sa, "superseded");
			this->_set_error("seed: superseded by a newer session");
			log_warning("partition %d: the snapshot of attempt %s (session %llu) is dropped at the commit: a newer session was adopted; the live copy, its cursor and STANDBY_STATE are unchanged",
				this->_p.partition, attempt.c_str(), (unsigned long long)gen);
			return false;
		}
		test_commit_barrier("in_lock");
		sguard.armed = false;			// the commit renames the staging directory (or removes it itself)
		if (this->_rdb->commit_staged_snapshot(staging, seq, carried) < 0) {
			sguard.armed = true;		// a refused commit leaves the directory: remove it
			this->_seed_aborted(sa, "commit_failed");
			this->_set_error("seed: the snapshot commit failed");
			return false;
		}
		const std::string got_epoch = this->_rdb->get_source_epoch();
		const std::string got_master = this->_rdb->get_master_id();
		const std::string got_local = this->_rdb->get_incarnation();
		const uint64_t cursor = this->_rdb->get_repl_last_lsn();
		if (cursor == 0 || got_local.empty() || got_epoch != before.epoch || got_master != before.master_id || (seq != 0 && seq != cursor)) {
			this->_seed_aborted(sa, seed_spool::kReasonCheckpointIdentity);
			this->_set_error("seed: the committed snapshot is not of the probed history");
			log_err("partition %d: the committed copy carries epoch %s / lineage %s at %llu, not the probed %s / %s (checkpoint %llu) -> not accepted", this->_p.partition,
				got_epoch.c_str(), got_master.c_str(), (unsigned long long)cursor, before.epoch.c_str(), before.master_id.c_str(), (unsigned long long)seq);
			return false;
		}
		state_record following = seeding;
		following.phase = state_record::phase_following;
		following.epoch = before.epoch;
		following.incarnation = before.incarnation;
		following.master_id = before.master_id;
		following.local_incarnation = got_local;
		following.seed_seq = cursor;
		following.seed_count = seeding.seed_count + 1;
		following.attempt.clear();
		// a concurrent seed: the record names the spool in the same atomic write that makes the copy `following`
		// (§6.2.2); a restart before the replay is drained resumes from it
		following.spool = sa.concurrent ? seeding.attempt : std::string();
		if (!this->_store_state(following)) {
			return false;
		}
		sa.keep = sa.concurrent;
		lock.release();
		this->_after_seed_proven();
		const uint64_t ms = now_ms() - t0;
		pthread_mutex_lock(&this->_mu);
		this->_st.snapshots++;
		this->_st.snapshot_bytes = this->_rdb->local_copy_bytes();
		this->_st.snapshot_last_ms = ms;
		this->_st.snapshot_last_unix = now_unix();
		this->_st.source = source;
		this->_st.last_error.clear();
		this->_st.source_latest = cursor;
		this->_st.behind_since_unix = 0;
		pthread_mutex_unlock(&this->_mu);
		this->_publish_identity();
		this->_unprovable = 0;
		this->_waits = 0;
		this->_backoff_reset();
		log_notice("partition %d: SEEDED from %s in %llu ms (reverse dial): %llu bytes, cursor %llu, epoch %s, incarnation %s, master_id %s", this->_p.partition,
			source.c_str(), (unsigned long long)ms, (unsigned long long)this->_rdb->local_copy_bytes(), (unsigned long long)cursor,
			before.epoch.c_str(), before.incarnation.c_str(), before.master_id.c_str());
		if (sa.concurrent) {
			// the copy is proven and at the checkpoint; the spool is replayed onto it with the reader still running, and the
			// follower takes over a few seconds behind the source (a held or stopped replay is handled inside)
			this->_spool_drain(sa, following);
		}
		scope.proven = true;
		return true;
	}

	static bool same_identity(const dial::identity& a, const source_identity& b) {
		return b.complete && a.complete() && a.epoch == b.epoch && a.incarnation == b.incarnation && a.master_id == b.master_id;
	}

	// `stats` over the control connection: the master's identity now
	bool _probe_dial(const shared_dial_session& sess, source_identity& out) {
		const int read_ms = this->_c.read_timeout_ms;
		// the control connection carries one request/response at a time: the WAL reader of a concurrent seed holds this
		// mutex for the length of one slice, a probe waits at most that long
		pthread_mutex_lock(&this->_ctl_mu);
		const bool ok = probe_via([&](const char* req, std::vector<std::string>& lines) {
			return ask_lines_on(shared_connection(sess->conn), read_ms, req, lines);
		}, out);
		pthread_mutex_unlock(&this->_ctl_mu);
		return ok;
	}
	// }}}

	// {{{ follow (repl_sync_wal)
	bool _master(std::string& host, int& port, std::string& why) {
		const uint64_t now = now_ms();
		if (this->_cache_port > 0 && now - this->_cache_at_ms < 10000) {
			host = this->_cache_host;
			port = this->_cache_port;
			return true;
		}
		if (!find_master(this->_c, this->_p, host, port, why)) {
			this->_cache_port = 0;
			return false;
		}
		this->_cache_host = host;
		this->_cache_port = port;
		this->_cache_at_ms = now;
		return true;
	}
	// anything but a good reply: look the master up again next time
	void _forget_master() { this->_cache_port = 0; }

	// The follower can no longer prove the copy it holds is the one it followed. A copy that was proven once is
	// an established copy (the latch is set): it is HELD, never replaced by itself.
	void _stop_applying(const std::string& reason) {
		this->_enter_hold(reason, this->_local());
	}

	void _follow_once(const local_view& lv) {
		std::string why;
		if (!request_allowed(lv, why)) {
			// never an empty expected epoch, never a request without a proven copy
			this->_stop_applying("request_not_allowed:" + why);
			return;
		}
		std::string host, fwhy;
		int port = 0;
		shared_dial_session sess;
		shared_connection c;
		std::string source;
		if (this->_slot != NULL) {
			// reverse dial: no master to look up, no connection to open: the one the master dialed
			sess = this->_slot->session();
			if (!sess || !sess->conn->is_available()) {
				this->_set_phase("waiting_hello");
				this->_set_error("no connection from the master");
				this->_sleep_ms(200);
				return;
			}
			source = sess->from;
			c = shared_connection(sess->conn);
		} else {
			if (!this->_master(host, port, fwhy)) {
				this->_set_phase("retry");
				this->_set_error("master not found: " + fwhy);
				this->_backoff();
				return;
			}
			source = host + ":" + boost::lexical_cast<std::string>(port);
		}
		if (source != this->_last_source) {
			if (!this->_last_source.empty()) {
				log_notice("partition %d: the master is now %s (was %s); its identity is checked on the next reply", this->_p.partition,
					source.c_str(), this->_last_source.c_str());
			}
			this->_last_source = source;
		}
		pthread_mutex_lock(&this->_mu);
		this->_st.source = source;
		pthread_mutex_unlock(&this->_mu);

		if (this->_slot == NULL) {
			c = bounded_connection(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms);
			if (c->open() < 0) {
				this->_forget_master();
				this->_set_phase("retry");
				this->_set_error("cannot connect to " + source);
				this->_backoff();
				return;
			}
		}
		op_repl_sync_wal* op = new op_repl_sync_wal(c, this->_rdb);
		op->set_follow_strict(true);
		op->set_expected_source(lv.state.incarnation, lv.state.master_id);
		// the REAL epoch, always: the source refuses another history before it sends a batch
		// the failing stage is in the result (client_transport_error for a write or read failure)
		(void)op->run_client_follow(lv.cursor, lv.master_id, lv.epoch, lv.incarnation,
			this->_c.max_batches, this->_c.max_response_bytes);
		const int client_result = static_cast<int>(op->get_client_result());
		const uint64_t server_latest = op->get_server_latest_lsn();
		const bool more = op->get_more_available();
		const std::string wire_fault = op->get_wire_fault();
		const uint64_t tail_end_s = op->get_tail_end();
		const bool named = !op->get_server_incarnation().empty();
		// reverse dial: the history the reply names against the one the master said in its hello
		const bool drifted = sess && named && !(sess->hello.id.epoch == op->get_server_epoch()
			&& sess->hello.id.incarnation == op->get_server_incarnation() && sess->hello.id.master_id == op->get_server_line_master_id());
		delete op;

		const uint64_t cursor_after = this->_rdb->get_repl_last_lsn();
		if (named && server_latest > 0) {
			pthread_mutex_lock(&this->_mu);
			this->_st.source_latest = server_latest;
			this->_st.last_contact_unix = now_unix();
			if (cursor_after >= server_latest) {
				this->_st.behind_since_unix = 0;
				this->_st.caught_up_unix = now_unix();
				if (this->_st.seed.stage == "follow-catchup") {
					this->_st.seed.end();		// the seed's last stage is over: the copy is at the source's position
				}
			} else if (this->_st.behind_since_unix == 0) {
				this->_st.behind_since_unix = now_unix();
			}
			pthread_mutex_unlock(&this->_mu);
		}
		pthread_mutex_lock(&this->_mu);
		this->_st.cursor = cursor_after;
		if (cursor_after > lv.cursor) {
			this->_st.progress_unix = now_unix();
		}
		pthread_mutex_unlock(&this->_mu);

		std::string detail;
		const slice_class sc = classify_slice(client_result, wire_fault, detail);
		if (sess && tail_end_s > 0 && sc == sc_ok) {
			// the old master's last word: this session ends here, whatever the next master does
			this->_on_tail_end(sess, tail_end_s);
			return;
		}
		// reverse dial: after a stream that broke or could not be proven, or when the reply names another history than
		// the hello did, the connection is closed (the master dials again with what it is now). A reply that was read
		// to its end (a refusal like lsn_purged or an identity change) leaves the connection fit for the next request.
		struct session_guard {
			dial_slot*			slot;
			shared_dial_session	sess;
			bool				drop;
			~session_guard() { if (drop && sess) slot->drop(sess); }
		} sguard = { this->_slot, sess, drifted || sc == sc_transport || sc == sc_wire_fault || sc == sc_unprovable };
		if (drifted) {
			log_notice("partition %d: the master's reply names another history than its hello: the connection is closed", this->_p.partition);
		}
		verdict v(act_follow, "ok");
		if (sc == sc_identity_changed) {
			// read the source's whole identity and let F1's decision rule on it
			if (this->_waits++ == 0) {
				this->_waits_since.start(now_ms());
			}
			source_identity now;
			chain_master_view view;
			const bool probed = sess ? this->_probe_dial(sess, now)
				: probe_source(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms, now);
			if (probed && now.complete) {
				view.complete = true;
				view.epoch = now.epoch;
				view.incarnation = now.incarnation;
				view.master_id = now.master_id;
				view.epoch_reason = now.epoch_reason;
			}
			const int connect_ms = this->_c.connect_timeout_ms, read_ms = this->_c.read_timeout_ms;
			probe_evidence_source evidence(sess
				? asker([sess, read_ms](const char* req, std::vector<std::string>& lines) {
					return ask_lines_on(shared_connection(sess->conn), read_ms, req, lines); })
				: asker([host, port, connect_ms, read_ms](const char* req, std::vector<std::string>& lines) {
					return ask_lines(host, port, connect_ms, read_ms, req, lines); }),
				this->_p.partition,
				// the receipt's cluster binding: over the reverse dial the master named its cluster in its hello and it
				// was checked at adoption; a pull follower is bound to the master it follows by the chain's own identity
				sess ? (!this->_c.cluster_id.empty() && sess->hello.cluster_id == this->_c.cluster_id) : true);
			local_view judged = lv;
			{
				// the switch can come while the last batches of the old chain are
				// not here yet (one poll interval): fetch them from the old master,
				// same epoch, same strict follow, up to its last LSN and no further
				// (design-wal-standby-chain.md §7-2). Anything short of it is decided
				// below as before (behind_old_last: a re-seed).
				chain_evidence ev;
				chain_next_batch nb;
				const chain_follower f = chain_follower_of(lv, chain_follower::cursor_ok);
				if (evidence.read(f, view, ev, nb) && ev.has_old_last_lsn && lv.cursor < ev.old_last_lsn) {
					this->_catch_up_tail(lv, ev.old_last_lsn, source);
					judged = this->_local();
				}
			}
			v = judge_identity(judged, view, evidence, this->_waits, this->_c.unprovable_limit,
				this->_waits_since.waited_s(now_ms()), this->_c.identity_wait_s);
			if (v.act == act_continue) {
				this->_switch_chain(judged, evidence.reply(), source);
				return;
			}
			if (v.act == act_reseed) {
				v.reason = detail + "/" + v.reason;
			}
		} else {
			if (sc == sc_unprovable) {
				this->_unprovable++;
			} else if (sc == sc_ok) {
				this->_unprovable = 0;
				this->_waits = 0;
				this->_chain_host = host;
				this->_chain_port = port;
			}
			v = judge_slice(sc, detail, this->_unprovable, this->_c.unprovable_limit);
		}

		switch (v.act) {
		case act_follow:
			this->_set_phase("following");
			this->_set_error("");
			this->_backoff_reset();
			if (cursor_after > lv.cursor && more) {
				return;						// a backlog: ask again at once
			}
			this->_sleep_ms(this->_c.poll_interval_ms);
			return;
		case act_retry:
			this->_forget_master();
			this->_set_phase("retry");
			this->_set_error(v.reason);
			if (sc != sc_transport) {
				log_warning("partition %d: nothing applied after %s (%s): asking again", this->_p.partition, source.c_str(), v.reason.c_str());
			}
			this->_backoff();
			return;
		case act_reseed:
		case act_hold:
			this->_forget_master();
			this->_stop_applying(v.reason);
			return;
		case act_continue:
			return;						// handled above (the switch), never reaches here
		}
	}

	// {{{ the tail drain (standby_retire_policy.h): the old master said TAIL_END <S>
	// R2: the copy is at S exactly and S is durable; only then the master is told (repl_retired_ack), and only when that is
	// taken the session is over and the new master's held hello is adopted. Anything short of it leaves the session as it is
	// (the old master ends by its deadline, the hold ends by its limit).
	void _on_tail_end(const shared_dial_session& sess, uint64_t s) {
		const uint64_t cursor = this->_rdb->get_repl_last_lsn();
		const bool current = this->_slot->session() == sess;
		bool synced = false;
		if (current && cursor == s) {
			synced = this->_rdb->sync_wal_now() == 0;
		}
		const dial::tail_end_verdict v = dial::judge_tail_end(s, cursor, synced, current);
		if (v != dial::tail_end_ack) {
			const char* why = v == dial::tail_end_short ? "the copy is short of S" : v == dial::tail_end_past ? "the copy is past S"
				: v == dial::tail_end_unsynced ? "S could not be made durable" : "the session is not the current one";
			log_warning("partition %d: the old master's TAIL_END %llu is not acknowledged: %s (cursor %llu)", this->_p.partition,
				(unsigned long long)s, why, (unsigned long long)cursor);
			return;
		}
		bool ok = false;
		{
			const std::string line = dial::format_retired_ack(s) + "\r\n";
			connection_tcp* t = sess->conn.get();
			t->set_deadline_from_now(this->_c.read_timeout_ms);
			char* reply = NULL;
			std::string r;
			if (sess->conn->write(line.c_str(), line.size()) >= 0 && sess->conn->readline(&reply) >= 0 && reply != NULL) {
				r = reply;
				delete[] reply;
				while (!r.empty() && (r[r.size() - 1] == '\n' || r[r.size() - 1] == '\r')) {
					r.erase(r.size() - 1);
				}
				ok = r == "OK";
				if (!ok) {
					log_warning("partition %d: the old master refused the acknowledgement of S=%llu (%s)", this->_p.partition, (unsigned long long)s, r.c_str());
				}
			}
			t->clear_deadlines();
		}
		if (!ok) {
			return;
		}
		log_notice("partition %d: the old master's tail is read to S=%llu and applied durably (epoch %s, incarnation %s, master_id %s): its session is finished",
			this->_p.partition, (unsigned long long)s, this->_state.epoch.c_str(), this->_state.incarnation.c_str(), this->_state.master_id.c_str());
		this->_planned_tail_s = s;
		this->_slot->session_retired(sess, s);
	}
	// }}}

	// F1: the tail of the old chain from the source of its last whole slice
	// (the old master, alive while it drains). Strict follow, the state's own
	// epoch and identity: the old master refuses anything else. Bounded: a few
	// slices and only while each one advances. Never past `old_last`: a batch
	// beyond it ends the catch-up (the decision then sees ahead_of_old_last).
	void _catch_up_tail(const local_view& lv, uint64_t old_last, const std::string& new_source) {
		uint64_t cursor = lv.cursor;
		std::vector<std::string> tried;
		if (!this->_chain_host.empty()) {
			const std::string from = this->_chain_host + ":" + boost::lexical_cast<std::string>(this->_chain_port);
			if (from != new_source) {
				tried.push_back(from);
				this->_tail_from(this->_chain_host, this->_chain_port, lv, old_last, cursor);
			}
		}
		if (cursor < old_last && !this->_stop()) {
			// this process never read the old master (a restart around the switch: _chain_host is a memory of one
			// process): the old master is a node of the cluster still, so ask the nodes `stats nodes` names. The strict
			// follow (expected incarnation and master_id) is refused by every node but the old master.
			const std::vector<std::string> cands = this->_tail_candidates(new_source);
			for (size_t i = 0; i < cands.size() && cursor < old_last && !this->_stop(); i++) {
				if (std::find(tried.begin(), tried.end(), cands[i]) != tried.end()) {
					continue;
				}
				tried.push_back(cands[i]);
				std::string h;
				int pt = 0;
				if (!split_host_port(cands[i], h, pt)) {
					continue;
				}
				this->_tail_from(h, pt, lv, old_last, cursor);
			}
		}
		if (tried.empty()) {
			log_notice("partition %d: the old chain's tail (%llu..%llu) cannot be fetched: no node to ask", this->_p.partition,
				(unsigned long long)cursor, (unsigned long long)old_last);
		}
	}

	// the nodes `stats nodes` lists for this partition but the new master (empty when no discovery endpoint answers)
	std::vector<std::string> _tail_candidates(const std::string& new_source) {
		std::vector<std::string> out;
		for (size_t i = 0; i < this->_c.discovery.size() && out.empty(); i++) {
			std::string h;
			int pt = 0;
			if (!split_host_port(this->_c.discovery[i], h, pt)) {
				continue;
			}
			std::vector<std::string> lines;
			if (!ask_lines(h, pt, this->_c.connect_timeout_ms, this->_c.read_timeout_ms, "stats nodes\r\n", lines)) {
				continue;
			}
			out = parse_stats_node_candidates(lines, this->_p.partition, new_source);
		}
		return out;
	}

	// slices of the old chain's tail from one node, advancing `cursor` (the copy's position) while each slice advances it
	void _tail_from(const std::string& host, int port, const local_view& lv, uint64_t old_last, uint64_t& cursor) {
		const std::string from = host + ":" + boost::lexical_cast<std::string>(port);
		for (int i = 0; i < kTailCatchUpSlices && cursor < old_last && !this->_stop(); i++) {
			shared_connection c(bounded_connection(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms));
			if (c->open() < 0) {
				log_notice("partition %d: the old chain's tail (%llu..%llu) cannot be fetched from %s: no connection",
					this->_p.partition, (unsigned long long)cursor, (unsigned long long)old_last, from.c_str());
				return;
			}
			op_repl_sync_wal* op = new op_repl_sync_wal(c, this->_rdb);
			op->set_follow_strict(true);
			op->set_expected_source(lv.state.incarnation, lv.state.master_id);
			(void)op->run_client_follow(cursor, lv.master_id, lv.epoch, lv.incarnation, this->_c.max_batches, this->_c.max_response_bytes);
			const int client_result = static_cast<int>(op->get_client_result());
			const std::string wire_fault = op->get_wire_fault();
			delete op;
			std::string detail;
			const uint64_t after = this->_rdb->get_repl_last_lsn();
			if (classify_slice(client_result, wire_fault, detail) != sc_ok || after <= cursor) {
				log_notice("partition %d: the old chain's tail stops at %llu (old master's last %llu) from %s (%s)",
					this->_p.partition, (unsigned long long)after, (unsigned long long)old_last, from.c_str(),
					detail.empty() ? "no progress" : detail.c_str());
				cursor = after > cursor ? after : cursor;
				return;
			}
			cursor = after;
		}
		log_notice("partition %d: the old chain's tail fetched from %s up to %llu (old master's last %llu)",
			this->_p.partition, from.c_str(), (unsigned long long)cursor, (unsigned long long)old_last);
	}

	// F1: the decision said the chain continues on the new master. ONE synced
	// batch in the database (epoch, master_id, cursor := S, the record of the
	// switch), then the state file. Anything the database refuses is a re-seed.
	void _switch_chain(const local_view& lv, const probe_reply& r, const std::string& source) {
		storage_rocksdb::continuation_record rec;
		rec.hid = r.hid;
		rec.from_epoch = r.from_epoch;
		rec.to_epoch = r.to_epoch;
		rec.seq = r.seq;
		rec.left_master_id = r.left_master_id;
		rec.left_incarnation = r.left_incarnation;
		rec.master_id = r.rec_master_id;
		rec.incarnation = r.rec_incarnation;
		rec.old_last_lsn = r.old_last_lsn;
		rec.caught_up = r.caught_up;
		rec.leader_epoch = r.leader_epoch;
		rec.map_version = r.map_version;
		storage_rocksdb::standby_chain_expect e;
		e.epoch = lv.epoch;
		e.master_id = lv.master_id;
		e.local_incarnation = lv.incarnation;
		e.cursor = lv.cursor;
		std::string result;
		if (this->_rdb->standby_continue_chain(e, rec, result) != 0) {
			this->_forget_master();
			this->_stop_applying("continue_refused:" + result);
			return;
		}
		state_record s = this->_state;
		s.epoch = rec.to_epoch;
		s.incarnation = rec.incarnation;
		s.master_id = rec.master_id;
		s.seed_seq = rec.seq;
		s.source = source;
		this->_unprovable = 0;
		this->_waits = 0;
		pthread_mutex_lock(&this->_mu);
		this->_st.continued_count++;
		this->_st.continued_unix = now_unix();
		this->_st.continued_hid = rec.hid;
		this->_st.last_error.clear();
		pthread_mutex_unlock(&this->_mu);
		log_notice("partition %d: the chain CONTINUES on %s (handover %s): epoch %s -> %s, cursor %llu -> %llu; no snapshot",
			this->_p.partition, source.c_str(), rec.hid.c_str(), rec.from_epoch.c_str(), rec.to_epoch.c_str(),
			(unsigned long long)lv.cursor, (unsigned long long)rec.seq);
		if (!this->_store_state(s)) {
			return;						// fatal; the restart reconciles the state file with the database's record
		}
		this->_publish_identity();
		this->_backoff_reset();
	}
	// }}}
};

}	// namespace
// }}}

// {{{ the process
namespace {
// the status line (log + STANDBY_STATUS) and the metrics (STANDBY_METRICS, and metrics_dir/flare_standby_p<N>.prom for a textfile collector)
void write_status(const config& c, partition_runner* r, int64_t now) {
	const partition_status st = r->status();
	const std::string line = format_status(st, now);
	log_notice("%s", line.c_str());
	const std::string& dir = r->config_of().data_dir;
	copy_fs::write_file_durable(dir, kStatusFileName, line + "\n");
	const std::string metrics = format_metrics(st, now);
	copy_fs::write_file_durable(dir, kMetricsFileName, metrics);
	if (!c.metrics_dir.empty()) {
		copy_fs::write_file_durable(c.metrics_dir, std::string("flare_standby_p") + boost::lexical_cast<std::string>(st.partition) + ".prom", metrics);
	}
}
}	// namespace

standby::standby(const config& c): _c(c) {
}

int standby::run(volatile sig_atomic_t* stop) {
	// connection_tcp counts every byte into the process-wide stats
	if (stats_object == NULL) {
		stats_object = new stats();
	}
	std::string err;
	if (validate_config(this->_c, err) < 0) {
		log_err("wal-standby-follow: %s", err.c_str());
		return exit_usage;
	}
	if (!this->_c.metrics_dir.empty() && mkdir_p(this->_c.metrics_dir) < 0) {
		log_err("wal-standby-follow: cannot create metrics_dir %s: %s", this->_c.metrics_dir.c_str(), util::strerror(errno));
		return exit_fatal;
	}
	int stopping = 0;
	std::vector<partition_runner*> runners;
	std::vector<dial_slot*> slots;
	dial_listener* listener = NULL;
	if (this->_c.dial) {
		listener = new dial_listener(this->_c, &stopping);
	}
	for (size_t i = 0; i < this->_c.partitions.size(); i++) {
		dial_slot* slot = NULL;
		if (listener != NULL) {
			slot = new dial_slot(this->_c.partitions[i].partition, this->_c.retire_drain_timeout_ms);
			slots.push_back(slot);
			listener->add_slot(this->_c.partitions[i].partition, slot);
		}
		runners.push_back(new partition_runner(this->_c, this->_c.partitions[i], &stopping, slot));
	}
	int rc = exit_ok;
	for (size_t i = 0; i < runners.size(); i++) {
		if (!runners[i]->open()) {
			rc = exit_fatal;
			break;
		}
	}
	if (rc == exit_ok && listener != NULL) {
		std::string lerr;
		if (!listener->start(lerr)) {
			log_err("wal-standby-follow: %s", lerr.c_str());
			rc = exit_fatal;
		} else {
			log_notice("wal-standby-follow: reverse dial: listening on %s for cluster %s (allow_from %s)", this->_c.listen.c_str(),
				this->_c.cluster_id.c_str(), this->_c.allow_from.c_str());
		}
	}
	if (rc == exit_ok) {
		for (size_t i = 0; i < runners.size(); i++) {
			runners[i]->start();
		}
		log_notice("wal-standby-follow: following %zu partition(s)%s; requests are bounded (%llu batches, %llu bytes)", runners.size(),
			this->_c.dial ? " (mode dial: the master connects here)" : "",
			(unsigned long long)this->_c.max_batches, (unsigned long long)this->_c.max_response_bytes);
		int64_t next_status = 0;
		// the first status line is written when every partition has read its files (hold, state): a restart never publishes
		// a held copy as hold 0 for the interval between the process starting and the thread reading STANDBY_HOLD
		for (int waited = 0; waited < 3000; waited++) {
			bool all = true;
			for (size_t i = 0; i < runners.size(); i++) {
				all = all && (runners[i]->loaded() || runners[i]->fatal());
			}
			if (all || *stop) {
				break;
			}
			usleep(10000);
		}
		for (;;) {
			if (*stop) {
				break;
			}
			bool fatal = false;
			for (size_t i = 0; i < runners.size(); i++) {
				fatal = fatal || runners[i]->fatal();
			}
			if (fatal) {
				rc = exit_fatal;
				break;
			}
			const int64_t now = now_unix();
			if (now >= next_status) {
				next_status = now + this->_c.status_interval_s;
				for (size_t i = 0; i < runners.size(); i++) {
					write_status(this->_c, runners[i], now);
				}
			}
			usleep(200000);
		}
	}
	flag_set(&stopping);
	if (listener != NULL) {
		listener->join();
	}
	// a runner blocked on a control connection is released by closing it
	for (size_t i = 0; i < slots.size(); i++) {
		slots[i]->drop(slots[i]->session());
	}
	for (size_t i = 0; i < runners.size(); i++) {
		runners[i]->join();
	}
	for (size_t i = 0; i < runners.size(); i++) {
		if (runners[i]->loaded()) {
			// a runner stopped before it read its files knows nothing of the hold: its status must not replace the last true one
			write_status(this->_c, runners[i], now_unix());
		}
		delete runners[i];
	}
	for (size_t i = 0; i < slots.size(); i++) {
		delete slots[i];
	}
	delete listener;
	return rc;
}

int main_standby(const char* config_path, volatile sig_atomic_t* stop) {
	if (config_path == NULL || *config_path == '\0') {
		fprintf(stderr, "usage: flared --wal-standby-follow CONFIG_FILE\n");
		return standby::exit_usage;
	}
	std::ifstream f(config_path);
	if (!f) {
		fprintf(stderr, "wal-standby-follow: cannot read %s\n", config_path);
		return standby::exit_usage;
	}
	std::stringstream ss;
	ss << f.rdbuf();
	config c;
	std::string err;
	if (parse_config(ss.str(), c, err) < 0 || validate_config(c, err) < 0) {
		fprintf(stderr, "wal-standby-follow: %s: %s\n", config_path, err.c_str());
		return standby::exit_usage;
	}
	standby s(c);
	return s.run(stop);
}
// }}}

// {{{ restore: push the standby's copies into a new cluster
namespace {

// the durable record of a data directory; false = absent or not trustworthy
bool read_state_file(const std::string& data_dir, state_record& out) {
	std::ifstream f((data_dir + "/" + kStateFileName).c_str());
	if (!f) {
		return false;
	}
	std::stringstream ss;
	ss << f.rdbuf();
	state_record r;
	if (parse_state(ss.str(), r) < 0) {
		return false;
	}
	out = r;
	return true;
}

// The state of one restore run: the selected partitions, their databases (opened
// in Phase 1, kept open for Phase 2 so the identity judged is the identity pushed)
// and what was pushed.
class restore_run {
public:
	restore_run(const config& c, const std::string& dhost, int dport, int partition_size,
			const std::vector<const partition_config*>& todo):
			_c(c), _dhost(dhost), _dport(dport), _partition_size(partition_size), _todo(todo),
			_rdb(todo.size(), static_cast<storage_rocksdb*>(NULL)), _view(todo.size()), _pushed(todo.size(), false), _attempted(0) {}
	~restore_run() {
		for (size_t i = 0; i < this->_rdb.size(); i++) {
			delete this->_rdb[i];
		}
	}

	void probe(size_t i, restore_probe& out) {
		const partition_config& p = *this->_todo[i];
		out.partition = p.partition;
		state_record st;
		out.state_ok = read_state_file(p.data_dir, st) && st.partition == p.partition;
		if (!out.state_ok) {
			return;
		}
		// The swap sentinel is looked at BEFORE the database is opened: opening a
		// directory that has one DISCARDS it.
		struct stat sb;
		out.sentinel = stat((p.data_dir + "/.flare_restore_pending").c_str(), &sb) == 0;
		if (out.sentinel) {
			return;
		}
		const uint64_t cache_mb = this->_c.block_cache_mb < 32 ? this->_c.block_cache_mb : 32;
		storage_rocksdb* rdb = new storage_rocksdb(p.data_dir, 32, 1024, cache_mb, this->_c.write_buffer_mb, 2,
			3600, 1024, this->_c.sync_writes);
		if (rdb->open() < 0) {
			delete rdb;
			return;
		}
		out.opened = true;
		this->_rdb[i] = rdb;
		out.view.state = st;
		out.view.epoch = rdb->get_source_epoch();
		out.view.master_id = rdb->get_master_id();
		out.view.incarnation = rdb->get_incarnation();
		out.view.cursor = rdb->get_repl_last_lsn();
		this->_view[i] = out.view;
	}

	// 0, or restore_exit_destination: this partition's master in the new cluster holds data
	// (the receiver's strict rule is the authority; this is the early, readable diagnosis)
	int destination(size_t i, std::string& reason) {
		const partition_config& p = *this->_todo[i];
		char num[32];
		snprintf(num, sizeof(num), "%d", p.partition);
		const std::string who = std::string("partition ") + num + ": destination ";
		std::vector<std::string> lines;
		if (!ask_lines(this->_dhost, this->_dport, this->_c.connect_timeout_ms, this->_c.read_timeout_ms, "stats nodes\r\n", lines)) {
			reason = who + "cannot be reached (stats nodes)";
			return restore_exit_destination;
		}
		std::string mhost, why;
		int mport = 0;
		if (!parse_stats_nodes(lines, p.partition, mhost, mport, why)) {
			reason = who + "has no single active master for the partition (" + why + ")";
			return restore_exit_destination;
		}
		if (!ask_lines(mhost, mport, this->_c.connect_timeout_ms, this->_c.read_timeout_ms, "stats\r\n", lines)) {
			reason = who + "master " + mhost + ":" + boost::lexical_cast<std::string>(mport) + " cannot be reached (stats)";
			return restore_exit_destination;
		}
		uint64_t items = 0;
		if (!parse_stat_uint(lines, "curr_items", items)) {
			reason = who + "master " + mhost + ":" + boost::lexical_cast<std::string>(mport) + " did not report curr_items";
			return restore_exit_destination;
		}
		if (items != 0) {
			reason = who + "master " + mhost + ":" + boost::lexical_cast<std::string>(mport)
				+ " already holds " + boost::lexical_cast<std::string>(items) + " key(s): a restore needs a new, empty cluster";
			return restore_exit_destination;
		}
		// the receiver's own judgement (strict empty rule: no key, no tombstone, no client write ever),
		// asked for every partition before any is pushed
		std::string how, host;
		int port = 0;
		if (!this->talk(i, true, how, host, port)) {
			reason = who + "refuses a restore (" + how + " by " + host + ":" + boost::lexical_cast<std::string>(port)
				+ "; restore_destination_not_empty if it holds or ever held data)";
			return restore_exit_destination;
		}
		return 0;
	}

	// one conversation with the destination (REDIRECT to the partition's master is followed);
	// dry = only the destination's judgement. true = accepted / pushed
	bool talk(size_t i, bool dry, std::string& how, std::string& host, int& port) {
		const partition_config& p = *this->_todo[i];
		storage_rocksdb* rdb = this->_rdb[i];
		if (this->_c.snapshot_bwlimit_kbps > 0) {
			rdb->set_snapshot_bwlimit(this->_c.snapshot_bwlimit_kbps);
		}
		host = this->_dhost;
		port = this->_dport;
		how = "no_attempt";
		for (int hops = 0; hops < 3; hops++) {
			// a fresh connection per attempt: a REDIRECT names another peer
			shared_connection conn = bounded_connection(host, port, this->_c.connect_timeout_ms, this->_c.read_timeout_ms * 10);
			if (conn->open() < 0) {
				how = "cannot_connect:" + host + ":" + boost::lexical_cast<std::string>(port);
				return false;
			}
			op_repl_snapshot_push* sp = new op_repl_snapshot_push(conn, NULL, rdb);
			// nothing writes to the standby after the checkpoint; its tail is only the writes of its own open()
			sp->set_skip_wal_tail(true);
			// the destination must be a new, empty cluster: its strict rule, not the freshness tolerance
			sp->set_restore(true);
			sp->set_dry_run(dry);
			const int r = sp->run_client(p.partition, this->_partition_size);
			const op_repl_snapshot_push::client_result cr = sp->get_client_result();
			const std::string rh = sp->get_redirect_host();
			const int rp = sp->get_redirect_port();
			delete sp;
			if (r == 0) {
				how = dry ? "accepted" : "pushed";
				return true;
			} else if (cr == op_repl_snapshot_push::client_result_redirect && rp > 0) {
				host = rh;
				port = rp;
				how = "redirect_loop";
			} else if (cr == op_repl_snapshot_push::client_result_declined) {
				how = "declined";
				return false;
			} else {
				how = "transfer_failed";
				return false;
			}
		}
		return false;
	}

	bool push(size_t i) {
		const partition_config& p = *this->_todo[i];
		this->_attempted = i + 1;
		std::string how, host;
		int port = 0;
		const bool pushed = this->talk(i, false, how, host, port);
		// one line per partition on stdout: what was pushed and what the copy's position was
		const local_view& l = this->_view[i];
		printf("restore partition=%d result=%s cursor=%llu epoch=%s master_id=%s destination=%s:%d\n",
			p.partition, how.c_str(), (unsigned long long)l.cursor,
			detail::token(l.epoch).c_str(), detail::token(l.master_id).c_str(), host.c_str(), port);
		fflush(stdout);
		this->_pushed[i] = pushed;
		return pushed;
	}

	// Phase 2 stopped part-way: say which partitions the destination holds and which to re-run
	void report_incomplete() {
		std::string done, todo;
		for (size_t i = 0; i < this->_todo.size(); i++) {
			std::string& dst = this->_pushed[i] ? done : todo;
			dst += (dst.empty() ? "" : ",") + boost::lexical_cast<std::string>(this->_todo[i]->partition);
			if (!this->_pushed[i] && i >= this->_attempted) {
				printf("restore partition=%d result=not_attempted\n", this->_todo[i]->partition);
			}
		}
		fflush(stdout);
		fprintf(stderr, "wal-standby-restore: INCOMPLETE: pushed partitions [%s]; not pushed [%s]. "
			"Re-run with PARTITION for each not pushed one; a pushed partition is declined when pushed again\n",
			done.c_str(), todo.c_str());
	}

private:
	const config&								_c;
	std::string									_dhost;
	int											_dport;
	int											_partition_size;
	std::vector<const partition_config*>		_todo;
	std::vector<storage_rocksdb*>				_rdb;
	std::vector<local_view>						_view;
	std::vector<bool>							_pushed;
	size_t										_attempted;
};

struct restore_probe_fn {
	restore_run* r;
	explicit restore_probe_fn(restore_run* run): r(run) {}
	void operator()(size_t i, restore_probe& p) const { r->probe(i, p); }
};
struct restore_destination_fn {
	restore_run* r;
	explicit restore_destination_fn(restore_run* run): r(run) {}
	int operator()(size_t i, std::string& reason) const { return r->destination(i, reason); }
};
struct restore_push_fn {
	restore_run* r;
	explicit restore_push_fn(restore_run* run): r(run) {}
	bool operator()(size_t i) const { return r->push(i); }
};

}	// namespace

int main_restore(const char* config_path, const char* destination, int only_partition) {
	if (config_path == NULL || *config_path == '\0' || destination == NULL || *destination == '\0') {
		fprintf(stderr, "usage: flared --wal-standby-restore CONFIG_FILE HOST:PORT [PARTITION]\n");
		return restore_exit_usage;
	}
	std::ifstream f(config_path);
	if (!f) {
		fprintf(stderr, "wal-standby-restore: cannot read %s\n", config_path);
		return restore_exit_usage;
	}
	std::stringstream ss;
	ss << f.rdbuf();
	config c;
	std::string err;
	if (parse_config(ss.str(), c, err) < 0 || validate_config(c, err) < 0 || validate_restore_partitions(c, err) < 0) {
		fprintf(stderr, "wal-standby-restore: %s: %s\n", config_path, err.c_str());
		return restore_exit_usage;
	}
	std::string dhost;
	int dport = 0;
	if (!split_host_port(destination, dhost, dport)) {
		fprintf(stderr, "wal-standby-restore: destination %s is not host:port\n", destination);
		return restore_exit_usage;
	}
	// the new cluster's partition count: stated, or the number of sections (validated to be 0..n-1)
	const int partition_size = c.cluster_partitions > 0 ? c.cluster_partitions : static_cast<int>(c.partitions.size());
	if (only_partition >= 0) {
		bool listed = false;
		for (size_t i = 0; i < c.partitions.size(); i++) {
			listed = listed || c.partitions[i].partition == only_partition;
		}
		if (!listed) {
			fprintf(stderr, "wal-standby-restore: partition %d is not in the configuration\n", only_partition);
			return restore_exit_usage;
		}
	}

	// the selected partitions, in configuration order
	std::vector<const partition_config*> todo;
	for (size_t i = 0; i < c.partitions.size(); i++) {
		if (only_partition < 0 || c.partitions[i].partition == only_partition) {
			todo.push_back(&c.partitions[i]);
		}
	}
	// connection_tcp counts every byte into the process-wide stats
	if (stats_object == NULL) {
		stats_object = new stats();
	}
	restore_run run(c, dhost, dport, partition_size, todo);
	std::string reason;
	// Phase 1 judges every selected partition (record, swap sentinel, the real
	// database opened and compared with the record, and the destination of that
	// partition); only when all pass does Phase 2 push. Nothing is pushed before.
	const int rc = restore_execute(todo.size(), restore_probe_fn(&run), restore_destination_fn(&run), restore_push_fn(&run), reason);
	if (rc != restore_exit_ok) {
		fprintf(stderr, "wal-standby-restore: %s\n", reason.c_str());
		if (rc == restore_exit_push_failed) {
			run.report_incomplete();
		} else {
			fprintf(stderr, "wal-standby-restore: nothing was pushed\n");
		}
	}
	return rc;
}
// }}}

// {{{ reset: the user's explicit initialization of ONE partition's copy
int main_reset(const char* config_path, int partition, const char* reason, bool force) {
	const char* usage = "usage: flared --wal-standby-reset CONFIG_FILE PARTITION REASON [--force]";
	if (config_path == NULL || *config_path == '\0' || partition < 0 || reason == NULL || *reason == '\0') {
		fprintf(stderr, "%s\n", usage);
		return reset_exit_usage;
	}
	std::ifstream f(config_path);
	if (!f) {
		fprintf(stderr, "wal-standby-reset: cannot read %s\n", config_path);
		return reset_exit_usage;
	}
	std::stringstream ss;
	ss << f.rdbuf();
	config c;
	std::string err;
	if (parse_config(ss.str(), c, err) < 0 || validate_config(c, err) < 0) {
		fprintf(stderr, "wal-standby-reset: %s: %s\n", config_path, err.c_str());
		return reset_exit_usage;
	}
	const partition_config* pc = NULL;
	for (size_t i = 0; i < c.partitions.size(); i++) {
		if (c.partitions[i].partition == partition) {
			pc = &c.partitions[i];
		}
	}
	if (pc == NULL) {
		fprintf(stderr, "wal-standby-reset: partition %d is not in %s\n", partition, config_path);
		return reset_exit_usage;
	}
	// what the user is about to throw away
	state_record st;
	const bool have_state = read_state_file(pc->data_dir, st) && st.partition == partition;
	std::string hold_text;
	hold_record hold;
	bool held = false;
	{
		std::ifstream hf((pc->data_dir + "/" + kHoldFileName).c_str());
		if (hf) {
			std::stringstream hs;
			hs << hf.rdbuf();
			held = true;
			hold_text = hs.str();
			if (parse_hold(hold_text, hold) < 0) {
				hold = hold_record();
				hold.reason = "hold_record_unreadable";
			}
		}
	}
	if (held) {
		printf("partition %d is held: reason=%s kind=%s since_unix=%lld cursor=%llu epoch=%s master_id=%s\n", partition,
			detail::token(hold.reason).c_str(), detail::token(hold.kind).c_str(), (long long)hold.since_unix,
			(unsigned long long)hold.cursor, detail::dashed(hold.epoch).c_str(), detail::dashed(hold.master_id).c_str());
	}
	if (!held && !force) {
		fprintf(stderr, "wal-standby-reset: partition %d is not held%s. A reset REPLACES the copy in %s with a new snapshot of the master; "
			"if that is what you want, add --force\n", partition, have_state ? " (its copy is being followed)" : "", pc->data_dir.c_str());
		return reset_exit_not_held;
	}
	reset_request r;
	r.partition = partition;
	r.requested_unix = static_cast<int64_t>(time(NULL));
	const char* user = getenv("USER");
	r.requested_by = (user != NULL && *user != '\0') ? user : "unknown";
	r.reason = reason;
	if (mkdir_p(pc->data_dir) < 0 || copy_fs::write_file_durable(pc->data_dir, kResetFileName, format_reset(r)) != 0) {
		fprintf(stderr, "wal-standby-reset: cannot write %s/%s: %s\n", pc->data_dir.c_str(), kResetFileName, util::strerror(errno));
		return reset_exit_io;
	}
	printf("reset requested: partition=%d reason=%s requested_by=%s. The follower takes a new snapshot of the master and replaces the copy; "
		"STANDBY_STATUS shows reset_pending=1 until it is proven (then reset_count rises and %s records it)\n",
		partition, detail::token(r.reason).c_str(), detail::token(r.requested_by).c_str(), kResetLogFileName);
	return reset_exit_ok;
}
// }}}

}	// namespace wal_standby
}	// namespace flare
}	// namespace gree
