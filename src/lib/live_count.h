/**
 *	live_count.h
 *
 *	The durable live-key count, stage S1 (docs/design-durable-key-count.md rev3,
 *	section 8): everything that has to exist in a binary BEFORE any counter
 *	Merge can be emitted. Nothing here emits.
 *
 *	  - the counter namespace (prefix test), shared by every receive path
 *	  - the total merge operator `flare_int64_add` (registered on every open path)
 *	  - the single strip function for batches this node did not build itself
 *	  - the marker column family and the capability it records
 *	  - count_cap: what this binary reports about itself (stats, image label)
 *
 *	The operator name and the byte format are a format contract (RocksDB 8.3.2
 *	does not compare the name at open): test_live_count pins both.
 */
#ifndef	LIVE_COUNT_H
#define	LIVE_COUNT_H

#include <stdint.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <memory>
#include <string>
#include <vector>

#include "count_cap.h"

#include <rocksdb/db.h>
#include <rocksdb/comparator.h>
#include <rocksdb/merge_operator.h>
#include <rocksdb/options.h>
#include <rocksdb/write_batch.h>

namespace gree {
namespace flare {
namespace live_count {

// every key with this prefix is the counter namespace (shards, state, anything
// a later format adds); written ONLY by the storage's own counter routines
static const char* const kCounterPrefix = "__flare_live_count";
static const char* const kCounterStateKey = "__flare_live_count_state";
static const char* const kMergeOperatorName = "flare_int64_add";

// the marker column family (E10, Q11 = option A): created by S2 BEFORE the
// first emission, dropped only after the purge proof. RocksDB 8.3.2 refuses an
// open that does not list it, which stops the flared main open of every older
// tag. Its single row records the capability a reader needs.
static const char* const kMarkerCfName = "__flare_count_v1";
static const char* const kMarkerCapKey = "required_cap";

inline bool is_counter_key(const std::string& key) {
	return key.compare(0, strlen(kCounterPrefix), kCounterPrefix) == 0;
}

/**
 *	The total signed 64-bit add. Values and operands are 8 bytes, little endian.
 *	It never returns false: a wrong size, an overflow or an existing value that is
 *	not 8 bytes yields the sticky sentinel INT64_MIN, which stays INT64_MIN under
 *	any later operand (T0 E5/E6: a false return makes every Get of the key a
 *	Corruption while flush and compaction keep the operands unmerged).
 */
static const int64_t kPoison = INT64_MIN;

inline void put_le64(int64_t v, std::string* out) {
	uint64_t u = static_cast<uint64_t>(v);
	char b[8];
	for (int i = 0; i < 8; i++) {
		b[i] = static_cast<char>((u >> (8 * i)) & 0xff);
	}
	out->assign(b, 8);
}

inline bool get_le64(const rocksdb::Slice& s, int64_t* v) {
	if (s.size() != 8) {
		return false;
	}
	uint64_t u = 0;
	for (int i = 0; i < 8; i++) {
		u |= static_cast<uint64_t>(static_cast<unsigned char>(s.data()[i])) << (8 * i);
	}
	*v = static_cast<int64_t>(u);
	return true;
}

// a + b with poison propagation; `ok` false = the operand was not 8 bytes
inline int64_t add_total(int64_t a, bool a_ok, int64_t b, bool b_ok) {
	if (!a_ok || !b_ok || a == kPoison || b == kPoison) {
		return kPoison;
	}
	int64_t r;
	if (__builtin_add_overflow(a, b, &r)) {
		return kPoison;
	}
	return r;		// a legitimate INT64_MIN IS the sentinel: it is invalid by definition
}

class int64_add_operator : public rocksdb::MergeOperator {
public:
	bool FullMergeV2(const MergeOperationInput& in, MergeOperationOutput* out) const override {
		int64_t acc = 0;
		bool ok = true;
		if (in.existing_value != NULL) {
			ok = get_le64(*in.existing_value, &acc);
		}
		for (size_t i = 0; i < in.operand_list.size(); i++) {
			int64_t d = 0;
			const bool dok = get_le64(in.operand_list[i], &d);
			acc = add_total(acc, ok, d, dok);
			ok = true;			// once folded in, the accumulator is a valid 8 byte value (maybe the sentinel)
		}
		put_le64(ok ? acc : kPoison, &out->new_value);
		return true;
	}
	bool PartialMerge(const rocksdb::Slice&, const rocksdb::Slice& left, const rocksdb::Slice& right,
			std::string* new_value, rocksdb::Logger*) const override {
		int64_t a = 0, b = 0;
		const bool aok = get_le64(left, &a);
		const bool bok = get_le64(right, &b);
		put_le64(add_total(a, aok, b, bok), new_value);
		return true;
	}
	const char* Name() const override { return kMergeOperatorName; }
};

/** The one operator instance every open path registers (default family only). */
inline std::shared_ptr<rocksdb::MergeOperator> merge_operator() {
	static std::shared_ptr<rocksdb::MergeOperator> op(new int64_add_operator());
	return op;
}

/** Register the operator on the options an open uses (idempotent). */
inline void register_merge_operator(rocksdb::Options& o) {
	o.merge_operator = merge_operator();
}

/** The Merge operand of a delta, as the (S2) emitter will build it. */
inline std::string delta_operand(int64_t delta) {
	std::string s;
	put_le64(delta, &s);
	return s;
}

// {{{ batches this node did not build itself
/**
 *	A counter-namespace operation of the DEFAULT family (cf id 0). The same
 *	predicate decides every receive path (wal decoder, delta handlers, tail
 *	rewriter, raw batch strip, archive validator).
 */
inline bool is_counter_op(uint32_t cf, const rocksdb::Slice& key) {
	return cf == 0 && is_counter_key(key.ToString());
}

/** What a walk of a batch found. */
struct batch_scan {
	size_t counter_ops;		// Put/Delete/SingleDelete/Merge on a counter-namespace key
	size_t other_merge;		// a Merge anywhere else
	size_t range_delete;	// any DeleteRange
	size_t merges;			// every Merge (counter namespace or not)
	batch_scan(): counter_ops(0), other_merge(0), range_delete(0), merges(0) {}
};

class scan_handler : public rocksdb::WriteBatch::Handler {
public:
	batch_scan r;
	rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& k, const rocksdb::Slice&) override { if (is_counter_op(cf, k)) r.counter_ops++; return rocksdb::Status::OK(); }
	rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& k) override { if (is_counter_op(cf, k)) r.counter_ops++; return rocksdb::Status::OK(); }
	rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& k) override { if (is_counter_op(cf, k)) r.counter_ops++; return rocksdb::Status::OK(); }
	rocksdb::Status MergeCF(uint32_t cf, const rocksdb::Slice& k, const rocksdb::Slice&) override {
		r.merges++;
		if (is_counter_op(cf, k)) { r.counter_ops++; } else { r.other_merge++; }
		return rocksdb::Status::OK();
	}
	rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) override { r.range_delete++; return rocksdb::Status::OK(); }
	void LogData(const rocksdb::Slice&) override {}
};

