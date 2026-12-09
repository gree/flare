/**
 *	wal_standby_dial_slot.h
 *
 *	The standby's side of the REVERSE DIAL for one partition (docs/WAL_STANDBY_FOLLOW.md): the adopted control
 *	connection (`dial_session`) and the meeting point of the listener thread, which accepts what the master dials,
 *	and the partition's runner, which follows and re-seeds over it (`dial_slot`): adoption, the fencing gate, the
 *	snapshot connection of an attempt, and the TAIL DRAIN's hold of a new master's hello until the old session is
 *	read to its end (standby_retire_policy.h). It lives in a header so that test/lib/test_standby_hold.cc runs the
 *	real thing over socket pairs; wal_standby.cc is its only other user.
 */
#ifndef	WAL_STANDBY_DIAL_SLOT_H
#define	WAL_STANDBY_DIAL_SLOT_H

#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <string>
#include <vector>

#include <boost/shared_ptr.hpp>

#include "connection_tcp.h"
#include "logger.h"
#include "standby_dial_policy.h"
#include "standby_retire_policy.h"

namespace gree {
namespace flare {
namespace wal_standby {

inline int64_t dial_slot_now_unix() {
	return static_cast<int64_t>(time(NULL));
}

inline uint64_t dial_slot_now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + static_cast<uint64_t>(ts.tv_nsec) / 1000000;
}

// One adopted control connection: the master dialed it, named itself in the hello and was answered
// with its session_gen. The runner of the partition is the client of repl_sync_wal / stats /
// repl_continuation over it.
struct dial_session {
	shared_connection_tcp	conn;
	dial::hello				hello;
	uint64_t				gen;
	std::string				from;		// "ip:port" of the master's end
	int64_t					at;
	dial_session(): gen(0), at(0) {}
};
typedef boost::shared_ptr<dial_session> shared_dial_session;


// The per-partition meeting point of the listener thread (which accepts what the master dials) and
// the partition's runner (which follows and re-seeds over it).
class dial_slot {
public:
	explicit dial_slot(int partition, int hold_timeout_ms = 30000): _partition(partition), _claimed(false), _on_adopted(NULL), _on_adopted_arg(NULL),
			_hold_timeout_ms(hold_timeout_ms), _hold_since_ms(0), _holds(0), _hold_timeouts(0), _drained(0), _drained_unix(0), _drained_s(0) {
		pthread_mutex_init(&this->_adopt_mu, NULL);
		pthread_mutex_init(&this->_mu, NULL);
		pthread_cond_init(&this->_cv, NULL);
	}
	~dial_slot() {
		pthread_cond_destroy(&this->_cv);
		pthread_mutex_destroy(&this->_mu);
		pthread_mutex_destroy(&this->_adopt_mu);
	}

	dial::fencing_gate& gate() { return this->_gate; }

	// told after a hello was adopted (status line)
	void set_adopted_hook(void (*fn)(void*, const dial_session&), void* arg) {
		this->_on_adopted = fn;
		this->_on_adopted_arg = arg;
	}

	/**
	 *	THE adoption of a hello (design 3, 4.2): one at a time per partition. The fencing lock is
	 *	taken (a snapshot commit in its critical section is waited for, at most `lock_timeout_ms`),
	 *	the token advances (the attempt in flight is invalid from here), the old connection closes,
	 *	the answer carries the new session_gen, and only then the runner sees the session.
	 *	false + why = the new connection is to be closed.
	 */
	enum adopt_result { adopt_done = 0, adopt_held, adopt_refused };
	adopt_result adopt(const shared_dial_session& s, int lock_timeout_ms, std::string& why) {
		pthread_mutex_lock(&this->_adopt_mu);
		const adopt_result r = this->_adopt_locked(s, lock_timeout_ms, why, false);
		pthread_mutex_unlock(&this->_adopt_mu);
		return r;
	}

