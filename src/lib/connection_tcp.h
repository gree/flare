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
 *	connection_tcp.h
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#ifndef CONNECTION_TCP_H
#define CONNECTION_TCP_H

#include "connection.h"
#include "logger.h"
#include "util.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <utility>
#include <vector>

namespace gree {
namespace flare {

typedef class connection_tcp connection_tcp;
typedef boost::shared_ptr<connection_tcp> shared_connection_tcp;

// orders shutdown_both() and peek_closed() (any thread) against the release of
// the descriptor number by the owning thread; a leaf lock, never held over
// blocking I/O or close()
class connection_tcp_sock_mutex {
public:
	connection_tcp_sock_mutex() { pthread_mutex_init(&this->_mu, NULL); };
	~connection_tcp_sock_mutex() { pthread_mutex_destroy(&this->_mu); };
	void lock() { pthread_mutex_lock(&this->_mu); };
	void unlock() { pthread_mutex_unlock(&this->_mu); };
private:
	pthread_mutex_t		_mu;
	connection_tcp_sock_mutex(const connection_tcp_sock_mutex&);
	connection_tcp_sock_mutex& operator=(const connection_tcp_sock_mutex&);
};

/**
 *	network connection class
 */
class connection_tcp : public connection {
protected:
	sa_family_t					_addr_family;
	struct sockaddr_in	_addr_inet;
	struct sockaddr_un	_addr_unix;
	string							_host;
	int									_port;
	string							_path;
	int									_sock;
	connection_tcp_sock_mutex		_sock_mu;
	int									_read_timeout;
	int									_errno;
	char*								_read_buf;
	char*								_read_buf_p;
	int									_read_buf_len;
	char*								_write_buf;
	int									_write_buf_len;
	int									_write_buf_chunk_size;
	int									_connect_retry_limit;
	int									_connect_retry_wait;	// usec
	// Opt-in connect deadline (msec; 0 = blocking connect as before). A peer
	// that vanished without a RST otherwise blocks connect() for the
	// kernel's SYN timeout on every retry (~15 min for 8 retries, CI
	// 37407630865: a reconstruction could not re-select its source).
	int									_connect_timeout_ms;
	// Opt-in TOTAL deadline for this connection's reads (monotonic msec,
	// 0 = none). The per-read timeout bounds a silent peer; this bounds a
	// peer that trickles bytes, for short requests such as an identity probe.
	uint64_t						_deadline_ms;
	// Client request window (connection::begin_request): the first byte of
	// a request stamps _request_arrival_ms and arms _deadline_ms with it.
	bool								_request_tracking;
	int									_request_window_ms;
	uint64_t						_request_arrival_ms;
	// Receive time (monotonic msec) of the last read() that returned bytes,
	// and of the oldest byte still held in the read-ahead buffer (0 = none):
	// a request already buffered when begin_request() runs arrived then, not
	// when the previous request's reply was finished.
	uint64_t						_last_recv_ms;
	uint64_t						_read_buf_ms;
	// (offset, receive time) of every ::read() that went into the buffer
	// last returned by a socket read(): read() may aggregate several
	// syscalls, and a remainder kept as read-ahead arrived with the chunk
	// holding its first byte, not with the last chunk.
	std::vector<std::pair<int, uint64_t> >	_chunk_recv;
	// Opt-in WRITE bounds (0 = none: a peer that stays connected but stops
	// reading blocks write() forever, as before). progress: the longest a
	// write may wait without a single byte accepted; deadline: monotonic msec
	// after which no write is attempted. Used by the verification capture
	// serve (op_repl_snapshot, capture mode); errno -4 / -5 when they fire.
	int									_write_progress_timeout_ms;
	uint64_t						_write_deadline_ms;
	// set by set_reply_deadline: the write deadline belongs to a client reply
	bool								_reply_bound;
	// When the last open() TIMED OUT (monotonic msec, 0 = the last open
	// succeeded or failed fast — refused, lookup failure): lets a sender fail
	// fast instead of queueing behind another connect that will time out.
	uint64_t						_open_failed_at_ms;
	// the SENDER's own verdict on this destination (cluster replication): a
	// forward already waited out its whole retry window here, so the next
	// ones make one attempt each instead of waiting again (see
	// queue_proxy_write::_run_foreign). Cleared by the first delivery.
	bool								_sender_given_up;
	// Reverse dial: set on a connection THIS process opened to a registered
	// external standby; the external-follower registry counts it under this
	// label (the dial destination) instead of the peer's socket address.
	string							_dial_label;

