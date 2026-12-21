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
 *	op.h
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#ifndef	OP_H
#define	OP_H

#include "config.h"
#include "singleton.h"
#include "logger.h"
#include "util.h"
#include "connection.h"
#include "thread.h"
#include "storage.h"
#include "binary_header.h"

using namespace std;

namespace gree {
namespace flare {

// Forward declaration
class binary_response_header;

/**
 *	opcode base class
 */
class op {
public:
	enum									result {
		result_error					= -3,
		result_client_error		= -2,
		result_server_error		= -1,

		result_none						= 0,
		result_ok,
		result_end,

		// followings are compatible w/ storage::result
		result_stored					= 16,
		result_not_stored,
		result_exists,
		result_not_found,
		result_deleted,
		result_found,
		result_touched,
	};

	enum protocol {
		text,
		binary,
	};

	// Reply text of a replica whose copy holds another history and is being
	// rebuilt (storage::identified_refused_history). The master matches the
	// PREFIX of the reply (queue_proxy_write::refused_rebuilding).
	static const char* const				rebuild_pending_message;

protected:
	shared_connection						_connection;
	protocol										_protocol;
	shared_thread								_thread;
	bool												_thread_available;
	const string								_ident;
	const binary_header::opcode	_opcode;
	const bool									_quiet;
	vector<string>							_proxy;
	bool												_proxy_request;
	// what the sender says this forward is (the mark on the wire, see
	// op::set_proxy); forward_none for a sender that does not mark (rc81)
	int													_forward_kind;
	bool												_shutdown_request;
	result											_result;
	string											_result_message;
	// monotonic msec at which this request reached this node: stamped when the
	// op is built, i.e. as soon as its command line / header was read and before
	// its body is read, before it waits to be dispatched and before any cluster
	// wait. The one clock every client-request deadline (W) counts from.
	uint64_t										_arrival_ms;

public:
	static uint64_t monotonic_now_ms();
	uint64_t arrival_ms() const { return this->_arrival_ms; };
	// a test can place the arrival in the past (a slow body, a dispatch delay)
	void set_arrival_ms(uint64_t ms) { this->_arrival_ms = ms; };

	op(shared_connection c, string ident, binary_header::opcode opcode = binary_header::opcode_noop);
	virtual ~op();

	virtual int run_server();
	virtual int run_client();

	void set_protocol(op::protocol protocol) { _protocol = protocol; }
	int set_thread(shared_thread t) { this->_thread = t; this->_thread_available = true; return 0; };
	vector<string> get_proxy() { return this->_proxy; };
	// The kind of a node-to-node forward, marked on the wire as a first token
	// of the proxy list, "~pre@<sender>" or "~post@<sender>". pre: a client
	// write a replica passes on to the master it knows. post: a master's
	// change sent on to a replica. The mark names its sender and counts only
	// when the sender is the last node of the list: a node that does not know
	// marks (rc81) copies the list on and adds itself, and the copied mark no
	// longer describes its own forward. A list without a valid mark is
	// forward_none. The token starts with '~', which no node key does, so an
	// older parser reads it as one more node it has no map entry for (rc81
	// op_parser_text.cc, cluster.cc _is_local_proxy_request: any one known node
	// is enough; _is_partition_master_sender reads the last node only).
	enum {
		forward_none = 0,
		forward_pre,
		forward_post,
	};
	int get_forward_kind() { return this->_forward_kind; };
	void set_forward_kind(int kind) { this->_forward_kind = kind; };
	int set_proxy(string proxy);
	int set_proxy(vector<string> proxy) { this->_proxy = proxy; return 0; };
	inline string get_ident() { return this->_ident; };
	shared_connection get_connection() { return this->_connection; };
	int is_proxy_request() { return this->_proxy_request; };
	bool is_shutdown_request() { return this->_shutdown_request; };
	result get_result() { return this->_result; };
	string get_result_message() { return this->_result_message; };

	static inline int result_cast(string s, result& r) {
		if (s == "") {
			r = result_none;
		} else if (s == "OK") {
			r = result_ok;
		} else if (s == "END") {
			r = result_end;
		} else if (s == "STORED") {
			r = result_stored;
		} else if (s == "NOT_STORED") {
			r = result_not_stored;
		} else if (s == "EXISTS") {
			r = result_exists;
		} else if (s == "NOT_FOUND") {
			r = result_not_found;
		} else if (s == "DELETED") {
			r = result_deleted;
		} else if (s == "FOUND") {
			r = result_found;
		} else if (s == "TOUCHED") {
			r = result_touched;
		} else if (s == "ERROR") {
			r = result_error;
		} else if (s == "CLIENT_ERROR") {
			r = result_client_error;
		} else if (s == "SERVER_ERROR") {
			r = result_server_error;
		} else {
			return -1;
		}
		return 0;
	};

	static inline string result_cast(result r) {
		switch (r) {
		case result_none:
			return "";
		case result_ok:
			return "OK";
		case result_end:
			return "END";
		case result_stored:
			return "STORED";
		case result_not_stored:
			return "NOT_STORED";
		case result_exists:
			return "EXISTS";
		case result_not_found:
			return "NOT_FOUND";
		case result_deleted:
			return "DELETED";
		case result_found:
			return "FOUND";
		case result_touched:
			return "TOUCHED";
		case result_error:
			return "ERROR";
		case result_client_error:
			return "CLIENT_ERROR";
		case result_server_error:
			return "SERVER_ERROR";
		}
		return "";
	};

protected:
	// Parse parameters
	virtual int _parse_text_server_parameters();
	int _parse_binary_server_parameters();
	// a binary request whose body is not to be read (it is refused and the
	// connection is closed instead): see op_set
	virtual bool _refuse_binary_body(const binary_request_header& header);
	virtual int _parse_binary_request(const binary_request_header&, const char* body);

	// Run op core
	virtual int _run_server();
	virtual int _run_client();

	// Communicate within cluster
	virtual int _parse_text_client_parameters();
	virtual int _parse_binary_client_parameters();
	virtual int _parse_text_response(const char* p, result& r, string& r_message);
	int _send_request(const char* request);
	string _get_proxy_ident();

	// Send reply back to sender
	inline int _send_result(result r, const char* message = NULL);
	// The terminal reply of a request that ran into its deadline (W = the
	// connection's request window; 0 = off, then a plain _send_result): written
	// with the time left until arrival + W and never beyond it (the deadline
	// of the request ended at arrival + W - R, connection::reply_reserve_ms, so
	// the error fits); if it cannot finish by arrival + W the connection is
	// reset, so the client observes the error or the end of the connection
	// within W and never an open silence.
	int _send_terminal_result(result r, const char* message = NULL);
	virtual int _send_text_result(result r, const char* message = NULL);
	virtual int _send_binary_result(result r, const char* message = NULL);
	int _send_binary_response(const binary_response_header& header, const char* body, bool buffer = false);

private:
	inline int _parse_server_parameters();
	inline int _parse_client_parameters();
};

int op::_parse_server_parameters() {
	return _protocol == text
		? _parse_text_server_parameters()
		: _parse_binary_server_parameters();
}

int op::_parse_client_parameters() {
	return _protocol == text
		? _parse_text_client_parameters()
		: _parse_binary_client_parameters();
}

int op::_send_result(result r, const char* message) {
	return _protocol == text
		? _send_text_result(r, message)
		: _send_binary_result(r, message);
}

}	// namespace flare
}	// namespace gree

#endif	// OP_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