	// the history the copy follows (the identity of its STANDBY_STATE): a master of that history is never refused as one this
	// standby has left (a rollback after the old master's tail was acknowledged)
	void set_copy_identity(const dial::identity& id) {
		pthread_mutex_lock(&this->_mu);
		this->_copy_id = id;
		pthread_mutex_unlock(&this->_mu);
	}

	/**
	 *	The held hello (a new master's, answered repl_dial_wait) is judged: adopted once the old session is read to its end,
	 *	gone, or the hold limit passed; closed when its master closed it or the standby stops. Called by the listener thread
	 *	every poll and by the runner when its session ends.
	 */
	void tick(uint64_t now_ms, bool stopping) {
		// the listener thread calls this at every poll: an adoption in progress (it may wait for a snapshot commit's lock)
		// is not waited for, the next poll looks again
		if (pthread_mutex_trylock(&this->_adopt_mu) != 0) {
			return;
		}
		this->_tick_locked(now_ms, stopping);
		pthread_mutex_unlock(&this->_adopt_mu);
	}

	// counters for the status
	void hold_stats(uint64_t& holds, uint64_t& timeouts, unsigned& holding) {
		pthread_mutex_lock(&this->_mu);
		holds = this->_holds;
		timeouts = this->_hold_timeouts;
		holding = this->_hold ? 1 : 0;
		pthread_mutex_unlock(&this->_mu);
	}
	void drained_stats(uint64_t& n, int64_t& unix_at, uint64_t& s) {
		pthread_mutex_lock(&this->_mu);
		n = this->_drained;
		unix_at = this->_drained_unix;
		s = this->_drained_s;
		pthread_mutex_unlock(&this->_mu);
	}

	shared_dial_session session() {
		pthread_mutex_lock(&this->_mu);
		shared_dial_session r = this->_current;
		pthread_mutex_unlock(&this->_mu);
		return r;
	}

	// A session is given up (a broken stream, or the process is stopping): its socket is shut down,
	// which ends a read or write of the runner at once, and it is no longer the current one.
	// The descriptor is closed when its last holder lets go (the runner may still be inside a read).
	void drop(const shared_dial_session& s) {
		if (!s) {
			return;
		}
		s->conn->shutdown_both();
		bool was_current = false;
		pthread_mutex_lock(&this->_mu);
		if (this->_current == s) {
			this->_current.reset();
			was_current = true;
		}
		const bool held = this->_hold != NULL;
		pthread_mutex_unlock(&this->_mu);
		if (was_current && held) {
			// the session a new master's hello was waiting for is gone: nothing more to wait for
			pthread_mutex_lock(&this->_adopt_mu);
			this->_tick_locked(dial_slot_now_ms(), false);
			pthread_mutex_unlock(&this->_adopt_mu);
		}
	}

	/**
	 *	The old master's session was read to its S, S is durable here and the master has the ack: the session is over.
	 *	It is NOT noted as left (the copy is still on its history until a continuation commits); the hello held for it, if any,
	 *	is adopted now.
	 */
	void session_retired(const shared_dial_session& s, uint64_t at_s) {
		if (!s) {
			return;
		}
		s->conn->shutdown_both();
		pthread_mutex_lock(&this->_adopt_mu);
		pthread_mutex_lock(&this->_mu);
		if (this->_current == s) {
			this->_current.reset();
			this->_drained_id = s->hello.id;
		}
		this->_drained++;
		this->_drained_unix = dial_slot_now_unix();
		this->_drained_s = at_s;
		const bool held = this->_hold != NULL;
		pthread_mutex_unlock(&this->_mu);
		if (held) {
			const shared_dial_session h = this->_take_hold();
			if (h) {
				this->_finish_hold(h, dial::hold_exit_drained);
			}
		}
		pthread_mutex_unlock(&this->_adopt_mu);
	}

	// the runner decided to re-seed: a new attempt of the CURRENT session
	bool begin_attempt(uint64_t& gen, std::string& attempt_id) {
		pthread_mutex_lock(&this->_mu);
		this->_claimed = false;
		this->_pending.reset();
		pthread_mutex_unlock(&this->_mu);
		return this->_gate.begin_attempt(this->_prefix(), gen, attempt_id);
	}
	void end_attempt() {
		this->_gate.end_attempt();
		pthread_mutex_lock(&this->_mu);
		this->_claimed = false;
		this->_pending.reset();
		this->_receiving.reset();
		pthread_mutex_unlock(&this->_mu);
	}

