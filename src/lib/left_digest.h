/**
 *	left_digest.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, section 3.1.1): the canonical,
 *	domain separated encoding and the SHA-256 digests of the evidence chain (d01, d2, dg) and of the
 *	copy state record (section 4.2.1a). Pure functions, no I/O.
 *
 *	enc(kind, fields) =
 *		prefix (ASCII, NUL terminated, one per kind) ||
 *		schema version (1 byte) ||
 *		for every field, in the fixed order of the kind:  tag (1 byte) || len (u32 BE) || value
 *	integers are u64 BE (8 bytes), booleans one byte (0 / 1), strings and ids the UTF-8 bytes as they
 *	are (no normalisation, case matters), a copy id is "<uuid>:<generation>". There is no optional
 *	field: a field without a value is present with len = 0. The tag of a field is its 1-based position
 *	in the kind's table, so a field that is dropped, added or moved changes the encoding (and a new
 *	schema version is needed to change the table). digest = SHA-256(enc).
 *
 *	Every party recomputes a digest from the raw items it holds and compares the 32 bytes; a digest it
 *	was handed is never trusted by itself. boot_id and the pod UID are NOT part of any digest.
 *
 *	The golden vectors in test/lib/left_digest_golden.txt are read by the flared cutter and (later) by
 *	the operator's unit test, so the two languages produce the same 32 bytes.
 */
#ifndef	LEFT_DIGEST_H
#define	LEFT_DIGEST_H

#include <stdint.h>
#include <string.h>
#include <string>
#include <vector>

using namespace std;