	// The two inputs of the socket read loop that come from the environment,
	// as virtual methods only so a test can inject an exact chunk sequence
	// with chosen receive times (a stream read may return less than asked):
	// the syscall read, and the clock stamped on the chunk it returned.
	virtual ssize_t _sys_read(char* buf, size_t len) { return ::read(this->_sock, buf, len); };
	virtual uint64_t _recv_clock() { return connection_tcp::_now_ms(); };
	// The two calls made on the descriptor number that decide WHICH socket is
	// hit, as virtual methods only so a test can act between the number being
	// read and used (close() and shutdown_both() run on different threads).
	virtual int _sys_close(int fd) { return ::close(fd); };
	virtual int _sys_shutdown(int fd) { return ::shutdown(fd, SHUT_RDWR); };
	// one byte looked at without consuming it and without waiting (peek_closed)
	virtual ssize_t _sys_peek(int fd) { char b; return ::recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT); };

public:
	static int read_timeout;												// msec, connections this process opens
	static int accepted_read_timeout;								// msec, connections it accepts
	static const int k8s_default_read_timeout_ms = 30 * 1000;
	// The read timeout flared applies to the connections it OPENS (to other
	// nodes), at startup AND on every reload: an explicitly configured
	// net-read-timeout wins; otherwise the k8s build uses 30 s (a silent peer
	// is detected sooner) and the classic build the option's default. (A
	// reload used to set net_read_timeout unconditionally: in the k8s build a
	// SIGHUP turned 30 s into 600 s.)
	static int effective_read_timeout_ms(bool k8s_build, bool explicitly_set, int net_read_timeout_sec) {
		if (explicitly_set || !k8s_build) {
			return net_read_timeout_sec * 1000;
		}
		return k8s_default_read_timeout_ms;
	};
	// The read timeout of the connections flared ACCEPTS (clients, and other
	// nodes' forwards): net_read_timeout (600 s unless configured) in every
	// build. It is how long an idle client connection stays open: the k8s
	// build's 30 s closed idle clients, and behind a stateful middlebox that
	// forgets the half-closed flow (a load balancer) a libmemcached client's
	// close() then hung for its SO_LINGER (1000 s).
	// client-idle-timeout (sec, > 0) overrides it for accepted connections
	// only, so the idle close of clients can be tuned without touching the
	// connections flared opens.
	static int effective_accepted_read_timeout_ms(int net_read_timeout_sec, int client_idle_timeout_sec = 0) {
		return (client_idle_timeout_sec > 0 ? client_idle_timeout_sec : net_read_timeout_sec) * 1000;
	};
	static const int connect_retry_limit = 8;
	static const int connect_retry_wait = 500*1000;	// usec
	static const int write_timeout = 10*1000;				// msec
	static const int chunk_size = 8192;

	connection_tcp(const std::string& host, int port);
	connection_tcp(int sock, struct sockaddr_in addr);
	connection_tcp(int sock, struct sockaddr_un addr);
	virtual ~connection_tcp();

	virtual int open();
	// true when the last open() timed out less than `ms` ago
	bool open_failed_within(int ms) const;
	bool sender_given_up() const { return this->_sender_given_up; };
	void set_dial_label(const string& l) { this->_dial_label = l; };
	const string& get_dial_label() const { return this->_dial_label; };
	// wakes a thread blocked in read()/write() on this socket from another thread (the descriptor stays open until close()).
	// Safe against the owner's close(), its own on an I/O error included: the number is never one another socket may have
	// taken (see _release_sock).
	void shutdown_both() {
		this->_sock_mu.lock();
		if (this->_sock >= 0) {
			this->_sys_shutdown(this->_sock);
		}
		this->_sock_mu.unlock();
	};
	// true when this connection is closed, the peer closed its end or the socket is broken: no byte is consumed and none is
	// waited for. Safe from any thread like shutdown_both(): the peek runs under _sock_mu (it does not block), so it never
	// reads a socket that took the number of this connection's closed one.
	bool peek_closed() {
		this->_sock_mu.lock();
		bool closed = true;
		if (this->_sock >= 0) {
			const ssize_t n = this->_sys_peek(this->_sock);
			closed = n == 0 || (n < 0 && !(errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR));
		}
		this->_sock_mu.unlock();
		return closed;
	};
	void set_sender_given_up(bool v) { this->_sender_given_up = v; };
	virtual int read(char** p, int expect_len, bool readline, bool& actual);
	virtual int readline(char** p);
	virtual int readsize(int expect_len, char** p);
	virtual inline int push_back(const char* p, int bufsiz) {
		log_debug("checking for lazy push back (bufsiz=%d, current=%d)", bufsiz, this->_read_buf_p - this->_read_buf);
		if (this->_read_buf_len <= 0 && this->_read_buf_ms == 0) {
			// pushed-back bytes were consumed earlier: the first chunk of the
			// last socket read is never later than their real receive time
			this->_read_buf_ms = this->_chunk_recv.empty() ? this->_last_recv_ms : this->_chunk_recv.front().second;
		}
		if (this->_read_buf && bufsiz <= (this->_read_buf_p - this->_read_buf)) {
			this->_read_buf_p -= bufsiz;
			this->_read_buf_len += bufsiz;
			return this->_read_buf_len;
		}

		char* tmp = new char[this->_read_buf_len+bufsiz];
		memcpy(tmp, p, bufsiz);
		if (this->_read_buf) {
			memcpy(tmp+bufsiz, this->_read_buf_p, this->_read_buf_len);
			delete[] this->_read_buf;
		}
		this->_read_buf = tmp;
		this->_read_buf_p = this->_read_buf;
		this->_read_buf_len += bufsiz;

		log_debug("successfully pushed back %d bytes (total buffer size=%d)", bufsiz, this->_read_buf_len);

		return this->_read_buf_len;
	};
	virtual int write(const char *p, int bufsiz, bool buffered = false);
	virtual int writeline(const char* p);
	