inline rocksdb::Status scan_batch(const rocksdb::WriteBatch& b, batch_scan* out) {
	scan_handler h;
	rocksdb::Status s = const_cast<rocksdb::WriteBatch&>(b).Iterate(&h);
	*out = h.r;
	return s;
}

class strip_handler : public rocksdb::WriteBatch::Handler {
public:
	rocksdb::WriteBatch* out;
	rocksdb::ColumnFamilyHandle* cf_default;
	rocksdb::ColumnFamilyHandle* cf_meta;
	size_t stripped;
	std::string bad;
	strip_handler(rocksdb::WriteBatch* o, rocksdb::ColumnFamilyHandle* d, rocksdb::ColumnFamilyHandle* m):
		out(o), cf_default(d), cf_meta(m), stripped(0) {}

	rocksdb::ColumnFamilyHandle* handle(uint32_t cf) {
		if (cf == 0) {
			return this->cf_default;
		}
		if (this->cf_meta != NULL && cf == this->cf_meta->GetID()) {
			return this->cf_meta;
		}
		return NULL;
	}
	rocksdb::Status refuse(const std::string& what) {
		this->bad = what;
		return rocksdb::Status::NotSupported(what);
	}
	rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& k, const rocksdb::Slice& v) override {
		if (is_counter_op(cf, k)) { this->stripped++; return rocksdb::Status::OK(); }
		rocksdb::ColumnFamilyHandle* h = this->handle(cf);
		return h != NULL ? this->out->Put(h, k, v) : this->refuse("put in an unknown column family");
	}
	rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& k) override {
		if (is_counter_op(cf, k)) { this->stripped++; return rocksdb::Status::OK(); }
		rocksdb::ColumnFamilyHandle* h = this->handle(cf);
		return h != NULL ? this->out->Delete(h, k) : this->refuse("delete in an unknown column family");
	}
	rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& k) override {
		if (is_counter_op(cf, k)) { this->stripped++; return rocksdb::Status::OK(); }
		rocksdb::ColumnFamilyHandle* h = this->handle(cf);
		return h != NULL ? this->out->SingleDelete(h, k) : this->refuse("single delete in an unknown column family");
	}
	rocksdb::Status MergeCF(uint32_t cf, const rocksdb::Slice& k, const rocksdb::Slice&) override {
		if (is_counter_op(cf, k)) { this->stripped++; return rocksdb::Status::OK(); }
		return this->refuse("merge outside the counter namespace in a replicated batch");
	}
	rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) override {
		// a range that covers the namespace cannot be told from any other: refused whole
		return this->refuse("DeleteRange in a replicated batch");
	}
	void LogData(const rocksdb::Slice& b) override { this->out->PutLogData(b); }
};

