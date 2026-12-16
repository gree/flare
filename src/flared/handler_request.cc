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
 *	handler_request.cc
 *	
 *	implementation of gree::flare::handler_request
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *	
 *	$Id$
 */
#include "handler_request.h"

#include "op_parser_binary_node.h"
#include "op_parser_text_node.h"
#include "op_proxy_read.h"
#include "op_proxy_write.h"

namespace gree {
namespace flare {

// {{{ ctor/dtor
/**
 *	ctor for handler_request
 */
int handler_request::_stop_after_request = 0;
int handler_request::_request_window_ms = 0;

handler_request::handler_request(shared_thread t, shared_connection_tcp c):
		thread_handler(t),
		_connection(c) {
}

/**
 *	dtor for handler_request
 */
handler_request::~handler_request() {
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
/**
 *	run thread proc
 */
int handler_request::run() {
	this->_thread->set_peer(this->_connection->get_host(), this->_connection->get_port());

	for (;;) {
		this->_thread->set_state("wait");
		this->_thread->set_op("");

		// W (0 = off) counts from the FIRST BYTE of the request: the wait for
		// that byte (idle, on a connection kept open) is not bounded, every
		// read after it is (connection::begin_request).
		this->_connection->begin_request(handler_request::get_request_window_ms());
		op* p = op_parser::parse_server<op_parser_binary_node, op_parser_text_node>(this->_connection);
		if (p == NULL) {
			this->_thread->set_state("shutdown");
			if (this->_connection->request_deadline_expired()) {
				// The command line itself did not arrive within W of its first
				// byte (spec 14b): answer the error of 14c, apply nothing and
				// close. The reply is bounded by arrival + W like any terminal
				// reply (op::_send_terminal_result); before this the connection
				// was closed with no answer (full matrix fix, read-timeout-reload).
				log_warning("request line not received completely within its deadline -> SERVER_ERROR and closing the connection; nothing applied", 0);
				const uint64_t arrival = this->_connection->request_arrival_ms();
				const int window = this->_connection->request_window_ms();
				if (arrival > 0 && window > 0) {
					this->_connection->set_reply_deadline(arrival + (uint64_t)window);
				}
				this->_connection->writeline("SERVER_ERROR request timeout");
				this->_connection->clear_reply_deadline();
				break;
			}
			if (this->_thread->is_shutdown_request()) {
				log_info("thread shutdown request -> breaking loop", 0);
			} else {
				log_info("something is going wrong while parsing request -> breaking loop", 0);
			}
			break;
		}

		p->set_thread(this->_thread);
		if (dynamic_cast<op_proxy_read*>(p) == NULL && dynamic_cast<op_proxy_write*>(p) == NULL) {
			// admin / replication / streaming ops are not client requests:
			// their later reads are not bounded by W
			this->_connection->release_request_deadline();
		}
		this->_thread->set_state("accept");
		this->_thread->set_op(p->get_ident());

		if (dynamic_cast<op_proxy_read*>(p) != NULL || dynamic_cast<op_proxy_write*>(p) != NULL) {
			stats_object->increment_client_requests();
		}
		stats_object->request_begin();
		p->run_server();
		stats_object->request_end();
		this->_connection->release_request_deadline();

		if (p->is_shutdown_request()) {
			this->_thread->set_state("shutdown");
			log_info("session shutdown request -> breaking loop", 0);
			delete p;
			break;
		}

		delete p;

		if (handler_request::is_stop_after_request()) {
			this->_thread->set_state("shutdown");
			log_info("graceful stop -> closing the client connection after its request", 0);
			break;
		}
		if (this->_thread->is_shutdown_request()) {
			this->_thread->set_state("shutdown");
			log_info("thread shutdown request -> breaking loop", 0);
			break;
		}
	}

	return 0;
}
// }}}

// {{{ protected methods
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
