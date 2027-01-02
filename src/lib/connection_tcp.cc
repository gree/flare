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
 *	connection_tcp.cc
 *	
 *	implementation of gree::flare::connection_tcp
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *	
 *	$Id$
 */
#include "app.h"
#include "connection_tcp.h"
#include <poll.h>
#include <fcntl.h>
#include <arpa/inet.h>
#include <algorithm>

namespace gree {
namespace flare {

int connection_tcp::read_timeout = 10*60*1000;
int connection_tcp::accepted_read_timeout = 10*60*1000;

namespace {
uint64_t monotonic_ms_now() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
}	// anonymous namespace

int connection_tcp::open() {
	const int r = this->_open(this->get_host(), this->get_port());
	// only an open that TIMED OUT (a destination that does not answer SYNs)
	// is stamped: that is the expensive failure a sender must not queue
	// behind. A refused connect or a failed lookup is fast to retry, and a
	// destination that comes straight back must be reached again at once
	// (test_handler_proxy::test_proxy_state_machine_for_node_state hung on
	// 69e789e, which stamped every failure)
	this->_open_failed_at_ms = (r < 0 && this->_errno == ETIMEDOUT) ? monotonic_ms_now() : 0;
	return r;
}

bool connection_tcp::open_failed_within(int ms) const {
	return this->_open_failed_at_ms > 0 && monotonic_ms_now() - this->_open_failed_at_ms < (uint64_t)ms;
}

// {{{ ctor/dtor
/**
 *	ctor for connection_tcp
 */
connection_tcp::connection_tcp(const std::string& host, int port):
		connection(),
		_addr_family(AF_INET),
		_addr_inet(),
		_addr_unix(),
		_host(host),
		_port(port),
		_path(""),
		_sock(-1),
		_read_timeout(read_timeout),
		_errno(0),
		_read_buf(NULL),
		_read_buf_p(NULL),
		_read_buf_len(0),
		_write_buf(NULL),
		_write_buf_len(0),
		_write_buf_chunk_size(0),
		_connect_retry_limit(connection_tcp::connect_retry_limit),
		_connect_retry_wait(connection_tcp::connect_retry_wait),
		_connect_timeout_ms(0),
		_deadline_ms(0),
		_request_tracking(false),
		_request_window_ms(0),
		_request_arrival_ms(0),
		_last_recv_ms(0),
		_read_buf_ms(0),
		_write_progress_timeout_ms(0),
		_write_deadline_ms(0),
		_reply_bound(false),
		_open_failed_at_ms(0),
		_sender_given_up(false) {
}

/**
 *	ctor for connection_tcp
 */
connection_tcp::connection_tcp(int sock, struct sockaddr_in addr):
		connection(),
		_addr_family(AF_INET),
		_addr_inet(addr),
		_addr_unix(),
		_host(""),
		_port(-1),
		_path(""),
		_sock(sock),
		_read_timeout(accepted_read_timeout),
		_errno(0),
		_read_buf(NULL),
		_read_buf_p(NULL),
		_read_buf_len(0),
		_write_buf(NULL),
		_write_buf_len(0),
		_write_buf_chunk_size(0),
		_connect_retry_limit(connection_tcp::connect_retry_limit),
		_connect_retry_wait(connection_tcp::connect_retry_wait),
		_connect_timeout_ms(0),
		_deadline_ms(0),
		_request_tracking(false),
		_request_window_ms(0),
		_request_arrival_ms(0),
		_last_recv_ms(0),
		_read_buf_ms(0),
		_write_progress_timeout_ms(0),
		_write_deadline_ms(0),
		_reply_bound(false),
		_open_failed_at_ms(0),
		_sender_given_up(false) {
}

/**
 *	ctor for connection_tcp
 */
connection_tcp::connection_tcp(int sock, struct sockaddr_un addr):
		connection(),
		_addr_family(AF_UNIX),
		_addr_inet(),
		_addr_unix(addr),
		_host(""),
		_port(-1),
		_path(""),
		_sock(sock),
		_read_timeout(accepted_read_timeout),
		_errno(0),
		_read_buf(NULL),
		_read_buf_p(NULL),
		_read_buf_len(0),
		_write_buf(NULL),
		_write_buf_len(0),
		_write_buf_chunk_size(0),
		_connect_retry_limit(connection_tcp::connect_retry_limit),
		_connect_retry_wait(connection_tcp::connect_retry_wait),
		_connect_timeout_ms(0),
		_deadline_ms(0),
		_request_tracking(false),
		_request_window_ms(0),
		_request_arrival_ms(0),
		_last_recv_ms(0),
		_read_buf_ms(0),
		_write_progress_timeout_ms(0),
		_write_deadline_ms(0),
		_reply_bound(false),
		_open_failed_at_ms(0),
		_sender_given_up(false) {
}

/**
 *	dtor for connection_tcp
 */
connection_tcp::~connection_tcp() {
	if (this->_sock >= 0) {
		if (::close(this->_sock) < 0) {
			log_err("close() for socket failed: %s (errno:%d fd:%d)", strerror(errno), errno, this->_sock);
		} else {
			log_debug("socket closed (%d)", this->_sock);
		}
	}
	delete[] this->_read_buf;
	this->_read_buf = NULL;
	delete[] this->_write_buf;
	this->_write_buf = NULL;
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
/**
 *	open tcp connection_tcp
 */
int connection_tcp::set_deadline_from_now(int ms) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	this->_deadline_ms = (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 + (uint64_t)(ms > 0 ? ms : 0);
	return 0;
}

uint64_t connection_tcp::_now_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

// The first byte of a tracked request (served from the read buffer or just
// reported readable by poll) is its arrival; with a window it arms the total
// read deadline. Later reads of the same request keep both.
// at_ms: the time the first byte was received when it is already known (a
// request held in the read-ahead buffer), 0 = now.
void connection_tcp::_stamp_request_arrival(uint64_t at_ms) {
	if (!this->_request_tracking || this->_request_arrival_ms != 0) {
		return;
	}
	if (at_ms == 0) {
		at_ms = connection_tcp::_now_ms();
	}
	this->_request_arrival_ms = at_ms;
	if (this->_request_window_ms > 0 && this->_deadline_ms == 0) {
		// arrival + W - R: the rest of W is the reserve of the terminal error
		this->_deadline_ms = this->_request_arrival_ms + (uint64_t)(this->_request_window_ms - connection::reply_reserve_for(this->_request_window_ms));
	}
}

// the hard end of a client reply: no floor, nothing past until_ms (an
// until_ms already passed resets the connection at the first write)
int connection_tcp::set_reply_deadline(uint64_t until_ms) {
	this->_write_deadline_ms = until_ms > 0 ? until_ms : 1;
	this->_reply_bound = true;
	return 0;
}

void connection_tcp::clear_reply_deadline() {
	this->_write_deadline_ms = 0;
	this->_reply_bound = false;
}

// close that does not wait for unsent data: SO_LINGER 0 makes the kernel
// drop the send queue and reset the peer. Only the read side is shut first
// (a blocked reader of the same socket wakes): SHUT_WR would send a FIN at
// once when the send queue happens to be empty, and the peer would see an
// orderly end of stream before the reset instead of the reset (nix-linux
// 49727952347: test_slow_but_progressing_reader_... "the end was not a reset")
void connection_tcp::_abort_close() {
	if (this->_sock >= 0) {
		struct linger lg;
		lg.l_onoff = 1;
		lg.l_linger = 0;
		setsockopt(this->_sock, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
		::shutdown(this->_sock, SHUT_RD);
	}
	this->close();
}

int connection_tcp::set_write_deadline_from_now(int ms) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	this->_write_deadline_ms = (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 + (uint64_t)(ms > 0 ? ms : 0);
	return 0;
}

int connection_tcp::_open(string host, int port) {
	this->_errno = 0;
	log_debug("connecting to %s:%d", host.c_str(), port);

	this->_sock = socket(AF_INET, SOCK_STREAM, 0);
	if (this->_sock < 0) {
		log_err("socket() failed: %s (%d)", util::strerror(errno), errno);
		this->_errno = errno;
		return -1;
	}

	this->_addr_family = AF_INET;

	if (util::gethostbyname(host, port, this->_addr_family, this->_addr_inet, this->_errno) < 0) {
		this->close();
		return -1;
	}

	int i;
	for (i = 0; i < (this->_connect_retry_limit+1); i++) {
		if (this->_connect_timeout_ms > 0) {
			// Bounded connect: non-blocking connect + poll(POLLOUT) with a
			// deadline, then back to blocking mode for the rest of the I/O.
			int flags = fcntl(this->_sock, F_GETFL, 0);
			fcntl(this->_sock, F_SETFL, flags | O_NONBLOCK);
			int rc = connect(this->_sock, (struct sockaddr*)&this->_addr_inet, sizeof(this->_addr_inet));
			int err = (rc < 0) ? errno : 0;
			if (rc < 0 && err == EINPROGRESS) {
				struct pollfd pfd;
				pfd.fd = this->_sock;
				pfd.events = POLLOUT;
				pfd.revents = 0;
				int pr = poll(&pfd, 1, this->_connect_timeout_ms);
				if (pr == 1) {
					socklen_t len = sizeof(err);
					if (getsockopt(this->_sock, SOL_SOCKET, SO_ERROR, &err, &len) < 0) {
						err = errno;
					}
				} else {
					err = (pr == 0) ? ETIMEDOUT : errno;
				}
			}
			fcntl(this->_sock, F_SETFL, flags);
			if (err == 0) {
				break;
			}
			{
				// which ADDRESS did not answer (T24, 2026-10-12: a connect to a
				// name another connection had just reached timed out; the
				// resolved address was not logged, so a stale DNS answer could
				// not be told from a path drop)
				char ip[INET_ADDRSTRLEN] = "?";
				inet_ntop(AF_INET, &this->_addr_inet.sin_addr, ip, sizeof(ip));
				log_warning("connect() to %s:%d (resolved %s) failed: %s (%d) within %d msec -> wait for %d usec",
					host.c_str(), port, ip, util::strerror(err), err, this->_connect_timeout_ms, this->_connect_retry_wait);
			}
			// a failed connect leaves the socket unusable: start a fresh one
			this->_release_sock();
			this->_sock = socket(AF_INET, SOCK_STREAM, 0);
			if (this->_sock < 0) {
				this->_errno = errno;
				return -1;
			}
			if (i < this->_connect_retry_limit) {
				// no wait after the last attempt: nothing follows it
				usleep(this->_connect_retry_wait);
			}
			errno = err;
			continue;
		}
		if (connect(this->_sock, (struct sockaddr*)&this->_addr_inet, sizeof(this->_addr_inet)) < 0) {
			log_warning("connect() failed: %s (%d) -> wait for %d usec", util::strerror(errno), errno, this->_connect_retry_wait);
			if (i < this->_connect_retry_limit) {
				usleep(this->_connect_retry_wait);
			}
			continue;
		}
		break;
	}
	if (i == (this->_connect_retry_limit+1)) {
		const int last = errno;		// before logging can change it
		char ip[INET_ADDRSTRLEN] = "?";
		inet_ntop(AF_INET, &this->_addr_inet.sin_addr, ip, sizeof(ip));
		log_err("connect() to %s:%d (resolved %s) failed", host.c_str(), port, ip);
		this->_errno = last;
		this->close();
		return -1;
	}

	this->_host = host;
	this->_port = port;

	return 0;
}

/**
 *	read chunk data from peer
 *	
 *	- caller should delete *p if this method is successfully done (returned > 0)
 */
int connection_tcp::read(char** p, int expect_len, bool readline, bool& actual) {
	if (this->_sock < 0) {
		log_warning("connection seems to be already closed (sock=%d)", this->_sock);
		return -1;
	}

	this->_errno = 0;

	// internal buffer handling
	if (this->_read_buf_len > 0) {
		// read-ahead bytes arrived with the recv that delivered them, not now
		this->_stamp_request_arrival(this->_read_buf_ms);
	}
	if (readline && this->_read_buf_len > 0) {
		log_debug("reading from internal buffer (mode=readline, read_buf_len=%d)", this->_read_buf_len);
		int len = 0;
		char* q = static_cast<char*>(memchr(this->_read_buf_p, '\n', this->_read_buf_len));
		if (q) {
			len = q-this->_read_buf_p+1;
			*p = new char[len+1];
			memcpy(*p, this->_read_buf_p, len);
			*((*p)+len) = '\0';
			this->_read_buf_p += len;
			this->_read_buf_len -= len;
			log_debug("new line char found [%s] (len=%d, read_buf_len=%d)", *p, len, this->_read_buf_len);

			// skip clearing read buffer (lazy deletion)
		} else {
			*p = new char[this->_read_buf_len];
			memcpy(*p, this->_read_buf_p, this->_read_buf_len);
			len = this->_read_buf_len;
			log_debug("no new line char found (read_buf_len=%d) -> flushing buffers", this->_read_buf_len);
			this->_clear_read_buf();
		}
		actual = false;

		return len;
	} else if (this->_read_buf_len > 0) {
		log_debug("reading from internal buffer (mode=binary, read_buf_len=%d, expect_len)", this->_read_buf_len, expect_len);
		int len = 0;
		if (expect_len > 0 && this->_read_buf_len > expect_len) {
			*p = new char[expect_len];
			memcpy(*p, this->_read_buf_p, expect_len);
			len = expect_len;
			this->_read_buf_p += expect_len;
			this->_read_buf_len -= expect_len;
		} else {
			*p = new char[this->_read_buf_len];
			memcpy(*p, this->_read_buf_p, this->_read_buf_len);
			len = this->_read_buf_len;
			this->_clear_read_buf();
		}
		actual = false;

		return len;
	}

	struct pollfd ufds = {0};
	ufds.fd = this->_sock;
	ufds.events = POLLIN | POLLPRI;

	*p = NULL;
	int bufsiz = -1;
	int len = 0;
	actual = true;
	this->_chunk_recv.clear();
	do {
		int wait_ms = this->_read_timeout;
		bool deadline_bound = false;	// this poll is shortened by the total deadline
		if (this->_deadline_ms > 0) {
			struct timespec ts;
			clock_gettime(CLOCK_MONOTONIC, &ts);
			const uint64_t now = (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
			if (now >= this->_deadline_ms) {
				log_info("request deadline exceeded before the reply was complete", 0);
				this->_errno = -3;		// distinct: total deadline (-1 = per-read timeout, -2 = peer closed)
				delete[] *p;
				*p = NULL;
				return -1;
			}
			const uint64_t left = this->_deadline_ms - now;
			if (left < (uint64_t)wait_ms) {
				wait_ms = (int)left;
				deadline_bound = true;
			}
		}
		int n = poll(&ufds, 1, wait_ms);
		if (n == 0 && deadline_bound) {
			// the poll ended because the TOTAL deadline ran out, not the
			// per-read timeout: report it as the deadline (-3)
			log_info("request deadline exceeded before the reply was complete", 0);
			this->_errno = -3;
			delete[] *p;
			*p = NULL;
			return -1;
		}
		if (n == 0) {
			log_info("poll() timed out (%0.4f sec)", this->_read_timeout / 1000.0);
			this->_errno = -1;
			delete[] *p;
			*p = NULL;
			return -1;
		}
		if (n > 0 && (ufds.revents & (POLLIN | POLLPRI))) {
			this->_stamp_request_arrival();
		}
		if (n < 0 || !(ufds.revents & (POLLIN | POLLPRI))) {
			this->_errno = errno;
#ifdef POLLRDHUP
			if (ufds.revents & POLLRDHUP) {  // since Linux 2.6.17
				log_notice("poll() failed: %s (%d) -> peer closed connection", util::strerror(errno), errno);
				this->close();
				delete[] *p;
				*p = NULL;
				return -1;
			}
#endif
			if (errno != EINTR) {
				log_err("poll() failed: %s (%d) -> closing socket", util::strerror(errno), errno);
				this->close();
			} else {
				log_notice("poll() failed: %s (%d)", util::strerror(errno), errno);
			}
			delete[] *p;
			*p = NULL;
			return -1;
		}

		if (bufsiz < 0) {
			// initial loop
			if (expect_len > 1 * 1024) {
				bufsiz = expect_len;
			} else {
				if (::ioctl(this->_sock, FIONREAD, &bufsiz)) {
					log_err("ioctl() failed: %s (%d) -> closing socket", util::strerror(errno), errno);
					this->close();
					this->_errno = errno;
					delete[] *p;
					*p = NULL;
					return -1;
				}
			}
			log_debug("trying to read %d bytes", bufsiz);
			*p = new char[bufsiz];
		}

		int tmp = this->_sys_read((*p) + len, bufsiz - len);
		if (tmp > 0) {
			this->_last_recv_ms = this->_recv_clock();
			this->_chunk_recv.push_back(std::make_pair(len, this->_last_recv_ms));
		}
		if (tmp == 0) {
			// peer seems to have closed the connection
			log_info("peer seems to have closed the connection (read 0 byte) -> closing socket", 0);
			delete[] *p;
			*p = NULL;
			this->close();
			this->_errno = -2;
			return -2;
		} else if ((len+tmp) >= bufsiz) {
			log_debug("read %d bytes (expect %d bytes) -> complete", len+tmp, bufsiz);
			if (expect_len > 0 && (len+tmp) > expect_len && bufsiz < (1 * 1024) && this->_read_buf == NULL) {
				// the first expect_len bytes are consumed at once: the read-ahead starts at that offset
				this->_add_read_buf(*p, len+tmp, expect_len);
				this->_read_buf_len -= expect_len;
				this->_read_buf_p += expect_len;

				stats_object->add_bytes_read(tmp);
				return expect_len;
			}
		} else if (tmp < 0) {
			if (errno == EAGAIN) {
				log_info("read() failed: %s (%d)", util::strerror(errno), errno);
				continue;
			}
			log_err("read() failed: %s (%d)", util::strerror(errno), errno);
			delete[] *p;
			*p = NULL;
			if (errno == EINTR) {
				return 0;
			}
			log_err("-> closing socket", 0);
			this->close();
			return -1;
		} else if ((len+tmp) < bufsiz) {
			// worth continuing
			log_info("expect %d bytes but read %d byes (total %d bytes) -> continue processing", bufsiz, tmp, len);
		}

		stats_object->add_bytes_read(tmp);
		len += tmp;
	} while (len < bufsiz);

	return len;
}

/**
 *	read 1 line (till \n) from peer
 *
 *	- caller should delete *p if this method is successfully done (returned > 0)
 *	- "\r\n" is converted to "\n"
 *	- returned data is NULL-terminated
 */
int connection_tcp::readline(char** p) {
	int r_len = 0;
	char* r = NULL;
	char* r_tmp = NULL;
	for (;;) {
		char* tmp = NULL;
		bool actual;
		int len = this->read(&tmp, -1, true, actual);
		if (len < 0) {
			if (r) {
				log_err("discarding intermediate buffers (%d bytes)", r_len);
				delete[] r;
			}
			return len;
		}

		// directly using read buffer (disirable case)
		if (actual == false && r_len == 0 && tmp[len-1] == '\n') {
			log_debug("seems that we can use internal buffer directly", 0);
			r_len = len;
			if (len > 1 && tmp[len-2] == '\r') {
				tmp[len-2] = '\n';
				tmp[len-1] = '\0';
				r_len--;
			}
			r = tmp;
			break;
		}

		char* q = static_cast<char*>(memchr(tmp, '\n', len));
		if (q) {
			char* w = q;
			if ((w-tmp) > 0 && *(w-1) == '\r') {
				w--;
			} else if ((w-tmp) == 0 && r_len > 0 && r[r_len-1] == '\r') {
				r_len -= 1;
			}
			int tmp_len = w-tmp+1;
			r_tmp = new char[r_len+tmp_len+1];
			if (r) {
				memcpy(r_tmp, r, r_len);
				delete[] r;
			}
			memcpy(r_tmp+r_len, tmp, tmp_len);
			*(r_tmp+r_len+tmp_len-1) = '\n';
			*(r_tmp+r_len+tmp_len) = '\0';
			r_len += tmp_len;
			r = r_tmp;

			if ((len - (q-tmp+1)) > 0) {
				this->_add_read_buf(tmp+(q-tmp+1), len-(q-tmp+1), actual ? (int)(q-tmp+1) : -1);
			}
			delete[] tmp;
			break;
		} else {
			// not yet
			r_tmp = new char[r_len+len];
			if (r) {
				memcpy(r_tmp, r, r_len);
				delete[] r;
			}
			memcpy(r_tmp+r_len, tmp, len);
			r_len += len;
			r = r_tmp;
		}
		delete[] tmp;
	}

	*p = r;
	log_debug("p=[%s] len=%d", *p, r_len);

	return r_len;
}

/**
 *	read specifized size from peer
 *
 *	- caller should delete *p if this method is successfully done (returned > 0)
 */
int connection_tcp::readsize(int expect_len, char** p) {
	char* data = NULL;
	char* data_tmp = NULL;
	int data_len = 0;
	log_debug("ready to read %d bytes", expect_len);

	while (data_len < expect_len) {
		char* tmp = NULL;
		bool actual;
		int tmp_len = this->read(&tmp, expect_len - data_len, false, actual);
		if (tmp_len < 0) {
			delete[] data;
			return tmp_len;
		} else if (data_len == 0 && tmp_len == expect_len) {
			log_debug("successfully read %d bytes (desirable)", tmp_len);
			*p = tmp;
			return tmp_len;
		} else if (data == NULL) {
			data = new char[expect_len];
			data_tmp = data;
		}

		if (data_len+tmp_len >= expect_len) {
			int diff_len = expect_len - data_len;
			memcpy(data_tmp, tmp, diff_len);
			data_tmp += diff_len;
			data_len = data_tmp - data;

			// add extra data to internal read buffer
			if (tmp_len-diff_len > 0) {
				this->_add_read_buf(tmp+diff_len, tmp_len-diff_len, actual ? diff_len : -1);
			}
		} else {
			memcpy(data_tmp, tmp, tmp_len);
			data_tmp += tmp_len;
			data_len = data_tmp - data;
		}
		delete[] tmp;
	}

	*p = data;
	log_debug("successfully read %d bytes", data_len);

	return data_len;
}

/**
 *	write data to peer
 */
int connection_tcp::write(const char* p, int bufsiz, bool buffered) {
	if (this->_sock < 0) {
		log_warning("connection seems to be already closed (sock=%d)", this->_sock);
		return -1;
	}

	if (buffered) {
		this->_add_write_buf(p, bufsiz);
		return bufsiz;
	}

	if (this->_write_buf != NULL) {
		this->_add_write_buf(p, bufsiz);
		p = this->_write_buf;
		bufsiz = this->_write_buf_len;
	}

	this->_errno = 0;

	// opt-in write bounds (see _write_progress_timeout_ms): -4 = no progress
	// for the progress timeout, -5 = the total write deadline passed.
	// A client request with a window W (connection::begin_request) bounds
	// EVERY reply by the absolute end arrival + W (exactly, no slack): a reply
	// not fully written by then resets the connection, a reply that is making
	// progress is cut too. What is left of a reply is never written after it
	// (no END after a partial value), so the client observes a complete reply
	// or the reset, within W of its first byte.
	const int progress_ms = this->_write_progress_timeout_ms;
	uint64_t hard_ms = this->_write_deadline_ms;
	if (this->_request_tracking && this->_request_window_ms > 0 && this->_request_arrival_ms > 0) {
		const uint64_t end_ms = this->_request_arrival_ms + (uint64_t)this->_request_window_ms;
		if (hard_ms == 0 || end_ms < hard_ms) {
			hard_ms = end_ms;
		}
	}
	const bool bounded = progress_ms > 0 || hard_ms > 0;
	uint64_t last_progress_ms = bounded ? monotonic_ms_now() : 0;
	int written = 0;
	while (written < bufsiz) {
		if (bounded) {
			const uint64_t now = monotonic_ms_now();
			int bound_errno = 0;
			if (hard_ms > 0 && now >= hard_ms) {
				bound_errno = -5;
				log_warning("write deadline exceeded (%d of %d bytes written) -> closing socket", written, bufsiz);
			} else if (progress_ms > 0 && now >= last_progress_ms + (uint64_t)progress_ms) {
				bound_errno = -4;
				log_warning("write made no progress for %d msec (peer connected but not reading; %d of %d bytes written) -> closing socket",
					progress_ms, written, bufsiz);
			}
			if (bound_errno != 0) {
				if (this->_request_tracking || this->_reply_bound) {
					// a client that does not take its reply: reset it, so it
					// observes the end of the connection and not a FIN queued
					// behind the bytes it never read
					this->_abort_close();
				} else {
					this->close();
				}
				this->_errno = bound_errno;
				delete[] this->_write_buf;
				this->_write_buf = NULL;
				this->_write_buf_len = this->_write_buf_chunk_size = 0;
				return -1;
			}
		}
		int len = ::write(this->_sock, p+written, bufsiz-written);
		if (len < 0) {
			if (errno == EAGAIN) {
				log_info("write() failed: %s (%d) -> poll()", util::strerror(errno), errno);

				struct pollfd ufds;
				ufds.fd = this->_sock;
				ufds.events = POLLOUT;
				int wait_ms = connection_tcp::write_timeout;
				if (bounded) {
					const uint64_t now = monotonic_ms_now();
					if (progress_ms > 0) {
						const uint64_t until = last_progress_ms + (uint64_t)progress_ms;
						const int left = until > now ? (int)(until - now) : 0;
						if (left < wait_ms) wait_ms = left;
					}
					if (hard_ms > 0) {
						const int left = hard_ms > now ? (int)min<uint64_t>(hard_ms - now, 0x7fffffff) : 0;
						if (left < wait_ms) wait_ms = left;
					}
				}
				int n = poll(&ufds, 1, wait_ms);
				if (n == 0) {
					log_info("poll() timed out (%0.4f sec)", wait_ms / 1000.0);
					continue;
				} else if (n < 0 || !(ufds.revents & (POLLOUT))) {
					if (errno == EINTR) {
						log_info("poll() failed: %s (%d)", util::strerror(errno), errno);
						continue;
					}

					// other errors are treated as write() error
				} else {
					log_debug("poll() -> ready to write", 0);
					continue;
				}
			} else if (errno == EINTR) {
				log_info("write() failed: %s (%d)", util::strerror(errno), errno);
				continue;
			}
			log_err("write() failed: %s (%d) -> closing socket", util::strerror(errno), errno);
			this->close();
			this->_errno = errno;

			// delete buffer...anyway
			delete[] this->_write_buf;
			this->_write_buf = NULL;
			this->_write_buf_len = this->_write_buf_chunk_size = 0;

			return -1;
		} else if (len == 0) {
			log_notice("write %d bytes (total %d bytes) -> perhaps no more write operation is available", len, written);
			break;
		}
		stats_object->add_bytes_written(len);
		written += len;
		if (bounded) {
			last_progress_ms = monotonic_ms_now();
		}
		if (written >= bufsiz) {
			log_debug("write %d bytes (total %d bytes) -> complete", len, written);
			break;
		} else {
			log_info("expect %d bytes but write %d bytes (total %d bytes) -> continue processing", bufsiz, len, written);
		}
	}

	delete[] this->_write_buf;
	this->_write_buf = NULL;
	this->_write_buf_len = this->_write_buf_chunk_size = 0;

	return written;
}

/**
 *	write "\r\n" terminated string to peer
 */
int connection_tcp::writeline(const char* p) {
	int len = strlen(p);
	log_debug("p=[%s] len=%d", p, len);
	char* q = new char[len+3];
	memcpy(q, p, len);
	memcpy(q+len, line_delimiter, 3);
	len += 2;

	int m = 0;
	int n = 0;
	int r = 0;
	do {
		r = this->write(q+n, len-n);
		if (r < 0) {
			delete[] q;
			return r;
		}
		n += r;
		m++;
	} while(n < len && m < 8);
	delete[] q;
	if (m == 8) {
		return -1;
	}

	return n;
}

string connection_tcp::get_peer() const {
	if (this->_addr_family != AF_INET || !this->_host.empty()) {
		return "";
	}
	char buf[BUFSIZ];
	util::inet_ntoa(this->_addr_inet.sin_addr, buf);
	ostringstream s;
	s << buf << ":" << ntohs(this->_addr_inet.sin_port);
	return s.str();
}

string connection_tcp::get_resolved() const {
	if (this->_addr_family != AF_INET || this->_addr_inet.sin_addr.s_addr == 0) {
		return "";
	}
	char buf[BUFSIZ];
	util::inet_ntoa(this->_addr_inet.sin_addr, buf);
	ostringstream s;
	s << buf << ":" << ntohs(this->_addr_inet.sin_port);
	return s.str();
}

string connection_tcp::get_host() const {
	if (this->_host.empty() == false) {
		return this->_host;
	} else if (this->_addr_family == AF_UNIX) {
		return "";
	}

	char buf[BUFSIZ];
	util::inet_ntoa(this->_addr_inet.sin_addr, buf);

	string s = buf;
	return s;
}

int connection_tcp::get_port() const {
	if (this->_port >= 0) {
		return this->_port;
	} else if (this->_addr_family == AF_UNIX) {
		return 0;
	}

	return ntohs(this->_addr_inet.sin_port);
}

string connection_tcp::get_path() const {
	if (this->_path.empty() == false) {
		return this->_path;
	} else if (this->_addr_family != AF_UNIX) {
		return "";
	}

	return this->_addr_unix.sun_path;
}

/**
 *	close connection
 */
int connection_tcp::close() {
	if (this->_sock >= 0) {
		this->_release_sock();
	} else {
		log_info("close() called but socket seems to be already closed [%d]", this->_sock);
	}
	this->_clear_read_buf();
	this->_clear_write_buf();
	return 0;
}

// Takes the number out of the object BEFORE the kernel frees it: a
// shutdown_both() of another thread either runs first (the socket is still
// open) or finds -1. close() itself runs outside the lock.
int connection_tcp::_release_sock() {
	this->_sock_mu.lock();
	const int fd = this->_sock;
	this->_sock = -1;
	this->_sock_mu.unlock();
	const int r = this->_sys_close(fd);
	if (r < 0) {
		log_err("close() failed: %s (errno:%d fd:%d)", strerror(errno), errno, fd);
	} else {
		log_debug("socket closed(%d)", fd);
	}
	return r;
}

/**
 *	setsockopt TCP_NODELAY
 */
int connection_tcp::set_tcp_nodelay(bool nodelay) {
	if (this->_sock < 0) {
		log_warning("connection seems to be already closed (sock=%d)", this->_sock);
		return -1;
	}
	if (this->_addr_family != AF_UNIX) {
		int flag = nodelay?1:0;
		if (setsockopt(this->_sock, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<char*>(&flag), sizeof(flag)) < 0) {
			log_err("setsockopt() failed: %s (%d) - TCP_NODELAY", util::strerror(errno), errno);
			return -1;
		}
	}
	return 0;
}

/**
 *	getsockopt TCP_NODELAY
 */
int connection_tcp::get_tcp_nodelay(bool& nodelay) {
	if (this->_sock < 0) {
		log_warning("connection seems to be already closed (sock=%d)", this->_sock);
		return -1;
	}
	if (this->_addr_family != AF_UNIX) {
		int flag = 0;
		socklen_t flaglen = sizeof(flag);
		if (getsockopt(this->_sock, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<char*>(&flag), &flaglen) < 0) {
			log_err("getsockopt() failed: %s (%d) - TCP_NODELAY", util::strerror(errno), errno);
			return -1;
		}
		nodelay = flag?true:false;
	} else {
		nodelay = false;
	}
	return 0;
}
// }}}

// {{{ protected methods
// }}}

// {{{ private methods
/**
 *	append data to internal read buffer
 */
// receive time of the byte at offset off of the buffer last returned by a
// socket read(): the chunk holding it (never later than its real recv)
uint64_t connection_tcp::_recv_ms_at(int off) const {
	if (off < 0 || this->_chunk_recv.empty()) {
		return this->_last_recv_ms;
	}
	uint64_t ms = this->_chunk_recv.front().second;
	for (size_t i = 0; i < this->_chunk_recv.size() && this->_chunk_recv[i].first <= off; i++) {
		ms = this->_chunk_recv[i].second;
	}
	return ms;
}

int connection_tcp::_add_read_buf(char* p, int len, int off) {
	if (this->_read_buf && this->_read_buf_len <= 0) {
		this->_clear_read_buf();
	}

	// the oldest unconsumed byte keeps its receive time; bytes added to an
	// empty buffer came from the chunk holding the first of them
	if (this->_read_buf_len <= 0 || this->_read_buf_ms == 0) {
		this->_read_buf_ms = this->_recv_ms_at(off);
	}
	char* tmp = new char[this->_read_buf_len+len];
	if (this->_read_buf_len > 0) {
		memcpy(tmp, this->_read_buf_p, this->_read_buf_len);
		delete[] this->_read_buf;
	}
	memcpy(tmp+this->_read_buf_len, p, len);

	this->_read_buf = tmp;
	this->_read_buf_p = this->_read_buf;
	this->_read_buf_len += len;

	return this->_read_buf_len;
}

int connection_tcp::_clear_read_buf() {
	log_debug("clearing internal read buffer (read_buf_len=%d)", this->_read_buf_len);
	delete[] this->_read_buf;
	this->_read_buf = NULL;
	this->_read_buf_p = NULL;
	this->_read_buf_len = 0;
	this->_read_buf_ms = 0;

	return 0;
}

/**
 *	append data to internal write buffer
 */
int connection_tcp::_add_write_buf(const char* p, int len) {
	int new_chunk_size = (this->_write_buf_len + len) / connection_tcp::chunk_size + 1;
	log_debug("adding to internal write buffer (current_len=%d, current_chunk_size=%d, write_len=%d, new_chunk_size=%d)", this->_write_buf_len, this->_write_buf_chunk_size, len, new_chunk_size);
	if (new_chunk_size > this->_write_buf_chunk_size) {
		char* tmp = new char[new_chunk_size * connection_tcp::chunk_size];
		if (this->_write_buf != NULL) {
			memcpy(tmp, this->_write_buf, this->_write_buf_len);
			delete[] this->_write_buf;
		}
		this->_write_buf = tmp;
	}
	memcpy(this->_write_buf+this->_write_buf_len, p, len);
	this->_write_buf_len += len;
	this->_write_buf_chunk_size = new_chunk_size;

	return this->_write_buf_len;
}

int connection_tcp::_clear_write_buf() {
	log_debug("clearing internal write buffer (write_buf_len=%d)", this->_write_buf_len);
	delete[] this->_write_buf;
	this->_write_buf = NULL;
	this->_write_buf_len = 0;
	this->_write_buf_chunk_size = 0;

	return 0;
}
// }}}


}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
