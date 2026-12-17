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
 *	external_follower.h
 *
 *	Server-side resource caps for EXTERNAL followers: standbys that pull this
 *	node's WAL (repl_sync_wal) and re-seed from it (repl_snapshot) but are
 *	not in the node map.
 *
 *	A peer is external only when its address is listed in
 *	external-follower-peers, or it is a destination this master dials
 *	(external-follower-dial) -- those are counted by "host:port", one record,
 *	limit slot and series per dialed process, whatever the host. With that list empty (the default) nothing is
 *	external and every code path behaves exactly as before; a peer that is
 *	not listed (every in-cluster replica) is never limited here. This class
 *	is NOT authentication: it bounds what a listed peer can cost.
 */
#ifndef	EXTERNAL_FOLLOWER_H
#define	EXTERNAL_FOLLOWER_H

#include <pthread.h>
#include <stdint.h>
#include <time.h>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include <boost/function.hpp>

#include "connection.h"

using namespace std;

namespace gree {
namespace flare {

class external_follower_registry {
public:
	typedef boost::function<void (bool, int)> master_listener;

	struct config {
		set<string>	peers;						// addresses (no port) of the allowed external followers
		unsigned	max_followers;				// distinct external followers active at once (per node = per partition master)
		uint64_t	wal_max_batches;			// per repl_sync_wal response; 0 = no cap
		uint64_t	wal_max_response_bytes;		// per repl_sync_wal response; 0 = no cap
		unsigned	snapshot_max_concurrent;	// concurrent repl_snapshot serves to external followers; 0 = no extra cap
		int			snapshot_bwlimit_kbps;		// extra cap on top of rocksdb-snapshot-bwlimit; 0 = none
		set<string>	dial_labels;				// "host:port" of each destination this master dials (external-follower-dial); its host is also in `peers`
		config(): max_followers(1), wal_max_batches(0), wal_max_response_bytes(0),
			snapshot_max_concurrent(0), snapshot_bwlimit_kbps(0) {}
	};

	struct record {
		string		peer;
		uint64_t	cursor_lsn;			// last position the follower asked from
		uint64_t	source_lsn;			// this node's latest position when it asked
		time_t		last_contact;		// 0 = never contacted in this master term
		time_t		term_started_at;	// start of the current master term (the clock of a never-contacted peer)
		uint64_t	lsn_purged;			// answers of "lsn_purged" it has received
		uint64_t	wal_requests;
		uint64_t	wal_refused;		// refused for the follower limit
		uint64_t	snapshot_count;		// completed serves
		uint64_t	snapshot_failed;
		uint64_t	snapshot_refused;	// busy / over the concurrency cap
		uint64_t	snapshot_bytes;
		uint64_t	snapshot_seconds;	// total serving time
		uint64_t	snapshot_last_seconds;
		unsigned	snapshots_active;
		uint64_t	snapshot_sent_bytes;	// live: bytes of the transfer being served so far (0 when none)
		uint64_t	snapshot_checked_bytes;	// live: bytes read by the CRC passes of the transfer being served so far (0 when none)
		uint64_t	snapshot_total_bytes;	// live: the checkpoint's size named at offer time (0 = unknown or none)
		uint64_t	snapshot_started_unix;	// live: when the transfer being served began (0 when none)
		bool		dial;				// this master dials this peer (reverse dial): the dial_* stats are exported
		unsigned	dial_connected;		// 1 while the dial connection is adopted by the standby
		uint64_t	dial_failures;		// dials that did not reach an adopted session
		bool		dial_unserved;		// this term: the standby process there said it does not follow this master's partition
		record(): cursor_lsn(0), source_lsn(0), last_contact(0), term_started_at(0), lsn_purged(0), wal_requests(0), wal_refused(0),
			snapshot_count(0), snapshot_failed(0), snapshot_refused(0), snapshot_bytes(0), snapshot_seconds(0),
			snapshot_last_seconds(0), snapshots_active(0), snapshot_sent_bytes(0), snapshot_checked_bytes(0), snapshot_total_bytes(0), snapshot_started_unix(0), dial(false), dial_connected(0), dial_failures(0), dial_unserved(false) {}
	};

	// Tail drain of a demoted master toward a dialed standby (standby_retire_policy.h). Kept whether or not
	// this node is a master now: the old master is exactly the node that is not, and its limit hits are what an
	// alert must see. Counted per dial destination.
	struct retire_record {
		string		peer;
		unsigned	retiring;				// 1 while a retiring is in progress
		uint64_t	started;				// retirings begun (the pin taken)
		uint64_t	acked;					// ended by the standby's ack of S
		uint64_t	deadline;				// ended by the time limit
		uint64_t	pin_bytes;				// ended by the pinned-WAL limit
		uint64_t	lsn_gap;				// not begun / ended: the standby was too far from S
		uint64_t	conn_error;				// the connection broke or a send did not finish
		uint64_t	other;					// shutdown, superseded, another partition, no position
		uint64_t	last_ms;				// duration of the last retiring
		retire_record(): retiring(0), started(0), acked(0), deadline(0), pin_bytes(0), lsn_gap(0), conn_error(0), other(0), last_ms(0) {}
	};

	// A follower that has not made contact for this long no longer holds a
	// slot of max_followers.
	static const time_t kActiveWindowSec = 300;

private:
	pthread_mutex_t		_mutex;
	config				_config;
	map<string, record>	_records;
	bool				_master;		// this node is currently a partition master
	master_listener		_listener;
	uint64_t			_map_version;
	map<string, retire_record>	_retires;

public:
	external_follower_registry();
	~external_follower_registry();

