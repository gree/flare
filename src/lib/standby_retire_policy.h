/**
 *	standby_retire_policy.h
 *
 *	The pure rules of the TAIL DRAIN of the external standby's reverse dial
 *	(docs/WAL_STANDBY_FOLLOW.md, "Tail drain"; design note STANDBY-REVERSE-DIAL-V4):
 *
 *	  A partition master that is demoted by a planned handover does not close the
 *	  connection it dialed. It RETIRES: its last position S is fixed (writes stopped,
 *	  accepted writes in the WAL), the standby reads up to S over the same connection,
 *	  the master says `TAIL_END <S>`, the standby applies S durably and answers
 *	  `repl_retired_ack <S>`, the master closes. The new master's hello is HELD by the
 *	  standby (`repl_dial_wait`) until the old session is read to its end, for at most
 *	  retire_hold_ms, and is adopted after that; whether the chain continues is then
 *	  decided as before by the receipt (F1), and by HOLD_COPY when it is not there.
 *
 *	Nothing here reads a socket, a disk or a clock (the callers pass `now_ms`), so every
 *	rule is unit-testable (test/lib/test_standby_retire.cc). The IO is in
 *	flared/external_follower_dial.cc (master) and wal_standby.cc (standby).
 *
 *	Wire lines added to standby_dial_policy.h's:
 *	  standby -> new master   repl_dial_wait                (instead of repl_dial_ok: held; the connection stays)
 *	  standby -> new master   repl_dial_ok <session_gen>     (later, on the same connection: adopted)
 *	  old master -> standby   TAIL_END <S>                   (in a repl_sync_wal reply, before END; only while retiring)
 *	  standby -> old master   repl_retired_ack <S>           (after S is durably applied)  -> OK | SERVER_ERROR <why>
 */
#ifndef	STANDBY_RETIRE_POLICY_H
#define	STANDBY_RETIRE_POLICY_H

#include <stdint.h>
#include <stdio.h>

#include <string>
#include <vector>

#include <boost/function.hpp>

#include "standby_dial_policy.h"

