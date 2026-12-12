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
 *  test_left_pin.cc
 *
 *  Old master continuation, stage 1 (design 7.2): the WAL pin marker with an owner of the old master
 *  (v2: its own lease and an absolute hard cap, from the reviewed constants), next to the replica pin
 *  (v1, 120 s, unchanged in every byte). decide() per owner kind; the storage side: one marker write
 *  for both owners, a release of one leaves the other, the cap stops renewals, the floor drops the old
 *  master's owner first, a marker that claims more than the constants allow loses only that owner.
 */
#include <cppcutter.h>

#include "left_test_util.h"
#include <app.h>
#include <storage_rocksdb.h>
#include <wal_pin.h>
#include <left_limits.h>
#include <copy_switch_fs.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <string>

using namespace std;
using namespace gree::flare;

namespace test_left_pin
{
	const uint64_t kLease = 60000;			// a short lease for the tests (the shipped constant is a placeholder)
	const uint64_t kCap = 600000;

	storage_rocksdb* make_db(const char* dir) {
		mkdir(dir, 0700);
		storage_rocksdb* s = new storage_rocksdb(dir, 32, 4, 16, 64, 2, 1, 1);
		s->set_max_total_wal_size_mb(1);
		s->set_left_pin_limits_for_test(kLease, kCap);
		return s;
	}

	string read_marker_file(const char* dir) {
		string content;
		copy_fs::read_small_file_status(string(dir) + "/WAL_PIN", content, NULL);
		return content;
	}

	wal_pin::left_owner owner(uint64_t created) {
		wal_pin::left_owner o;
		o.copy_id = "uuid-a:2";
		o.hid = "h1";
		o.seq = 100;
		o.created_ms = created;
		o.lease_deadline_ms = created + kLease;
		o.cap_ms = created + kCap;
		return o;
	}

	// ---- the format -------------------------------------------------------------------------------

	void test_a_marker_without_the_old_master_owner_is_v1_byte_for_byte()
	{
		wal_pin::marker m;
		m.has_pin = true;
		m.p.hid = "hx:1";
		m.p.seq = 42;
		m.p.deadline_ms = 77;
		m.p.requested_deadline_ms = 99;
		cppcut_assert_equal(wal_pin::serialize(m.p), wal_pin::serialize_marker(m));
		cppcut_assert_equal(string("v1 hx:1 42 77 99\n"), wal_pin::serialize_marker(m));
		wal_pin::marker back;
		string why;
		cppcut_assert_equal(true, wal_pin::parse_marker("v1 hx:1 42 77 99", back, why));
		cppcut_assert_equal(true, back.has_pin);
		cppcut_assert_equal(false, back.has_left);
		cppcut_assert_equal(string("hx:1"), back.p.hid);
	}

	void test_v2_round_trips_with_and_without_the_replica_pin()
	{
		wal_pin::marker m;
		m.has_left = true;
		m.l = owner(1000000);
		string why;
		wal_pin::marker back;
		cppcut_assert_equal(true, wal_pin::parse_marker(wal_pin::serialize_marker(m), back, why));
		cppcut_assert_equal(false, back.has_pin);
		cppcut_assert_equal(true, back.has_left);
		cppcut_assert_equal(string("uuid-a:2"), back.l.copy_id);
		cppcut_assert_equal(static_cast<uint64_t>(1000000 + kCap), back.l.cap_ms);
		m.has_pin = true;
		m.p.hid = "h1";
		m.p.seq = 100;
		m.p.deadline_ms = 1120000;
		cppcut_assert_equal(true, wal_pin::parse_marker(wal_pin::serialize_marker(m), back, why));
		cppcut_assert_equal(true, back.has_pin);
		cppcut_assert_equal(true, back.has_left);
		cppcut_assert_equal(static_cast<uint64_t>(100), back.p.seq);
	}

