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
 *	op_set.cc
 *
 *	implementation of gree::flare::op_set
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include <sstream>
#include <boost/lexical_cast.hpp>
#include "app.h"
#include "op_set.h"
#include "queue_proxy_write.h"
#include "binary_request_header.h"
#include "time_watcher_scoped_observer.h"

namespace gree {
namespace flare {

// {{{ ctor/dtor
/**
 *	ctor for op_set
 */
op_set::op_set(shared_connection c, cluster* cl, storage* st):
		op_proxy_write(c, "set", binary_header::opcode_set, cl, st),
		_too_large(false) {
	this->_behavior = 0;
}

/**
 *	ctor for op_set
 */
op_set::op_set(shared_connection c, string ident, binary_header::opcode opcode, cluster* cl, storage* st):
		op_proxy_write(c, ident, opcode, cl, st),
		_too_large(false) {
	this->_behavior = 0;
}

/**
 *	dtor for op_set
 */
op_set::~op_set() {
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
// }}}

// {{{ protected methods
/**
 *	parse server request parameters
 */
int op_set::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}

	const int parsed = this->_entry.parse(p, this->get_ident() == "cas" ? storage::parse_type_cas : storage::parse_type_set);
	const bool over_protocol = parsed < 0 && this->_entry.size > storage::entry::max_data_size;
	if (over_protocol) {
		// the options were not parsed: look for noreply in the line
		istringstream line(p);
		string word;
		for (int i = 0; line >> word; i++) {
			if (i >= 4 && word == "noreply") {
				this->_entry.option |= storage::option_noreply;
			}
		}
	}
	delete[] p;
	if (over_protocol || (parsed == 0 && this->_is_over_client_limit())) {
		// A value over the limit (over the protocol limit for every sender,
		// over the client limit for a request that is not marked as proxied,
		// see _is_over_client_limit): the data is not read, not even to read
		// it off, so a huge or invalid length holds no worker. It is answered
		// from _run_server and the connection is closed after the answer.
		this->_too_large = true;
		this->_shutdown_request = true;
		return 0;
	}
	if (parsed < 0) {
		return -1;
	}

	// data (+2 -> "\r\n")
	if (this->_connection->readsize(this->_entry.size + 2, &p) < 0) {
		return -1;
	}
	shared_byte data(new uint8_t[this->_entry.size]);
	memcpy(data.get(), p, this->_entry.size);
	delete[] p;
	this->_entry.data = data;
	log_debug("storing data [%d bytes]", this->_entry.size);

