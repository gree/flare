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
 *	external_follower.cc
 */
#include "external_follower.h"
#include "connection_tcp.h"

namespace gree {
namespace flare {

external_follower_registry::external_follower_registry(): _master(false) {
	pthread_mutex_init(&this->_mutex, NULL);
}

external_follower_registry::~external_follower_registry() {
	pthread_mutex_destroy(&this->_mutex);
}

external_follower_registry& external_follower_registry::instance() {
	static external_follower_registry r;
	return r;
}

void external_follower_registry::configure(const config& c, time_t now) {
	pthread_mutex_lock(&this->_mutex);
	this->_config = c;
	// records follow the configured set: drop unlisted ones, seed the missing
	for (map<string, record>::iterator it = this->_records.begin(); it != this->_records.end();) {
		if (c.peers.count(it->first) == 0) {
			this->_records.erase(it++);
		} else {
			++it;
		}
	}
	for (set<string>::const_iterator p = c.peers.begin(); p != c.peers.end(); ++p) {
		record& rec = this->_records[*p];
		rec.peer = *p;
		if (rec.term_started_at == 0) {
			rec.term_started_at = now;
		}
		rec.dial = c.dial_hosts.count(*p) > 0;
		if (!rec.dial) {
			rec.dial_connected = 0;
		}
	}
	pthread_mutex_unlock(&this->_mutex);
}

void external_follower_registry::reset() {
	pthread_mutex_lock(&this->_mutex);
	this->_config = config();
	this->_records.clear();
	this->_master = false;
	this->_listener = master_listener();
	pthread_mutex_unlock(&this->_mutex);
}

void external_follower_registry::set_master_listener(master_listener l) {
	pthread_mutex_lock(&this->_mutex);
	this->_listener = l;
	pthread_mutex_unlock(&this->_mutex);
}

void external_follower_registry::note_master(bool master, time_t now, int partition) {
	pthread_mutex_lock(&this->_mutex);
	if (master && !this->_master) {
		for (map<string, record>::iterator i = this->_records.begin(); i != this->_records.end(); ++i) {
			i->second.term_started_at = now;
			i->second.last_contact = 0;
			// the positions were observed in the previous term, against another
			// history: lag is 0 until the follower asks this master again
			i->second.cursor_lsn = 0;
			i->second.source_lsn = 0;
		}
	}
	this->_master = master;
	const master_listener l = this->_listener;
	pthread_mutex_unlock(&this->_mutex);
	if (l) {
		l(master, master ? partition : -1);
	}
}

bool external_follower_registry::is_master() {
	pthread_mutex_lock(&this->_mutex);
	const bool r = this->_master;
	pthread_mutex_unlock(&this->_mutex);
	return r;
}

bool external_follower_registry::snapshot_active() {
	pthread_mutex_lock(&this->_mutex);
	bool r = false;
	for (map<string, record>::const_iterator i = this->_records.begin(); i != this->_records.end(); ++i) {
		if (i->second.snapshots_active > 0) {
			r = true;
		}
	}
	pthread_mutex_unlock(&this->_mutex);
	return r;
}

bool external_follower_registry::validate_limits(int max_followers, int snapshot_max_concurrent, int snapshot_bwlimit_kbps, string& err) {
	if (max_followers < 0) {
		err = "external-follower-max-followers must be >= 0";
		return false;
	}
	if (snapshot_max_concurrent < 0) {
		err = "external-follower-snapshot-max-concurrent must be >= 0";
		return false;
	}
	if (snapshot_bwlimit_kbps < 0) {
		err = "external-follower-snapshot-bwlimit must be >= 0";
		return false;
	}
	return true;
}

set<string> external_follower_registry::parse_peers(const string& list) {
	set<string> r;
	string cur;
	for (size_t i = 0; i <= list.size(); i++) {
		const char ch = i < list.size() ? list[i] : ',';
		if (ch == ',' || ch == ' ' || ch == '\t' || ch == ';') {
			if (!cur.empty()) {
				r.insert(cur);
				cur.clear();
			}
		} else {
			cur += ch;
		}
	}
	return r;
}

void external_follower_registry::note_dial(const string& peer, bool connected) {
	pthread_mutex_lock(&this->_mutex);
	map<string, record>::iterator it = this->_records.find(peer);
	if (it != this->_records.end() && it->second.dial) {
		it->second.dial_connected = connected ? 1 : 0;
	}
	pthread_mutex_unlock(&this->_mutex);
}

void external_follower_registry::note_dial_failure(const string& peer) {
	pthread_mutex_lock(&this->_mutex);
	map<string, record>::iterator it = this->_records.find(peer);
	if (it != this->_records.end() && it->second.dial) {
		it->second.dial_failures++;
		it->second.dial_connected = 0;
	}
	pthread_mutex_unlock(&this->_mutex);
}

void external_follower_registry::note_dials_closed() {
	pthread_mutex_lock(&this->_mutex);
	for (map<string, record>::iterator i = this->_records.begin(); i != this->_records.end(); ++i) {
		i->second.dial_connected = 0;
	}
	pthread_mutex_unlock(&this->_mutex);
}

string external_follower_registry::peer_address(const shared_connection& c) {
	const connection_tcp* t = dynamic_cast<const connection_tcp*>(c.get());
	if (t == NULL) {
		return "";
	}
	if (!t->get_dial_label().empty()) {
		return t->get_dial_label();
	}
	const string p = t->get_peer();		// "ip:port"
	const size_t colon = p.rfind(':');
	return colon == string::npos ? p : p.substr(0, colon);
}

bool external_follower_registry::configured() {
	pthread_mutex_lock(&this->_mutex);
	const bool r = !this->_config.peers.empty();
	pthread_mutex_unlock(&this->_mutex);
	return r;
}

bool external_follower_registry::is_external(const string& peer) {
	if (peer.empty()) {
		return false;
	}
	pthread_mutex_lock(&this->_mutex);
	const bool r = this->_config.peers.count(peer) > 0;
	pthread_mutex_unlock(&this->_mutex);
	return r;
}

external_follower_registry::admit_result external_follower_registry::admit(const string& peer, time_t now) {
	if (!this->is_external(peer)) {
		return admit_not_external;
	}
	pthread_mutex_lock(&this->_mutex);
	map<string, record>::iterator it = this->_records.find(peer);
	const bool known_active = it != this->_records.end() && it->second.last_contact > 0
		&& now - it->second.last_contact <= kActiveWindowSec;
	admit_result r = admit_ok;
	if (!known_active && it != this->_records.end() && it->second.snapshots_active > 0) {
		// a serve in flight keeps its slot
	} else if (!known_active) {
		unsigned active = 0;
		for (map<string, record>::const_iterator i = this->_records.begin(); i != this->_records.end(); ++i) {
			if (i->first != peer && ((i->second.last_contact > 0 && now - i->second.last_contact <= kActiveWindowSec)
					|| i->second.snapshots_active > 0)) {
				active++;
			}
		}
		if (this->_config.max_followers > 0 && active >= this->_config.max_followers) {
			r = admit_follower_limit;
		}
	}
	record& rec = this->_records[peer];
	rec.peer = peer;
	if (r == admit_ok) {
		rec.last_contact = now;
	} else {
		rec.wal_refused++;
	}
	pthread_mutex_unlock(&this->_mutex);
	return r;
}

void external_follower_registry::clamp_wal_request(const string& peer, uint64_t& max_batches, uint64_t& max_response_bytes) {
	if (!this->is_external(peer)) {
		return;
	}
	pthread_mutex_lock(&this->_mutex);
	const uint64_t cb = this->_config.wal_max_batches;
	const uint64_t cy = this->_config.wal_max_response_bytes;
	pthread_mutex_unlock(&this->_mutex);
	if (cb > 0 && (max_batches == 0 || max_batches > cb)) {
		max_batches = cb;
	}
	if (cy > 0 && (max_response_bytes == 0 || max_response_bytes > cy)) {
		max_response_bytes = cy;
	}
}

void external_follower_registry::note_wal_request(const string& peer, uint64_t cursor_lsn, uint64_t source_lsn, time_t now) {
	if (!this->is_external(peer)) {
		return;
	}
	pthread_mutex_lock(&this->_mutex);
	record& rec = this->_records[peer];
	rec.peer = peer;
	rec.cursor_lsn = cursor_lsn;
	rec.source_lsn = source_lsn;
	rec.last_contact = now;
	rec.wal_requests++;
	pthread_mutex_unlock(&this->_mutex);
}

void external_follower_registry::note_lsn_purged(const string& peer) {
	if (!this->is_external(peer)) {
		return;
	}
	pthread_mutex_lock(&this->_mutex);
	this->_records[peer].lsn_purged++;
	pthread_mutex_unlock(&this->_mutex);
}

bool external_follower_registry::snapshot_begin(const string& peer, time_t now) {
	if (!this->is_external(peer)) {
		return true;
	}
	pthread_mutex_lock(&this->_mutex);
	unsigned active = 0;
	for (map<string, record>::const_iterator i = this->_records.begin(); i != this->_records.end(); ++i) {
		active += i->second.snapshots_active;
	}
	record& rec = this->_records[peer];
	rec.peer = peer;
	bool ok = true;
	if (this->_config.snapshot_max_concurrent > 0 && active >= this->_config.snapshot_max_concurrent) {
		rec.snapshot_refused++;
		ok = false;
	} else {
		rec.snapshots_active++;
		rec.last_contact = now;		// a serve is contact
	}
	pthread_mutex_unlock(&this->_mutex);
	return ok;
}

void external_follower_registry::snapshot_end(const string& peer, bool ok, uint64_t bytes, uint64_t seconds, time_t now) {
	if (!this->is_external(peer)) {
		return;
	}
	pthread_mutex_lock(&this->_mutex);
	record& rec = this->_records[peer];
	if (rec.snapshots_active > 0) {
		rec.snapshots_active--;
	}
	if (ok) {
		rec.snapshot_count++;
	} else {
		rec.snapshot_failed++;
	}
	rec.snapshot_bytes += bytes;
	rec.snapshot_seconds += seconds;
	rec.snapshot_last_seconds = seconds;
	rec.last_contact = now;
	pthread_mutex_unlock(&this->_mutex);
}

uint64_t external_follower_registry::snapshot_bwlimit_kbps(const string& peer, uint64_t node_kbps) {
	if (!this->is_external(peer)) {
		return node_kbps;
	}
	pthread_mutex_lock(&this->_mutex);
	const int ext = this->_config.snapshot_bwlimit_kbps;
	pthread_mutex_unlock(&this->_mutex);
	if (ext <= 0) {
		return node_kbps;
	}
	return (node_kbps == 0 || static_cast<uint64_t>(ext) < node_kbps) ? static_cast<uint64_t>(ext) : node_kbps;
}

vector<external_follower_registry::record> external_follower_registry::get_records() {
	vector<record> v;
	pthread_mutex_lock(&this->_mutex);
	if (this->_master) {
		for (map<string, record>::const_iterator i = this->_records.begin(); i != this->_records.end(); ++i) {
			v.push_back(i->second);
		}
	}
	pthread_mutex_unlock(&this->_mutex);
	return v;
}

vector<pair<string, uint64_t> > external_follower_registry::record_stats(const record& r, time_t now) {
	vector<pair<string, uint64_t> > v;
	const time_t since = r.last_contact > 0 ? r.last_contact : r.term_started_at;
	const uint64_t age = r.snapshots_active > 0 ? 0 : static_cast<uint64_t>(now > since ? now - since : 0);
	v.push_back(make_pair("cursor_lsn", r.cursor_lsn));
	v.push_back(make_pair("source_lsn", r.source_lsn));
	v.push_back(make_pair("lag", r.source_lsn > r.cursor_lsn ? r.source_lsn - r.cursor_lsn : static_cast<uint64_t>(0)));
	v.push_back(make_pair("ever_contacted", static_cast<uint64_t>(r.last_contact > 0 ? 1 : 0)));
	v.push_back(make_pair("last_contact_age_sec", age));
	v.push_back(make_pair("wal_requests", r.wal_requests));
	v.push_back(make_pair("wal_refused", r.wal_refused));
	v.push_back(make_pair("lsn_purged", r.lsn_purged));
	v.push_back(make_pair("snapshot_count", r.snapshot_count));
	v.push_back(make_pair("snapshot_failed", r.snapshot_failed));
	v.push_back(make_pair("snapshot_refused", r.snapshot_refused));
	v.push_back(make_pair("snapshot_bytes", r.snapshot_bytes));
	v.push_back(make_pair("snapshot_seconds", r.snapshot_seconds));
	v.push_back(make_pair("snapshot_last_seconds", r.snapshot_last_seconds));
	if (r.dial) {
		v.push_back(make_pair("dial_connected", static_cast<uint64_t>(r.dial_connected)));
		v.push_back(make_pair("dial_failures", r.dial_failures));
	}
	return v;
}

}	// namespace flare
}	// namespace gree
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
