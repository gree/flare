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
 *	storage.h
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#ifndef	STORAGE_H
#define	STORAGE_H

#include "tcutil.h"

#include "logger.h"
#include "storage_listener.h"
#include "util.h"

#include <libhashkit/hashkit.h>
#include <zlib.h>

using namespace std;

namespace gree {
namespace flare {

// Forward declarations
class binary_request_header;
class binary_response_header;

/**
 *	storage class
 */
class storage {
public:
	/** true while a restore holds the destination: client writes are refused (restore_in_progress) */
	virtual bool is_restore_reserved() { return false; }

	enum 									option {
		option_none				= 0,
		option_noreply		= 0x01,
		option_sync				= 0x01 << 1,
		option_async			= 0x01 << 2,
	};

	enum									behavior {
		behavior_skip_lock 			= 0x01,
		behavior_skip_timestamp = 0x01 << 1,
		behavior_skip_version 	= 0x01 << 2,
		behavior_version_equal	= 0x01 << 3,
		behavior_add						= 0x01 << 4,
		behavior_replace				= 0x01 << 5,
		behavior_cas						= 0x01 << 6,
		behavior_append					= 0x01 << 7,
		behavior_prepend				= 0x01 << 8,
		behavior_dump						= 0x01 << 9,
		behavior_touch					= 0x01 << 10,
		// get(): a read the store failed (an I/O error, a record it cannot
		// decode) returns -1 with result_none instead of result_not_found +
		// 0, so a caller that acts on "not found" (a seed skipping a key,
		// retracting it on the destination) can tell it from a real absence
		behavior_read_error			= 0x01 << 11,
		// This node DECIDES the write (it is the master of the key's
		// partition, for a client's write): a stored value over
		// entry::max_client_data_size is refused with result_too_large before
		// anything is written. For append/prepend the size that counts is the
		// merged result. Never set for a replicated, dump or WAL-applied
		// write: a replica must keep what its master accepted.
		behavior_cap_value			= 0x01 << 12,
	};

	enum									result {
		result_none						= 0,
		result_stored					= 16,
		result_not_stored,
		result_exists,
		result_not_found,
		result_deleted,
		result_found,
		result_touched,
		// behavior_cap_value: the value (for append/prepend, the merged one)
		// is over entry::max_client_data_size; nothing was written
		result_too_large,
	};

	enum									type {
		type_tch,
		type_tcb,
		type_kch,
		type_rocksdb,
	};

	enum									capability {
		capability_prefix_search,
		capability_list,
	};

	enum									compress {
		compress_none,
		compress_deflate,
		compress_bz2,
		compress_tcbs,
	};

	enum									hash_algorithm {
		hash_algorithm_simple = 0,
		hash_algorithm_bitshift,
		hash_algorithm_crc32,
		hash_algorithm_adler32,
		hash_algorithm_murmur,
		hash_algorithm_jenkins,
	};

	enum									parse_type {
		parse_type_set,
		parse_type_cas,
		parse_type_get,
		parse_type_delete,
		parse_type_touch,
	};

	enum									response_type {
		response_type_get,
		response_type_gets,
		response_type_dump,
	};

	enum									iteration {
		iteration_error = -1,
		iteration_end = 0,
		iteration_continue,
	};