namespace gree {
namespace flare {
namespace wal_standby {
namespace dial {

// {{{ wire lines
inline std::string format_tail_end(uint64_t s) {
	char b[48];
	snprintf(b, sizeof(b), "TAIL_END %llu", (unsigned long long)s);
	return b;
}

/** "TAIL_END <S>" with S > 0 (a retiring master that has nothing never says it) */
inline bool parse_tail_end(const std::string& line, uint64_t& s) {
	const std::vector<std::string> w = split_words(line);
	uint64_t v = 0;
	if (w.size() != 2 || w[0] != "TAIL_END" || !to_uint(w[1], v) || v == 0) {
		return false;
	}
	s = v;
	return true;
}

inline std::string format_retired_ack(uint64_t s) {
	char b[64];
	snprintf(b, sizeof(b), "repl_retired_ack %llu", (unsigned long long)s);
	return b;
}

inline bool parse_retired_ack(const std::string& line, uint64_t& s) {
	const std::vector<std::string> w = split_words(line);
	uint64_t v = 0;
	if (w.size() != 2 || w[0] != "repl_retired_ack" || !to_uint(w[1], v) || v == 0) {
		return false;
	}
	s = v;
	return true;
}

/** what a dialing master reads after its hello */
enum hello_reply_kind {
	hello_reply_bad = 0,
	hello_reply_ok,			// repl_dial_ok <gen>: adopted
	hello_reply_wait,		// repl_dial_wait: held until the old session is read to its end; the answer follows
	hello_reply_unserved,	// repl_dial_refused unknown_partition: this standby process does not follow the master's partition
};

inline std::string format_hello_wait() { return "repl_dial_wait"; }

// A standby process that follows only some partitions (one process per partition on one host) is dialed by every
// master of the cluster; the one it does not follow is told so, and does not count it a failed standby.
inline std::string format_hello_unserved() { return "repl_dial_refused unknown_partition"; }

inline hello_reply_kind parse_hello_reply(const std::string& line, uint64_t& session_gen) {
	if (parse_hello_ok(line, session_gen)) {
		return hello_reply_ok;
	}
	const std::vector<std::string> w = split_words(line);
	if (w.size() == 1 && w[0] == "repl_dial_wait") {
		return hello_reply_wait;
	}
	if (w.size() == 2 && w[0] == "repl_dial_refused" && w[1] == "unknown_partition") {
		return hello_reply_unserved;
	}
	return hello_reply_bad;
}
// }}}

// {{{ limits and reasons (master side, R1)
struct retire_limits {
	int			drain_ms;		// external-follower-retire-drain-ms: the whole retiring
	uint64_t	pin_bytes;		// external-follower-retire-pin-bytes: WAL the pin keeps (growth while pinned)
	uint64_t	max_lsn;		// external-follower-retire-max-lsn: S minus the standby's position (0 = no limit)
	retire_limits(): drain_ms(30000), pin_bytes(256ULL * 1024 * 1024), max_lsn(2000000) {}
};

/** how a retiring ended; each is the FIRST thing that happened */
enum retire_reason {
	retire_none = 0,
	retire_acked,			// the standby has S durably: the one good end
	retire_deadline,		// drain_ms passed
	retire_pin_limit,		// the pin kept more WAL than pin_bytes
	retire_lsn_limit,		// the standby was too far from S to be worth waiting for
	retire_conn_error,		// the connection broke or a send did not finish (the standby died, or stopped reading)
	retire_shutdown,		// this process is stopping (SIGTERM drain), or the target left the configuration
	retire_superseded,		// a newer retiring of the same partition began
	retire_no_position,		// S could not be fixed (no storage, no latest sequence): never started
	retire_other_partition,	// the node became master of another partition
};

inline const char* retire_reason_name(retire_reason r) {
	switch (r) {
	case retire_none: return "none";
	case retire_acked: return "acked";
	case retire_deadline: return "deadline";
	case retire_pin_limit: return "pin_bytes";
	case retire_lsn_limit: return "lsn_gap";
	case retire_conn_error: return "conn_error";
	case retire_shutdown: return "shutdown";
	case retire_superseded: return "superseded";
	case retire_no_position: return "no_position";
	case retire_other_partition: return "other_partition";
	}
	return "?";
}

/** the endings the operator must be told about (alert): the tail was NOT handed over because of a limit */
inline bool retire_reason_is_limit(retire_reason r) {
	return r == retire_deadline || r == retire_pin_limit || r == retire_lsn_limit;
}

/** the endings after which the standby still has to be able to reach S (everything but the good end ends the tail short) */
inline bool retire_reason_handed_over(retire_reason r) { return r == retire_acked; }
// }}}

// {{{ the WAL pin ledger (every exit releases it)
/**
 *	One pin per retiring, taken when the tail begins and released ONCE on every exit
 *	(the ack, an error, a limit, the process stopping, a rollback, a newer retiring).
 *	release() is idempotent; held() is what the unit tests read after each exit.
 */
class pin_ledger {
public:
	typedef boost::function<bool ()> action;
	pin_ledger(const action& acquire, const action& release): _acquire(acquire), _release(release), _held(false), _acquired(0), _released(0) {}
	/** false = the pin could not be taken (the retiring does not start) */
	bool acquire() {
		if (this->_held) {
			return true;
		}
		if (this->_acquire && !this->_acquire()) {
			return false;
		}
		this->_held = true;
		this->_acquired++;
		return true;
	}
	void release() {
		if (!this->_held) {
			return;
		}
		this->_held = false;
		this->_released++;
		if (this->_release) {
			this->_release();
		}
	}
	bool held() const { return this->_held; }
	unsigned acquired_count() const { return this->_acquired; }
	unsigned released_count() const { return this->_released; }
private:
	action		_acquire, _release;
	bool		_held;
	unsigned	_acquired, _released;
};
// }}}

// {{{ the retiring master (R1, R2, R3)
/** a pin base / a pinned-WAL reading that is not known (yet): the first reading becomes the base, an unknown one is not judged */
inline uint64_t pin_bytes_unknown() { return ~static_cast<uint64_t>(0); }

/** What a retiring is bound to (R3): the handover and the map that demoted this node, and the history it served. */
struct retire_binding {
	std::string	hid;			// the handover the demotion belongs to ("" = this node was told none)
	uint64_t	attempt;		// the node map version that demoted it (V1); a rollback map is a newer one
	identity	id;				// the history the standby follows here
	retire_binding(): attempt(0) {}
};

enum retire_phase {
	phase_idle = 0,		// not retiring
	phase_tail,			// S is fixed, the standby is reading up to it
	phase_end_sent,		// TAIL_END was sent, the ack is awaited
	phase_done,			// ended (see the reason)
};

enum rollback_effect {
	rollback_none = 0,		// nothing was retiring, or it had ended: the usual dial (same identity) continues
	rollback_ignored,		// another handover's / an older map's: retiring is unchanged
	rollback_dissolved,		// retiring is lifted, the same connection goes on as an ordinary follow
};

/**
 *	One partition master's retiring toward one standby. begin() fixes S (the caller read
 *	it with writes stopped); tick() applies the three limits and the deadline; tail_end_sent()
 *	/ ack() / ended() move it; repromoted() is the rollback map's arrival (R3).
 */
class retire_machine {
public:
	retire_machine(): _phase(phase_idle), _s(0), _started_ms(0), _reason(retire_none), _standby_pos(0), _pin_base(0) {}