/**
 *	THE strip (design 5.5 rule 1): `out` gets every operation of `in` except the
 *	counter-namespace ones (Put, Delete, SingleDelete, Merge on `__flare_live_count*`
 *	in the default family: the shards AND the state). Any other Merge, any
 *	DeleteRange, an unknown column family: refused. `stripped` counts what was
 *	removed. The result is verified before it is returned: it must hold no
 *	counter-namespace operation (a failure here is a refusal, never a write).
 */
inline rocksdb::Status strip_batch(const rocksdb::WriteBatch& in, rocksdb::WriteBatch* out,
		rocksdb::ColumnFamilyHandle* cf_default, rocksdb::ColumnFamilyHandle* cf_meta,
		size_t* stripped, std::string* why) {
	strip_handler h(out, cf_default, cf_meta);
	rocksdb::Status s = const_cast<rocksdb::WriteBatch&>(in).Iterate(&h);
	if (!s.ok()) {
		if (why != NULL) {
			*why = h.bad.empty() ? s.ToString() : h.bad;
		}
		return s;
	}
	batch_scan after;
	s = scan_batch(*out, &after);
	if (!s.ok() || after.counter_ops != 0 || after.other_merge != 0 || after.range_delete != 0) {
		if (why != NULL) {
			*why = "counter-namespace operation left after the strip";
		}
		return s.ok() ? rocksdb::Status::Corruption("counter-namespace operation left after the strip") : s;
	}
	if (stripped != NULL) {
		*stripped = h.stripped;
	}
	return rocksdb::Status::OK();
}
// }}}

// {{{ marker column family
/**
 *	What a reader needs of the capability recorded in the marker family:
 *	  absent family          -> 0 (no counter was ever emitted by S2)
 *	  family without the row -> 1 (created, the row not yet written: any S1 reader)
 *	  row "<n>"              -> n
 *	  a row that is not a number -> -1 (malformed: fail closed)
 */
inline int marker_required_cap(rocksdb::DB* db, rocksdb::ColumnFamilyHandle* marker) {
	if (marker == NULL) {
		return 0;
	}
	std::string v;
	rocksdb::Status s = db->Get(rocksdb::ReadOptions(), marker, kMarkerCapKey, &v);
	if (s.IsNotFound()) {
		return 1;
	}
	if (!s.ok() || v.empty() || v.size() > 6) {
		return -1;
	}
	int n = 0;
	for (size_t i = 0; i < v.size(); i++) {
		if (v[i] < '0' || v[i] > '9') {
			return -1;
		}
		n = n * 10 + (v[i] - '0');
	}
	return n;
}

/**
 *	The capability the marker records, read through a READ-ONLY open of every
 *	family, so that a refusal leaves the directory byte-identical (the read-write
 *	open replays the WAL into new SSTs and writes a new MANIFEST; a read-only one
 *	replays in memory only). `families` = what ListColumnFamilies returned. need =
 *	0 without the marker family. A failure of the read-only open itself is returned.
 */
inline rocksdb::Status marker_required_cap_readonly(const rocksdb::Options& base, const std::string& dir,
		const std::vector<std::string>& families, int* need) {
	*need = 0;
	bool has = false;
	for (size_t i = 0; i < families.size(); i++) {
		if (families[i] == kMarkerCfName) {
			has = true;
		}
	}
	if (!has) {
		return rocksdb::Status::OK();
	}
	rocksdb::Options ro(base);
	ro.create_if_missing = false;
	ro.merge_operator = merge_operator();
	std::vector<rocksdb::ColumnFamilyDescriptor> all;
	for (size_t i = 0; i < families.size(); i++) {
		all.push_back(rocksdb::ColumnFamilyDescriptor(families[i], rocksdb::ColumnFamilyOptions(ro)));
	}
	std::vector<rocksdb::ColumnFamilyHandle*> h;
	rocksdb::DB* db = NULL;
	rocksdb::Status s = rocksdb::DB::OpenForReadOnly(rocksdb::DBOptions(ro), dir, all, &h, &db);
	if (!s.ok()) {
		return s;
	}
	*need = -1;
	for (size_t i = 0; i < families.size(); i++) {
		if (families[i] == kMarkerCfName) {
			*need = marker_required_cap(db, h[i]);
		}
	}
	for (size_t i = 0; i < h.size(); i++) {
		db->DestroyColumnFamilyHandle(h[i]);
	}
	delete db;
	return rocksdb::Status::OK();
}

/** A reader of capability `cap` may open a DB that needs `required`. */
inline bool reader_may_open(int cap, int required) {
	return required >= 0 && cap >= required;
}
// }}}

}	// namespace live_count
}	// namespace flare
}	// namespace gree

#endif	// LIVE_COUNT_H