	string get_host() const;
	int get_port() const;
	// "ip:port" of the peer of an ACCEPTED inet connection ("" otherwise):
	// identifies one client connection in diagnostics
	string get_peer() const;
	// "ip:port" the last open() resolved the dial name to ("" before any open
	// or for a unix socket): which pod a forward was really sent to
	string get_resolved() const;
	string get_path() const;
	
	virtual int get_read_timeout() const { return this->_read_timeout; };
	virtual int set_read_timeout(int timeout) { this->_read_timeout = timeout; return 0; };
	virtual int get_connect_retry_limit() const { return this->_connect_retry_limit; };
	virtual int set_connect_retry_limit(int retry_limit) { this->_connect_retry_limit = retry_limit; return 0; };
	virtual int set_connect_timeout_ms(int ms) { this->_connect_timeout_ms = ms; return 0; };
	int get_connect_timeout_ms() const { return this->_connect_timeout_ms; };
	// drop the whole-request read / write deadlines (set_*deadline_from_now)
	void clear_deadlines() { this->_deadline_ms = 0; this->_write_deadline_ms = 0; };
	// Whole-request deadline, `ms` from now (applies to every read after it).
	virtual int set_deadline_from_now(int ms);
	virtual void begin_request(int window_ms) {
		this->_request_tracking = true;
		this->_request_window_ms = window_ms > 0 ? window_ms : 0;
		this->_request_arrival_ms = 0;
		this->_deadline_ms = 0;
	};
	virtual uint64_t request_arrival_ms() const { return this->_request_arrival_ms; };
	virtual void release_request_deadline() { this->_request_tracking = false; this->_deadline_ms = 0; };
	virtual bool request_deadline_expired() const { return this->_errno == -3; };
	virtual int set_write_progress_timeout_ms(int ms) { this->_write_progress_timeout_ms = ms > 0 ? ms : 0; return 0; };
	int get_write_progress_timeout_ms() const { return this->_write_progress_timeout_ms; };
	virtual int set_write_deadline_from_now(int ms);
	virtual int request_window_ms() const { return this->_request_tracking ? this->_request_window_ms : 0; };
	virtual int set_reply_deadline(uint64_t until_ms);
	virtual void clear_reply_deadline();

	int get_errno() const { return this->_errno; };
	bool is_error() const { return this->_errno != 0 ? true : false; };

	virtual int close();
	virtual bool is_available() const { return this->_sock >= 0 ? true : false; };
	int get_sock() const { return this->_sock; };

	int set_tcp_nodelay(bool nodelay);
	int get_tcp_nodelay(bool& nodelay);

private:
	int _open(string host, int port);
	void _stamp_request_arrival(uint64_t at_ms = 0);
	static uint64_t _now_ms();
	void _abort_close();
	int _release_sock();
	// off: offset of p in the buffer last returned by a socket read() (-1 = unknown)
	int _add_read_buf(char* p, int len, int off = -1);
	uint64_t _recv_ms_at(int off) const;
	int _clear_read_buf();
	int _add_write_buf(const char* p, int len);
	int _clear_write_buf();
};

}	// namespace flare
}	// namespace gree

#endif // CONNECTION_TCP_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