	typedef struct 				_entry {
		string							key;
		uint32_t						flag;
		time_t							expire;
		uint64_t						size;
		uint64_t						version;
		uint32_t						option;
		shared_byte					data;
		// ORDER LABEL (SAF-10): the source's own commit position for this
		// change, captured INSIDE the key's critical section by every path
		// that can change a key. It orders two deliveries of the same key
		// against each other across the forwarding and WAL paths; it is not
		// a change identifier and not a position (it can be inflated by
		// other keys' writes committed between our write and our read).
		// In-memory only: never serialized into the value header.
		uint64_t						seq_label;
		// REPLICATION TAG (SAF-10b stage 3), wire form "rl=<epoch>/<label>".
		// Present on a forwarded change whose source could identify itself;
		// empty means "no identity travelled with this change", and the
		// receiver then applies it the way it always has. Never serialized
		// into the value header either.
		string							repl_tag;

		static const int				header_size = sizeof(uint32_t) + sizeof(time_t) + sizeof(uint64_t) + sizeof(uint64_t);
		// the protocol limit: what a replicated, proxied-to-replica, dump or WAL
		// apply path still takes (it must keep what an older master accepted)
		static const uint64_t		max_data_size = 2147483647;
		// the largest value a node accepts as the deciding master (a client's
		// write, an append/prepend result included): 256 MiB. See
		// op_repl_sync_wal::kCatchUpSliceBytes for the bound it gives the
		// rebuild catch-up (one write <= this + metadata).
		static const uint64_t		max_client_data_size = 256ULL * 1024 * 1024;

		_entry() { flag = expire = size = version = option = 0; seq_label = 0; };

		bool is_data_available() const { return this->data.get() != NULL; };

		inline int get_key_hash_value(const char* p, hash_algorithm h) const {
			int r = 0;
			switch (h) {
			case hash_algorithm_simple:
				while (*p) {
					r += static_cast<int>(*p);
					p++;
				}
				break;
			case hash_algorithm_bitshift:
				r = 19790217;
				while (*p) {
					r = (r << 5) + (r << 2) + r + static_cast<int>(*p);
					p++;
				}
				break;
			case hash_algorithm_crc32:
				// Note that the result value isn't crc32 because this function returns 31-bit value.
				// The initial value of crc32 is 0.
				r = crc32(crc32(0L, Z_NULL, 0), (const Bytef*)p, strlen(p));
				break;
			case hash_algorithm_adler32:
				// Note that the result value isn't adler32 because this function returns 31-bit value.
				// The initial value of alder is 1.
				r = adler32(adler32(0L, Z_NULL, 0), (const Bytef*)p, strlen(p));
				break;
			case hash_algorithm_murmur:
				r = libhashkit_murmur(p, strlen(p));
				break;
			case hash_algorithm_jenkins:
				r = libhashkit_jenkins(p, strlen(p));
				break;
			}
			if (r < 0) {
				r *= -1;
			}
			return r;
		}

		inline int get_key_hash_value(hash_algorithm h) const {
			return this->get_key_hash_value(this->key.c_str(), h);
		}

		int parse(const char* p, parse_type t);
		int parse(const binary_request_header& header, const char* body);
		
		int response(char** p, int& len, response_type t) const;
		int response(binary_response_header& header, char** body, bool prepend_key = false) const;
	} entry;

protected:
	bool									_open;
	string								_data_dir;
	string								_data_path;
	int										_mutex_slot_size;
	pthread_rwlock_t*			_mutex_slot;
	bool									_iter_lock;
	pthread_mutex_t				_mutex_iter_lock;
	int										_header_cache_size;
	TCMAP*								_header_cache_map;
	pthread_rwlock_t			_mutex_header_cache_map;
	storage_listener*			_listener;
	pthread_rwlock_t			_mutex_wholelock;

public:
	storage(string data_dir, int mutex_slot_size, int header_cache_size);
	virtual ~storage();

	virtual int open() = 0;
	virtual int close() = 0;
	virtual int set(entry& e, result& r, int b = 0) = 0;
	virtual int incr(entry& e, uint64_t value, result& r, bool increment, int b = 0) = 0;
	virtual int get(entry& e, result& r, int b = 0) = 0;
	virtual int remove(entry& e, result& r, int b = 0) = 0;
	virtual int truncate(int b = 0) = 0;
	virtual int iter_begin() = 0;
	virtual iteration iter_next(string& key) = 0;
	virtual int iter_end() = 0;
	virtual uint32_t count() = 0;
	virtual uint64_t size() = 0;
	virtual int get_key(string key, int limit, vector<string>& r) { return -1; };

	// Physically reap entries whose expire is in the past. Chunked so the
	// caller can throttle a full-keyspace sweep: scans up to max_scan keys
	// whose key is > after_key (empty = from the start), deletes the expired
	// ones, sets last_key to the last key visited and more=true if further
	// chunks remain. scanned/reaped are per-call counts. The deletes go
	// through the normal write path (never a compaction filter, whose drops
	// bypass the WAL and diverge followers). NOTE: a storage-level remove is
	// LOCAL — live slaves are fed by op-level proxying, and WAL sync only runs
	// at reconstruction — so the caller (handler_reaper) must replicate each
	// reaped key itself: pass `reaped_entries` to receive (key, version) of
	// every key actually deleted, and forward them as version-carrying
	// deletes exactly like a client delete. Default: not supported.
	virtual int reap_expired(time_t now, uint32_t max_scan, const string& after_key,
			string& last_key, bool& more, uint32_t& scanned, uint32_t& reaped,
			vector<entry>* reaped_entries = NULL) {
		(void)now; (void)max_scan; (void)after_key; (void)last_key; (void)more;
		(void)scanned; (void)reaped; (void)reaped_entries;
		return -1;
	}

