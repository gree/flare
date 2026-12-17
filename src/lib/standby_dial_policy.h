/**
 *	standby_dial_policy.h
 *
 *	The pure rules of the REVERSE-DIAL mode of the external WAL standby
 *	(docs/WAL_STANDBY_FOLLOW.md, "Reverse dial"): the partition master (flared)
 *	opens the TCP connection to the registered standby, and over it the standby
 *	is still the client of repl_sync_wal / repl_snapshot / stats /
 *	repl_continuation. Nothing here reads a socket, a disk or a clock, so every
 *	rule is unit-testable (test/lib/test_standby_dial.cc). The IO is in
 *	wal_standby.cc (standby side) and flared/external_follower_dial.cc (master).
 *
 *	Wire lines (all text, one per line, CRLF):
 *	  master -> standby   repl_dial <partition> <cluster_id> <epoch> <incarnation> <master_id>
 *	  standby -> master   repl_dial_ok <session_gen>                  (adopted; else the standby closes)
 *	  standby -> master   repl_snapshot_request <partition> <session_gen> <attempt_id>
 *	  master -> standby   repl_dial_snapshot <partition> <cluster_id> <epoch> <incarnation> <master_id> <session_gen> <attempt_id>
 *	                      (a SECOND connection, opened by the master, carrying one repl_snapshot)
 */
#ifndef	STANDBY_DIAL_POLICY_H
#define	STANDBY_DIAL_POLICY_H

