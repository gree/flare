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
 *	op_parser_text_node.cc
 *	
 *	implementation of gree::flare::op_parser_text_node
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *	
 *	$Id$
 */
#include "flared.h"
#include "op_parser_text_node.h"
#include "op_stats_node.h"
#include "op_show_node.h"
#include "op_repl_sync_wal.h"
#include "op_repl_snapshot.h"
#include "op_repl_snapshot_push.h"
#include "ini_option.h"
#include "op_orphan_scan.h"
#include "op_orphan_purge.h"
#include "op_backup.h"
#include "op_copy_discard.h"
#include "op_rebuild_resume.h"
#include "op_wal_pin.h"
#include "op_history.h"
#include "op_repl_continuation.h"
#include "op_repl_left_confirm.h"
#include "op_repl_snapshot_request.h"
#include "op_repl_retired_ack.h"

namespace gree {
namespace flare {

// {{{ ctor/dtor
/**
 *	ctor for op_parser_text_node
 */
op_parser_text_node::op_parser_text_node(shared_connection c):
		op_parser_text(c) {
}

/**
 *	dtor for op_parser_text_node
 */
op_parser_text_node::~op_parser_text_node() {
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
// }}}

// {{{ protected methods
/**
 *	determine op
 */
op* op_parser_text_node::_determine_op(const char* first, const char* buf, int& consume) {
	op* r = NULL;
	if (strcmp(first, "get") == 0) {
		r = new op_get(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "set") == 0) {
		r = new op_set(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "add") == 0) {
		r = new op_add(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "replace") == 0) {
		r = new op_replace(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "cas") == 0) {
		r = new op_cas(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "append") == 0) {
		r = new op_append(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "prepend") == 0) {
		r = new op_prepend(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "incr") == 0) {
		r = new op_incr(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "decr") == 0) {
		r = new op_decr(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "delete") == 0) {
		r = new op_delete(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "gets") == 0) {
		r = new op_gets(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "touch") == 0) {
		r = new op_touch(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "gat") == 0) {
		r = new op_gat(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage()); 
	} else if (strcmp(first, "ping") == 0) {
		r = new op_ping(this->_connection); 
	} else if (strcmp(first, "stats") == 0) {
		r = new op_stats_node(this->_connection); 
	} else if (strcmp(first, "node") == 0) {
		char second[BUFSIZ];
		consume += util::next_word(buf+consume, second, sizeof(second));
		log_debug("get second word (s=%s consume=%d)", second, consume);
		if (strcmp(second, "sync") == 0) {
			r = new op_node_sync(this->_connection, singleton<flared>::instance().get_cluster());
		} else {
			r = new op_error(this->_connection);
		} 
	} else if (strcmp(first, "keys") == 0) {
		r = new op_keys(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "dump") == 0) {
		r = new op_dump(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "dump_key") == 0) {
		r = new op_dump_key(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "flush_all") == 0) {
		op_flush_all* fa = new op_flush_all(this->_connection, singleton<flared>::instance().get_storage());
		fa->set_flush_all_enabled(ini_option_object().is_flush_all_enabled());
		fa->set_cluster(singleton<flared>::instance().get_cluster());
		r = fa;
	} else if (strcmp(first, "kill") == 0) {
		r = new op_kill(this->_connection, singleton<flared>::instance().get_req_thread_pool(), singleton<flared>::instance().get_other_thread_pool());
	} else if (strcmp(first, "quit") == 0) {
		r = new op_quit(this->_connection); 
	} else if (strcmp(first, "verbosity") == 0) {
		r = new op_verbosity(this->_connection); 
	} else if (strcmp(first, "version") == 0) {
		r = new op_version(this->_connection); 
	} else if (strcmp(first, "show") == 0) {
		r = new op_show_node(this->_connection);
	} else if (strcmp(first, "meta") == 0) {
		r = new op_meta(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "repl_sync_wal") == 0) {
		r = new op_repl_sync_wal(this->_connection, singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "repl_continuation") == 0) {
		r = new op_repl_continuation(this->_connection, singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "repl_left_confirm") == 0) {
		r = new op_repl_left_confirm(this->_connection, singleton<flared>::instance().get_storage(), singleton<flared>::instance().get_cluster());
	} else if (strcmp(first, "repl_left_installed") == 0) {
		r = new op_repl_left_installed(this->_connection, singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "repl_snapshot_request") == 0) {
		// only the reverse dial's control connection installs a handler; anywhere else it is refused
		r = new op_repl_snapshot_request(this->_connection);
	} else if (strcmp(first, "repl_retired_ack") == 0) {
		// only a retiring master's dial control connection installs a handler; anywhere else it is refused
		r = new op_repl_retired_ack(this->_connection);
	} else if (strcmp(first, "repl_snapshot") == 0) {
		r = new op_repl_snapshot(this->_connection, singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "repl_snapshot_push") == 0) {
		r = new op_repl_snapshot_push(this->_connection, singleton<flared>::instance().get_cluster(), singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "orphan_scan") == 0) {
		r = new op_orphan_scan(this->_connection,
			singleton<flared>::instance().get_cluster(),
			singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "orphan_purge") == 0) {
		r = new op_orphan_purge(this->_connection,
			singleton<flared>::instance().get_cluster(),
			singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "backup") == 0) {
		r = new op_backup(this->_connection,
			singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "rebuild_resume") == 0) {
		r = new op_rebuild_resume(this->_connection,
			singleton<flared>::instance().get_cluster(),
			singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "history") == 0) {
		r = new op_history(this->_connection,
			singleton<flared>::instance().get_storage(),
			singleton<flared>::instance().get_cluster());
	} else if (strcmp(first, "wal_pin") == 0) {
		r = new op_wal_pin(this->_connection,
			singleton<flared>::instance().get_storage());
	} else if (strcmp(first, "copy_discard") == 0) {
		r = new op_copy_discard(this->_connection,
			singleton<flared>::instance().get_cluster(),
			singleton<flared>::instance().get_storage());
	} else {
		r = new op_error(this->_connection);
	}

	return r;
}
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