	/**
	 *	A connection that opened with repl_dial_snapshot (design 4.1): accepted only if every rule
	 *	holds, one per attempt. snapshot_accept = it is now waiting for the runner.
	 */
	dial::snapshot_verdict offer_snapshot(const dial::snapshot_hello& h, const std::string& cluster_id, const shared_connection_tcp& conn) {
		// the fencing token is the authority at the commit; this read only decides whether to keep the connection
		const std::string attempt = this->_gate.attempt();
		pthread_mutex_lock(&this->_mu);
		dial::session_view v;
		v.adopted = this->_current != NULL;
		if (v.adopted) {
			v.session_gen = this->_current->gen;
			v.id = this->_current->hello.id;
		}
		v.attempt_id = attempt;
		v.attempt_claimed = this->_claimed;
		const dial::snapshot_verdict r = dial::check_snapshot_hello(h, this->_partition, cluster_id, v);
		if (r == dial::snapshot_accept) {
			this->_claimed = true;
			this->_pending = conn;
			pthread_cond_broadcast(&this->_cv);
		}
		pthread_mutex_unlock(&this->_mu);
		return r;
	}

	// the runner waits for the master's snapshot connection of its attempt; the connection is marked as
	// being received (a new hello's adoption shuts it)
	// A newer session voids the attempt (adoption advances the token): the wait ends then, not at the timeout.
	shared_connection_tcp wait_snapshot(int timeout_ms, const int* stopping, uint64_t gen, const std::string& attempt_id) {
		pthread_mutex_lock(&this->_mu);
		for (int left = timeout_ms; !this->_pending && left > 0 && !__atomic_load_n(stopping, __ATOMIC_SEQ_CST); left -= 100) {
			if (!this->_gate_attempt_is_unlocked(gen, attempt_id)) {
				break;
			}
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_nsec += 100 * 1000000L;
			if (ts.tv_nsec >= 1000000000L) {
				ts.tv_sec++;
				ts.tv_nsec -= 1000000000L;
			}
			pthread_cond_timedwait(&this->_cv, &this->_mu, &ts);
		}
		shared_connection_tcp r = this->_pending;
		this->_pending.reset();
		this->_receiving = r;
		pthread_mutex_unlock(&this->_mu);
		return r;
	}

	// the session this slot lost to a newer one (for the log)
	size_t retired_count() {
		pthread_mutex_lock(&this->_mu);
		const size_t n = this->_retired.size();
		pthread_mutex_unlock(&this->_mu);
		return n;
	}

private:
	// attempt_is takes the fencing lock, which a commit may hold for a while: never wait for it with _mu held
	// in the other order (adopt takes the gate first, then _mu), so ask without _mu
	bool _gate_attempt_is_unlocked(uint64_t gen, const std::string& attempt_id) {
		pthread_mutex_unlock(&this->_mu);
		const bool r = this->_gate.attempt_is(gen, attempt_id);
		pthread_mutex_lock(&this->_mu);
		return r;
	}

	int							_partition;
	dial::fencing_gate			_gate;
	pthread_mutex_t				_adopt_mu;
	pthread_mutex_t				_mu;
	pthread_cond_t				_cv;
	shared_dial_session			_current;
	std::vector<dial::identity>	_retired;
	bool						_claimed;
	shared_connection_tcp		_pending;		// accepted snapshot connection, not yet taken by the runner
	shared_connection_tcp		_receiving;		// the snapshot connection the runner is reading
	void						(*_on_adopted)(void*, const dial_session&);
	void*						_on_adopted_arg;
	// TAIL DRAIN: a new master's hello held until the old session is read to its end (under _mu unless noted)
	int							_hold_timeout_ms;
	shared_dial_session			_hold;
	uint64_t					_hold_since_ms;
	uint64_t					_holds;
	uint64_t					_hold_timeouts;
	dial::identity				_copy_id;
	dial::identity				_drained_id;		// the history of the last session read to its end (noted as left when another is adopted)
	uint64_t					_drained;
	int64_t						_drained_unix;
	uint64_t					_drained_s;