namespace gree {
namespace flare {
namespace left_digest {

// ---- SHA-256 (FIPS 180-4) -------------------------------------------------------------------

class sha256_ctx {
public:
	sha256_ctx() { reset(); }
	void reset() {
		static const uint32_t iv[8] = {
			0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
		};
		memcpy(_h, iv, sizeof(_h));
		_len = 0;
		_fill = 0;
	}
	void update(const void* data, size_t n) {
		const uint8_t* p = static_cast<const uint8_t*>(data);
		_len += n;
		while (n > 0) {
			size_t take = 64 - _fill;
			if (take > n) take = n;
			memcpy(_buf + _fill, p, take);
			_fill += take;
			p += take;
			n -= take;
			if (_fill == 64) {
				_block(_buf);
				_fill = 0;
			}
		}
	}
	// the 32 raw bytes
	string final() {
		uint64_t bits = _len * 8;
		uint8_t pad = 0x80;
		update(&pad, 1);
		uint8_t zero = 0;
		while (_fill != 56) {
			update(&zero, 1);
		}
		uint8_t lenb[8];
		for (int i = 0; i < 8; i++) {
			lenb[i] = static_cast<uint8_t>(bits >> (56 - 8 * i));
		}
		update(lenb, 8);
		string out(32, '\0');
		for (int i = 0; i < 8; i++) {
			out[i * 4] = static_cast<char>(_h[i] >> 24);
			out[i * 4 + 1] = static_cast<char>(_h[i] >> 16);
			out[i * 4 + 2] = static_cast<char>(_h[i] >> 8);
			out[i * 4 + 3] = static_cast<char>(_h[i]);
		}
		return out;
	}
private:
	static uint32_t _rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }
	void _block(const uint8_t* b) {
		static const uint32_t k[64] = {
			0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
			0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
			0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
			0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
			0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
			0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
			0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
			0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
		};
		uint32_t w[64];
		for (int i = 0; i < 16; i++) {
			w[i] = (static_cast<uint32_t>(b[i * 4]) << 24) | (static_cast<uint32_t>(b[i * 4 + 1]) << 16)
				| (static_cast<uint32_t>(b[i * 4 + 2]) << 8) | static_cast<uint32_t>(b[i * 4 + 3]);
		}
		for (int i = 16; i < 64; i++) {
			uint32_t s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
			uint32_t s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
			w[i] = w[i - 16] + s0 + w[i - 7] + s1;
		}
		uint32_t a = _h[0], bb = _h[1], c = _h[2], d = _h[3], e = _h[4], f = _h[5], g = _h[6], h = _h[7];
		for (int i = 0; i < 64; i++) {
			uint32_t s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
			uint32_t ch = (e & f) ^ ((~e) & g);
			uint32_t t1 = h + s1 + ch + k[i] + w[i];
			uint32_t s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
			uint32_t maj = (a & bb) ^ (a & c) ^ (bb & c);
			uint32_t t2 = s0 + maj;
			h = g; g = f; f = e; e = d + t1; d = c; c = bb; bb = a; a = t1 + t2;
		}
		_h[0] += a; _h[1] += bb; _h[2] += c; _h[3] += d; _h[4] += e; _h[5] += f; _h[6] += g; _h[7] += h;
	}
	uint32_t _h[8];
	uint64_t _len;
	uint8_t _buf[64];
	size_t _fill;
};

inline string sha256(const string& data) {
	sha256_ctx c;
	c.update(data.data(), data.size());
	return c.final();
}

inline string to_hex(const string& raw) {
	static const char* const d = "0123456789abcdef";
	string out;
	for (size_t i = 0; i < raw.size(); i++) {
		unsigned char ch = static_cast<unsigned char>(raw[i]);
		out += d[ch >> 4];
		out += d[ch & 15];
	}
	return out;
}

// ---- canonical encoding -----------------------------------------------------------------------

static const uint8_t kSchemaVersion = 1;

static const char* const kPrefixD01 = "flare/old-master-continuation/d01/v1";
static const char* const kPrefixD2 = "flare/old-master-continuation/d2/v1";
static const char* const kPrefixDg = "flare/old-master-continuation/dg/v1";
static const char* const kPrefixCopyState = "flare/copy_state/v1";

class encoder {
public:
	explicit encoder(const char* prefix) : _tag(0) {
		_out.assign(prefix);
		_out.push_back('\0');
		_out.push_back(static_cast<char>(kSchemaVersion));
	}
	encoder& str(const string& v) { return _field(v); }
	encoder& u64(uint64_t v) {
		string b(8, '\0');
		for (int i = 0; i < 8; i++) {
			b[i] = static_cast<char>(v >> (56 - 8 * i));
		}
		return _field(b);
	}
	encoder& boolean(bool v) { return _field(string(1, v ? '\1' : '\0')); }
	const string& bytes() const { return _out; }
	string digest() const { return sha256(_out); }
private:
	encoder& _field(const string& v) {
		_tag++;
		_out.push_back(static_cast<char>(_tag));
		uint32_t n = static_cast<uint32_t>(v.size());
		for (int i = 0; i < 4; i++) {
			_out.push_back(static_cast<char>(n >> (24 - 8 * i)));
		}
		_out += v;
		return *this;
	}
	string _out;
	uint8_t _tag;
};

/**
 *	Structural check of an encoding (what a receiver of an encoded blob does before it trusts it):
 *	the prefix of the kind, the schema version, tags 1..n in order with a length that fits, nothing
 *	left over. `fields` is the number of fields the kind has. An unknown version, a missing tag or
 *	trailing bytes is "chain_broken" for the caller.
 */
inline bool check_encoding(const char* prefix, size_t fields, const string& blob, string& why) {
	size_t p = strlen(prefix);
	if (blob.size() < p + 2 || blob.compare(0, p, prefix) != 0 || blob[p] != '\0') {
		why = "prefix";
		return false;
	}
	if (static_cast<uint8_t>(blob[p + 1]) != kSchemaVersion) {
		why = "schema_version";
		return false;
	}
	size_t pos = p + 2;
	for (size_t i = 1; i <= fields; i++) {
		if (pos + 5 > blob.size()) {
			why = "missing_tag";
			return false;
		}
		if (static_cast<uint8_t>(blob[pos]) != i) {
			why = "tag_order";
			return false;
		}
		uint32_t n = 0;
		for (int j = 0; j < 4; j++) {
			n = (n << 8) | static_cast<uint8_t>(blob[pos + 1 + j]);
		}
		pos += 5;
		if (blob.size() - pos < n) {
			why = "length";
			return false;
		}
		pos += n;
	}
	if (pos != blob.size()) {
		why = "trailing";
		return false;
	}
	return true;
}

// ---- the digests (items in the order of section 3.1.1) -----------------------------------------

// d01: H0 and H1 bound together
struct d01_input {
	string hid;
	uint64_t partition;
	uint64_t gen;
	uint64_t leader_epoch;
	uint64_t map_version;
	string from_epoch;			// E
	uint64_t last_lsn;			// L
	string left_copy_id;		// with the generation
	string left_master_id;
	string left_incarnation;
	string succ_master_id;
	string succ_incarnation;
	string succ_copy_id;
	d01_input(): partition(0), gen(0), leader_epoch(0), map_version(0), last_lsn(0) {}
};
static const size_t kD01Fields = 13;

inline encoder encode_d01(const d01_input& in) {
	encoder e(kPrefixD01);
	e.str(in.hid).u64(in.partition).u64(in.gen).u64(in.leader_epoch).u64(in.map_version)
		.str(in.from_epoch).u64(in.last_lsn).str(in.left_copy_id).str(in.left_master_id)
		.str(in.left_incarnation).str(in.succ_master_id).str(in.succ_incarnation).str(in.succ_copy_id);
	return e;
}
inline string d01(const d01_input& in) { return encode_d01(in).digest(); }

// d2: every item of the successor's record (v2), in the record's order
struct d2_input {
	string d01;					// 32 raw bytes
	uint64_t record_version;
	string hid;
	uint64_t partition;
	uint64_t gen;
	uint64_t leader_epoch;
	string from_epoch;			// E
	uint64_t last_lsn;			// L
	string left_copy_id;
	string left_master_id;
	string left_incarnation;
	string to_epoch;			// E'
	uint64_t seq;				// S
	bool caught_up;
	bool completed;
	string master_id;			// master_id'
	string incarnation;			// incarnation'
	string copy_id;				// copy_id'
	uint64_t map_version_c;
	uint64_t committed_at_ms;
	d2_input(): record_version(2), partition(0), gen(0), leader_epoch(0), last_lsn(0), seq(0),
		caught_up(false), completed(false), map_version_c(0), committed_at_ms(0) {}
};
static const size_t kD2Fields = 20;

inline encoder encode_d2(const d2_input& in) {
	encoder e(kPrefixD2);
	e.str(in.d01).u64(in.record_version).str(in.hid).u64(in.partition).u64(in.gen).u64(in.leader_epoch)
		.str(in.from_epoch).u64(in.last_lsn).str(in.left_copy_id).str(in.left_master_id).str(in.left_incarnation)
		.str(in.to_epoch).u64(in.seq).boolean(in.caught_up).boolean(in.completed).str(in.master_id)
		.str(in.incarnation).str(in.copy_id).u64(in.map_version_c).u64(in.committed_at_ms);
	return e;
}
inline string d2(const d2_input& in) { return encode_d2(in).digest(); }

// dg: the operator's grant
struct dg_input {
	string d2;					// 32 raw bytes
	string grant_id;
	uint64_t leader_epoch;
	uint64_t map_version;
	uint64_t expires_ms;
	string left_copy_id;
	string hid;
	dg_input(): leader_epoch(0), map_version(0), expires_ms(0) {}
};
static const size_t kDgFields = 7;

inline encoder encode_dg(const dg_input& in) {
	encoder e(kPrefixDg);
	e.str(in.d2).str(in.grant_id).u64(in.leader_epoch).u64(in.map_version).u64(in.expires_ms)
		.str(in.left_copy_id).str(in.hid);
	return e;
}
inline string dg(const dg_input& in) { return encode_dg(in).digest(); }

// the copy state record (section 4.2.1a): copy_id, kind, E, gen, hid ("-" = none), seq_before, n_ops
struct copy_state_input {
	string copy_id;
	string kind;
	string epoch;
	uint64_t gen;
	string hid;
	uint64_t seq_before;
	uint64_t n_ops;
	copy_state_input(): gen(0), seq_before(0), n_ops(0) {}
};
static const size_t kCopyStateFields = 7;

inline encoder encode_copy_state(const copy_state_input& in) {
	encoder e(kPrefixCopyState);
	e.str(in.copy_id).str(in.kind).str(in.epoch).u64(in.gen).str(in.hid).u64(in.seq_before).u64(in.n_ops);
	return e;
}
inline string copy_state(const copy_state_input& in) { return encode_copy_state(in).digest(); }

}	// namespace left_digest
}	// namespace flare
}	// namespace gree

#endif	// LEFT_DIGEST_H
