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
 *	connection.h
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#ifndef CONNECTION_H
#define CONNECTION_H

#include <stdint.h>
#include <string>

#include <boost/shared_ptr.hpp>

using std::string;

namespace gree {
namespace flare {

typedef class connection connection;
typedef boost::shared_ptr<connection> shared_connection;

/**
 *	network connection class
 */
class connection {
public:
	connection() { }
	virtual ~connection() { }

	virtual int open() = 0;
	virtual int close() = 0;
	virtual bool is_available() const = 0;

	virtual int read(char** p, int expect_len, bool readline, bool& actual) = 0;
	virtual int readline(char** p) = 0;
	virtual int readsize(int expect_len, char** p) = 0;
	virtual int push_back(const char* p, int bufsiz) = 0;
	virtual int write(const char *p, int bufsiz, bool buffered = false) = 0;
	virtual int writeline(const char* p) = 0;

	// Client request window (flared, accepted connections). begin_request()
	// starts tracking a new request: the first byte received for it stamps
	// request_arrival_ms() (monotonic msec, 0 = none yet; the wait for that
	// first byte is the idle wait between requests and is not bounded) and,
	// with window_ms > 0, arms a total read deadline of arrival + window_ms
	// that every later read of the request obeys. release_request_deadline()
	// drops that deadline once the request is parsed / answered.
	// request_deadline_expired(): the last read failed because it ran out.
	// Defaults: no tracking (connections that are not accepted clients).
	virtual void begin_request(int window_ms) { }
	virtual uint64_t request_arrival_ms() const { return 0; }
	virtual void release_request_deadline() { }
	virtual bool request_deadline_expired() const { return false; }
	// W of the request being tracked (0 = none). W is strict: the client sees
	// the reply or the end of the connection within W of its first byte. So W
	// holds a reserve R (reply_reserve_ms) for the terminal error: the read /
	// processing deadline of a request is arrival + W - R, and the terminal
	// reply is written with set_reply_deadline(arrival + W): never beyond it,
	// and a write that does not finish by then resets the connection whatever
	// is left unsent. If W <= R there is no reserve (reply_reserve_for = 0):
	// the deadline is arrival + W and the reset at arrival + W is the only end.
	// EVERY reply of a tracked request (W > 0), not only the terminal error,
	// ends by arrival + W: a reply not fully written by then, however much
	// progress it made, resets the connection and nothing more of it is
	// written (so a partial get value is never followed by END).
	// clear_reply_deadline() when the reply is out.
	static const int reply_reserve_ms = 50;
	static int reply_reserve_for(int window_ms) { return window_ms > reply_reserve_ms ? reply_reserve_ms : 0; }
	virtual int request_window_ms() const { return 0; }
	virtual int set_reply_deadline(uint64_t until_ms) { return 0; }
	virtual void clear_reply_deadline() { }
};

}	// namespace flare
}	// namespace gree

#endif // CONNECTION_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
