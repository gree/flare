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
 *	queue_proxy_write.cc
 *
 *	implementation of gree::flare::queue_proxy_write
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include "queue_proxy_write.h"

#include <algorithm>
#include <cctype>
#include <set>
#include <pthread.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <boost/lexical_cast.hpp>
#include "handler_proxy.h"
#include "app.h"
#include "connection_tcp.h"
#include "op_proxy_write.h"
#include "op_add.h"
#include "op_append.h"
#include "op_cas.h"
#include "op_decr.h"
#include "op_delete.h"
#include "op_incr.h"
#include "op_prepend.h"
#include "op_set.h"
#include "op_replace.h"
#include "op_touch.h"
#include "op_gat.h"

namespace gree {
namespace flare {

// {{{ ctor/dtor
/**
 *	ctor for queue_proxy_write
 */
queue_proxy_write::queue_proxy_write(cluster* cl, storage* st, vector<string> proxy, storage::entry entry, string op_ident):
		thread_queue("proxy_write"),
		_cluster(cl),
		_storage(st),
		_proxy(proxy),
		_entry(entry),
		_op_ident(op_ident),
		_result(op::result_none),
		_result_message(""),
		_post_proxy(false),
		_forward_kind(op::forward_none),
		_maybe_sent(false),
		_pre_dest(""),
		_pre_answered(false),
		_pre_attempt_open(false),
		_pre_send_ms(0),
		_generic_value(0),
		_foreign(false),
		_in_flight(false),
		_skipped(false),
		_reroutes(0),
		_origin("internal: unknown"),
		_client_waits(false),
		_queued_ms(0) {
	pthread_mutex_init(&this->_mutex_repl_dests, NULL);
	pthread_mutex_init(&this->_mutex_owner, NULL);
	pthread_mutex_init(&this->_mutex_result, NULL);
	// SAF-10b stage 3: the source's replication identity travels with the
	// change, so the destination can order it against the same change
	// arriving through the WAL stream. Set ONCE here, by the writer, before
	// the item is shared by every replica's forwarding thread: setting it in
	// run() wrote the shared entry's string from each thread at once while
	// the others read it (risk flare-risk-repl-tag-race). The label was
	// captured inside the key's critical section when the master wrote
	// locally (design §3.9(B)); an empty epoch sends nothing.
	if (cl != NULL && cl->get_repl_identity_forward() && st != NULL && this->_entry.seq_label > 0) {
		const string epoch = st->get_source_epoch();
		if (!epoch.empty()) {
			this->_entry.repl_tag = epoch + "/" + boost::lexical_cast<string>(this->_entry.seq_label);
		}
	}
}

/**
 *	dtor for queue_proxy_write
 */
queue_proxy_write::~queue_proxy_write() {
	// an item destroyed before its thread settled it (abandoned, queue closed):
	// not sent = nothing to remember, possibly sent = unanswered
	this->settle_pre_in_flight();
	if (this->_in_flight) {
		stats_object->crepl_in_flight_sub();
	}
	for (vector<string>::const_iterator it = this->_repl_dests.begin(); it != this->_repl_dests.end(); it++) {
		stats_object->repl_in_flight_sub(*it);
	}
	pthread_mutex_destroy(&this->_mutex_repl_dests);
	pthread_mutex_destroy(&this->_mutex_owner);
	pthread_mutex_destroy(&this->_mutex_result);
}

/**
 *	Count this in-cluster forward as in flight toward replica `dest` until
 *	the item is destroyed. Called before it is queued for `dest`.
 */
void queue_proxy_write::track_repl_in_flight(const string& dest) {
	// under the same mutex as release_repl_in_flight: the first replica's
	// forwarding thread may already release (erase) while the writer tracks the
	// next replica (push_back may reallocate) — unlocked, that corrupted the
	// heap (flared SIGSEGV, 41284282067 empty-source; 41278035134 forward-window)
	// the gauge moves under the same mutex too: added after a concurrent
	// release had already subtracted (a no-op below 0), it stayed up for ever
	// (the cutter test below found it)
	pthread_mutex_lock(&this->_mutex_repl_dests);
	this->_repl_dests.push_back(dest);
	stats_object->repl_in_flight_add(dest);
	pthread_mutex_unlock(&this->_mutex_repl_dests);
}

void queue_proxy_write::track_pre_in_flight(const string& dest) {
	if (this->_post_proxy) {
		return;
	}
	// a rerouted item (skipped, queued again) is counted for the new destination
	this->settle_pre_in_flight();
	pthread_mutex_lock(&this->_mutex_repl_dests);
	this->_pre_dest = dest;
	stats_object->pre_in_flight_add(dest);
	pthread_mutex_unlock(&this->_mutex_repl_dests);
}

void queue_proxy_write::settle_pre_in_flight() {
	pthread_mutex_lock(&this->_mutex_repl_dests);
	if (!this->_pre_dest.empty()) {
		// every attempt that was possibly sent and not answered is recorded
		// (the destination may still apply it: an old release applies it as a
		// replica's copy once its sender is the master); an answered one, or one
		// never sent, leaves no trace
		// an attempt still open (sent, thread gone before an answer or a failure
		// was seen) is unanswered; the record and the count-out are one step
		stats_object->pre_in_flight_settle(this->_pre_dest, this->_pre_attempt_open, this->_pre_send_ms);
		this->_pre_attempt_open = false;
		this->_pre_dest.clear();
	}
	pthread_mutex_unlock(&this->_mutex_repl_dests);
}

bool queue_proxy_write::pre_tracked() {
	pthread_mutex_lock(&this->_mutex_repl_dests);
	const bool r = !this->_pre_dest.empty();
	pthread_mutex_unlock(&this->_mutex_repl_dests);
	return r;
}

/**
 *	One replica's thread publishes its answer: the item is shared by every
 *	replica's forwarding thread, each of which used to assign _result and the
 *	_result_message string at once (a data race on a std::string; risk
 *	flare-risk-proxy-write-result-race). The last answer wins, as before.
 */
void queue_proxy_write::_publish_result(op::result r, const string& msg) {
	pthread_mutex_lock(&this->_mutex_result);
	this->_success = true;
	this->_result = r;
	this->_result_message = msg;
	pthread_mutex_unlock(&this->_mutex_result);
}

op::result queue_proxy_write::get_result() {
	pthread_mutex_lock(&this->_mutex_result);
	const op::result r = this->_result;
	pthread_mutex_unlock(&this->_mutex_result);
	return r;
}

string queue_proxy_write::get_result_message() {
	pthread_mutex_lock(&this->_mutex_result);
	const string m = this->_result_message;
	pthread_mutex_unlock(&this->_mutex_result);
	return m;
}

void queue_proxy_write::set_owner(shared_thread t) {
	pthread_mutex_lock(&this->_mutex_owner);
	this->_owner = t;
	pthread_mutex_unlock(&this->_mutex_owner);
}

/**
 *	The forwarding thread of replica `dest` is done with this item (answered,
 *	counted as dropped or skipped, or abandoned): it is no longer in flight
 *	toward `dest`, whatever the other replicas' threads still do with it.
 *	The item is shared by every replica's queue and was destroyed only after
 *	the LAST of them released it, so a forward stuck toward an unreachable
 *	replica kept every other replica's gauge up (d0ddf54 41016847026 and
 *	5d4ab32 41046471421 forward-window S3: 25 in flight to the handover's
 *	successor for 10 s while the replaced slave was Pending; the handover
 *	aborted "not drained"). A destination not tracked (or already released)
 *	is left alone.
 */
void queue_proxy_write::release_repl_in_flight(const string& dest) {
	bool found = false;
	pthread_mutex_lock(&this->_mutex_repl_dests);
	vector<string>::iterator it = find(this->_repl_dests.begin(), this->_repl_dests.end(), dest);
	if (it != this->_repl_dests.end()) {
		this->_repl_dests.erase(it);
		found = true;
	}
	if (found) {
		stats_object->repl_in_flight_sub(dest);
	}
	pthread_mutex_unlock(&this->_mutex_repl_dests);
}

/**
 *	Count this asynchronous cross-cluster forward as in flight until it is
 *	destroyed. Called once, BEFORE it is queued: a forward that is queued
 *	but not yet counted as enqueued, or answered but not yet released, is
 *	still in flight — the counters alone cannot say so (forward_enqueued is
 *	counted after the queue took it, the outcome before the item is gone).
 */
void queue_proxy_write::track_in_flight() {
	if (!this->_in_flight) {
		this->_in_flight = true;
		stats_object->crepl_in_flight_add();
	}
}
// }}}

// {{{ operator overloads
// }}}

/**
 *	The forward's thread shut down with it still queued: a write the client
 *	was already told STORED that the destination will never get. Counted
 *	like any other replica drop (the repair path sees it) — it vanished
 *	without a trace before. A pre-proxy item is the client's own failure.
 */
void queue_proxy_write::on_abandoned(const string& dest) {
	if (!this->_post_proxy) {
		return;
	}
	if (dest.empty()) {
		stats_object->increment_proxy_write_dropped();
	} else {
		stats_object->increment_proxy_write_dropped(dest);
	}
	if (this->_foreign) {
		stats_object->crepl_incr("forward_dropped_abandoned");
	}
	if (stats_object->diag_enabled()) {
		stats_object->diag_incr("fwd_abandoned:" + dest);
	}
	this->log_drop("abandoned", dest, NULL, "its forwarding thread shut down with it queued");
	if (!this->_foreign && !dest.empty()) {
		this->release_repl_in_flight(dest);
	}
	static AtomicCounter abandoned_logged(0);
	if (abandoned_logged.incr() % 100 == 1) {
		log_err("proxy write ABANDONED (dest=%s, op=%s, key=%s, version=%u): its thread shut down with it queued — counted; replica diverges until it is repaired (logged 1 in 100)",
			dest.c_str(), this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version);
	}
}

/**
 *	A forward to another cluster. Its answer is always READ: a client's
 *	noreply is not passed on, or the destination's verdict (and a broken
 *	connection) could never be seen and every outcome would look applied.
 */
void queue_proxy_write::set_foreign(bool foreign) {
	this->_foreign = foreign;
	if (foreign) {
		this->_entry.option &= ~storage::option_noreply;
	}
}

queue_proxy_write::foreign_answer queue_proxy_write::classify_foreign_answer(const string& sent_op, op::result r) {
	if (sent_op == "delete") {
		if (r == op::result_deleted) return foreign_applied;
		if (r == op::result_not_found) return foreign_noop;
		return foreign_failed;
	}
	if (sent_op == "touch") {
		if (r == op::result_touched || r == op::result_ok) return foreign_applied;
		if (r == op::result_not_found) return foreign_missing;
		return foreign_failed;
	}
	// every other post-proxy op is sent as a versioned set (_get_op)
	if (r == op::result_stored) return foreign_applied;
	if (r == op::result_not_stored) return foreign_noop;
	return foreign_failed;
}

/**
 *	The outcome counter of an ANSWERED forward: forward_applied, or
 *	forward_{noop,missing,failed}_<sent op>_<answer, lower case>. The sent op
 *	is set, delete or touch (_get_op sends every other post-proxy op as a
 *	versioned set, gat as touch), so the names are a closed set — the
 *	operator's switch gate (Migration/Types.lean forwardTerminal) accepts
 *	exactly that set and holds on any other name; the cutter test
 *	test_foreign_outcome_counters_are_the_gate_set pins the two together.
 */
string queue_proxy_write::foreign_outcome_counter(const string& sent_op, op::result r) {
	const string rname = op::result_cast(r);
	string rkey;
	for (string::const_iterator ci = rname.begin(); ci != rname.end(); ci++) {
		rkey += (*ci == ' ') ? '_' : static_cast<char>(tolower(*ci));
	}
	if (rkey.empty()) {
		rkey = "none";
	}
	switch (classify_foreign_answer(sent_op, r)) {
		case foreign_applied:
			return "forward_applied";
		case foreign_noop:
			return "forward_noop_" + sent_op + "_" + rkey;
		case foreign_missing:
			return "forward_missing_" + sent_op + "_" + rkey;
		case foreign_failed:
		default:
			return "forward_failed_" + sent_op + "_" + rkey;
	}
}

// {{{ public methods
void queue_proxy_write::freeze_forward_kind() {
	if (this->_forward_kind == op::forward_none && !this->_foreign) {
		this->_forward_kind = this->_post_proxy ? op::forward_post : op::forward_pre;
	}
}

bool queue_proxy_write::is_idempotent_op(const string& op_ident) {
	// the same change sent twice leaves the same state: a set (with its
	// version or none), a delete, a touch/gat. add, replace, cas, append,
	// prepend, incr and decr give another result (or another value) a second time.
	return op_ident == "set" || op_ident == "delete" || op_ident == "touch" || op_ident == "gat";
}

int queue_proxy_write::run(shared_connection c) {
	if (this->_foreign && this->_post_proxy) {
		return this->_run_foreign(c);
	}
	if (this->_post_proxy) {
		return this->_run_attempts(c);
	}
	this->_pre_answered = false;
	const int r = this->_run_attempts(c);
	// the outcome of this pre forward is known (answered, skipped before any
	// send, failed): out of proxy_pre_in_flight. Each attempt that was sent and
	// got no answer was recorded when it failed (or is recorded now when it was
	// still open). A skipped item that is routed again is counted again when it
	// is queued again.
	this->settle_pre_in_flight();
	return r;
}

int queue_proxy_write::_run_attempts(shared_connection c) {
#ifdef DEBUG
	if (const connection_tcp* ctp = dynamic_cast<const connection_tcp*>(c.get())) {
		log_debug("proxy request (write) (host=%s, port=%d, op=%s, key=%s, version=%u)", ctp->get_host().c_str(), ctp->get_port(), this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version);
	}
#endif

	// a forward to a replica of this cluster waits out a destination that does
	// not answer (hold_window_ms) instead of dropping at once
	const bool held = this->_post_proxy && queue_proxy_write::hold_window_ms > 0;

	// FAIL FAST (forward-window-steps 38048708017): the destination's
	// connection is down and its last open TIMED OUT moments ago — count this forward
	// as dropped now (the repair path sees it) instead of queueing it behind
	// another bounded connect; a later forward tries to connect again.
	// Not for a held forward: it waits the destination out itself.
	if (connection_tcp* fctp = dynamic_cast<connection_tcp*>(c.get())) {
		if (!held && !fctp->is_available() && fctp->open_failed_within(handler_proxy::proxy_fail_fast_window_ms)) {
			char dest[BUFSIZ];
			snprintf(dest, sizeof(dest), "%s:%d", fctp->get_host().c_str(), fctp->get_port());
			if (!this->_post_proxy) {
				// a client write forwarded TO the master: the client hears the
				// failure (no replica fell behind, nothing to count)
				return -1;
			}
			stats_object->increment_proxy_write_dropped(string(dest));
			if (stats_object->diag_enabled()) {
				stats_object->diag_incr(string("fwd_dropped_fast:") + dest);
			}
			this->log_drop("fail-fast", dest, fctp, "the connection's last open timed out moments ago");
			static AtomicCounter fast_logged(0);
			if (fast_logged.incr() % 100 == 1) {
				log_err("proxy write DROPPED at once (dest=%s, op=%s, key=%s, version=%u): the connection's last open timed out %d ms ago or less — counted; replica diverges until it is repaired (logged 1 in 100)",
						dest, this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version, handler_proxy::proxy_fail_fast_window_ms);
			}
			return -1;
		}
	}

	op_proxy_write* p = this->_get_op(this->_op_ident, c);
	if (p == NULL) {
		return -1;
	}
	p->set_proxy(this->_proxy);
	this->freeze_forward_kind();
	p->set_forward_kind(this->_forward_kind);
	// _entry.repl_tag was set by the ctor, before the item was shared

	if (held) {
		if (!this->_send_held(c, p)) {
			delete p;
			return -1;
		}
	}
	int retry = held ? 1 : queue_proxy_write::max_retry;
	while (!held && retry > 0) {
		if (!this->_post_proxy && this->_cluster != NULL) {
			// Before EACH attempt of a client write on its way to the master:
			// the destination may have stopped being the master of the key's
			// partition while the forward waited (behind a connect that kept
			// failing, behind earlier forwards). Sent now, a node that became a
			// replica of the new master would answer for a write the new master
			// never has (T9, 50575272362). Not yet sent by any attempt: skipped,
			// and the sender routes it again by the map in force. Possibly sent:
			// never skipped (it may be applied already) and never sent again
			// unless the same change repeated is the same state.
			string dest_key;
			if (const connection_tcp* dctp = dynamic_cast<const connection_tcp*>(c.get())) {
				dest_key = this->_cluster->to_node_key(dctp->get_host(), dctp->get_port());
			}
			if (!dest_key.empty() && !this->_cluster->is_forward_target_master(this->_entry, dest_key)) {
				if (!this->_maybe_sent) {
					log_notice("skip a client write queued to %s: it is not the master of the key's partition in the map in force (key=%s)", dest_key.c_str(), this->_entry.key.c_str());
					this->_skipped = true;
					delete p;
					return 0;
				}
				log_warning("a client write sent to %s may have been applied there, and it is not the master of the key's partition now: not sent again, the client hears an error (op=%s, key=%s)", dest_key.c_str(), this->_op_ident.c_str(), this->_entry.key.c_str());
				delete p;
				return -1;
			}
			if (this->_maybe_sent && !queue_proxy_write::is_idempotent_op(this->_op_ident)) {
				log_warning("a client %s sent to %s got no answer: not sent again (it is not idempotent), the client hears an error (key=%s)", this->_op_ident.c_str(), dest_key.c_str(), this->_entry.key.c_str());
				delete p;
				return -1;
			}
		}
		// TEST SEAM (E2E only, never set in production): a pre forward whose key
		// starts with FLARE_TEST_PRE_SEND_HOLD_PREFIX waits here, AFTER the check
		// above found the destination to be the master and BEFORE the first byte is
		// sent, while the file FLARE_TEST_PRE_SEND_HOLD_FILE exists (at most 300 s).
		// The E2E promotes this node meanwhile: the destination, a release that
		// judges a pre by its sender's role in its own map, would then take the late
		// forward for a replica's copy (the T9 hole of a mixed update). The forward
		// is counted in proxy_pre_in_flight the whole time.
		if (!this->_post_proxy) {
			static const char* send_hold_file = getenv("FLARE_TEST_PRE_SEND_HOLD_FILE");
			static const char* send_hold_prefix = getenv("FLARE_TEST_PRE_SEND_HOLD_PREFIX");
			struct stat send_hold_st;
			if (send_hold_file != NULL && send_hold_file[0] != '\0' && send_hold_prefix != NULL && send_hold_prefix[0] != '\0'
					&& this->_entry.key.compare(0, strlen(send_hold_prefix), send_hold_prefix) == 0 && stat(send_hold_file, &send_hold_st) == 0) {
				log_warning("TEST SEAM: a pre forward is held before it is sent (key=%s, file=%s)", this->_entry.key.c_str(), send_hold_file);
				for (int i = 0; i < 6000 && stat(send_hold_file, &send_hold_st) == 0; i++) {
					usleep(50 * 1000);
				}
				log_warning("TEST SEAM: the held pre forward is sent now (key=%s)", this->_entry.key.c_str());
			}
		}
		// pre only: the item of a post is shared by the threads of every replica
		// (cluster::_post_proxy_write), a pre has one destination (one enqueue to
		// the master; a rerouted one is queued again only after it was skipped)
		if (!this->_post_proxy) {
			this->_maybe_sent = true;
		}
		if (this->_post_proxy) {
			if (p->run_client(this->_entry) >= 0) {
				break;
			}
		} else {
			// pre: EVERY attempt is counted. The answer is always read: a client's
			// noreply is not passed on (an older release does not answer a noreply
			// request, so its forward could never be told from one that was lost);
			// the client still gets nothing for it (the sender does not wait).
			const uint32_t client_option = this->_entry.option;
			this->_entry.option &= ~storage::option_noreply;
			this->_pre_send_ms = stats::monotonic_ms();
			this->_pre_attempt_open = true;
			const int rc = p->run_client(this->_entry);
			this->_entry.option = client_option;
			if (rc >= 0) {
				this->_pre_attempt_open = false;
				break;
			}
			// sent (maybe) and no answer: recorded now, though a later attempt of
			// this item may be answered (the first may still reach its destination)
			this->_pre_attempt_open = false;
			string dest;
			pthread_mutex_lock(&this->_mutex_repl_dests);
			dest = this->_pre_dest;
			pthread_mutex_unlock(&this->_mutex_repl_dests);
			if (!dest.empty()) {
				stats_object->pre_unanswered_mark(dest, this->_pre_send_ms);
			}
		}
		if (c->is_available() == false) {
#ifdef DEBUG
			if (const connection_tcp* ctp = dynamic_cast<const connection_tcp*>(c.get())) {
				log_debug("reconnecting (host=%s, port=%d)", ctp->get_host().c_str(), ctp->get_port());
			}
#endif
			c->open();
		}
		retry--;
	}
	if (retry <= 0 && !this->_post_proxy) {
		// A client write forwarded TO its master (pre-proxy) that could not be
		// delivered: the client hears the failure. No replica fell behind, so
		// it is NOT counted as a replica drop (it was before: a refused master
		// connection asked the repair path to rebuild a replica for nothing).
		delete p;
		return -1;
	}
	if (retry <= 0) {
		// GIVING UP on a replica write. Nothing above us looks at this return
		// value (thread::run() ignores it) and the client was already told
		// STORED by the master, so the op is now silently missing on that
		// replica until its next reconstruction. Make it loud and countable —
		// this used to be completely invisible.
		if (const connection_tcp* ctp = dynamic_cast<const connection_tcp*>(c.get())) {
			log_err("proxy write DROPPED after %d retries (dest=%s:%d, op=%s, key=%s, version=%u): replica now diverges until it reconstructs",
					queue_proxy_write::max_retry, ctp->get_host().c_str(), ctp->get_port(),
					this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version);
			// Attribute it: a controller needs to know WHICH replica fell
			// behind so it can resync that one instead of guessing.
			char dest[BUFSIZ];
			snprintf(dest, sizeof(dest), "%s:%d", ctp->get_host().c_str(), ctp->get_port());
			stats_object->increment_proxy_write_dropped(string(dest));
			this->log_drop("retries-exhausted", string(dest), ctp, "after " + boost::lexical_cast<string>(queue_proxy_write::max_retry) + " retries");
		} else {
			this->log_drop("retries-exhausted", "?", NULL, "no tcp connection");
			log_err("proxy write DROPPED after %d retries (op=%s, key=%s, version=%u): replica now diverges until it reconstructs",
					queue_proxy_write::max_retry, this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version);
			stats_object->increment_proxy_write_dropped();
		}
		delete p;
		return -1;
	}

	// this thread's answer, in locals: the item is shared by every replica's
	// thread, so its fields are written once below, under _mutex_result
	const op::result r = p->get_result();
	if (!this->_post_proxy) {
		this->_pre_answered = true;
	}
	string msg;
	if (stats_object->diag_enabled() && this->_post_proxy) {
		if (const connection_tcp* ctp = dynamic_cast<const connection_tcp*>(c.get())) {
			stats_object->diag_incr("fwd_answered:" + ctp->get_host() + ":" + boost::lexical_cast<string>(ctp->get_port())
				+ ":" + boost::lexical_cast<string>(static_cast<int>(r)));
		}
	}
	// DIAGNOSTIC (copy-identity 11, manual run 37899958227: 10 forwarded writes
	// acknowledged by the master never reached a replica, with no drop logged
	// or counted): the replica ANSWERED, but not with a success — its answer
	// was ignored here. Logged (rate-limited) with the destination; no change
	// of behaviour (whether such an answer is a drop is not decided yet).
	// terminal outcome of an answered in-cluster forward, per destination
	// (node key = host:port, the same key as proxy_write_dropped[...])
	if (this->_post_proxy && !this->_foreign) {
		if (const connection_tcp* ctp = dynamic_cast<const connection_tcp*>(c.get())) {
			const string dest = ctp->get_host() + ":" + boost::lexical_cast<string>(ctp->get_port());
			if (r == op::result_not_stored) {
				stats_object->increment_proxy_write_skipped(dest);
			} else if (this->_refused_rebuilding(p, ctp)) {
				stats_object->increment_proxy_write_refused_rebuilding(dest);
			} else if (r != op::result_stored && r != op::result_deleted
					&& r != op::result_touched && r != op::result_ok
					&& r != op::result_not_found) {
				stats_object->increment_proxy_write_failed(dest);
			}
		}
	}
	if (r != op::result_stored && r != op::result_deleted
			&& r != op::result_touched && r != op::result_ok
			&& r != op::result_not_found
			&& !this->_refused_rebuilding(p, dynamic_cast<const connection_tcp*>(c.get()))) {
		static AtomicCounter unexpected_logged(0);
		if (unexpected_logged.incr() % 100 == 1) {
			const connection_tcp* ctp = dynamic_cast<const connection_tcp*>(c.get());
			log_warning("proxy write ANSWERED but not stored by the replica (dest=%s:%d, op=%s, key=%s, version=%u, result=%s) — the replica may now miss this write (logged 1 in 100)",
				ctp ? ctp->get_host().c_str() : "?", ctp ? ctp->get_port() : 0,
				this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version,
				op::result_cast(r).c_str());
		}
	}
	// :(
	log_debug("result: %s:%d", p->get_ident().c_str(), r);
	if ((p->get_ident() == "incr" || p->get_ident() == "decr") && r == op::result_stored) {
		log_debug("available: %d", this->_entry.is_data_available());
		if (this->_entry.is_data_available()) {
			char buf[BUFSIZ];
			memcpy(buf, this->_entry.data.get(), this->_entry.size);
			snprintf(buf+this->_entry.size, sizeof(buf)-this->_entry.size, "%s", line_delimiter);
			msg = buf;
		} else {
			msg = p->get_result_message();
		}
	} else {
		msg = p->get_result_message();
	}
	this->_publish_result(r, msg);
	delete p;

	return 0;
}
// }}}

// {{{ protected methods
int queue_proxy_write::foreign_retry_window_ms = 120 * 1000;

namespace {
uint64_t foreign_now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
}	// anonymous namespace

void queue_proxy_write::set_origin(const string& origin, bool client_waits) {
	this->_origin = origin;
	this->_client_waits = client_waits;
	this->_queued_ms = foreign_now_ms();
}

/**
 *	One notice line for every forward counted as dropped (replica-repair #10:
 *	6 drops after the adopted completion had no identified writer). Never
 *	rate-limited at the start: the first 1000 lines of a process are all
 *	logged, then 1 in 100 (a destination down for a long time drops every
 *	write).
 */
void queue_proxy_write::log_drop(const char* path, const string& dest, const connection_tcp* ctp, const string& detail) {
	static AtomicCounter drop_logged(0);
	const unsigned long n = drop_logged.incr();
	if (n > 1000 && n % 100 != 0) {
		return;
	}
	const string resolved = ctp ? ctp->get_resolved() : string("");
	const char* answered;
	if (this->_entry.option & storage::option_noreply) {
		answered = "never (noreply: the client expects no answer)";
	} else if (this->_client_waits) {
		answered = "no (sync: the client's answer waits for this forward)";
	} else {
		answered = "yes (async: the client was answered when the write was queued)";
	}
	const uint64_t now = foreign_now_ms();
	log_notice("forward DROPPED #%lu path=%s dest=%s resolved=%s op=%s key=%s version=%u origin=[%s] client_answered=%s age_ms=%llu%s%s",
		n, path, dest.c_str(), resolved.empty() ? "?" : resolved.c_str(),
		this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version,
		this->_origin.c_str(), answered,
		(unsigned long long)(this->_queued_ms > 0 && now >= this->_queued_ms ? now - this->_queued_ms : 0),
		detail.empty() ? "" : " ", detail.c_str());
}

bool queue_proxy_write::_owner_stopping() {
	pthread_mutex_lock(&this->_mutex_owner);
	shared_thread o = this->_owner;
	pthread_mutex_unlock(&this->_mutex_owner);
	return o && o->is_shutdown_request() != thread::shutdown_request_none;
}

int queue_proxy_write::hold_window_ms = 0;

namespace {
// Replicas whose last held forward waited out the whole window, by node key.
// Shared by every forwarding thread to that replica (review of cf27570: a
// per-connection mark let each of the proxy-concurrency threads wait out a
// window of its own).
pthread_mutex_t held_given_up_mutex = PTHREAD_MUTEX_INITIALIZER;
set<string> held_given_up;

bool held_is_given_up(const string& dest) {
	pthread_mutex_lock(&held_given_up_mutex);
	const bool r = held_given_up.count(dest) > 0;
	pthread_mutex_unlock(&held_given_up_mutex);
	return r;
}

void held_set_given_up(const string& dest, bool v) {
	pthread_mutex_lock(&held_given_up_mutex);
	if (v) {
		held_given_up.insert(dest);
	} else {
		held_given_up.erase(dest);
	}
	pthread_mutex_unlock(&held_given_up_mutex);
}
}	// anonymous namespace

void queue_proxy_write::clear_held_given_up() {
	pthread_mutex_lock(&held_given_up_mutex);
	held_given_up.clear();
	pthread_mutex_unlock(&held_given_up_mutex);
}

/**
 *	Send one in-cluster forward to a replica, waiting out a destination that
 *	does not answer, or answers SERVER_ERROR, for at most hold_window_ms (L12).
 *
 *	- Each try opens the connection again when it is down, which resolves the
 *	  replica's name again: a replica recreated under the same name is reached
 *	  at its new address once the name resolves to it.
 *	- The window is a hard bound on the whole send: each try's connect (one
 *	  connect, no inner retry), read and write are bounded by the time left
 *	  (review of cf27570: an open's own connect retries or a read timeout ran
 *	  past it). The name lookup itself is not bounded here.
 *	- A failed exchange closes the connection (what is left on it is not
 *	  trusted). SERVER_ERROR (a replica that restarted and has not got its
 *	  role back, "no partition available") is resent like no answer. Sending a
 *	  versioned change again is idempotent: one applied whose reply was lost
 *	  comes back NOT_STORED / NOT_FOUND. Any other answer is final.
 *	- Waits 200 ms, 400 ms ... 2 s between tries (never past the window).
 *	  This thread's later forwards wait behind this one (order kept); they
 *	  are counted in flight, so a graceful stop waits for them too.
 *	- Ends early, counted as dropped: the thread is stopping, or the
 *	  destination is a proxy in the node map now (it holds no copy to keep).
 *	- After a forward waited out the whole window without any answer, or
 *	  with SERVER_ERROR only, the destination is given up for EVERY forwarding
 *	  thread: later forwards try once each (counted at once when it fails)
 *	  until one is delivered (an answer other than SERVER_ERROR).
 *
 *	Returns true when the destination answered (the last answer is
 *	classified by the caller: a SERVER_ERROR at the end of the window counts
 *	as failed); false when the forward is dropped (counted here).
 */
bool queue_proxy_write::_refused_rebuilding(op_proxy_write* p, const connection_tcp* ctp) {
	if (ctp == NULL || this->_cluster == NULL || p->get_result() != op::result_server_error) {
		return false;
	}
	const string m = p->get_result_message();
	const string prefix = op::rebuild_pending_message;
	if (m.compare(0, prefix.size(), prefix) != 0) {
		return false;
	}
	return this->_cluster->get_node(ctp->get_host(), ctp->get_port()).node_state != cluster::state_active;
}

bool queue_proxy_write::_send_held(shared_connection c, op_proxy_write* p) {
	connection_tcp* ctp = dynamic_cast<connection_tcp*>(c.get());
	const string dest = ctp ? ctp->get_host() + ":" + boost::lexical_cast<string>(ctp->get_port()) : "";
	const bool given_up = !dest.empty() && held_is_given_up(dest);
	const uint64_t window = (uint64_t)queue_proxy_write::hold_window_ms;
	const uint64_t started = foreign_now_ms();
	const int saved_connect_ms = ctp ? ctp->get_connect_timeout_ms() : 0;
	const int saved_retry = ctp ? ctp->get_connect_retry_limit() : 0;
	const int saved_read_ms = ctp ? ctp->get_read_timeout() : 0;
	int wait_ms = 200;
	int attempts = 0;
	bool answered = false;
	bool rebuilding = false;
	const char* why = "its hold window ended";
	for (;;) {
		const uint64_t elapsed = foreign_now_ms() - started;
		if (elapsed >= window) {
			break;
		}
		const int left = (int)(window - elapsed);
		if (ctp != NULL) {
			ctp->set_connect_timeout_ms(saved_connect_ms > 0 && saved_connect_ms < left ? saved_connect_ms : left);
			ctp->set_connect_retry_limit(0);
			ctp->set_read_timeout(saved_read_ms > 0 && saved_read_ms < left ? saved_read_ms : left);
			ctp->set_deadline_from_now(left);
			ctp->set_write_deadline_from_now(left);
		}
		if (!c->is_available()) {
			c->open();
		}
		attempts++;
		answered = c->is_available() && p->run_client(this->_entry) >= 0;
		if (ctp != NULL) {
			ctp->clear_deadlines();
		}
		if (answered && p->get_result() != op::result_server_error) {
			break;
		}
		if (answered && this->_refused_rebuilding(p, ctp)) {
			// the replica is being rebuilt: no hold, no given-up (the caller
			// counts it apart from failed)
			rebuilding = true;
			break;
		}
		if (!answered) {
			c->close();
		}
		if (given_up) {
			why = "an earlier forward to it already waited out its hold window";
			break;
		}
		if (this->_owner_stopping()) {
			why = "the forwarding thread is stopping";
			break;
		}
		if (this->_cluster != NULL && ctp != NULL
				&& this->_cluster->get_node(ctp->get_host(), ctp->get_port()).node_role == cluster::role_proxy) {
			why = "the destination is a proxy in the node map now";
			break;
		}
		const uint64_t now_elapsed = foreign_now_ms() - started;
		if (now_elapsed >= window) {
			break;
		}
		const int sleep_ms = (uint64_t)wait_ms < window - now_elapsed ? wait_ms : (int)(window - now_elapsed);
		for (int slept = 0; slept < sleep_ms && !this->_owner_stopping(); slept += 100) {
			usleep((sleep_ms - slept < 100 ? sleep_ms - slept : 100) * 1000);
		}
		wait_ms = wait_ms * 2 > 2000 ? 2000 : wait_ms * 2;
	}
	if (ctp != NULL) {
		ctp->set_connect_timeout_ms(saved_connect_ms);
		ctp->set_connect_retry_limit(saved_retry);
		ctp->set_read_timeout(saved_read_ms);
	}
	const uint64_t took = foreign_now_ms() - started;
	if (attempts > 1 && !dest.empty()) {
		stats_object->note_proxy_write_held(dest, took);
	}

	// SERVER_ERROR is a refusal, not a delivery (review of 09624ee): it never
	// lifts the given-up mark, and a refusal that lasted the whole window
	// gives the replica up like no answer (the caller counts it as failed)
	const bool refused = answered && !rebuilding && p->get_result() == op::result_server_error;
	if (refused) {
		if (!given_up && !dest.empty() && !this->_owner_stopping() && took >= window) {
			held_set_given_up(dest, true);
		}
		static AtomicCounter refused_logged(0);
		if (refused_logged.incr() % 100 == 1) {
			log_err("proxy write REFUSED by the replica after %d attempts in %llu ms (dest=%s, op=%s, key=%s, version=%u): %s — counted as failed (logged 1 in 100)",
				attempts, (unsigned long long)took, dest.c_str(),
				this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version,
				given_up ? "the replica was already given up" : "SERVER_ERROR through its hold window");
		}
		return true;
	}
	if (rebuilding) {
		// not a delivery, not a failure: leaves the given-up mark as it was
		return true;
	}
	if (answered) {
		if (given_up) {
			held_set_given_up(dest, false);
			log_notice("replica %s answers again — forwards to it wait out their hold window again", dest.c_str());
		}
		if (attempts > 1) {
			static AtomicCounter held_logged(0);
			if (held_logged.incr() % 100 == 1) {
				log_notice("proxy write answered after %d attempts in %llu ms (dest=%s, op=%s, key=%s, version=%u, result=%s) (logged 1 in 100)",
					attempts, (unsigned long long)took, dest.c_str(),
					this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version,
					op::result_cast(p->get_result()).c_str());
			}
		}
		return true;
	}

	if (dest.empty()) {
		stats_object->increment_proxy_write_dropped();
	} else {
		stats_object->increment_proxy_write_dropped(dest);
	}
	if (!given_up && !dest.empty() && !this->_owner_stopping() && took >= window) {
		held_set_given_up(dest, true);
	}
	this->log_drop("hold-window-ended", dest, ctp,
		"attempts=" + boost::lexical_cast<string>(attempts) + " took_ms=" + boost::lexical_cast<string>((unsigned long long)took) + " why=" + why);
	static AtomicCounter dropped_logged(0);
	if (dropped_logged.incr() % 100 == 1) {
		log_err("proxy write DROPPED after %d attempts in %llu ms (dest=%s, op=%s, key=%s, version=%u): %s — counted; replica now diverges until it reconstructs (logged 1 in 100)",
			attempts, (unsigned long long)took, dest.c_str(),
			this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version, why);
	}
	return false;
}

/**
 *	One forward to ANOTHER cluster (cluster_replication), until the
 *	destination answers or the retry window ends.
 *
 *	- The destination answers: classify_foreign_answer decides whether the
 *	  change is there; a failed answer is counted as dropped.
 *	- No answer (connect refused or timed out, name not resolvable, the
 *	  connection broke, the reply did not parse): reconnect and send again
 *	  — a forward applied whose reply was lost comes back NOT_STORED /
 *	  NOT_FOUND, a noop — waiting 1, 2, 4 ... 10 s in between, for
 *	  foreign_retry_window_ms in all; then dropped and counted, and the
 *	  connection is marked given up: later forwards make ONE attempt each
 *	  (counted at once when it fails) until one is delivered, so a dead
 *	  destination does not hold every write for the whole window.
 *	- The thread is asked to stop: the wait ends; the forward is counted.
 */
int queue_proxy_write::_run_foreign(shared_connection c) {
	connection_tcp* ctp = dynamic_cast<connection_tcp*>(c.get());
	char dest[BUFSIZ];
	snprintf(dest, sizeof(dest), "%s:%d", ctp ? ctp->get_host().c_str() : "?", ctp ? ctp->get_port() : 0);

	op_proxy_write* p = this->_get_op(this->_op_ident, c);
	if (p == NULL) {
		stats_object->increment_proxy_write_dropped(string(dest));
		stats_object->crepl_incr("forward_dropped_unknown_op");
		this->log_drop("foreign-unknown-op", string(dest), ctp);
		return -1;
	}
	p->set_proxy(this->_proxy);

	const bool given_up = ctp != NULL && ctp->sender_given_up();
	const uint64_t started = foreign_now_ms();
	int wait_ms = 1000;
	bool answered = false;
	int attempts = 0;
	for (;;) {
		if (!c->is_available()) {
			c->open();
		}
		attempts++;
		if (c->is_available() && p->run_client(this->_entry) >= 0) {
			answered = true;
			// SERVER_ERROR is the destination's TRANSIENT refusal — a node that
			// restarted and has not got its role back answers it (E2E
			// cluster-replication-faults restart test on 50f65f1: 21 changes
			// answered SERVER_ERROR, none stored, none counted). Resending a
			// versioned change is idempotent, so it is retried like no answer,
			// within the same window; anything else the destination says is
			// final.
			if (p->get_result() != op::result_server_error) {
				break;
			}
		} else {
			answered = false;
			// whatever is left on a failed exchange is not trusted: resync
			c->close();
		}
		if (given_up || this->_owner_stopping()
				|| foreign_now_ms() - started >= (uint64_t)foreign_retry_window_ms) {
			break;
		}
		if (answered) {
			stats_object->crepl_incr("forward_server_error_retried");
		}
		for (int slept = 0; slept < wait_ms && !this->_owner_stopping(); slept += 100) {
			usleep(100 * 1000);
		}
		wait_ms = wait_ms * 2 > 10000 ? 10000 : wait_ms * 2;
	}

	if (!answered) {
		delete p;
		stats_object->increment_proxy_write_dropped(string(dest));
		this->log_drop("foreign-retries-exhausted", string(dest), ctp,
			"attempts=" + boost::lexical_cast<string>(attempts) + " given_up=" + (given_up ? "1" : "0"));
		if (given_up) {
			stats_object->crepl_incr("forward_dropped_down");
			static AtomicCounter down_logged(0);
			if (down_logged.incr() % 100 == 1) {
				log_err("cluster replication write DROPPED (dest=%s, op=%s, key=%s, version=%u): the destination is still unreachable after an earlier forward waited out its retry window — counted; the destination diverges until it is repaired (logged 1 in 100)",
					dest, this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version);
			}
		} else {
			stats_object->crepl_incr(this->_owner_stopping() ? "forward_dropped_stopping" : "forward_dropped_retries");
			if (ctp != NULL && !this->_owner_stopping()) {
				ctp->set_sender_given_up(true);
			}
			log_err("cluster replication write DROPPED after %d attempts in %llu ms (dest=%s, op=%s, key=%s, version=%u) — counted; later forwards to this destination try once each until one is delivered; the destination diverges until it is repaired",
				attempts, (unsigned long long)(foreign_now_ms() - started), dest, this->_op_ident.c_str(), this->_entry.key.c_str(), this->_entry.version);
		}
		return -1;
	}

	if (p->get_result() == op::result_server_error) {
		// refused for the whole window (or once, when already given up):
		// later forwards try once each, as for a destination that is down
		if (ctp != NULL && !given_up && !this->_owner_stopping()) {
			ctp->set_sender_given_up(true);
		}
	} else if (given_up && ctp != NULL) {
		ctp->set_sender_given_up(false);
		log_notice("cluster replication destination %s answers again — forwards wait out their retry window again", dest);
	}
	if (attempts > 1) {
		stats_object->crepl_incr("forward_retried");
	}
	const op::result answered_result = p->get_result();
	this->_publish_result(answered_result, p->get_result_message());

	// The destination ANSWERED. Whether that answer put the change there
	// depends on the op (classify_foreign_answer). A failed answer is a drop
	// like an exhausted retry — counted under the destination, where the
	// operator and the runbook look — and was only a rate-limited warning
	// before (audit 2026-10-11).
	const string sent = p->get_ident();
	const string rname = op::result_cast(answered_result);
	const string counter = foreign_outcome_counter(sent, answered_result);
	switch (classify_foreign_answer(sent, answered_result)) {
		case foreign_applied:
			stats_object->crepl_incr(counter);
			break;
		case foreign_noop:
			stats_object->crepl_incr(counter);
			break;
		case foreign_missing: {
			stats_object->crepl_incr(counter);
			static AtomicCounter missing_logged(0);
			if (missing_logged.incr() % 100 == 1) {
				log_warning("cluster replication: the destination has no key this source holds alive (dest=%s, op=%s, key=%s, version=%u, result=%s) — an earlier drop, an expiry or a newer delete there; the destination may diverge (logged 1 in 100)",
					dest, sent.c_str(), this->_entry.key.c_str(), this->_entry.version, rname.c_str());
			}
			break;
		}
		case foreign_failed:
		default: {
			this->_success = false;
			stats_object->crepl_incr(counter);
			stats_object->increment_proxy_write_dropped(string(dest));
			this->log_drop("foreign-not-stored", string(dest), ctp, "result=" + rname);
			static AtomicCounter failed_logged(0);
			if (failed_logged.incr() % 100 == 1) {
				log_err("cluster replication write NOT STORED by the destination (dest=%s, op=%s, key=%s, version=%u, result=%s %s) — counted as dropped; the destination diverges until it is repaired (logged 1 in 100)",
					dest, sent.c_str(), this->_entry.key.c_str(), this->_entry.version, rname.c_str(), this->_result_message.c_str());
			}
			break;
		}
	}
	delete p;
	return this->_success ? 0 : -1;
}

op_proxy_write* queue_proxy_write::_get_op(string op_ident, shared_connection c) {
	if (op_ident == "set") {
		return new op_set(c, this->_cluster, this->_storage);
	} else if (op_ident == "add") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			return new op_add(c, this->_cluster, this->_storage);
		}
	} else if (op_ident == "replace") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			return new op_replace(c, this->_cluster, this->_storage);
		}
	} else if (op_ident == "cas") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			return new op_cas(c, this->_cluster, this->_storage);
		}
	} else if (op_ident == "append") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			return new op_append(c, this->_cluster, this->_storage);
		}
	} else if (op_ident == "prepend") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			return new op_prepend(c, this->_cluster, this->_storage);
		}
	} else if (op_ident == "incr") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			op_incr* p = new op_incr(c, this->_cluster, this->_storage);
			p->set_value(this->_generic_value);
			return p;
		}
	} else if (op_ident == "decr") {
		if (this->is_post_proxy()) {
			return new op_set(c, this->_cluster, this->_storage);
		} else {
			op_incr* p = new op_decr(c, this->_cluster, this->_storage);
			p->set_value(this->_generic_value);
			return p;
		}
	} else if (op_ident == "delete") {
		return new op_delete(c, this->_cluster, this->_storage);
	} else if (op_ident == "touch") {
		return new op_touch(c, this->_cluster, this->_storage);
	} else if (op_ident == "gat") {
		if (this->is_post_proxy()) {
			return new op_touch(c, this->_cluster, this->_storage);
		} else {
			return new op_gat(c, this->_cluster, this->_storage);
		}
	}
	log_warning("unknown op (ident=%s)", op_ident.c_str());

	return NULL;
}
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
