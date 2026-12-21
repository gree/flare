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
 *	handler_proxy.cc
 *
 *	implementation of gree::flare::handler_proxy
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include "app.h"
#include <boost/lexical_cast.hpp>
#include "handler_proxy.h"
#include "connection_tcp.h"
#include "queue_proxy_read.h"
#include "queue_proxy_write.h"

namespace gree {
namespace flare {

// {{{ global functions
// }}}

int handler_proxy::proxy_idle_close_sec = 30;

namespace {
uint64_t proxy_monotonic_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
}	// anonymous namespace

// {{{ ctor/dtor
/**
 *	ctor for handler_proxy
 */
handler_proxy::handler_proxy(shared_thread t, cluster* cl, string node_server_name, int node_server_port):
		thread_handler(t),
		_cluster(cl),
		_node_server_name(node_server_name),
		_node_server_port(node_server_port),
		_noreply_count(0),
		_skip_proxy(false),
		_idle_closed(false),
		_last_used_ms(0) {
}

/**
 *	dtor for handler_proxy
 */
handler_proxy::~handler_proxy() {
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
int handler_proxy::run() {
	this->_thread->set_peer(this->_node_server_name, this->_node_server_port);
	this->_thread->set_state("connect");

	connection_tcp* ctp = new connection_tcp(this->_node_server_name, this->_node_server_port);
	// The live write path: a destination that does not answer SYNs (a
	// replaced pod's old address, forward-window-steps 38048708017) blocked
	// a blocking connect ~130 s per attempt x 8 retries, and every forward
	// to it queued behind — not sent, not answered, not counted as dropped.
	// Bounded like the other replication connections; the host is resolved
	// again on every open.
	ctp->set_connect_timeout_ms(proxy_connect_timeout_ms);
	ctp->set_connect_retry_limit(proxy_connect_retry_limit);
	shared_connection c(ctp);
	this->_connection = c;
	this->_last_used_ms = proxy_monotonic_ms();
	if (c->open() < 0) {
		log_err("failed to connect to node server [name=%s, port=%d]", this->_node_server_name.c_str(), this->_node_server_port);
	}

	for (;;) {
		this->_thread->set_state("wait");
		this->_thread->set_op("");

		if (this->_thread->is_shutdown_request()) {
			log_info("thread shutdown request -> breaking loop", 0); 
			this->_thread->set_state("shutdown");
			break;
		}

		// dequeue, waiting at most proxy_idle_close_sec: a forwarding
		// connection not used for that long is closed from this side, also
		// while the requests that arrive are all skipped (destination proxy)
		shared_thread_queue q;
		const int dq = this->_thread->dequeue(q, proxy_idle_close_sec > 0 ? proxy_idle_close_sec : 0);
		if (proxy_idle_close_sec > 0 && this->_connection->is_available()
				&& proxy_monotonic_ms() - this->_last_used_ms >= (uint64_t)proxy_idle_close_sec * 1000) {
			log_info("forwarding connection not used for %d s -> closing it from this side [name=%s, port=%d]",
					proxy_idle_close_sec, this->_node_server_name.c_str(), this->_node_server_port);
			this->_connection->close();
			this->_noreply_count = 0;
			this->_idle_closed = true;
		}
		if (dq > 0) {
			// timed out: nothing to forward
			continue;
		}
		if (dq < 0) {
			// FIXME: check if we can safely ignore this...
			log_info("dequeued but no queue is available (something is inconsistent?)", 0);
			continue;
		}
		if (this->_thread->is_shutdown_request()) {
			log_info("thread shutdown request -> breaking loop", 0); 
			this->_thread->set_state("shutdown");
			break;
		}

		cluster::node n = this->_cluster->get_node(this->_node_server_name, this->_node_server_port);
		if (n.node_role == cluster::role_proxy) {
			if (!this->_skip_proxy) {
				log_warning("skip to proxy because the destination node is proxy [name=%s, port=%d]",
						this->_node_server_name.c_str(), this->_node_server_port);
				this->_skip_proxy = true;
			}
			string key = "";
			if (q->get_ident() == "proxy_read") {
				shared_queue_proxy_read r = boost::dynamic_pointer_cast<queue_proxy_read, thread_queue>(q);
				if (r) {
					key = r->get_entry().key;
				}
			} else if (q->get_ident() == "proxy_write") {
				shared_queue_proxy_write r = boost::dynamic_pointer_cast<queue_proxy_write, thread_queue>(q);
				if (r) {
					key = r->get_entry().key;
					// a forward to a replica that is not delivered because the
					// destination became a proxy: a write the client was told
					// STORED that this copy will not get — counted as a drop so
					// the repair path takes it (it was only a notice before)
					if (r->is_post_proxy()) {
						const string dest_key = this->_node_server_name + ":" + boost::lexical_cast<string>(this->_node_server_port);
						stats_object->increment_proxy_write_dropped(dest_key);
						r->log_drop("dest-became-proxy", dest_key, dynamic_cast<const connection_tcp*>(this->_connection.get()), "the destination is a proxy in the node map");
					} else if (r->get_entry().option & storage::option_noreply) {
						// a noreply client write on its way to the master: its
						// sender is not waiting for it, so it is routed again
						// from here (review of 93f5cc3)
						this->_cluster->reroute_skipped_noreply_write(r);
					} else {
						// a client write on its way to the master: never sent,
						// so the sender (waiting for it) routes it again by the
						// map in force (cluster::pre_proxy_write)
						r->set_skipped(true);
					}
				}
			}
			log_notice("skipped proxy request is [ident=%s, key=%s]", q->get_ident().c_str(), key.c_str());
			if (stats_object->diag_enabled()) {
				stats_object->diag_incr("fwd_skipped_as_proxy:" + this->_node_server_name + ":" + boost::lexical_cast<string>(this->_node_server_port));
			}
		} else {
			if (this->_idle_closed) {
				// open again here rather than letting the request fail its
				// first send on a closed socket; a failed open is handled by the
				// queue as before (fail-fast drop, held wait, retries)
				this->_idle_closed = false;
				if (!this->_connection->is_available() && this->_connection->open() < 0) {
					log_err("failed to reconnect to node server [name=%s, port=%d]", this->_node_server_name.c_str(), this->_node_server_port);
				}
			}
			this->_process_queue(q);
			this->_last_used_ms = proxy_monotonic_ms();
			// a client write the forwarding found, before an attempt, no longer
			// addressed to the master of its partition (queue_proxy_write::run):
			// never sent. A noreply one has no sender waiting: routed again from here
			if (q->get_ident() == "proxy_write") {
				shared_queue_proxy_write sk = boost::dynamic_pointer_cast<queue_proxy_write, thread_queue>(q);
				if (sk && sk->is_skipped() && !sk->is_post_proxy() && (sk->get_entry().option & storage::option_noreply)) {
					this->_cluster->reroute_skipped_noreply_write(sk);
				}
			}
			if (this->_skip_proxy) {
				log_notice("node [name=%s, port=%d] is rollback to active, stopped to skip to proxy",
						this->_node_server_name.c_str(), this->_node_server_port);
				this->_skip_proxy = false;
			}
		}

		// failover if we need

		// this replica is done with the forward (the item is shared by every
		// replica's thread): release its in-flight count now
		if (q->get_ident() == "proxy_write") {
			shared_queue_proxy_write w = boost::dynamic_pointer_cast<queue_proxy_write, thread_queue>(q);
			if (w) {
				w->release_repl_in_flight(this->_node_server_name + ":" + boost::lexical_cast<string>(this->_node_server_port));
			}
		}
		q->sync_unref();
	}

	return 0;
}
// }}}

// {{{ protected methods
int handler_proxy::_process_queue(shared_thread_queue q) {
	log_debug("queue: %s", q->get_ident().c_str());
	this->_thread->set_state("execute");
	this->_thread->set_op(q->get_ident());

	if (q->get_ident() == "proxy_read") {
		shared_queue_proxy_read r = boost::dynamic_pointer_cast<queue_proxy_read, thread_queue>(q);
		return r->run(this->_connection);
	} else if (q->get_ident() == "proxy_write") {
		shared_queue_proxy_write r = boost::dynamic_pointer_cast<queue_proxy_write, thread_queue>(q);
		// a held forward (queue_proxy_write::hold_window_ms) stops waiting when
		// this thread is asked to stop
		r->set_owner(this->_thread);
		int noreply_window_limit = this->_cluster->get_noreply_window_limit();
		if (!r->is_post_proxy() || (r->get_entry().option & storage::option_noreply) || noreply_window_limit <= 0) {
			return r->run(this->_connection);
		} else {
			if (this->_noreply_count < noreply_window_limit) {
				this->_noreply_count++;
				storage::entry& entry = r->get_entry();
				uint32_t option = entry.option;
				entry.option = option | storage::option_noreply;
				r->run(this->_connection);
			} else {
				this->_noreply_count = 0;
				if (r->run(this->_connection) < 0) {
					log_err("failed to send '%s' command to %s:%d after noreply requests.",
									r->get_op_ident().c_str(), this->_node_server_name.c_str(), this->_node_server_port);
					return -1;
				}
			}
		}
	} else {
		log_warning("unknown queue [ident=%s] -> skip processing", q->get_ident().c_str());
		return -1;
	}

	return 0;
}
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