	retire_phase phase() const { return this->_phase; }
	bool active() const { return this->_phase == phase_tail || this->_phase == phase_end_sent; }
	uint64_t s() const { return this->_s; }
	retire_reason reason() const { return this->_reason; }
	const retire_binding& binding() const { return this->_binding; }
	const retire_limits& limits() const { return this->_limits; }
	uint64_t started_ms() const { return this->_started_ms; }
	uint64_t standby_pos() const { return this->_standby_pos; }

	/**
	 *	The demotion: S is the last sequence of this node at that moment (0 = unknown),
	 *	`standby_pos` the position the standby last asked from (0 = never). If a retiring is
	 *	active it ends first (superseded). The lsn limit is judged at once: a standby too far
	 *	from S gets no tail. Returns the reason the retiring did not start (retire_none = started).
	 */
	retire_reason begin(const retire_binding& b, uint64_t s, uint64_t standby_pos, const retire_limits& l, uint64_t now_ms,
			uint64_t pin_base_bytes) {
		if (this->active()) {
			this->ended(retire_superseded);
		}
		this->_binding = b;
		this->_limits = l;
		this->_s = s;
		this->_started_ms = now_ms;
		this->_standby_pos = standby_pos;
		this->_pin_base = pin_base_bytes;
		this->_reason = retire_none;
		if (s == 0) {
			this->_phase = phase_done;
			this->_reason = retire_no_position;
			return this->_reason;
		}
		if (lsn_gap_exceeded(s, standby_pos, l.max_lsn)) {
			this->_phase = phase_done;
			this->_reason = retire_lsn_limit;
			return this->_reason;
		}
		this->_phase = phase_tail;
		return retire_none;
	}

	/** the standby asked from `pos` (it moves toward S) */
	void note_position(uint64_t pos) {
		if (pos > this->_standby_pos) {
			this->_standby_pos = pos;
		}
	}

	/** the limits, judged now; ends the retiring (and returns the reason) when one is hit, else retire_none */
	retire_reason tick(uint64_t now_ms, uint64_t pin_bytes_now) {
		if (!this->active()) {
			return retire_none;
		}
		if (now_ms >= this->_started_ms + static_cast<uint64_t>(this->_limits.drain_ms > 0 ? this->_limits.drain_ms : 0)) {
			return this->ended(retire_deadline);
		}
		if (pin_bytes_now == pin_bytes_unknown()) {
			return retire_none;			// the WAL could not be measured now: the deadline still holds
		}
		if (this->_pin_base == pin_bytes_unknown()) {
			this->_pin_base = pin_bytes_now;		// the base is the first reading (taking it in the demotion's critical section is avoided)
			return retire_none;
		}
		if (this->_limits.pin_bytes > 0 && pin_bytes_now > this->_pin_base && pin_bytes_now - this->_pin_base > this->_limits.pin_bytes) {
			return this->ended(retire_pin_limit);
		}
		return retire_none;
	}

	/** ms left of drain_ms (0 when over or not retiring): the deadline of every send and wait */
	int remaining_ms(uint64_t now_ms) const {
		if (!this->active()) {
			return 0;
		}
		const uint64_t end = this->_started_ms + static_cast<uint64_t>(this->_limits.drain_ms > 0 ? this->_limits.drain_ms : 0);
		if (now_ms >= end) {
			return 0;
		}
		const uint64_t left = end - now_ms;
		return left > 0x7fffffff ? 0x7fffffff : static_cast<int>(left);
	}

