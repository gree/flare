/**
 *	left_copy_tail.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, stage 0, V3):
 *	what does the WAL of a copy hold after the sequence L its fence reported?
 *
 *	A fenced old master may rejoin as a replica of the successor only if its copy
 *	is "the successor's prefix up to L" (design §2, P-a and P-b):
 *	  P-a  no user-key operation in (L, latest]
 *	  P-b  L is the last sequence of a WAL batch (never in the middle of one)
 *	       and latest >= L
 *	These are pure functions of what storage_rocksdb::get_updates_since() returns,
 *	so they are kept here without any I/O: the caller reads the WAL and hands the
 *	batches over. NOT wired into flared in stage 0 (nothing calls it but the tests).
 *
 *	How the batches are obtained (the contract the tests pin against a real RocksDB):
 *
 *	    get_updates_since(L, updates, 0, 0, NULL, L)     // the last argument is applied_through
 *
 *	RocksDB starts at the batch that CONTAINS sequence L. With applied_through = L a
 *	batch that ends at or before L is skipped, so
 *	  - nothing comes back when latest == L (the tail is empty and L is a boundary),
 *	  - the first batch is the one starting at L+1 when L is a batch boundary,
 *	  - the first batch starts at or below L when L falls in the middle of a batch
 *	    (that batch is returned whole: its sequence is <= L): not a boundary.
 *
 *	A tail that cannot be judged (a gap, an operation this code does not understand,
 *	a count that does not add up, latest < L) is "unknown": the caller treats it as
 *	HOLD (D12 / D13), never as "only reserved keys".
 */
#ifndef	LEFT_COPY_TAIL_H
#define	LEFT_COPY_TAIL_H

#include <stdint.h>
#include <string>
#include <utility>
#include <vector>

#include <rocksdb/write_batch.h>

namespace gree {
namespace flare {
namespace left_tail {

enum verdict {
	// latest == L: nothing after the fence
	tail_empty = 0,
	// (L, latest] is not empty and every operation is on a reserved key of the
	// default column family
	tail_only_reserved,
	// some operation is on a user key, or in another column family (the
	// replication-metadata family only a replica writes)
	tail_has_user_ops,
	// cannot be judged; `why` says why
	tail_unknown,
};

enum why {
	why_none = 0,
	// latest < L: the copy lost its tail (power loss) or L was never reached
	why_behind,
	// L is in the middle of a batch (first batch starts at or below L)
	why_not_boundary,
	// the batches do not continue each other, or do not start at L+1 / end at latest
	why_gap,
	// Merge / DeleteRange: flare never writes them, nothing can be said of them
	why_unsupported_op,
	// the operations seen do not add up to batch.Count()
	why_count_mismatch,
	// L == 0
	why_bad_input,
};

struct report {
	verdict		v;
	why			w;
	uint64_t	L;
	uint64_t	latest;
	// L is the last sequence of a batch (or latest == L). Meaningful when v != tail_unknown
	// or w is not why_not_boundary / why_gap.
	bool		boundary;
	uint64_t	batches;
	uint64_t	reserved_ops;
	uint64_t	user_ops;
	uint64_t	other_cf_ops;
	std::string	first_user_key;		// the first user key seen, for the alert text
	report(): v(tail_unknown), w(why_none), L(0), latest(0), boundary(false), batches(0),
		reserved_ops(0), user_ops(0), other_cf_ops(0) {}
};

typedef bool (*reserved_pred)(const std::string& key);

namespace detail {

class counter : public rocksdb::WriteBatch::Handler {
public:
	reserved_pred	is_reserved;
	uint64_t		ops;
	uint64_t		reserved_ops;
	uint64_t		user_ops;
	uint64_t		other_cf_ops;
	bool			unsupported;
	std::string		first_user_key;

	explicit counter(reserved_pred p): is_reserved(p), ops(0), reserved_ops(0), user_ops(0),
		other_cf_ops(0), unsupported(false) {}