	virtual void set_listener(storage_listener* l) { this->_listener = l; };

	// Filesystem usage of the data dir (statvfs; 0 on error). On a tmpfs
	// cluster this is RAM the dataset occupies — the quantity that drives
	// the pod's memory limit and that container-level memory metrics
	// (working_set of the flared container) do NOT show. Exported via
	// `stats` -> /metrics as flare_node_data_dir_{used,capacity}_bytes.
	virtual uint64_t get_data_dir_used_bytes();
	virtual uint64_t get_data_dir_capacity_bytes();

	virtual type get_type() = 0;
	virtual bool is_capable(capability c) = 0;

	// Replication-cursor / lineage accessors. Meaningful only for WAL-capable
	// backends (storage_rocksdb overrides these); the base defaults let
	// backend-agnostic callers (e.g. cluster::_shift_node_role) query them via
	// a storage* without pulling in backend-specific headers. Non-WAL backends
	// report 0, so cursor-vs-sequence logic is a safe no-op there.
	virtual uint64_t get_repl_last_lsn() { return 0; }
	virtual int set_repl_last_lsn(uint64_t lsn) { return 0; }
	virtual uint64_t get_latest_sequence_number() { return 0; }

	// GENERATIONS (SAF-10, design §3.1). Two tokens with different jobs:
	//  - source epoch: identifies the MASTER'S HISTORY, i.e. the sequence
	//    space order labels live in. Advanced on promotion, on a replacement
	//    of this node's history (snapshot swap, hard reset) and on a bulk
	//    operation that rewrites it (truncate / flush_all). NOT advanced by
	//    an ordinary process restart, which keeps the same DB and sequence
	//    space, so a follower can reconnect and resume from its cursor.
	//  - receiver incarnation: identifies THIS NODE'S COPY. Advanced
	//    whenever the local DB is replaced, so deliveries and streams issued
	//    against the previous copy can be refused. Also not advanced by a
	//    plain restart.
	// Non-WAL backends report 0 and the callers treat that as "no
	// generations" (today's behaviour).
	// Both are OPAQUE IDENTITIES compared for equality, never ordered: a
	// per-node counter cannot distinguish two histories that advanced the
	// same number of times (sequential promotion of two different copies
	// would produce the same value for unrelated sequence spaces), so each
	// value carries a freshly minted token. An empty string means
	// "unavailable" — the node could not establish or persist its
	// generations — and every replication path must refuse to serve or
	// accept on that, rather than assuming a default.
	// Apply a forwarded change that carries a replication identity
	// ("rl=<epoch>/<label>", SAF-10b stage 3) through the COMMON APPLY RULE,
	// so it is ordered against the same change arriving through the WAL
	// stream instead of overwriting whatever is there. Backends without a
	// replication identity return identified_unsupported and the caller does
	// what it always did.
	enum identified_apply {
		identified_unsupported = -1,	// backend cannot order changes: fall back
		identified_applied = 0,			// written
		identified_skipped,				// already has this change or a newer one
		identified_refused,				// not following this history / not this copy
		// the copy follows ANOTHER history (its epoch differs) and the change
		// is an ordinary key: the copy is being rebuilt. INVARIANT that makes
		// refusing it safe: a copy accepts an epoch only through adopt_history
		// followed by a WAL catch-up (or a WAL reconstruction), so a change
		// refused here that is not in the snapshot/dump comes back from the
		// master's WAL (purged WAL -> needs_rebuild). Malformed tags, reserved
		// keys, incarnation refusals and an unavailable epoch stay
		// identified_refused.
		identified_refused_history,
		identified_error,				// storage failure; nothing written
	};
	virtual int apply_identified_change(const string& tag, entry& e, bool is_delete) {
		(void)tag; (void)e; (void)is_delete;
		return identified_unsupported;
	}