	/** may a reply to a position `pos` carry TAIL_END <S> now? (S fixed, the reply covered everything up to S) */
	bool tail_end_due(bool reply_covers_s) const { return this->active() && reply_covers_s; }

	void tail_end_sent() {
		if (this->_phase == phase_tail) {
			this->_phase = phase_end_sent;
		}
	}

	/** the standby's `repl_retired_ack <s>`: only an ack of THIS S, after TAIL_END, ends it well */
	enum ack_verdict { ack_accepted = 0, ack_not_retiring, ack_wrong_s, ack_before_tail_end };
	ack_verdict ack(uint64_t s) {
		if (!this->active()) {
			return ack_not_retiring;
		}
		if (s != this->_s) {
			return ack_wrong_s;
		}
		if (this->_phase != phase_end_sent) {
			return ack_before_tail_end;
		}
		this->ended(retire_acked);
		return ack_accepted;
	}

	/** an exit (error, shutdown, ...): the first one counts; an ended retiring keeps its reason */
	retire_reason ended(retire_reason r) {
		if (this->active()) {
			this->_phase = phase_done;
			this->_reason = r;
		}
		return this->_reason;
	}

	/**
	 *	This node is master of the partition again (a rollback map, V1'). R3: only the SAME handover's
	 *	rollback lifts the retiring - the same history (nothing was committed), no other handover's id,
	 *	a map newer than the one that demoted it. After the tail began and before it ended the same
	 *	connection returns to an ordinary follow; after the ack nothing is left to lift (the master
	 *	dials again, the standby accepts the same identity).
	 */
	rollback_effect repromoted(const std::string& hid_now, uint64_t map_version_now, const identity& id_now) {
		if (!this->active()) {
			return rollback_none;
		}
		if (!this->binding_matches(hid_now, map_version_now, id_now)) {
			return rollback_ignored;
		}
		this->_phase = phase_idle;
		this->_reason = retire_none;
		this->_s = 0;
		return rollback_dissolved;
	}

	bool binding_matches(const std::string& hid_now, uint64_t map_version_now, const identity& id_now) const {
		if (!this->_binding.id.same_as(id_now)) {
			return false;
		}
		if (!this->_binding.hid.empty() && !hid_now.empty() && this->_binding.hid != hid_now) {
			return false;
		}
		return map_version_now > this->_binding.attempt;
	}

	static bool lsn_gap_exceeded(uint64_t s, uint64_t standby_pos, uint64_t max_lsn) {
		return max_lsn > 0 && s > standby_pos && s - standby_pos > max_lsn;
	}

private:
	retire_phase	_phase;
	retire_binding	_binding;
	retire_limits	_limits;
	uint64_t		_s;
	uint64_t		_started_ms;
	retire_reason	_reason;
	uint64_t		_standby_pos;
	uint64_t		_pin_base;
};

/**
 *	What the retiring master puts in a repl_sync_wal reply: no batch past S ever (the node may apply
 *	a successor's writes after the demotion, in its own numbering), and TAIL_END once everything up to
 *	S is in this reply. `batches_beyond_s` = the WAL had a batch starting after S; `truncated` = the
 *	reply was cut by the slice bounds (MORE); `request_lsn` = where the standby asked from.
 */
struct tail_slice {
	bool	covers_s;		// everything up to S is (or was already) in the standby's hands after this reply
	bool	lsn_ahead;		// the standby claims a position beyond S: not this history's tail
	tail_slice(): covers_s(false), lsn_ahead(false) {}
};

inline tail_slice judge_tail_slice(uint64_t s, uint64_t request_lsn, bool batches_beyond_s, bool truncated) {
	tail_slice t;
	if (request_lsn > s) {
		t.lsn_ahead = true;
		return t;
	}
	if (request_lsn == s) {
		t.covers_s = true;
		return t;
	}
	t.covers_s = batches_beyond_s || !truncated;
	return t;
}
// }}}

/**
 *	retire_machine + pin_ledger: the pin is taken when the tail begins and released by EVERY transition
 *	that ends it (the ack, a failure, a limit, the process stopping, a rollback, a newer retiring), so
 *	"no exit leaves the pin held" is one property of this class (unit tests walk every exit).
 */
class retire_session {
public:
	retire_session(const pin_ledger::action& acquire, const pin_ledger::action& release): _pin(acquire, release) {}