#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <algorithm>
#include <deque>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace gree {
namespace flare {
namespace wal_standby {
namespace dial {

// {{{ tokens and lines
/** a token of a hello line: not empty, printable, no blank */
inline bool valid_token(const std::string& s) {
	if (s.empty() || s.size() > 128) {
		return false;
	}
	for (size_t i = 0; i < s.size(); i++) {
		const unsigned char c = static_cast<unsigned char>(s[i]);
		if (c <= ' ' || c >= 0x7f) {
			return false;
		}
	}
	return true;
}

inline std::vector<std::string> split_words(const std::string& line) {
	std::vector<std::string> w;
	std::string cur;
	for (size_t i = 0; i <= line.size(); i++) {
		const char ch = i < line.size() ? line[i] : ' ';
		if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
			if (!cur.empty()) {
				w.push_back(cur);
				cur.clear();
			}
		} else {
			cur += ch;
		}
	}
	return w;
}

inline bool to_uint(const std::string& s, uint64_t& out) {
	if (s.empty() || s.size() > 20) {
		return false;
	}
	uint64_t v = 0;
	for (size_t i = 0; i < s.size(); i++) {
		if (s[i] < '0' || s[i] > '9') {
			return false;
		}
		const uint64_t d = static_cast<uint64_t>(s[i] - '0');
		if (v > (UINT64_MAX - d) / 10) {
			return false;
		}
		v = v * 10 + d;
	}
	out = v;
	return true;
}
// }}}

// {{{ identity and hello
/** the history a master serves: what the standby binds a session and a snapshot to */
struct identity {
	std::string epoch, incarnation, master_id;
	bool complete() const { return valid_token(epoch) && valid_token(incarnation) && valid_token(master_id); }
	bool same_as(const identity& o) const {
		return complete() && o.complete() && epoch == o.epoch && incarnation == o.incarnation && master_id == o.master_id;
	}
};

struct hello {
	int			partition;
	std::string	cluster_id;
	identity	id;
	hello(): partition(-1) {}
};

inline std::string format_hello(const hello& h) {
	char num[32];
	snprintf(num, sizeof(num), "%d", h.partition);
	return std::string("repl_dial ") + num + " " + h.cluster_id + " " + h.id.epoch + " " + h.id.incarnation + " " + h.id.master_id;
}

/** exactly six words, every token valid; false = not a hello */
inline bool parse_hello(const std::string& line, hello& out) {
	const std::vector<std::string> w = split_words(line);
	if (w.size() != 6 || w[0] != "repl_dial") {
		return false;
	}
	uint64_t p = 0;
	if (!to_uint(w[1], p) || p > 1000000) {
		return false;
	}
	hello h;
	h.partition = static_cast<int>(p);
	h.cluster_id = w[2];
	h.id.epoch = w[3];
	h.id.incarnation = w[4];
	h.id.master_id = w[5];
	if (!valid_token(h.cluster_id) || !h.id.complete()) {
		return false;
	}
	out = h;
	return true;
}

enum hello_verdict {
	hello_ok = 0,
	hello_bad_syntax,
	hello_unknown_partition,		// a partition this standby does not follow
	hello_cluster_mismatch,			// another cluster's master
};

inline const char* hello_verdict_name(hello_verdict v) {
	switch (v) {
	case hello_ok: return "ok";
	case hello_bad_syntax: return "bad_syntax";
	case hello_unknown_partition: return "unknown_partition";
	case hello_cluster_mismatch: return "cluster_mismatch";
	}
	return "?";
}

/** `line` is a first line of an accepted connection; configured = the partitions of the standby's configuration */
inline hello_verdict check_hello(const std::string& line, const std::set<int>& configured, const std::string& cluster_id, hello& out) {
	hello h;
	if (!parse_hello(line, h)) {
		return hello_bad_syntax;
	}
	if (configured.count(h.partition) == 0) {
		return hello_unknown_partition;
	}
	if (cluster_id.empty() || h.cluster_id != cluster_id) {
		return hello_cluster_mismatch;
	}
	out = h;
	return hello_ok;
}

/** The reply of the standby to an adopted hello. */
inline std::string format_hello_ok(uint64_t session_gen) {
	char b[64];
	snprintf(b, sizeof(b), "repl_dial_ok %llu", (unsigned long long)session_gen);
	return b;
}

inline bool parse_hello_ok(const std::string& line, uint64_t& session_gen) {
	const std::vector<std::string> w = split_words(line);
	uint64_t g = 0;
	if (w.size() != 2 || w[0] != "repl_dial_ok" || !to_uint(w[1], g) || g == 0) {
		return false;
	}
	session_gen = g;
	return true;
}
// }}}

// {{{ snapshot request and the snapshot connection's hello
struct snapshot_request {
	int			partition;
	uint64_t	session_gen;
	std::string	attempt_id;
	snapshot_request(): partition(-1), session_gen(0) {}
};

inline std::string format_snapshot_request(const snapshot_request& r) {
	char b[96];
	snprintf(b, sizeof(b), "repl_snapshot_request %d %llu ", r.partition, (unsigned long long)r.session_gen);
	return std::string(b) + r.attempt_id;
}

inline bool parse_snapshot_request(const std::string& line, snapshot_request& out) {
	const std::vector<std::string> w = split_words(line);
	if (w.size() != 4 || w[0] != "repl_snapshot_request") {
		return false;
	}
	uint64_t p = 0, g = 0;
	if (!to_uint(w[1], p) || p > 1000000 || !to_uint(w[2], g) || g == 0 || !valid_token(w[3])) {
		return false;
	}
	snapshot_request r;
	r.partition = static_cast<int>(p);
	r.session_gen = g;
	r.attempt_id = w[3];
	out = r;
	return true;
}

struct snapshot_hello {
	hello		base;
	uint64_t	session_gen;
	std::string	attempt_id;
	snapshot_hello(): session_gen(0) {}
};

inline std::string format_snapshot_hello(const snapshot_hello& h) {
	char num[96];
	snprintf(num, sizeof(num), "repl_dial_snapshot %d ", h.base.partition);
	char gen[32];
	snprintf(gen, sizeof(gen), "%llu", (unsigned long long)h.session_gen);
	return std::string(num) + h.base.cluster_id + " " + h.base.id.epoch + " " + h.base.id.incarnation + " " + h.base.id.master_id
		+ " " + gen + " " + h.attempt_id;
}

inline bool parse_snapshot_hello(const std::string& line, snapshot_hello& out) {
	const std::vector<std::string> w = split_words(line);
	if (w.size() != 8 || w[0] != "repl_dial_snapshot") {
		return false;
	}
	uint64_t p = 0, g = 0;
	if (!to_uint(w[1], p) || p > 1000000 || !to_uint(w[6], g) || g == 0 || !valid_token(w[7])) {
		return false;
	}
	snapshot_hello h;
	h.base.partition = static_cast<int>(p);
	h.base.cluster_id = w[2];
	h.base.id.epoch = w[3];
	h.base.id.incarnation = w[4];
	h.base.id.master_id = w[5];
	h.session_gen = g;
	h.attempt_id = w[7];
	if (!valid_token(h.base.cluster_id) || !h.base.id.complete()) {
		return false;
	}
	out = h;
	return true;
}
// }}}

// {{{ the adopted session and the acceptance of a snapshot connection (design 4.1)
/** What the standby holds for one partition while a control connection is adopted. */
struct session_view {
	bool		adopted;			// a control connection is adopted
	uint64_t	session_gen;
	identity	id;
	std::string	attempt_id;			// the attempt in flight; "" = none
	bool		attempt_claimed;	// a snapshot connection is already attached to it
	session_view(): adopted(false), session_gen(0), attempt_claimed(false) {}
};

enum snapshot_verdict {
	snapshot_accept = 0,
	snapshot_bad_syntax,
	snapshot_cluster_mismatch,
	snapshot_partition_mismatch,
	snapshot_no_session,
	snapshot_identity_mismatch,		// epoch / incarnation / master_id differ from the adopted session's
	snapshot_session_mismatch,		// another (older) session
	snapshot_no_attempt,			// the session is not waiting for a snapshot
	snapshot_attempt_mismatch,		// not the attempt in flight (an earlier one's late connection)
	snapshot_duplicate,				// the attempt already has its snapshot connection
};

inline const char* snapshot_verdict_name(snapshot_verdict v) {
	switch (v) {
	case snapshot_accept: return "accept";
	case snapshot_bad_syntax: return "bad_syntax";
	case snapshot_cluster_mismatch: return "cluster_mismatch";
	case snapshot_partition_mismatch: return "partition_mismatch";
	case snapshot_no_session: return "no_session";
	case snapshot_identity_mismatch: return "identity_mismatch";
	case snapshot_session_mismatch: return "session_mismatch";
	case snapshot_no_attempt: return "no_attempt";
	case snapshot_attempt_mismatch: return "attempt_mismatch";
	case snapshot_duplicate: return "duplicate";
	}
	return "?";
}

/** every condition of design 4.1 ("the standby accepts only if all hold"), in order */
inline snapshot_verdict check_snapshot_hello(const snapshot_hello& h, int partition, const std::string& cluster_id, const session_view& s) {
	if (cluster_id.empty() || h.base.cluster_id != cluster_id) {
		return snapshot_cluster_mismatch;
	}
	if (h.base.partition != partition) {
		return snapshot_partition_mismatch;
	}
	if (!s.adopted) {
		return snapshot_no_session;
	}
	if (!h.base.id.same_as(s.id)) {
		return snapshot_identity_mismatch;
	}
	if (h.session_gen != s.session_gen) {
		return snapshot_session_mismatch;
	}
	if (s.attempt_id.empty()) {
		return snapshot_no_attempt;
	}
	if (h.attempt_id != s.attempt_id) {
		return snapshot_attempt_mismatch;
	}
	if (s.attempt_claimed) {
		return snapshot_duplicate;
	}
	return snapshot_accept;
}
// }}}

// {{{ adoption of a hello (design 3 and 5)
enum adoption {
	adopt_new = 0,			// no control connection: take it
	adopt_replace,			// the same master reconnected (or another, newer one): take it, close the old one
	adopt_refuse_retired,	// a master this standby already left for a newer one: close the new connection
};

/**
 *	One adopted control connection per partition. A hello whose identity this
 *	standby ALREADY LEFT (an old master that has not noticed its demotion and
 *	dials again) never evicts the current session: that would cancel an attempt
 *	and flap between two masters. Any other hello replaces the current one (a
 *	reconnect of the same master, or the successor); what the data does with the
 *	new identity is decided, as in pull mode, by the strict follow and the
 *	identity rules - never by who connected.
 */
inline adoption decide_adoption(bool has_current, const identity& current, const identity& incoming,
		const std::vector<identity>& retired) {
	if (!has_current) {
		for (size_t i = 0; i < retired.size(); i++) {
			if (retired[i].same_as(incoming)) {
				return adopt_refuse_retired;
			}
		}
		return adopt_new;
	}
	if (current.same_as(incoming)) {
		return adopt_replace;
	}
	for (size_t i = 0; i < retired.size(); i++) {
		if (retired[i].same_as(incoming)) {
			return adopt_refuse_retired;
		}
	}
	return adopt_replace;
}

/** the retired identities are bounded */
inline void note_retired(std::vector<identity>& retired, const identity& id, size_t keep = 16) {
	if (!id.complete()) {
		return;
	}
	for (size_t i = 0; i < retired.size(); i++) {
		if (retired[i].same_as(id)) {
			return;
		}
	}
	retired.push_back(id);
	if (retired.size() > keep) {
		retired.erase(retired.begin());
	}
}
// }}}

// {{{ the fencing lock and token (design 4.2)
/**
 *	One per partition: a mutex and the token (session_gen, attempt_id) read and
 *	written under it.
 *	  - adopt(): the ONE place a new hello is adopted. Takes the lock, advances
 *	    the session_gen and invalidates the attempt.
 *	  - begin_attempt(): the standby decided to re-seed.
 *	  - lock_for_commit() ... unlock(): the commit's critical section. Inside it
 *	    token_is() is checked FIRST; a snapshot whose token is not the current
 *	    one changes nothing.
 *	A hello waiting for the lock gives up after commit_lock_timeout_ms (its
 *	connection is closed; the master dials again).
 */
class fencing_gate {
public:
	fencing_gate(): _gen(0), _attempt_seq(0), _held(false) {
		pthread_mutex_init(&this->_mu, NULL);
	}
	~fencing_gate() { pthread_mutex_destroy(&this->_mu); }