	return 0;
}

int op_set::_parse_binary_request(const binary_request_header& header, const char* body) {
	if (header.get_extras_length() == _binary_request_required_extras_length
			&& this->_entry.parse(header, body) == 0) {
		if (this->_entry.version > 0) {
			this->_behavior |= storage::behavior_cas;
		}
		this->_entry.flag = ntohl(*(reinterpret_cast<const uint32_t*>(body)));
		this->_entry.expire = util::realtime(ntohl(*(reinterpret_cast<const uint32_t*>(body + 4))));
		shared_byte data(new uint8_t[this->_entry.size]);
		memcpy(data.get(), body + header.get_extras_length() + header.get_key_length(), this->_entry.size);
		this->_entry.data = data;
		return 0;
	}
	return -1;
}

bool op_set::_is_over_client_limit() {
	// A request marked as proxied comes from another node: a replica's forward
	// of a change its master accepted, a replica's relay of a client write, or
	// another cluster's replication. The old protocol limit holds for it here;
	// the master that DECIDES the write holds it to the client limit at
	// storage (behavior_cap_value, see _run_server), where an append's merged
	// size is known.
	return !this->is_proxy_request() && this->_entry.size > storage::entry::max_client_data_size;
}

bool op_set::_refuse_binary_body(const binary_request_header& header) {
	// the value is what the body holds besides the extras and the key; a
	// binary request is never marked as proxied
	const uint64_t body = header.get_total_body_length();
	const uint64_t other = static_cast<uint64_t>(header.get_extras_length()) + header.get_key_length();
	if (body > other && body - other > storage::entry::max_client_data_size) {
		this->_too_large = true;
		return true;
	}
	return false;
}

int op_set::_run_server() {
	stats_object->increment_cmd_set();

	if (this->_too_large || this->_is_over_client_limit()) {
		// before anything is stored or forwarded
		if (this->_entry.option & storage::option_noreply) {
			return 0;
		}
		return this->_send_result(result_server_error, "object too large for cache");
	}

	// pre-proxy (proxy if node is not master in request-partition)
	shared_queue_proxy_write q;
	cluster::proxy_request r_proxy = this->_cluster->pre_proxy_write(this, q);
	if (stats_object->diag_enabled() && this->is_proxy_request()) {
		stats_object->diag_incr("recv_proxied_set:pre=" + boost::lexical_cast<string>(static_cast<int>(r_proxy)));
	}
	if (r_proxy == cluster::proxy_request_complete) {
		if (this->_entry.option & storage::option_noreply) {
			// we should not access variable "q"
			return 0;
		} else if (q->is_success() == false) {
			return this->_send_terminal_result(result_server_error, "no partition available");
		} else {
			if (q->get_result() == result_touched
					&& q->get_entry().is_data_available()) {
				this->_entry = q->get_entry();
			}
			return this->_send_result(q->get_result(), q->get_result_message().c_str());
		}
	} else if (r_proxy == cluster::proxy_request_error_enqueue) {
		return this->_send_result(result_server_error, "proxy failure");
	} else if (r_proxy == cluster::proxy_request_error_partition) {
		return this->_send_terminal_result(result_server_error, "no partition available");
	}

	// storage i/o
	storage::result r_storage;
	int retcode;
	// SAF-10b stage 3: a forwarded change that carries a replication identity
	// goes through the COMMON APPLY RULE, so it is ordered against the copy
	// of itself that the WAL stream will deliver, instead of overwriting
	// whatever is there. Anything else — a client write, an older source, a
	// backend without an identity — takes the path it always took.
	if (!this->_entry.repl_tag.empty() && this->is_proxy_request()) {
		storage_access_info info = { this->_thread };
		time_watcher_scoped_observer ob(info);
		const int applied = this->_storage->apply_identified_change(this->_entry.repl_tag, this->_entry, false);
		switch (applied) {
			case storage::identified_applied:
				stats_object->increment_total_items();
				return this->_send_result(result_stored);
			case storage::identified_skipped:
				// This copy already holds this change or a newer one: the
				// source is not ahead of us, so this is a success for it.
				return this->_send_result(result_stored);
			case storage::identified_refused_history:
				// A copy being rebuilt follows another history until the
				// switch: the change comes back through the rebuild's
				// catch-up. An Active replica of another history really
				// diverged, so it keeps the loud answer.
				if (this->_cluster->is_rebuild_pending_here(this->_storage)) {
					return this->_send_result(result_server_error, op::rebuild_pending_message);
				}
				return this->_send_result(result_server_error, "replication identity refused");
			case storage::identified_refused:
				return this->_send_result(result_server_error, "replication identity refused");
			case storage::identified_error:
				return this->_send_result(result_server_error, "i/o error");
			default:
				break;		// identified_unsupported: fall through
		}
	}
	{
		storage_access_info info = { this->_thread };
		time_watcher_scoped_observer ob(info);
		// the deciding master holds the write to the client limit; a replica's
		// apply (a forward from its master) does not
		int behavior = this->_behavior;
		if (this->decides_write()) {
			behavior |= storage::behavior_cap_value;
		}
		retcode = this->_storage->set(this->_entry, r_storage, behavior);
	}
	if (stats_object->diag_enabled() && this->is_proxy_request()) {
		stats_object->diag_incr("recv_proxied_set:local rc=" + boost::lexical_cast<string>(retcode)
			+ " result=" + boost::lexical_cast<string>(static_cast<int>(r_storage)));
	}
	if (retcode < 0) {
		return this->_send_result(result_server_error, this->_storage->is_restore_reserved() ? "restore_in_progress" : "i/o error");
	}
	if (r_storage == storage::result_too_large) {
		// an append/prepend whose merged value would be over the limit (or a
		// proxied set over it): the stored value is unchanged
		if (this->_entry.option & storage::option_noreply) {
			return 0;
		}
		return this->_send_result(result_server_error, "object too large for cache");
	}
	if (r_storage == storage::result_stored) {
		stats_object->increment_total_items();
	}
	if (r_storage == storage::result_stored
			|| r_storage == storage::result_touched) {
		if ((this->_behavior & storage::behavior_cas) || this->get_ident() == "cas"){
			stats_object->increment_cas_hits();
		} else if (this->get_ident() == "touch"){
			stats_object->increment_touch_hits();
		}
		r_proxy = this->_cluster->post_proxy_write(this,
																							 this->_is_sync(this->_entry.option,
																															this->_cluster->get_replication_type()));
	} else {
		if ((this->_behavior & storage::behavior_cas) || this->get_ident() == "cas"){
			if (r_storage == storage::result_exists){
				stats_object->increment_cas_badval();
			} else if (r_storage == storage::result_not_found) {
				stats_object->increment_cas_misses();
			}
		} else if (this->get_ident() == "touch"){
			if (r_storage == storage::result_not_found) {
				stats_object->increment_touch_misses();
			}
		}
	}
	
	if ((this->_entry.option & storage::option_noreply) == 0) {
		if (r_proxy == cluster::proxy_request_error_deadline) {
			// a sync write whose forwards were not answered within W: no late
			// STORED; the outcome is unknown to the client (cluster::_post_proxy_write)
			return this->_send_terminal_result(result_server_error, "no partition available");
		}
		return this->_send_result(static_cast<result>(r_storage));
	}

	return 0;
}

int op_set::_run_client(storage::entry& e) {
	string proxy_ident = this->_get_proxy_ident();
	int request_len = proxy_ident.size() + e.key.size() + e.size + BUFSIZ;
	char* request = new char[request_len];
	int offset = snprintf(request, request_len, "%s%s %s %u %ld %llu", proxy_ident.c_str(), this->get_ident().c_str(), e.key.c_str(), e.flag, e.expire, static_cast<unsigned long long>(e.size));
	if (e.version > 0 || this->get_ident() == "cas") {
		offset += snprintf(request+offset, request_len-offset, " %llu", static_cast<unsigned long long>(e.version));
	}
	if (e.option & storage::option_noreply) {
		offset += snprintf(request+offset, request_len-offset, " %s", storage::option_cast(storage::option_noreply).c_str());
	}
	if (e.option & storage::option_sync) {
		offset += snprintf(request+offset, request_len-offset, " %s", storage::option_cast(storage::option_sync).c_str());
	}
	if (e.option & storage::option_async) {
		offset += snprintf(request+offset, request_len-offset, " %s", storage::option_cast(storage::option_async).c_str());
	}
	// SAF-10b: the source's replication identity, last on the line so an
	// unknown trailing token is the only thing an older parser would see —
	// and it is only ever sent when the feature is on cluster-wide.
	if (!e.repl_tag.empty()) {
		offset += snprintf(request+offset, request_len-offset, " rl=%s", e.repl_tag.c_str());
	}
	offset += snprintf(request+offset, request_len-offset, "%s", line_delimiter);
	memcpy(request+offset, e.data.get(), e.size);
	offset += e.size;
	offset += snprintf(request+offset, request_len-offset, "%s", line_delimiter);
	if (this->_connection->write(request, offset) < 0) {
		delete[] request;
		return -1;
	}
	delete[] request;

	return 0;
}

int op_set::_parse_text_client_parameters(storage::entry& e) {
	if (e.option & storage::option_noreply) {
		this->_result = result_none;
		return 0;
	}

	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}

	if (this->_parse_text_response(p, this->_result, this->_result_message) < 0) {
		delete[] p;
		return -1;
	}
	delete[] p;

	return 0;
}
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
