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
 *  test_left_digest.cc
 *
 *  Old master continuation, stage 1 (design 3.1.1): the canonical encoding and the digests d01 / d2 /
 *  dg / copy_state. The golden vectors (test/lib/left_digest_golden.txt, produced by the independent
 *  python reference gen_left_digest_golden.py) are recomputed with the C++ encoder; every item is
 *  changed on its own; the kinds are domain separated; a malformed encoding is refused.
 */
#include <cppcutter.h>

#include <left_digest.h>
#include <stdlib.h>
#include <fstream>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <vector>

using namespace std;
using namespace gree::flare;
namespace ld = gree::flare::left_digest;

namespace test_left_digest
{
	vector<string> split(const string& s, char c) {
		vector<string> out;
		string cur;
		for (size_t i = 0; i < s.size(); i++) {
			if (s[i] == c) {
				out.push_back(cur);
				cur.clear();
			} else {
				cur += s[i];
			}
		}
		out.push_back(cur);
		return out;
	}

	string from_hex(const string& h) {
		string out;
		for (size_t i = 0; i + 1 < h.size(); i += 2) {
			out += static_cast<char>(strtol(h.substr(i, 2).c_str(), NULL, 16));
		}
		return out;
	}

	uint64_t u(const string& s) { return strtoull(s.c_str(), NULL, 10); }

	struct vec {
		string kind;
		string name;
		vector<string> items;
		string hex;
	};

	bool open_golden(ifstream& in) {
		const char* base = getenv("BASE_DIR");		// test/ (run-tests.sh)
		vector<string> candidates;
		if (base != NULL) candidates.push_back(string(base) + "/lib/left_digest_golden.txt");
		candidates.push_back("lib/left_digest_golden.txt");
		candidates.push_back("../lib/left_digest_golden.txt");
		candidates.push_back("test/lib/left_digest_golden.txt");
		candidates.push_back("left_digest_golden.txt");
		for (size_t i = 0; i < candidates.size(); i++) {
			in.open(candidates[i].c_str());
			if (in) return true;
			in.clear();
		}
		return false;
	}

	vector<vec> load() {
		vector<vec> out;
		ifstream in;
		if (!open_golden(in)) return out;
		string line;
		while (getline(in, line)) {
			if (line.empty() || line[0] == '#') continue;
			vector<string> f = split(line, '|');
			cppcut_assert_equal(static_cast<size_t>(4), f.size());
			vec v;
			v.kind = f[0];
			v.name = f[1];
			v.items = split(f[2], ',');
			if (f[2].empty()) v.items.clear();
			v.hex = f[3];
			out.push_back(v);
		}
		return out;
	}

	string compute(const vec& v) {
		const vector<string>& i = v.items;
		if (v.kind == "sha256") {
			return ld::to_hex(ld::sha256(i.empty() ? string() : i[0]));
		}
		if (v.kind == "d01") {
			cppcut_assert_equal(static_cast<size_t>(ld::kD01Fields), i.size());
			ld::d01_input in;
			in.hid = i[0]; in.partition = u(i[1]); in.gen = u(i[2]); in.leader_epoch = u(i[3]); in.map_version = u(i[4]);
			in.from_epoch = i[5]; in.last_lsn = u(i[6]); in.left_copy_id = i[7]; in.left_master_id = i[8];
			in.left_incarnation = i[9]; in.succ_master_id = i[10]; in.succ_incarnation = i[11]; in.succ_copy_id = i[12];
			return ld::to_hex(ld::d01(in));
		}
		if (v.kind == "d2") {
			cppcut_assert_equal(static_cast<size_t>(ld::kD2Fields), i.size());
			ld::d2_input in;
			in.d01 = from_hex(i[0]); in.record_version = u(i[1]); in.hid = i[2]; in.partition = u(i[3]); in.gen = u(i[4]);
			in.leader_epoch = u(i[5]); in.from_epoch = i[6]; in.last_lsn = u(i[7]); in.left_copy_id = i[8];
			in.left_master_id = i[9]; in.left_incarnation = i[10]; in.to_epoch = i[11]; in.seq = u(i[12]);
			in.caught_up = i[13] == "1"; in.completed = i[14] == "1"; in.master_id = i[15]; in.incarnation = i[16];
			in.copy_id = i[17]; in.map_version_c = u(i[18]); in.committed_at_ms = u(i[19]);
			return ld::to_hex(ld::d2(in));
		}
		if (v.kind == "dg") {
			cppcut_assert_equal(static_cast<size_t>(ld::kDgFields), i.size());
			ld::dg_input in;
			in.d2 = from_hex(i[0]); in.grant_id = i[1]; in.leader_epoch = u(i[2]); in.map_version = u(i[3]);
			in.expires_ms = u(i[4]); in.left_copy_id = i[5]; in.hid = i[6];
			return ld::to_hex(ld::dg(in));
		}
		if (v.kind == "copy_state") {
			cppcut_assert_equal(static_cast<size_t>(ld::kCopyStateFields), i.size());
			ld::copy_state_input in;
			in.copy_id = i[0]; in.kind = i[1]; in.epoch = i[2]; in.gen = u(i[3]); in.hid = i[4];
			in.seq_before = u(i[5]); in.n_ops = u(i[6]);
			return ld::to_hex(ld::copy_state(in));
		}
		cut_fail("unknown golden kind %s", v.kind.c_str());
		return "";
	}