	const retire_machine& machine() const { return this->_m; }
	retire_machine& machine_for_test() { return this->_m; }
	bool pinned() const { return this->_pin.held(); }
	const pin_ledger& ledger() const { return this->_pin; }
	bool active() const { return this->_m.active(); }

	/** retire_none = the tail begins (the pin is held); anything else = it does not begin (the pin is not held) */
	retire_reason start(const retire_binding& b, uint64_t s, uint64_t standby_pos, const retire_limits& l, uint64_t now_ms,
			uint64_t pin_base_bytes) {
		if (this->_m.active()) {
			this->_pin.release();
		}
		const retire_reason r = this->_m.begin(b, s, standby_pos, l, now_ms, pin_base_bytes);
		if (r != retire_none) {
			this->_pin.release();
			return r;
		}
		if (!this->_pin.acquire()) {
			this->_m.ended(retire_no_position);
			return retire_no_position;
		}
		return retire_none;
	}

	retire_reason tick(uint64_t now_ms, uint64_t pin_bytes_now) {
		const retire_reason r = this->_m.tick(now_ms, pin_bytes_now);
		if (!this->_m.active()) {
			this->_pin.release();
		}
		return r;
	}

	void note_position(uint64_t pos) { this->_m.note_position(pos); }
	void tail_end_sent() { this->_m.tail_end_sent(); }

	retire_machine::ack_verdict ack(uint64_t s) {
		const retire_machine::ack_verdict v = this->_m.ack(s);
		if (!this->_m.active()) {
			this->_pin.release();
		}
		return v;
	}

	/** every other exit: a broken connection, the process stopping, the target removed, another partition */
	retire_reason fail(retire_reason r) {
		const retire_reason got = this->_m.ended(r);
		this->_pin.release();
		return got;
	}