	virtual string get_source_epoch() { return ""; }
	virtual string get_incarnation() { return ""; }
	// 0 on success, -1 when the new value could not be persisted. A failure
	// leaves the node with UNAVAILABLE generations (fail closed).
	// `reason` is recorded with the new epoch: "promotion" or "bulk"
	// (truncate / flush_all). It lets a repair tell a legitimately emptied
	// source from an empty copy that was promoted (SAF-08).
	virtual int advance_source_epoch(const char* reason = "unspecified") { (void)reason; return 0; }
	// History continuation across an ordered handover (storage_rocksdb):
	// a map was accepted whose master of `partition` is `master_key` ("" =
	// none) — a prepared replica commits when it is the prepared successor
	// and discards when it is another node. A promotion to master of
	// `partition`: 1 = a prepared history was committed (the caller does not
	// advance the epoch again), 0 = none, -1 = it could not be committed.
	virtual int history_on_map(int partition, const string& master_key, const string& own_key, uint64_t map_version) {
		(void)partition; (void)master_key; (void)own_key; (void)map_version; return 0;
	}
	virtual int history_on_promotion(int partition, const string& own_key, uint64_t map_version) {
		(void)partition; (void)own_key; (void)map_version; return 0;
	}
	// true while this copy holds a prepared history continuation as a
	// replica (prepared, not yet committed or discarded): its follower must
	// not be started toward another source meanwhile (the commit decides the
	// epoch, master_id and cursor the new follower starts from)
	virtual bool history_replica_pending() { return false; }
	// the same question for a follower about to start toward `source_key`: an
	// open (not yet sealed) record of the 100 ms window forbids only the
	// successor as a source (the old master's history is still the one followed)
	// the 100 ms window's map gate (see storage_rocksdb): "" = admit
	virtual string history_map_gate(uint64_t gen, const string& hid, bool is_master_in_map) {
		(void)gen; (void)hid; (void)is_master_in_map; return "";
	}
	virtual bool history_follow_blocked(const string& source_key) { (void)source_key; return this->history_replica_pending(); }
	virtual int advance_incarnation() { return 0; }
	virtual int regenerate_master_id() { return 0; }
	// decision 2026-10-08 (flared's own refusal): true when this copy must not
	// serve as a master — being rebuilt, left part-way, quarantined, copy
	// identity records disagree. Non-RocksDB backends never refuse.
	virtual bool promotion_forbidden(std::string& why) { (void)why; return false; }
	// Partition binding (restore provenance): which partition, under which
	// routing layout, this copy's data belongs to. `want` is the binding the
	// accepted node map gives it. Returns 0 (allowed / recorded), 1 (refused:
	// `why` says why), -1 (could not be read or written). Backends without
	// copy evidence allow everything.
	virtual int check_partition_binding(const std::string& want, bool as_master, std::string& why) { (void)want; (void)as_master; (void)why; return 0; }
	// Whether get() may physically delete an entry it finds expired (only the
	// partition master; see storage_rocksdb). Backends without replication
	// ordering ignore it.
	virtual void set_lazy_expiry_delete(bool on) { (void)on; }
	// D7: a new follow generation (stop/start of the WAL follower); 0 = the
	// backend has no continuous follower.
	virtual uint64_t bump_follow_generation() { return 0; }

	static inline int option_cast(string s, option& r) {
		if (s == "") {
			r = option_none;
		} else if (s == "noreply") {
			r = option_noreply;
		} else if (s == "sync") {
			r = option_sync;
		} else if (s == "async") {
			r = option_async;
		} else {
			return -1;
		}
		return 0;
	};

	static inline string option_cast(option r) {
		switch (r) {
		case option_none:
			return "";
		case option_noreply:
			return "noreply";
		case option_sync:
			return "sync";
		case option_async:
			return "async";
		}
		return "";
	};

	static inline int result_cast(string s, result& r) {
		if (s == "") {
			r = result_none;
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
		} else {
			return -1;
		}
		return 0;
	};

	static inline string result_cast(result r) {
		switch (r) {
		case result_none:
			return "";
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
		case result_too_large:
			return "";
		}
		return "";
	};

	static inline int type_cast(string s, type& t) {
		if (s == "tch") {
			t = type_tch;
		} else if (s == "tcb") {
			t = type_tcb;
		} else if (s == "kch") {
			t = type_kch;
		} else if (s == "rocksdb") {
			t = type_rocksdb;
		} else {
			return -1;
		}
		return 0;
	};

