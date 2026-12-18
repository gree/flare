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
 *	connection_limit.h
 *
 *	The two rules around max-connection, as pure functions so a test can
 *	check them without a server: when a new connection is refused, and which
 *	file descriptor limit the process needs for a given max-connection.
 */
#ifndef	CONNECTION_LIMIT_H
#define	CONNECTION_LIMIT_H

#include <stdint.h>
#include <sys/resource.h>

namespace gree {
namespace flare {
namespace connection_limit {

/**
 *	a new connection is refused when the request threads (one per connection)
 *	already reach max-connection
 */
inline bool is_at_limit(uint64_t current_connections, uint64_t max_connection) {
	return current_connections >= max_connection;
}

/**
 *	descriptors needed for max-connection connections: one per connection,
 *	one more for each the node opens toward another node on behalf of it,
 *	and a margin for the listener, the storage and the logs
 */
inline uint64_t fd_needed(uint64_t max_connection) {
	return max_connection * 2 + 16;
}

/**
 *	new RLIMIT_NOFILE for max_connection, given the current one. Returns false
 *	when the current soft limit is already enough (it is never lowered).
 *	Otherwise *out is the limit to set: the soft limit is raised to the need
 *	and the hard limit with it when it is lower.
 */
inline bool nofile_to_set(const struct rlimit& cur, uint64_t max_connection, struct rlimit* out) {
	rlim_t need = static_cast<rlim_t>(fd_needed(max_connection));
	if (cur.rlim_cur != RLIM_INFINITY && cur.rlim_cur < need) {
		*out = cur;
		out->rlim_cur = need;
		if (out->rlim_max != RLIM_INFINITY && out->rlim_max < out->rlim_cur) {
			out->rlim_max = out->rlim_cur;
		}
		return true;
	}
	return false;
}

/**
 *	what a process that may not raise its hard limit (no CAP_SYS_RESOURCE) can
 *	still do: raise the soft limit up to the hard one. Returns false when that
 *	is no gain.
 */
inline bool nofile_to_hard(const struct rlimit& cur, struct rlimit* out) {
	if (cur.rlim_max != RLIM_INFINITY && cur.rlim_cur < cur.rlim_max) {
		*out = cur;
		out->rlim_cur = cur.rlim_max;
		return true;
	}
	return false;
}

/**
 *	the connections max-connection allows with this soft descriptor limit
 *	(the inverse of fd_needed)
 */
inline uint64_t connections_allowed_by_fd(rlim_t soft) {
	if (soft == RLIM_INFINITY) {
		return UINT64_MAX;
	}
	return soft < 16 ? 0 : (static_cast<uint64_t>(soft) - 16) / 2;
}

}	// namespace connection_limit
}	// namespace flare
}	// namespace gree

#endif	// CONNECTION_LIMIT_H