	/** false = the lock could not be taken in time (nothing changed) */
	bool adopt(int timeout_ms, uint64_t& new_gen) {
		if (!this->_lock(timeout_ms)) {
			return false;
		}
		this->_gen++;
		this->_attempt.clear();
		new_gen = this->_gen;
		this->_unlock();
		return true;
	}

	/** a new attempt of the CURRENT session; "" attempt_id = no session yet */
	bool begin_attempt(const std::string& prefix, uint64_t& gen, std::string& attempt_id) {
		this->_lock(-1);
		if (this->_gen == 0) {
			this->_unlock();
			return false;
		}
		this->_attempt_seq++;
		char b[32];
		snprintf(b, sizeof(b), "-%llu", (unsigned long long)this->_attempt_seq);
		this->_attempt = prefix + b;
		gen = this->_gen;
		attempt_id = this->_attempt;
		this->_unlock();
		return true;
	}

	void end_attempt() {
		this->_lock(-1);
		this->_attempt.clear();
		this->_unlock();
	}

	/** the commit's critical section: lock (no timeout: the committer is the one that waits), then token_is(), then unlock() */
	void lock_for_commit() { this->_lock(-1); }
	bool token_is(uint64_t gen, const std::string& attempt_id) const {
		return this->_held && this->_gen == gen && !attempt_id.empty() && this->_attempt == attempt_id;
	}
	void unlock() { this->_unlock(); }