	static inline string type_cast(type t) {
		switch (t) {
		case type_tch:
			return "tch";
		case type_tcb:
			return "tcb";
		case type_kch:
			return "kch";
		case type_rocksdb:
			return "rocksdb";
		}
		return "";
	};

	static inline int compress_cast(string s, compress& t) {
		if (s == "") {
			t = compress_none;
		} else if (s == "deflate") {
			t = compress_deflate;
		} else if (s == "bz2") {
			t = compress_bz2;
		} else if (s == "tcbs") {
			t = compress_tcbs;
		} else {
			return -1;
		}
		return 0;
	};

	static inline string compress_cast(compress t) {
		switch (t) {
		case compress_none:
			return "";
		case compress_deflate:
			return "deflate";
		case compress_bz2:
			return "bz2";
		case compress_tcbs:
			return "tcbs";
		}
		return "";
	};

	static inline int hash_algorithm_cast(const string& s, hash_algorithm& t) {
		if (s == "simple") {
			t = hash_algorithm_simple;
		} else if (s == "bitshift") {
			t = hash_algorithm_bitshift;
		} else if (s == "crc32") {
			t = hash_algorithm_crc32;
		} else if (s == "adler32") {
			t = hash_algorithm_adler32;
		} else if (s == "murmur") {
			t = hash_algorithm_murmur;
		} else if (s == "jenkins") {
			t = hash_algorithm_jenkins;
		} else {
			return -1;
		}
		return 0;
	}

	static inline string hash_algorithm_cast(hash_algorithm t) {
		switch (t) {
		case hash_algorithm_simple:
			return "simple";
		case hash_algorithm_bitshift:
			return "bitshift";
		case hash_algorithm_crc32:
			return "crc32";
		case hash_algorithm_adler32:
			return "adler32";
		case hash_algorithm_murmur:
			return "murmur";
		case hash_algorithm_jenkins:
			return "jenkins";
		}
		return "";
	}

protected:
	void inline _mutex_slot_rdlock_all() {
		for (int i = 0; i < this->_mutex_slot_size; i++) {
			pthread_rwlock_rdlock(&this->_mutex_slot[i]);
		}
	}

	void inline _mutex_slot_wrlock_all() {
		for (int i = 0; i < this->_mutex_slot_size; i++) {
			pthread_rwlock_wrlock(&this->_mutex_slot[i]);
		}
	}

	void inline _mutex_slot_unlock_all() {
		for (int i = this->_mutex_slot_size-1; i >= 0; i--) {
			pthread_rwlock_unlock(&this->_mutex_slot[i]);
		}
	}

	virtual int _serialize_header(entry& e, uint8_t* data);
	virtual int _unserialize_header(const uint8_t* data, int data_len, entry& e);
	virtual int _get_header(string key, entry& e) = 0;
	int _set_header_cache(string key, entry& e);

	inline int _get_header_cache(string key, entry& e) {
		log_debug("get header from cache (key=%s)", key.c_str());
		int tmp_len;

		pthread_rwlock_rdlock(&this->_mutex_header_cache_map);

		uint8_t* tmp = (uint8_t*)tcmapget(this->_header_cache_map, key.c_str(), key.size(), &tmp_len);
		if (tmp == NULL) {
			log_debug("no header in cache (key=%s)", key.c_str());
			pthread_rwlock_unlock(&this->_mutex_header_cache_map);
			return 0;
		}
		e.expire = *(reinterpret_cast<time_t*>(tmp));
		e.version = *(reinterpret_cast<uint64_t*>(tmp+sizeof(time_t)));
		log_debug("header from cache (key=%s, expire=%ld, version=%llu)", key.c_str(), e.expire, e.version);

		pthread_rwlock_unlock(&this->_mutex_header_cache_map);

		return 0;
	};

	int _clear_header_cache() {
		pthread_rwlock_wrlock(&this->_mutex_header_cache_map);
		tcmapdel(this->_header_cache_map);
		this->_header_cache_map = tcmapnew();
		pthread_rwlock_unlock(&this->_mutex_header_cache_map);

		return 0;
	};
};

}	// namespace flare
}	// namespace gree

#endif	// STORAGE_H
// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