	void note(uint32_t cf, const rocksdb::Slice& key) {
		this->ops++;
		if (cf != 0) {
			this->other_cf_ops++;
			return;
		}
		const std::string k = key.ToString();
		if (this->is_reserved(k)) {
			this->reserved_ops++;
			return;
		}
		if (this->user_ops == 0) {
			this->first_user_key = k;
		}
		this->user_ops++;
	}
	rocksdb::Status PutCF(uint32_t cf, const rocksdb::Slice& key, const rocksdb::Slice&) override {
		this->note(cf, key);
		return rocksdb::Status::OK();
	}
	rocksdb::Status DeleteCF(uint32_t cf, const rocksdb::Slice& key) override {
		this->note(cf, key);
		return rocksdb::Status::OK();
	}
	rocksdb::Status SingleDeleteCF(uint32_t cf, const rocksdb::Slice& key) override {
		this->note(cf, key);
		return rocksdb::Status::OK();
	}
	rocksdb::Status MergeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) override {
		this->ops++;
		this->unsupported = true;
		return rocksdb::Status::OK();
	}
	rocksdb::Status DeleteRangeCF(uint32_t, const rocksdb::Slice&, const rocksdb::Slice&) override {
		this->ops++;
		this->unsupported = true;
		return rocksdb::Status::OK();
	}
	void LogData(const rocksdb::Slice&) override {}		// consumes no sequence
};

}	// namespace detail

/**
 *	Judge (L, latest] from the batches get_updates_since(L, ..., applied_through = L) returned.
 *	`is_reserved` is storage_rocksdb::is_reserved_key in flared (passed in so this header does
 *	not depend on storage_rocksdb.h).
 */
inline report judge_tail(uint64_t L, uint64_t latest,
		const std::vector<std::pair<uint64_t, rocksdb::WriteBatch> >& batches, reserved_pred is_reserved) {
	report r;
	r.L = L;
	r.latest = latest;
	if (L == 0 || is_reserved == NULL) {
		r.w = why_bad_input;
		return r;
	}
	if (latest < L) {
		r.w = why_behind;
		return r;
	}
	if (latest == L) {
		// everything the copy ever wrote is <= L; a batch returned here would be one that
		// extends past latest, which cannot be
		if (!batches.empty()) {
			r.w = why_gap;
			return r;
		}
		r.v = tail_empty;
		r.boundary = true;
		return r;
	}
	// latest > L: the tail is there, and it starts exactly at L+1
	if (batches.empty()) {
		r.w = why_gap;
		return r;
	}
	if (batches[0].first <= L) {
		r.w = why_not_boundary;
		return r;
	}
	if (batches[0].first != L + 1) {
		r.w = why_gap;
		return r;
	}
	r.boundary = true;
	uint64_t next = L + 1;
	for (size_t i = 0; i < batches.size(); i++) {
		if (batches[i].first != next) {
			r.w = why_gap;
			return r;
		}
		detail::counter c(is_reserved);
		const rocksdb::Status s = batches[i].second.Iterate(&c);
		if (!s.ok() || c.unsupported) {
			r.w = why_unsupported_op;
			return r;
		}
		if (c.ops != batches[i].second.Count()) {
			r.w = why_count_mismatch;
			return r;
		}
		r.batches++;
		r.reserved_ops += c.reserved_ops;
		r.other_cf_ops += c.other_cf_ops;
		if (r.user_ops == 0 && c.user_ops > 0) {
			r.first_user_key = c.first_user_key;
		}
		r.user_ops += c.user_ops;
		next += c.ops;
	}
	if (next != latest + 1) {
		r.w = why_gap;		// the batches stop short of latest (or run past it)
		return r;
	}
	r.v = (r.user_ops > 0 || r.other_cf_ops > 0) ? tail_has_user_ops : tail_only_reserved;
	return r;
}

}	// namespace left_tail
}	// namespace flare
}	// namespace gree

#endif	// LEFT_COPY_TAIL_H