	// the current token (a snapshot of it: only the critical section's check is authoritative)
	uint64_t gen() {
		this->_lock(-1);
		const uint64_t g = this->_gen;
		this->_unlock();
		return g;
	}
	std::string attempt() {
		this->_lock(-1);
		const std::string a = this->_attempt;
		this->_unlock();
		return a;
	}
	/** is an attempt in flight? A commit that holds the lock for longer than `timeout_ms` answers true (a snapshot is being committed) */
	bool attempt_in_flight(int timeout_ms) {
		if (!this->_lock(timeout_ms)) {
			return true;
		}
		const bool r = !this->_attempt.empty();
		this->_unlock();
		return r;
	}
	bool attempt_is(uint64_t gen, const std::string& attempt_id) {
		this->_lock(-1);
		const bool r = this->_gen == gen && !attempt_id.empty() && this->_attempt == attempt_id;
		this->_unlock();
		return r;
	}

private:
	pthread_mutex_t		_mu;
	uint64_t			_gen;
	uint64_t			_attempt_seq;
	std::string			_attempt;
	bool				_held;			// set while the mutex is held (read only by the holder)

	bool _lock(int timeout_ms) {
		if (timeout_ms < 0) {
			pthread_mutex_lock(&this->_mu);
		} else {
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_sec += timeout_ms / 1000;
			ts.tv_nsec += static_cast<long>(timeout_ms % 1000) * 1000000L;
			if (ts.tv_nsec >= 1000000000L) {
				ts.tv_sec++;
				ts.tv_nsec -= 1000000000L;
			}
			if (pthread_mutex_timedlock(&this->_mu, &ts) != 0) {
				return false;
			}
		}
		this->_held = true;
		return true;
	}
	void _unlock() {
		this->_held = false;
		pthread_mutex_unlock(&this->_mu);
	}
	fencing_gate(const fencing_gate&);
	fencing_gate& operator=(const fencing_gate&);
};
// }}}

// {{{ re-dial schedule (master side, design 6)
static const int kDialBackoffCapMs = 60000;

/**
 *	How long the master waits before the next dial. `failures` = the dials in a
 *	row that did not reach an adopted session. 0 failures = the session just
 *	ended normally (the standby closed it): the plain interval. Then doubling
 *	from the interval, never above 60 s.
 */
inline int next_dial_delay_ms(int failures, int interval_ms) {
	if (interval_ms < 100) {
		interval_ms = 100;
	}
	if (failures <= 0) {
		return interval_ms > kDialBackoffCapMs ? kDialBackoffCapMs : interval_ms;
	}
	int64_t d = interval_ms;
	for (int i = 1; i < failures && d < kDialBackoffCapMs; i++) {
		d *= 2;
	}
	return d > kDialBackoffCapMs ? kDialBackoffCapMs : static_cast<int>(d);
}

/**
 *	The control connection's read ended without a request (parse_server gave NULL). Does the session go on?
 *	The connection's errno says why: -1 = the read deadline passed with nothing said (the standby is silent by
 *	design while it receives a snapshot on its second connection, and again while it verifies and loads the
 *	copy: its next request, repl_sync_wal, comes only after the load); -2 = the peer closed; anything else = an
 *	error. Only a silent deadline with the connection still open and a seed of this session in progress keeps
 *	the session: a snapshot of THIS session (generation) in flight, or a snapshot of this session served with no request
 *	since that ends the seed (seed_wait::in_progress_for). A closed or broken connection (TCP keepalive finds a
 *	dead peer) and an idle session (no snapshot served since its last request) still end it. There is no upper
 *	bound on the post-snapshot wait beyond keepalive: the load takes as long as the data needs (an hour or more
 *	at 10x the data), and any bound would be a guess that cuts exactly the seed it was meant to protect.
 */
static const int kReadTimedOutErrno = -1;

/**
 *	The seed state of a dial worker, kept PER CONTROL SESSION GENERATION: the snapshot threads in flight of each
 *	generation, and the generations whose served snapshot no request has answered. A snapshot thread of an old
 *	session can outlive that session and even end after the newer session's snapshot: it must never extend the read
 *	deadline of a newer one, nor take a newer one's mark away, so every mark is kept by generation (no single
 *	"latest" slot an out-of-order end could overwrite) and the deadline check asks only about the generation it
 *	decides for. Not thread-safe: the caller holds its mutex.
 */
struct seed_wait {
	std::map<uint64_t, int>	in_flight;		// session_gen -> snapshot threads running
	std::set<uint64_t>		served;			// session_gens whose snapshot was served and not yet answered
	uint64_t				newest;			// the generation that started a snapshot last (the current session's)
	seed_wait(): in_flight(), served(), newest(0) {}