	// the peer closed its end (or the socket is broken): a read of one byte without waiting says so without consuming anything
	static bool _peer_closed(const shared_connection_tcp& c) {
		if (!c) {
			return true;
		}
		const int sock = c->get_sock();
		if (sock < 0) {
			return true;
		}
		char b;
		const ssize_t n = recv(sock, &b, 1, MSG_PEEK | MSG_DONTWAIT);
		if (n == 0) {
			return true;
		}
		if (n < 0) {
			return !(errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR);
		}
		return false;
	}

	shared_dial_session _take_hold() {
		pthread_mutex_lock(&this->_mu);
		shared_dial_session h = this->_hold;
		this->_hold.reset();
		pthread_mutex_unlock(&this->_mu);
		return h;
	}

	// under _adopt_mu
	void _tick_locked(uint64_t now, bool stopping) {
		shared_dial_session held, cur;
		uint64_t since = 0;
		pthread_mutex_lock(&this->_mu);
		held = this->_hold;
		cur = this->_current;
		since = this->_hold_since_ms;
		pthread_mutex_unlock(&this->_mu);
		if (!held) {
			return;
		}
		dial::hold_view_now v;
		v.stopping = stopping;
		v.pending_peer_closed = _peer_closed(held->conn);
		v.current_gone = !cur || _peer_closed(cur->conn);
		const dial::hold_exit e = dial::judge_hold(v, since, now, this->_hold_timeout_ms);
		if (e == dial::hold_exit_none) {
			return;
		}
		const shared_dial_session h = this->_take_hold();
		if (h) {
			this->_finish_hold(h, e);
		}
	}

	// under _adopt_mu: the held hello leaves the hold
	void _finish_hold(const shared_dial_session& h, dial::hold_exit e) {
		if (e == dial::hold_exit_timeout) {
			pthread_mutex_lock(&this->_mu);
			this->_hold_timeouts++;
			pthread_mutex_unlock(&this->_mu);
		}
		if (!dial::hold_exit_adopts(e)) {
			log_notice("reverse dial: partition %d: the held hello from %s is closed (%s)", this->_partition, h->from.c_str(), dial::hold_exit_name(e));
			h->conn->close();
			return;
		}
		std::string why;
		if (e == dial::hold_exit_timeout) {
			log_warning("reverse dial: partition %d: the old master's tail was not read to its end within %d ms: its session is dropped and the new master's hello from %s is adopted "
				"(the chain continues only if the new master's receipt covers the copy's position; otherwise the copy is held)", this->_partition, this->_hold_timeout_ms, h->from.c_str());
		}
		if (this->_adopt_locked(h, 30000, why, true) != adopt_done) {
			log_warning("reverse dial: partition %d: the held hello from %s was not adopted (%s): closed", this->_partition, h->from.c_str(), why.c_str());
			h->conn->close();
			return;
		}
		log_notice("reverse dial: partition %d: the held hello from %s adopted after the old session (%s; session %llu)", this->_partition, h->from.c_str(),
			dial::hold_exit_name(e), (unsigned long long)h->gen);
	}

	// a per-process random prefix (an attempt of a previous run is never mistaken for this one's)
	static std::string _prefix() {
		static std::string p;
		if (p.empty()) {
			char b[32];
			snprintf(b, sizeof(b), "a%llx", (unsigned long long)dial_slot_now_ms() ^ (static_cast<unsigned long long>(getpid()) << 20));
			p = b;
		}
		return p;
	}