	static external_follower_registry& instance();

	// Also creates a (never contacted) record for EVERY configured peer, so
	// that a peer that never connects is still exported and can be alerted on.
	void configure(const config& c, time_t now = time(NULL));
	void reset();					// config and records (tests)
	// "a.b.c.d, e.f.g.h" -> set (whitespace and empty items ignored)
	static set<string> parse_peers(const string& list);
	// The signed limits must not be negative: 0 means "no limit", so a negative value
	// (a typo or a bad value) must never silently become 0. Returns false with err set.
	static bool validate_limits(int max_followers, int snapshot_max_concurrent, int snapshot_bwlimit_kbps, string& err);
	// "host" of a dial label "host:port"
	static string label_host(const string& label);
	// address of the peer of an accepted inet connection ("" for any other
	// kind of connection, which is therefore never external). A connection this
	// master DIALED is labelled with the dial destination instead (the address
	// a NAT may rewrite is not what the registration names).
	static string peer_address(const shared_connection& c);

	// Whether this node is currently a partition master. Only a master exports
	// the per-peer series. Becoming master (non-master -> master) starts the
	// untouched clock of every record at `now` (term_started_at = now,
	// last_contact = 0, counters kept); ever_contacted and last_contact_age
	// therefore mean "in this master term". Losing mastership hides the series.
	// `partition` is the partition this node is master of (-1 when it is not).
	void note_master(bool master, time_t now = time(NULL), int partition = -1, uint64_t map_version = 0);
	// the version of the node map of the last note_master (0 = not told): read by the master listener it calls
	uint64_t last_map_version();
	// Told after every note_master (outside the registry's lock, never blocking): flared's reverse
	// dial starts and stops its connections with it.
	void set_master_listener(master_listener l);
	bool is_master();
	// a snapshot serve is in flight for any peer
	bool snapshot_active();

	// Reverse dial (external-follower-dial): this master's connection to the
	// peer `peer` (the dial host as configured) is adopted / gone, or a dial
	// attempt failed. No-ops for a peer that is not configured. A dial
	// connection is counted like any other external follower.
	void note_dial(const string& peer, bool connected);
	void note_dial_failure(const string& peer);
	// The standby process at this destination follows another partition than this master's (one process per
	// partition on one host: every master dials every process). Not a failure: its series is not exported by this
	// master (it would be a follower that never contacts, and alert as one) until this node becomes master again
	// or the destination is adopted.
	void note_dial_unserved(const string& peer);
	// Losing mastership closes every dial connection
	void note_dials_closed();

	// Tail drain (see retire_record): `reason` is retire_reason_name(). begin = the pin was taken; end = it was
	// released (an end without a begin counts too: the lsn limit refuses a tail before any pin).
	void note_retire_begin(const string& peer);
	void note_retire_end(const string& peer, const string& reason, uint64_t duration_ms, bool had_begun);
	vector<retire_record> get_retire_records();
	// "<field>" -> value for one record (op_stats prefixes "external_follower_retire.<peer>.")
	static vector<pair<string, uint64_t> > retire_stats(const retire_record& r);

	bool configured();
	bool is_external(const string& peer);

	enum admit_result { admit_not_external = 0, admit_ok, admit_follower_limit };
	// Registers contact from `peer`; refuses a new external follower once
	// max_followers distinct ones are active.
	admit_result admit(const string& peer, time_t now);

	// Clamp the client-requested slice to the per-response caps. A cap also
	// bounds a request for "unbounded" (0). No-op for a peer that is not external.
	void clamp_wal_request(const string& peer, uint64_t& max_batches, uint64_t& max_response_bytes);
	void note_wal_request(const string& peer, uint64_t cursor_lsn, uint64_t source_lsn, time_t now);
	void note_lsn_purged(const string& peer);

	// Snapshot serves. begin returns false when the serve must be refused
	// (over the concurrency cap). end must follow every successful begin.
	bool snapshot_begin(const string& peer, time_t now = time(NULL));
	void snapshot_end(const string& peer, bool ok, uint64_t bytes, uint64_t seconds, time_t now = time(NULL));
	// The live numbers of the transfer being served (reset by snapshot_begin and snapshot_end; snapshot_bytes
	// above still only grows when a serve ENDS). offer = the checkpoint's size is known; progress = bytes sent so
	// far. The caller reports at most about once a second (each call takes the registry's lock).
	void snapshot_offer(const string& peer, uint64_t total_bytes);
	// The serve reads every file twice (a CRC pass, then the stream): the work is checked + sent out of 2 x total.
	// checked = bytes read by the CRC passes so far; the 2-argument form leaves it as it was.
	void snapshot_progress(const string& peer, uint64_t sent_bytes);
	void snapshot_progress(const string& peer, uint64_t sent_bytes, uint64_t checked_bytes);
	// effective bandwidth for an external peer: the smaller non-zero of the
	// node's cap and the external cap (0 = unlimited)
	uint64_t snapshot_bwlimit_kbps(const string& peer, uint64_t node_kbps);

	// The records to export: empty unless this node is a master; a dial destination that does not follow this
	// master's partition (note_dial_unserved) is left out.
	vector<record> get_records();
	// The "external_follower.<peer>.<field>" stats of one record (without the
	// prefix). A never-contacted peer has ever_contacted 0 and an age counted
	// from the start of the master term; while a snapshot is being served the
	// age is 0 (the serve is contact).
	static vector<pair<string, uint64_t> > record_stats(const record& r, time_t now);
};

}	// namespace flare
}	// namespace gree

#endif	// EXTERNAL_FOLLOWER_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