	rollback_effect repromoted(const std::string& hid_now, uint64_t map_version_now, const identity& id_now) {
		const rollback_effect e = this->_m.repromoted(hid_now, map_version_now, id_now);
		if (e == rollback_dissolved) {
			this->_pin.release();
		}
		return e;
	}

private:
	retire_machine	_m;
	pin_ledger		_pin;
};

/**
 *	While retiring, a snapshot is not served: the history this node serves ends at S and the standby
 *	is about to leave it; a copy taken now would be of a master that is not one. (`repl_dial_snapshot`
 *	of the standby is refused by the session rule of v3 as well; this keeps the old master from opening it.)
 */
inline bool retire_refuses_snapshot(const retire_machine& m) { return m.active(); }

// {{{ the standby: holding the new master's hello (design: v4 "standby")
/** what the slot of a partition looks like when a hello arrives */
struct hold_view {
	bool		has_current;		// a control connection is adopted
	bool		current_alive;		// its socket is still open
	bool		current_drained;	// TAIL_END was received, S applied and acked: nothing more to read from it
	bool		same_identity;		// the hello names the identity of the current connection (a reconnect)
	bool		attempt_in_flight;	// a re-seed attempt of the current session is running (it cannot go on across a switch)
	bool		incoming_is_copy_history;	// the hello names the history the COPY is still on (the old master after a rollback)
	hold_view(): has_current(false), current_alive(false), current_drained(false), same_identity(false), attempt_in_flight(false),
		incoming_is_copy_history(false) {}
};

enum hold_decision {
	hold_adopt_now = 0,		// the usual adoption (decide_adoption)
	hold_wait,				// reply repl_dial_wait and keep the connection until the old session is read to its end
};

/**
 *	A hello of ANOTHER master (identity differs) while the current session is alive and not yet read
 *	to its end is held. A reconnect of the same master, no current session, a session that is gone or
 *	drained, a snapshot attempt in flight (a switch voids it anyway), and the history the copy itself is still on (the old
 *	master dialing again after a rollback: there is no tail to wait for on the session it replaces) are adopted at once.
 */
inline hold_decision decide_hold(const hold_view& v) {
	if (!v.has_current || !v.current_alive || v.current_drained || v.same_identity || v.attempt_in_flight || v.incoming_is_copy_history) {
		return hold_adopt_now;
	}
	return hold_wait;
}

/** why a held hello leaves the hold */
enum hold_exit {
	hold_exit_none = 0,
	hold_exit_drained,		// the old session was read to its end (TAIL_END, S applied, acked)
	hold_exit_session_gone,	// the old session ended (the connection broke, or the standby gave it up)
	hold_exit_timeout,		// retire_hold_ms passed: the old session is dropped, the hello is adopted (a re-seed or HOLD_COPY follows)
	hold_exit_peer_closed,	// the new master closed its connection (it is not master any more: a rollback)
	hold_exit_replaced,		// a newer hello of the partition took its place
	hold_exit_stopping,		// the standby is stopping
};

inline const char* hold_exit_name(hold_exit e) {
	switch (e) {
	case hold_exit_none: return "none";
	case hold_exit_drained: return "drained";
	case hold_exit_session_gone: return "session_gone";
	case hold_exit_timeout: return "timeout";
	case hold_exit_peer_closed: return "peer_closed";
	case hold_exit_replaced: return "replaced";
	case hold_exit_stopping: return "stopping";
	}
	return "?";
}

/** is the held hello adopted after this exit (the others close it) */
inline bool hold_exit_adopts(hold_exit e) {
	return e == hold_exit_drained || e == hold_exit_session_gone || e == hold_exit_timeout;
}

struct hold_view_now {
	bool	current_gone;		// the old session's connection is gone or was given up
	bool	current_drained;
	bool	pending_peer_closed;
	bool	stopping;
	hold_view_now(): current_gone(false), current_drained(false), pending_peer_closed(false), stopping(false) {}
};

/** the first exit that applies to a held hello now; hold_exit_none = keep holding */
inline hold_exit judge_hold(const hold_view_now& v, uint64_t held_since_ms, uint64_t now_ms, int hold_ms) {
	if (v.stopping) {
		return hold_exit_stopping;
	}
	if (v.pending_peer_closed) {
		return hold_exit_peer_closed;
	}
	if (v.current_drained) {
		return hold_exit_drained;
	}
	if (v.current_gone) {
		return hold_exit_session_gone;
	}
	if (now_ms >= held_since_ms + static_cast<uint64_t>(hold_ms > 0 ? hold_ms : 0)) {
		return hold_exit_timeout;
	}
	return hold_exit_none;
}

/**
 *	The standby's own reading of TAIL_END <S> (R2): it may answer repl_retired_ack only when the
 *	copy's position is EXACTLY S and S is durably applied (synced). A position short of S, past S or an
 *	unsynced S is not acknowledged (the old master then ends by its deadline; the hello is held at most
 *	retire_hold_ms).
 */
enum tail_end_verdict {
	tail_end_ack = 0,
	tail_end_short,			// the copy is before S
	tail_end_past,			// the copy is past S: not this master's history
	tail_end_unsynced,		// S is applied but not yet durable
	tail_end_wrong_session,	// not the adopted session
};

inline tail_end_verdict judge_tail_end(uint64_t s, uint64_t cursor, bool synced, bool session_is_current) {
	if (!session_is_current) {
		return tail_end_wrong_session;
	}
	if (cursor < s) {
		return tail_end_short;
	}
	if (cursor > s) {
		return tail_end_past;
	}
	return synced ? tail_end_ack : tail_end_unsynced;
}

/**
 *	adoption with the copy's own history: an identity the standby "left" for a newer master is
 *	refused only when it is not also the history the COPY is still on. After a rollback past the
 *	ack the old master dials again with the identity the copy never left; it must be taken (R3).
 */
inline adoption decide_adoption_for_copy(bool has_current, const identity& current, const identity& incoming,
		const std::vector<identity>& retired, const identity& copy_identity) {
	const adoption a = decide_adoption(has_current, current, incoming, retired);
	if (a == adopt_refuse_retired && copy_identity.same_as(incoming)) {
		return has_current ? adopt_replace : adopt_new;
	}
	return a;
}
// }}}

}	// namespace dial
}	// namespace wal_standby
}	// namespace flare
}	// namespace gree

#endif	// STANDBY_RETIRE_POLICY_H