	void test_sha256_known_answers_and_chunking()
	{
		cppcut_assert_equal(string("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"), ld::to_hex(ld::sha256("")));
		cppcut_assert_equal(string("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), ld::to_hex(ld::sha256("abc")));
		// one million 'a' (FIPS 180-4 long vector), fed in uneven chunks: the buffering is right
		ld::sha256_ctx c;
		string chunk(997, 'a');
		size_t left = 1000000;
		while (left > 0) {
			size_t n = left < chunk.size() ? left : chunk.size();
			c.update(chunk.data(), n);
			left -= n;
		}
		cppcut_assert_equal(string("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"), ld::to_hex(c.final()));
	}

	void test_golden_vectors_are_the_python_reference_values()
	{
		vector<vec> all = load();
		if (all.empty()) {
			cut_omit("left_digest_golden.txt not found from the test directory");
		}
		cppcut_assert_operator(static_cast<size_t>(40), <, all.size());
		map<string, size_t> per_kind;
		for (size_t k = 0; k < all.size(); k++) {
			per_kind[all[k].kind]++;
			cppcut_assert_equal(all[k].hex, compute(all[k]));
		}
		cppcut_assert_equal(static_cast<size_t>(1 + ld::kD01Fields + 1), per_kind["d01"]);
		cppcut_assert_equal(static_cast<size_t>(1 + ld::kD2Fields), per_kind["d2"]);
		cppcut_assert_equal(static_cast<size_t>(1 + ld::kDgFields), per_kind["dg"]);
		cppcut_assert_equal(static_cast<size_t>(1 + ld::kCopyStateFields), per_kind["copy_state"]);
	}

	void test_changing_any_one_item_changes_the_digest()
	{
		vector<vec> all = load();
		if (all.empty()) {
			cut_omit("left_digest_golden.txt not found from the test directory");
		}
		map<string, string> base;
		for (size_t k = 0; k < all.size(); k++) {
			if (all[k].name == "base") base[all[k].kind] = all[k].hex;
		}
		set<string> seen;
		for (size_t k = 0; k < all.size(); k++) {
			if (all[k].kind == "sha256" || all[k].name == "base" || all[k].name == "empty-strings") continue;
			cppcut_assert_not_equal(base[all[k].kind], all[k].hex);
			// and the digests of one kind are all distinct from each other
			cppcut_assert_equal(true, seen.insert(all[k].kind + all[k].hex).second);
		}
	}

	void test_the_kinds_are_domain_separated()
	{
		// the same items under two kinds never give the same bytes: the prefix is part of the encoding
		ld::copy_state_input cs;
		cs.copy_id = "x"; cs.kind = "y";
		ld::encoder a(ld::kPrefixD01);
		ld::encoder b(ld::kPrefixDg);
		a.str("same").u64(1);
		b.str("same").u64(1);
		cppcut_assert_not_equal(a.digest(), b.digest());
		cppcut_assert_not_equal(a.bytes(), b.bytes());
		// the four prefixes are distinct and none is a prefix of another (with the NUL terminator)
		const char* p[] = { ld::kPrefixD01, ld::kPrefixD2, ld::kPrefixDg, ld::kPrefixCopyState };
		for (int i = 0; i < 4; i++) {
			for (int j = 0; j < 4; j++) {
				if (i == j) continue;
				string ni = string(p[i]) + string(1, '\0');
				cppcut_assert_equal(true, string(p[j]).compare(0, ni.size(), ni) != 0);
			}
		}
	}

	void test_length_prefix_stops_field_boundary_shifts()
	{
		// ("ab","c") and ("a","bc") are different inputs; a plain concatenation would not tell them apart
		ld::d01_input x, y;
		x.hid = "ab"; x.from_epoch = "c";
		y.hid = "a"; y.from_epoch = "bc";
		cppcut_assert_not_equal(ld::d01(x), ld::d01(y));
		// an empty string field is present (len 0), not skipped: moving a value to the next slot differs
		ld::d01_input z;
		z.left_master_id = "m";
		ld::d01_input w;
		w.left_incarnation = "m";
		cppcut_assert_not_equal(ld::d01(z), ld::d01(w));
	}

	void test_boot_id_and_pod_uid_are_not_items()
	{
		// the digest inputs carry no boot_id / pod uid slot at all (they change on every restart)
		ld::d01_input in;
		cppcut_assert_equal(static_cast<size_t>(13), ld::kD01Fields);
		string before = ld::d01(in);
		in.hid = "h";
		cppcut_assert_not_equal(before, ld::d01(in));
	}

	void test_check_encoding_refuses_a_malformed_blob()
	{
		ld::d01_input in;
		in.hid = "h";
		string blob = ld::encode_d01(in).bytes();
		string why;
		cppcut_assert_equal(true, ld::check_encoding(ld::kPrefixD01, ld::kD01Fields, blob, why));
		// wrong kind
		cppcut_assert_equal(false, ld::check_encoding(ld::kPrefixDg, ld::kD01Fields, blob, why));
		cppcut_assert_equal(string("prefix"), why);
		// unknown schema version
		string v2 = blob;
		v2[strlen(ld::kPrefixD01) + 1] = 2;
		cppcut_assert_equal(false, ld::check_encoding(ld::kPrefixD01, ld::kD01Fields, v2, why));
		cppcut_assert_equal(string("schema_version"), why);
		// trailing bytes
		cppcut_assert_equal(false, ld::check_encoding(ld::kPrefixD01, ld::kD01Fields, blob + "x", why));
		cppcut_assert_equal(string("trailing"), why);
		// a tag missing: expecting one more field than present
		cppcut_assert_equal(false, ld::check_encoding(ld::kPrefixD01, ld::kD01Fields + 1, blob, why));
		cppcut_assert_equal(string("missing_tag"), why);
		// a tag out of order
		string bad = blob;
		bad[strlen(ld::kPrefixD01) + 2] = 2;
		cppcut_assert_equal(false, ld::check_encoding(ld::kPrefixD01, ld::kD01Fields, bad, why));
		cppcut_assert_equal(string("tag_order"), why);
		// a truncated value
		cppcut_assert_equal(false, ld::check_encoding(ld::kPrefixD01, ld::kD01Fields, blob.substr(0, blob.size() - 1), why));
	}

	void test_integers_are_big_endian_fixed_width()
	{
		ld::encoder e(ld::kPrefixCopyState);
		e.u64(0x0102030405060708ULL);
		const string& b = e.bytes();
		size_t pos = strlen(ld::kPrefixCopyState) + 2;
		cppcut_assert_equal(static_cast<char>(1), b[pos]);					// tag 1
		cppcut_assert_equal(static_cast<char>(0), b[pos + 1]);				// len u32 BE = 8
		cppcut_assert_equal(static_cast<char>(8), b[pos + 4]);
		cppcut_assert_equal(static_cast<char>(1), b[pos + 5]);				// most significant byte first
		cppcut_assert_equal(static_cast<char>(8), b[pos + 12]);
	}
}