	// a snapshot request is accepted only from the current session, so the last generation that started one is the
	// newest; generation numbers themselves are not compared (they come from the standby)
	void snapshot_started(uint64_t gen) { this->in_flight[gen]++; this->newest = gen; }
	// the snapshot thread of `gen` is done; it was served: the standby of `gen` now verifies and loads in silence.
	// The newest generation's serve takes the marks of older ones away (their sessions are over); an older
	// generation's late serve only adds its own mark and never takes the newest one's.
	void snapshot_ended(uint64_t gen, bool served) {
		std::map<uint64_t, int>::iterator it = this->in_flight.find(gen);
		if (it != this->in_flight.end() && --it->second <= 0) {
			this->in_flight.erase(it);
		}
		if (served && gen != 0) {
			if (gen == this->newest) {
				this->served.clear();
			}
			this->served.insert(gen);
		}
	}
	// the standby of `gen` spoke again: its wait is over. Marks of other generations belong to sessions that have
	// ended (a worker has one control session at a time), so they are dropped too; a late end of an old
	// generation's snapshot may set its mark again, which no deadline of another generation ever reads.
	void answered(uint64_t gen) {
		(void)gen;
		this->served.clear();
	}
	bool in_progress_for(uint64_t gen) const {
		if (gen == 0) {
			return false;
		}
		std::map<uint64_t, int>::const_iterator it = this->in_flight.find(gen);
		return (it != this->in_flight.end() && it->second > 0) || this->served.count(gen) > 0;
	}
};

inline bool session_survives_read_end(int conn_errno, bool seed_in_progress_for_this_session, bool connection_open) {
	return conn_errno == kReadTimedOutErrno && seed_in_progress_for_this_session && connection_open;
}

/**
 *	Does a request on the control connection end the "seed in progress" wait that follows a served snapshot?
 *	`stats` does not: the standby asks it once after the transfer, BEFORE it commits and loads the copy (the
 *	final identity check), so the silence of the load starts after it. Every other request (repl_sync_wal: the
 *	first one after the load; a new repl_snapshot_request: a new attempt; repl_continuation; repl_retired_ack)
 *	is the standby speaking again.
 */
inline bool request_ends_seed_wait(const std::string& ident) {
	return ident != "stats";
}

struct target {
	std::string	host;
	int			port;
	target(): port(0) {}
	bool operator==(const target& o) const { return host == o.host && port == o.port; }
	// The key of everything the master counts for this destination (record, limit, metrics, retiring):
	// host AND port, so that two standby processes on one host are two followers.
	std::string label() const {
		char num[16];
		snprintf(num, sizeof(num), ":%d", port);
		return host + num;
	}
};

/** "host:port,host:port" (dial targets); false when any item is malformed */
inline bool parse_targets(const std::string& list, std::vector<target>& out, std::string& err) {
	std::vector<target> r;
	size_t b = 0;
	while (b <= list.size()) {
		size_t c = list.find_first_of(",; ", b);
		if (c == std::string::npos) {
			c = list.size();
		}
		const std::string item = list.substr(b, c - b);
		b = c + 1;
		if (item.empty()) {
			continue;
		}
		const size_t colon = item.rfind(':');
		if (colon == std::string::npos || colon == 0 || colon + 1 >= item.size()) {
			err = "dial target " + item + " is not host:port";
			return false;
		}
		char* e = NULL;
		const long p = strtol(item.c_str() + colon + 1, &e, 10);
		if (*e != '\0' || p <= 0 || p > 65535) {
			err = "dial target " + item + " has a bad port";
			return false;
		}
		target t;
		t.host = item.substr(0, colon);
		t.port = static_cast<int>(p);
		bool dup = false;
		for (size_t i = 0; i < r.size(); i++) {
			dup = dup || r[i] == t;
		}
		if (!dup) {
			r.push_back(t);
		}
	}
	out = r;
	return true;
}

/** every dial host must also be a listed peer (the dial connection counts as an external follower) */
inline bool dial_hosts_are_peers(const std::vector<target>& targets, const std::set<std::string>& peers, std::string& err) {
	for (size_t i = 0; i < targets.size(); i++) {
		if (peers.count(targets[i].host) == 0) {
			err = "dial host " + targets[i].host + " is not in external-follower-peers";
			return false;
		}
	}
	return true;
}

/**
 *	Should this node hold a dial connection to a target now? Only the current
 *	partition master, with an identity it can name, and only while the target
 *	is still configured. A demotion (or a removed target) is "no": the
 *	connection is closed and not opened again.
 */
inline bool dial_wanted(bool is_master, int partition, bool target_configured, bool stopping) {
	return is_master && partition >= 0 && target_configured && !stopping;
}
// }}}

// {{{ allow_from (CIDR, IPv4)
struct cidr {
	uint32_t	net;
	uint32_t	mask;
	cidr(): net(0), mask(0) {}
	bool contains(uint32_t addr_host_order) const { return (addr_host_order & mask) == net; }
};

inline bool parse_ipv4(const std::string& s, uint32_t& out) {
	uint32_t v = 0;
	int parts = 0;
	size_t i = 0;
	while (i <= s.size()) {
		size_t dot = s.find('.', i);
		if (dot == std::string::npos) {
			dot = s.size();
		}
		const std::string p = s.substr(i, dot - i);
		uint64_t n = 0;
		if (p.empty() || p.size() > 3 || !to_uint(p, n) || n > 255) {
			return false;
		}
		v = (v << 8) | static_cast<uint32_t>(n);
		parts++;
		i = dot + 1;
		if (dot == s.size()) {
			break;
		}
	}
	if (parts != 4) {
		return false;
	}
	out = v;
	return true;
}

/** "a.b.c.d/len" or a bare address (/32); the network is the address with the host bits cleared */
inline bool parse_cidr(const std::string& s, cidr& out) {
	std::string addr = s;
	uint64_t len = 32;
	const size_t slash = s.find('/');
	if (slash != std::string::npos) {
		addr = s.substr(0, slash);
		if (!to_uint(s.substr(slash + 1), len) || len > 32) {
			return false;
		}
	}
	uint32_t a = 0;
	if (!parse_ipv4(addr, a)) {
		return false;
	}
	cidr c;
	c.mask = len == 0 ? 0 : (0xffffffffu << (32 - static_cast<unsigned>(len)));
	c.net = a & c.mask;
	out = c;
	return true;
}

/** "10.0.0.0/8, 192.0.2.0/24" -> list; empty or any bad item = false (an empty list refuses everything, so it is a configuration error) */
inline bool parse_allow_from(const std::string& list, std::vector<cidr>& out, std::string& err) {
	std::vector<cidr> r;
	size_t b = 0;
	while (b <= list.size()) {
		size_t c = list.find_first_of(", \t", b);
		if (c == std::string::npos) {
			c = list.size();
		}
		const std::string item = list.substr(b, c - b);
		b = c + 1;
		if (item.empty()) {
			continue;
		}
		cidr x;
		if (!parse_cidr(item, x)) {
			err = "allow_from item " + item + " is not an IPv4 address or CIDR";
			return false;
		}
		r.push_back(x);
	}
	if (r.empty()) {
		err = "allow_from is required (an IPv4 CIDR list)";
		return false;
	}
	out = r;
	return true;
}

inline bool allowed(const std::vector<cidr>& list, uint32_t addr_host_order) {
	for (size_t i = 0; i < list.size(); i++) {
		if (list[i].contains(addr_host_order)) {
			return true;
		}
	}
	return false;
}
// }}}

}	// namespace dial
}	// namespace wal_standby
}	// namespace flare
}	// namespace gree

#endif	// STANDBY_DIAL_POLICY_H