	void test_a_malformed_v2_marker_is_refused()
	{
		wal_pin::marker m;
		string why;
		cppcut_assert_equal(false, wal_pin::parse_marker("v3\nleft a b 1 1 1 1\n", m, why));
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\n", m, why));
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\npin h1 1 100\n", m, why));	// no old master owner: not a v2 marker
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\nleft a b 1 1 1\n", m, why));	// a number missing
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\nleft a b 1 1 1 1 x\n", m, why));
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\nleft a b 1 1 1 1\nleft c d 1 1 1 1\n", m, why));	// two owners
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\nleft a b 1 0 1 1\n", m, why));	// created 0
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\nleft a/b h 1 1 1 1\n", m, why));
		cppcut_assert_equal(false, wal_pin::parse_marker("v2\nzzz a b\nleft a b 1 1 1 1\n", m, why));
		cppcut_assert_equal(true, wal_pin::parse_marker("v2\nleft a b 1 1 1 1\n", m, why));
	}

	void test_an_old_reader_sees_a_v2_marker_as_invalid()
	{
		// rollback to a flared without owners: the v2 marker is not a v1 marker, so the old decide() says
		// invalid (every WAL kept, released only with an approved release_invalid)
		wal_pin::marker m;
		m.has_left = true;
		m.l = owner(1000000);
		wal_pin::pin p;
		string why;
		cppcut_assert_equal(static_cast<int>(wal_pin::state_invalid),
			static_cast<int>(wal_pin::decide(copy_fs::file_present, wal_pin::serialize_marker(m), 1000001, 120000, p, why)));
	}

	// ---- decide() per owner kind --------------------------------------------------------------------

	void test_the_replica_owner_keeps_its_rule_unchanged()
	{
		wal_pin::pin p;
		string why;
		const uint64_t now = 1000000;
		// the same vectors as test_wal_pin_decide (test_storage_rocksdb): 120 s limit, twice that is the most believed
		cppcut_assert_equal(static_cast<int>(wal_pin::state_valid), static_cast<int>(wal_pin::decide(copy_fs::file_present, "v1 h1 10 1060000", now, 120000, p, why)));
		cppcut_assert_equal(static_cast<int>(wal_pin::state_invalid), static_cast<int>(wal_pin::decide(copy_fs::file_present, "v1 h1 10 1300000\n", now, 120000, p, why)));
		cppcut_assert_equal(static_cast<int>(wal_pin::state_expired), static_cast<int>(wal_pin::decide(copy_fs::file_present, "v1 h1 10 999999\n", now, 120000, p, why)));
		// a deadline 30 minutes ahead is NOT believed for a replica pin (the old master's lease is not borrowed)
		cppcut_assert_equal(static_cast<int>(wal_pin::state_invalid), static_cast<int>(wal_pin::decide(copy_fs::file_present, "v1 h1 10 2800000\n", now, 120000, p, why)));
	}