	adopt_result _adopt_locked(const shared_dial_session& s, int lock_timeout_ms, std::string& why, bool from_hold) {
		// an attempt in flight is read BEFORE _mu is taken (a commit may hold the fencing lock for a while)
		const bool attempt_in_flight = this->_gate.attempt_in_flight(lock_timeout_ms < 1000 ? lock_timeout_ms : 1000);
		// 1. is it a master this standby already left? (the history the copy itself is still on is never "left")
		pthread_mutex_lock(&this->_mu);
		const bool has = this->_current != NULL;
		const dial::identity cur = has ? this->_current->hello.id : dial::identity();
		const dial::adoption verdict = dial::decide_adoption_for_copy(has, cur, s->hello.id, this->_retired, this->_copy_id);
		const dial::identity copy_id = this->_copy_id;
		const bool alive = has && !_peer_closed(this->_current->conn);
		pthread_mutex_unlock(&this->_mu);
		if (verdict == dial::adopt_refuse_retired) {
			why = "retired_identity";
			return adopt_refused;
		}
		// 2. another master's hello while the old session is alive and not read to its end: HELD (design v4)
		if (!from_hold) {
			dial::hold_view hv;
			hv.has_current = has;
			hv.current_alive = alive;
			hv.same_identity = has && cur.same_as(s->hello.id);
			hv.attempt_in_flight = attempt_in_flight;
			hv.incoming_is_copy_history = copy_id.same_as(s->hello.id);
			if (dial::decide_hold(hv) == dial::hold_wait) {
				if (s->conn->writeline(dial::format_hello_wait().c_str()) < 0) {
					why = "reply_failed";
					s->conn->close();
					return adopt_refused;
				}
				shared_dial_session replaced;
				pthread_mutex_lock(&this->_mu);
				replaced = this->_hold;
				this->_hold = s;
				this->_hold_since_ms = dial_slot_now_ms();
				this->_holds++;
				pthread_mutex_unlock(&this->_mu);
				if (replaced) {
					// a newer hello of the partition takes its place
					log_notice("reverse dial: partition %d: the held hello from %s is replaced by one from %s", this->_partition, replaced->from.c_str(), s->from.c_str());
					replaced->conn->close();
				}
				return adopt_held;
			}
		}
		// 3. the fencing lock: the token advances, the attempt in flight is void
		uint64_t gen = 0;
		if (!this->_gate.adopt(lock_timeout_ms, gen)) {
			why = "commit_lock_timeout";
			return adopt_refused;
		}
		s->gen = gen;
		// 4. the old connection (and the snapshot it may be receiving) goes
		shared_dial_session old;
		shared_connection_tcp receiving, pending;
		pthread_mutex_lock(&this->_mu);
		old = this->_current;
		this->_current.reset();
		receiving = this->_receiving;
		pending = this->_pending;
		this->_receiving.reset();
		this->_pending.reset();
		this->_claimed = false;
		if (old && !old->hello.id.same_as(s->hello.id)) {
			dial::note_retired(this->_retired, old->hello.id);
		} else if (!old && this->_drained_id.complete() && !this->_drained_id.same_as(s->hello.id)) {
			// the session read to its end earlier: the history it served is left now that another master is adopted
			dial::note_retired(this->_retired, this->_drained_id);
		}
		if (!old) {
			this->_drained_id = dial::identity();
		}
		pthread_mutex_unlock(&this->_mu);
		if (receiving) {
			receiving->shutdown_both();
		}
		if (pending) {
			pending->shutdown_both();
		}
		if (old) {
			// the runner may be inside a read of it: shut down, the last holder closes
			old->conn->shutdown_both();
		}
		// 5. the answer, then the runner may use the connection
		const std::string reply = dial::format_hello_ok(gen);
		if (s->conn->writeline(reply.c_str()) < 0) {
			why = "reply_failed";
			s->conn->close();
			return adopt_refused;
		}
		pthread_mutex_lock(&this->_mu);
		this->_current = s;
		pthread_mutex_unlock(&this->_mu);
		if (this->_on_adopted != NULL) {
			this->_on_adopted(this->_on_adopted_arg, *s);
		}
		return adopt_done;
	}
};

}	// namespace wal_standby
}	// namespace flare
}	// namespace gree

#endif	// WAL_STANDBY_DIAL_SLOT_H