	void test_the_old_master_owner_is_judged_by_its_own_lease_and_cap()
	{
		string why;
		const uint64_t created = 1000000;
		wal_pin::left_owner o = owner(created);
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_valid), static_cast<int>(wal_pin::decide_left(o, created + 1, kLease, kCap, why)));
		// 30 minutes ahead is believed for the old master's owner with a 30 minute lease
		wal_pin::left_owner big = owner(created);
		big.lease_deadline_ms = created + 30ULL * 60 * 1000;
		big.cap_ms = created + 6ULL * 3600 * 1000;
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_valid),
			static_cast<int>(wal_pin::decide_left(big, created, 30ULL * 60 * 1000, 6ULL * 3600 * 1000, why)));
		// lease passed
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_expired), static_cast<int>(wal_pin::decide_left(o, o.lease_deadline_ms, kLease, kCap, why)));
		// the lease keeps being renewed, the absolute cap stops it
		o.lease_deadline_ms = o.cap_ms + 5;
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_expired), static_cast<int>(wal_pin::decide_left(o, o.cap_ms, kLease, kCap, why)));
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_valid), static_cast<int>(wal_pin::decide_left(o, o.cap_ms - 1, kLease, kCap, why)));
		// a marker that claims a cap longer than the constant is not believed (it cannot extend itself)
		wal_pin::left_owner longer = owner(created);
		longer.cap_ms = created + kCap + 1;
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_not_believed), static_cast<int>(wal_pin::decide_left(longer, created + 1, kLease, kCap, why)));
		// a cap before the creation, a lease further than twice the limit, a clock that cannot be read
		wal_pin::left_owner back = owner(created);
		back.cap_ms = created - 1;
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_not_believed), static_cast<int>(wal_pin::decide_left(back, created, kLease, kCap, why)));
		wal_pin::left_owner far = owner(created);
		far.lease_deadline_ms = created + 2 * kLease + 1;
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_not_believed), static_cast<int>(wal_pin::decide_left(far, created, kLease, kCap, why)));
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_not_believed), static_cast<int>(wal_pin::decide_left(o, 0, kLease, kCap, why)));
	}

	void test_a_wall_clock_jump_does_not_stretch_the_cap()
	{
		string why;
		const uint64_t created = 1000000;
		wal_pin::left_owner o = owner(created);
		// the clock goes BACK a day: the claimed length (cap - created) is still checked against the constant,
		// and the lease is further than twice its limit ahead, so the owner is not believed (never trusted for longer)
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_not_believed), static_cast<int>(wal_pin::decide_left(o, 1, kLease, kCap, why)));
		// the clock jumps FORWARD past the cap: the owner is gone
		cppcut_assert_equal(static_cast<int>(wal_pin::owner_expired), static_cast<int>(wal_pin::decide_left(o, created + kCap + 10 * 3600 * 1000ULL, kLease, kCap, why)));
	}

	void test_renewal_never_passes_the_cap_and_never_shortens()
	{
		const uint64_t created = 1000000;
		wal_pin::left_owner o = owner(created);
		cppcut_assert_equal(static_cast<uint64_t>(created + 5000 + kLease), wal_pin::renewed_lease(o, created + 5000, kLease));
		// near the cap the renewal stops at the cap
		cppcut_assert_equal(o.cap_ms, wal_pin::renewed_lease(o, o.cap_ms - 10, kLease));
		// an owner already at the cap stays at it
		o.lease_deadline_ms = o.cap_ms;
		cppcut_assert_equal(o.cap_ms, wal_pin::renewed_lease(o, o.cap_ms - 5, kLease));
		// a renewal earlier than the lease in force never shortens it
		wal_pin::left_owner l = owner(created);
		l.lease_deadline_ms = created + kLease + 20000;
		cppcut_assert_equal(l.lease_deadline_ms, wal_pin::renewed_lease(l, created, kLease));
	}

	void test_the_shipped_constants_are_marked_not_approved_and_never_valid()
	{
		string why;
		cppcut_assert_equal(false, left_limits::shipped().reviewed);
		cppcut_assert_equal(false, left_limits::valid(left_limits::shipped(), why));
		cppcut_assert_equal(string("not reviewed"), why);
		cppcut_assert_equal(false, left_limits::continuation_approved());
		// a table that is reviewed but partial / out of range counts as none
		left_limits::table t = left_limits::shipped();
		t.reviewed = true;
		cppcut_assert_equal(false, left_limits::valid(t, why));	// max_pin_bytes / a_min unset
		t.max_pin_bytes = 1;
		t.a_min_bytes_per_sec = 1;
		cppcut_assert_equal(true, left_limits::valid(t, why));
		t.left_rejoin_max_ms = t.left_pin_hard_cap_ms + 1;
		cppcut_assert_equal(false, left_limits::valid(t, why));
		t = left_limits::shipped();
		t.reviewed = true; t.max_pin_bytes = 1; t.a_min_bytes_per_sec = 1;
		t.left_pin_lease_ms = t.left_pin_hard_cap_ms + 1;
		cppcut_assert_equal(false, left_limits::valid(t, why));
		t = left_limits::shipped();
		t.reviewed = true; t.max_pin_bytes = 1; t.a_min_bytes_per_sec = 1;
		t.confirm_ttl_ms = 0;
		cppcut_assert_equal(false, left_limits::valid(t, why));
	}

	// ---- storage ------------------------------------------------------------------------------------

	void test_both_owners_are_taken_in_one_marker_write()
	{
		const char dir[] = "tmp_left_pin_both";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		string res;
		const uint64_t dl = wal_pin::now_ms() + 60000;
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, dl, res, "uuid-a:2"));
		cppcut_assert_equal(string("pinned"), res);
		// one marker holds both
		wal_pin::marker m;
		string why;
		cppcut_assert_equal(true, wal_pin::parse_marker(read_marker_file(dir), m, why));
		cppcut_assert_equal(true, m.has_pin);
		cppcut_assert_equal(true, m.has_left);
		cppcut_assert_equal(string("uuid-a:2"), m.l.copy_id);
		cppcut_assert_equal(m.l.created_ms + kCap, m.l.cap_ms);
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(string("active"), w.state);
		cppcut_assert_equal(true, w.left_present);
		cppcut_assert_equal(string("uuid-a:2"), w.left_copy_id);
		cppcut_assert_equal(true, w.deletions_disabled);
		// the same request again is idempotent; another owner for the same hid is not
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, dl, res, "uuid-a:2"));
		cppcut_assert_equal(string("already"), res);
		cppcut_assert_equal(-1, s->wal_pin_set("h1", 100, dl, res, "uuid-b:1"));
		cppcut_assert_equal(string("refused:another_pin"), res);
		// asking for the old master's owner where the pin has none is a different pin
		s->wal_pin_release("h1", res);
		s->wal_pin_release_left("h1", "uuid-a:2", res);
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, dl, res));
		cppcut_assert_equal(-1, s->wal_pin_set("h1", 100, dl, res, "uuid-a:2"));
		cppcut_assert_equal(string("refused:different_pin"), res);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_a_replica_only_pin_is_still_a_v1_marker()
	{
		const char dir[] = "tmp_left_pin_v1only";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		string res;
		const uint64_t dl = wal_pin::now_ms() + 60000;
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, dl, res));
		const string text = read_marker_file(dir);
		cppcut_assert_equal(0, text.compare(0, 3, "v1 "));
		wal_pin::pin p;
		string why;
		cppcut_assert_equal(true, wal_pin::parse(text, p, why));
		cppcut_assert_equal(false, s->get_wal_pin_status().left_present);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_releasing_one_owner_leaves_the_other()
	{
		const char dir[] = "tmp_left_pin_release";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		string res;
		const uint64_t dl = wal_pin::now_ms() + 60000;
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, dl, res, "uuid-a:2"));
		// the operator releases the replicas' pin: the old master still holds S+1
		cppcut_assert_equal(0, s->wal_pin_release("h1", res));
		cppcut_assert_equal(string("released"), res);
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(string("none"), w.state);
		cppcut_assert_equal(true, w.left_present);
		cppcut_assert_equal(true, w.deletions_disabled);		// still protected
		wal_pin::marker m;
		string why;
		cppcut_assert_equal(true, wal_pin::parse_marker(read_marker_file(dir), m, why));
		cppcut_assert_equal(false, m.has_pin);
		cppcut_assert_equal(true, m.has_left);
		// the old master's release names the owner; another owner / hid is refused
		cppcut_assert_equal(-1, s->wal_pin_release_left("h1", "uuid-x:1", res));
		cppcut_assert_equal(string("refused:other_owner"), res);
		cppcut_assert_equal(-1, s->wal_pin_release_left("h9", "uuid-a:2", res));
		cppcut_assert_equal(0, s->wal_pin_release_left("h1", "uuid-a:2", res));
		cppcut_assert_equal(string("released"), res);
		cppcut_assert_equal(false, s->get_wal_pin_status().left_present);
		cppcut_assert_equal(false, s->get_wal_pin_status().deletions_disabled);
		struct stat sb;
		cppcut_assert_equal(true, stat((string(dir) + "/WAL_PIN").c_str(), &sb) != 0);
		cppcut_assert_equal(0, s->wal_pin_release_left("h1", "uuid-a:2", res));
		cppcut_assert_equal(string("already"), res);
		// the other way round: the old master's owner goes first, the replicas' pin stays (v1 again)
		cppcut_assert_equal(0, s->wal_pin_set("h2", 200, wal_pin::now_ms() + 60000, res, "uuid-a:2"));
		cppcut_assert_equal(0, s->wal_pin_release_left("h2", "uuid-a:2", res));
		cppcut_assert_equal(string("active"), s->get_wal_pin_status().state);
		cppcut_assert_equal(0, read_marker_file(dir).compare(0, 3, "v1 "));
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_the_old_master_owner_survives_a_restart()
	{
		const char dir[] = "tmp_left_pin_restart";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		string res;
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, wal_pin::now_ms() + 60000, res, "uuid-a:2"));
		cppcut_assert_equal(0, s->wal_pin_release("h1", res));
		const storage_rocksdb::wal_pin_status before = s->get_wal_pin_status();
		s->close();
		cppcut_assert_equal(0, s->open());
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(true, w.left_present);
		cppcut_assert_equal(before.left_cap_ms, w.left_cap_ms);
		cppcut_assert_equal(true, w.protected_open);
		cppcut_assert_equal(true, w.deletions_disabled);
		// a restart does not give the owner a new cap
		cppcut_assert_equal(before.left_created_ms, w.left_created_ms);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_the_hard_cap_stops_renewals_and_the_owner_is_lost_at_the_cap()
	{
		const char dir[] = "tmp_left_pin_cap";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		s->set_left_pin_limits_for_test(1500, 3000);		// a 1.5 s lease, a 3 s cap
		cppcut_assert_equal(0, s->open());
		string res;
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, wal_pin::now_ms() + 60000, res, "uuid-a:2"));
		cppcut_assert_equal(0, s->wal_pin_release("h1", res));
		const uint64_t cap = s->get_wal_pin_status().left_cap_ms;
		// renewals (a forged one included: the cap is what bounds it) never pass the cap
		for (int i = 0; i < 6; i++) {
			usleep(300 * 1000);
			if (s->wal_pin_renew_left("h1", "uuid-a:2", res) != 0) break;
			cppcut_assert_operator(cap, >=, s->get_wal_pin_status().left_lease_deadline_ms);
		}
		cppcut_assert_equal(cap, s->get_wal_pin_status().left_cap_ms);
		cppcut_assert_equal(-1, s->wal_pin_renew_left("h1", "uuid-x:1", res));
		cppcut_assert_equal(string("refused:other_owner"), res);
		while (wal_pin::now_ms() <= cap) usleep(50 * 1000);
		// the cap has passed: no renewal revives it, the tick drops the owner (pin_lost)
		cppcut_assert_equal(-1, s->wal_pin_renew_left("h1", "uuid-a:2", res));
		cppcut_assert_equal(string("refused:expired"), res);
		s->wal_pin_tick(wal_pin::now_ms());
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(false, w.left_present);
		cppcut_assert_equal(static_cast<uint64_t>(1), w.left_lost);
		cppcut_assert_equal(false, w.deletions_disabled);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_an_owner_whose_marker_claims_a_longer_cap_is_dropped_alone()
	{
		const char dir[] = "tmp_left_pin_longcap";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		s->close();
		// a marker with a valid replica pin and an old master's owner that claims a cap longer than the constant
		const uint64_t now = wal_pin::now_ms();
		wal_pin::marker m;
		m.has_pin = true;
		m.p.hid = "h1";
		m.p.seq = 100;
		m.p.deadline_ms = now + 60000;
		m.has_left = true;
		m.l = owner(now);
		m.l.cap_ms = now + kCap + 1000;
		cppcut_assert_equal(0, wal_pin::write_marker(dir, m));
		cppcut_assert_equal(0, s->open());
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(string("active"), w.state);		// the replica pin is untouched
		cppcut_assert_equal(false, w.left_present);			// the owner alone is gone
		cppcut_assert_equal(static_cast<uint64_t>(1), w.left_lost);
		cppcut_assert_equal(0, read_marker_file(dir).compare(0, 3, "v1 "));
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_an_expired_owner_is_removed_at_open_and_the_open_is_normal()
	{
		const char dir[] = "tmp_left_pin_expired_open";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		s->close();
		const uint64_t now = wal_pin::now_ms();
		wal_pin::marker m;
		m.has_left = true;
		m.l = owner(now - 2 * kCap);
		m.l.lease_deadline_ms = now - 1000;
		m.l.cap_ms = now - kCap;
		cppcut_assert_equal(0, wal_pin::write_marker(dir, m));
		cppcut_assert_equal(0, s->open());
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(false, w.left_present);
		cppcut_assert_equal(false, w.protected_open);
		struct stat sb;
		cppcut_assert_equal(true, stat((string(dir) + "/WAL_PIN").c_str(), &sb) != 0);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_the_free_space_floor_drops_the_old_master_owner_first()
	{
		const char dir[] = "tmp_left_pin_floor";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		string res;
		cppcut_assert_equal(0, s->wal_pin_set("h1", 100, wal_pin::now_ms() + 60000, res, "uuid-a:2"));
		// a floor larger than any disk: below it at once
		s->set_wal_pin_floor_bytes(static_cast<int64_t>(1) << 60);
		s->wal_pin_tick(wal_pin::now_ms());
		storage_rocksdb::wal_pin_status w = s->get_wal_pin_status();
		cppcut_assert_equal(false, w.left_present);			// the old master's owner went first
		cppcut_assert_equal(string("active"), w.state);		// the replica pin is protected for this tick
		cppcut_assert_equal(static_cast<uint64_t>(1), w.left_lost);
		cppcut_assert_equal(static_cast<uint64_t>(0), w.floor_releases);
		s->wal_pin_tick(wal_pin::now_ms());
		w = s->get_wal_pin_status();
		cppcut_assert_equal(string("none"), w.state);		// the next tick releases the replica pin as before
		cppcut_assert_equal(static_cast<uint64_t>(1), w.floor_releases);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}

	void test_archived_wal_is_kept_while_only_the_old_master_owner_remains()
	{
		const char dir[] = "tmp_left_pin_keeps";
		cut_remove_path(dir, NULL);
		storage_rocksdb* s = make_db(dir);
		cppcut_assert_equal(0, s->open());
		const uint64_t first = s->get_latest_sequence_number();
		const string value(1000, 'v');
		for (int i = 0; i < 4000; i++) {
			char key[48];
			snprintf(key, sizeof(key), "k_%d", i);
			cppcut_assert_equal(0, left_test::set_string(s, key, value));
		}
		usleep(500 * 1000);
		string res;
		cppcut_assert_equal(0, s->wal_pin_set("h1", first, wal_pin::now_ms() + 60000, res, "uuid-a:2"));
		cppcut_assert_equal(0, s->wal_pin_release("h1", res));
		sleep(3);
		// the replica pin is gone but the old master's owner holds: the tick must not purge the archive
		cppcut_assert_equal(0, s->wal_pin_tick(wal_pin::now_ms()));
		vector<pair<uint64_t, rocksdb::WriteBatch> > updates;
		cppcut_assert_equal(0, s->get_updates_since(first, updates, 16, 1024 * 1024));
		cppcut_assert_equal(false, updates.empty());
		// after the owner is released a handle that was opened pinned would purge; this one was not opened
		// protected, so the tick purges nothing and deletions are enabled again
		cppcut_assert_equal(0, s->wal_pin_release_left("h1", "uuid-a:2", res));
		cppcut_assert_equal(false, s->get_wal_pin_status().deletions_disabled);
		s->close();
		delete s;
		cut_remove_path(dir, NULL);
	}
}
