/**
 *	op_history.cc
 *
 *	implementation of gree::flare::op_history (see the header)
 */
#include "app.h"
#include "op_history.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

#include <cstdlib>
#include <unistd.h>
#include <sstream>

namespace gree {
namespace flare {

op_history::op_history(shared_connection c, storage* st, cluster* cl):
		op(c, "history"),
		_storage(st),
		_cluster(cl) {
}

op_history::~op_history() {
}

namespace {
bool u64(const string& s, uint64_t& v) {
	if (s.empty() || s.size() > 20 || s.find_first_not_of("0123456789") != string::npos) {
		return false;
	}
	v = strtoull(s.c_str(), NULL, 10);
	return true;
}
}	// anonymous namespace

int op_history::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	istringstream in(p);
	delete[] p;
	string a;
	while (in >> a) {
		this->_args.push_back(a);
	}
	if (this->_args.empty()) {
		return -1;
	}
	const string& op = this->_args[0];
	const size_t n = this->_args.size();
	if (op == "promote_prepare" && (n == 5 || n == 9)) return 0;
	if (op == "prepare" && n == 10) return 0;
	if (op == "discard" && n == 2) return 0;
	if (op == "arm" && n == 3) return 0;
	// the 100 ms window (docs/design-handover-window-100ms.md): every one carries
	// the leader generation g
	if (op == "fence_install" && n == 2) return 0;
	if (op == "open" && n == 14) return 0;
	if (op == "fence_report" && n == 6) return 0;
	// 12 items, or 15 for a continuation-marked window: + <left_copy_id> <d01_map_version> <d01>
	if (op == "seal" && (n == 12 || n == 15)) return 0;
	// the old master's side of a continuation-marked window (docs/design-old-master-continuation.md 4.1):
	//   left_pending <hid> <g> <part> <leader_epoch> <map_version> <E> <left_copy_id> <left_master_id> <left_incarnation>
	//     <succ_master_id> <succ_incarnation> <succ_copy_id>
	//   left_pending_cancel <hid> <g>
	//   fence_report ... marked <leader_epoch> <map_version> <E> <left_copy_id> <left_master_id> <left_incarnation>
	//     <succ_master_id> <succ_incarnation> <succ_copy_id>     (the same fence_report with the window's binding)
	// and the commands that were designed and withdrawn (an unfence after a fence), answered as unsupported
	if (op == "left_pending" && n == 13) return 0;
	if (op == "left_pending_cancel" && n == 3) return 0;
	if (op == "fence_report" && n == 16 && this->_args[6] == "marked") return 0;
	// stage 3: the old master's rejoin (design 6, 8.2):
	//   left_rejoin_grant <hid> <g> <grant_id> <d2> <dg> <expires_ms> <leader_epoch> <map_version> <left_copy_id>
	//   left_rejoin_revoke <hid> <grant_id>
	//   left_exit <approval_id> <operation> <pod_uid> <copy_id> <hid|-> <reason> <expires_ms>
	if (op == "left_rejoin_grant" && n == 10) return 0;
	if (op == "left_rejoin_revoke" && n == 3) return 0;
	if (op == "left_exit" && n == 8) return 0;
	if ((op == "left_fence_release" || op == "left_fence_release_begin" || op == "left_fence_release_commit") && n >= 1) return 0;
	if (op == "arm" && n == 4) return 0;
	if (op == "discard" && n == 3) return 0;
	return -1;
}

int op_history::_run_server() {
#ifdef HAVE_LIBROCKSDB
	storage_rocksdb* rdb = this->_storage ? dynamic_cast<storage_rocksdb*>(this->_storage) : NULL;
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "not_supported");
	}
	const vector<string>& a = this->_args;
	string result;
	ostringstream extra;
	if (a[0] == "left_fence_release" || a[0] == "left_fence_release_begin" || a[0] == "left_fence_release_commit") {
		// R-NR: after a fence nothing gives the Master authority back by a message (no clock, no nonce, no generation):
		// these commands do not exist, whoever sends them and whenever they arrive
		string line = "STAT history_result refused:release_unsupported\r\n";
		this->_connection->write(line.c_str(), line.size());
		return this->_send_result(result_end);
	}
	const bool g_form = a[0] == "fence_install" || a[0] == "open" || a[0] == "fence_report" || a[0] == "seal"
		|| a[0] == "left_pending" || a[0] == "left_pending_cancel"
		|| a[0] == "left_rejoin_grant" || a[0] == "left_rejoin_revoke" || a[0] == "left_exit"
		|| (a[0] == "arm" && a.size() == 4) || (a[0] == "discard" && a.size() == 3);
	if (g_form) {
		return this->_run_server_window(rdb);
	}
	if (rdb->get_fence_gen() > 0) {
		// a leader generation is installed: an operation without one is a stale
		// (or old) operator's, whatever it asks
		string line = "STAT history_result refused:gen_required\r\n";
		this->_connection->write(line.c_str(), line.size());
		return this->_send_result(result_end);
	}
	if (a[0] == "promote_prepare") {
		uint64_t partition = 0, deadline = 0;
		if (!u64(a[2], partition) || !u64(a[4], deadline)) {
			return this->_send_result(result_client_error, "bad number");
		}
		storage_rocksdb::pending_history out;
		storage_rocksdb::continuation_input ci;
		bool with_ci = false;
		if (a.size() == 9) {
			// F1: the fence evidence of the old master (all or nothing)
			if (!u64(a[5], ci.old_last_lsn) || !u64(a[8], ci.leader_epoch)) {
				return this->_send_result(result_client_error, "bad number");
			}
			ci.left_master_id = a[6];
			ci.left_incarnation = a[7];
			with_ci = true;
		}
		if (rdb->history_promote_prepare(a[1], partition, a[3], deadline, out, result, with_ci ? &ci : NULL) == 0) {
			extra << "STAT history_from_epoch " << out.from_epoch << "\r\n"
				<< "STAT history_to_epoch " << out.to_epoch << "\r\n"
				<< "STAT history_seq " << out.seq << "\r\n"
				<< "STAT history_master_id " << out.master_id << "\r\n";
		}
	} else if (a[0] == "prepare") {
		storage_rocksdb::pending_history in;
		in.hid = a[1];
		in.successor = a[3];
		in.from_epoch = a[4];
		in.to_epoch = a[5];
		in.master_id = a[7];
		if (!u64(a[2], in.partition) || !u64(a[6], in.seq) || !u64(a[8], in.deadline_ms)) {
			return this->_send_result(result_client_error, "bad number");
		}
		rdb->history_replica_prepare(in, a[9], result);
	} else if (a[0] == "arm") {
		uint64_t v = 0;
		if (!u64(a[2], v)) {
			return this->_send_result(result_client_error, "bad number");
		}
		rdb->history_arm(a[1], v, result);
	} else {
		rdb->history_discard(a[1], "discarded by the operator", result);
	}
	string line = "STAT history_result " + result + "\r\n" + extra.str();
	this->_connection->write(line.c_str(), line.size());
	return this->_send_result(result_end);
#else
	(void)this->_storage;
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

#ifdef HAVE_LIBROCKSDB
namespace {
string dash(const string& s) {
	return s == "-" ? string("") : s;
}

void put_record(ostringstream& o, const storage_rocksdb::pending_history& p) {
	o << "STAT history_phase " << p.phase << "\r\n"
		<< "STAT history_gen " << p.gen << "\r\n"
		<< "STAT history_from_epoch " << p.from_epoch << "\r\n"
		<< "STAT history_to_epoch " << p.to_epoch << "\r\n"
		<< "STAT history_seq " << p.seq << "\r\n"
		<< "STAT history_master_id " << (p.master_id.empty() ? string("-") : p.master_id) << "\r\n"
		<< "STAT history_armed " << p.armed_version << "\r\n";
}

void put_snapshot(ostringstream& o, const storage_rocksdb::fence_snapshot& f) {
	o << "STAT fence_stored_gen " << f.stored_gen << "\r\n"
		<< "STAT fence_phase " << f.phase << "\r\n"
		<< "STAT fence_hid " << (f.hid.empty() ? string("-") : f.hid) << "\r\n"
		<< "STAT fence_role " << (f.role.empty() ? string("-") : f.role) << "\r\n"
		<< "STAT fence_record_gen " << f.record_gen << "\r\n"
		<< "STAT fence_armed " << f.armed_version << "\r\n"
		<< "STAT fence_seq " << f.seq << "\r\n"
		<< "STAT fence_master_id " << (f.master_id.empty() ? string("-") : f.master_id) << "\r\n"
		<< "STAT fence_from_epoch " << (f.from_epoch.empty() ? string("-") : f.from_epoch) << "\r\n"
		<< "STAT fence_to_epoch " << (f.to_epoch.empty() ? string("-") : f.to_epoch) << "\r\n"
		<< "STAT fence_epoch " << (f.epoch.empty() ? string("-") : f.epoch) << "\r\n"
		<< "STAT fence_cursor " << f.cursor << "\r\n"
		<< "STAT fence_latest_seq " << f.latest_seq << "\r\n"
		<< "STAT fence_master_id_now " << (f.master_id_now.empty() ? string("-") : f.master_id_now) << "\r\n"
		<< "STAT fence_incarnation " << (f.incarnation.empty() ? string("-") : f.incarnation) << "\r\n"
		<< "STAT fence_done_hid " << (f.done_hid.empty() ? string("-") : f.done_hid) << "\r\n"
		<< "STAT fence_done_gen " << f.done_gen << "\r\n"
		<< "STAT fence_done_state " << (f.done_state.empty() ? string("-") : f.done_state) << "\r\n"
		<< "STAT fence_done_epoch " << (f.done_epoch.empty() ? string("-") : f.done_epoch) << "\r\n";
}

// asked INSIDE the seal's exclusive section: the follower is connected and
// applying, or has nothing to apply, and is not flagged for a rebuild
bool follower_ok(void*) {
	if (stats_object == NULL) {
		return true;
	}
	const string st = stats_object->get_follow_record().state;
	return st != "needs_rebuild" && st != "error";
}
}	// anonymous namespace

/**
 *	The old master's rejoin driver, run from the op that just made it possible (a grant arrived): the answer lines say what was decided
 *	and, when the copy was installed, the reconstruction its Slave / Prepare role asked for while it was frozen is dispatched.
 */
void op_history::_left_rejoin_attempt(storage_rocksdb* rdb, ostringstream& extra) {
	cluster::role r = cluster::role_proxy;
	cluster::state st = cluster::state_prepare;
	int part = -1;
	const bool known = this->_cluster != NULL && this->_cluster->get_own_assignment(r, st, part);
	const bool slave_prepare = known && r == cluster::role_slave && st == cluster::state_prepare && part >= 0;
	left_peer* peer = new_left_peer_tcp(this->_cluster, part);
	storage_rocksdb::left_rejoin_result res;
	rdb->left_rejoin_attempt(*peer, slave_prepare, part, res);
	delete peer;
	extra << "STAT left_rejoin_kind " << res.kind << "\r\n"
		<< "STAT left_rejoin_reason " << (res.reason.empty() ? string("-") : res.reason) << "\r\n";
	if (res.kind == "installed" && this->_cluster != NULL) {
		this->_cluster->resume_after_left_guard();
	}
}

int op_history::_run_server_window(storage_rocksdb* rdb) {
	const vector<string>& a = this->_args;
	string result;
	ostringstream extra;
	uint64_t g = 0;
	if (a[0] == "fence_install") {
		if (!u64(a[1], g)) {
			return this->_send_result(result_client_error, "bad number");
		}
		storage_rocksdb::fence_snapshot snap;
		rdb->history_fence_install(g, snap, result);
		if (result == "installed" || result == "already") {
			put_snapshot(extra, snap);
		} else {
			extra << "STAT fence_stored_gen " << snap.stored_gen << "\r\n";
		}
	} else if (a[0] == "open") {
		// open <role> <hid> <g> <part> <successor> <deadline> <left_master_id> <left_incarnation>
		//   <leader_epoch> <from_epoch|-> <to_epoch|-> <expected_incarnation|-> <pod_uid|->
		storage_rocksdb::open_args o;
		o.role = a[1];
		o.hid = a[2];
		if (!u64(a[3], o.gen) || !u64(a[4], o.partition) || !u64(a[6], o.deadline_ms) || !u64(a[9], o.leader_epoch)) {
			return this->_send_result(result_client_error, "bad number");
		}
		o.successor = a[5];
		o.left_master_id = a[7];
		o.left_incarnation = a[8];
		o.from_epoch = dash(a[10]);
		o.to_epoch = dash(a[11]);
		o.expected_incarnation = dash(a[12]);
		o.pod_uid = dash(a[13]);
		storage_rocksdb::pending_history out;
		if (rdb->history_open(o, out, result) == 0) {
			put_record(extra, out);
		}
	} else if (a[0] == "seal") {
		// seal <hid> <g> <L> <left_master_id> <left_incarnation> <wait_ms> <commit_deadline>
		//   <arm_version> <S|-> <master_id'|-> <pod_uid|-> [<left_copy_id> <d01_map_version> <d01>]
		storage_rocksdb::seal_args s;
		s.hid = a[1];
		if (!u64(a[2], s.gen) || !u64(a[3], s.last_lsn) || !u64(a[6], s.wait_ms) || !u64(a[7], s.commit_deadline_ms)
				|| !u64(a[8], s.arm_version)) {
			return this->_send_result(result_client_error, "bad number");
		}
		s.left_master_id = a[4];
		s.left_incarnation = a[5];
		if (a[9] != "-") {
			s.has_seq = true;
			if (!u64(a[9], s.seq)) {
				return this->_send_result(result_client_error, "bad number");
			}
			s.master_id = dash(a[10]);
		}
		s.pod_uid = dash(a[11]);
		if (a.size() == 15) {
			s.left_copy_id = a[12];
			s.d01 = a[14];
			if (!u64(a[13], s.d01_map_version)) {
				return this->_send_result(result_client_error, "bad number");
			}
		}
		storage_rocksdb::pending_history out;
		if (rdb->history_seal(s, out, result, follower_ok, NULL) == 0) {
			put_record(extra, out);
		}
	} else if (a[0] == "left_pending" && rdb->left_confirm_latched()) {
		// a confirmation of an old master's rejoin is in flight on this node: no other handover begins (design 6.2)
		result = "refused:left_confirm_busy";
	} else if (a[0] == "left_pending") {
		storage_rocksdb::left_window_args w;
		w.hid = a[1];
		if (!u64(a[2], w.gen) || !u64(a[3], w.partition) || !u64(a[4], w.leader_epoch) || !u64(a[5], w.map_version)) {
			return this->_send_result(result_client_error, "bad number");
		}
		w.from_epoch = a[6];
		w.left_copy_id = a[7];
		w.left_master_id = a[8];
		w.left_incarnation = a[9];
		w.succ_master_id = a[10];
		w.succ_incarnation = a[11];
		w.succ_copy_id = a[12];
		rdb->left_pending(w, result);
	} else if (a[0] == "left_pending_cancel") {
		if (!u64(a[2], g)) {
			return this->_send_result(result_client_error, "bad number");
		}
		rdb->left_pending_cancel(a[1], g, result);
	} else if (a[0] == "left_rejoin_grant") {
		left_rejoin::grant_line gl;
		gl.hid = a[1];
		gl.grant_id = a[3];
		gl.d2 = a[4];
		gl.dg = a[5];
		gl.left_copy_id = a[9];
		if (!u64(a[2], gl.gen) || !u64(a[6], gl.expires_ms) || !u64(a[7], gl.leader_epoch) || !u64(a[8], gl.map_version)) {
			return this->_send_result(result_client_error, "bad number");
		}
		rdb->left_rejoin_grant(gl, result);
		if (result == "accepted" || result == "already") {
			// the grant is the last thing the old master was waiting for: decide now (the successor is asked inside)
			this->_left_rejoin_attempt(rdb, extra);
		}
	} else if (a[0] == "left_rejoin_revoke") {
		rdb->left_rejoin_revoke(a[1], a[2], result);
	} else if (a[0] == "left_exit") {
		left_rejoin::exit_request er;
		er.approval_id = a[1];
		er.operation = a[2];
		er.pod_uid = a[3];
		er.copy_id = a[4];
		er.hid = dash(a[5]);
		er.reason = a[6];
		if (!u64(a[7], er.expires_ms)) {
			return this->_send_result(result_client_error, "bad number");
		}
		cluster::role r = cluster::role_proxy;
		cluster::state st = cluster::state_prepare;
		int part = -1;
		const bool known = this->_cluster != NULL && this->_cluster->get_own_assignment(r, st, part);
		rdb->left_exit_approve(er, known && r == cluster::role_master, known && r == cluster::role_slave && st == cluster::state_active, result);
		if (result == "released" && this->_cluster != NULL) {
			this->_cluster->resume_after_left_guard();
		}
	} else if (a[0] == "arm") {
		// arm <hid> <V> <g>
		uint64_t v = 0;
		if (!u64(a[2], v) || !u64(a[3], g)) {
			return this->_send_result(result_client_error, "bad number");
		}
		rdb->history_arm_g(a[1], g, v, result);
	} else if (a[0] == "discard") {
		// discard <hid> <g>
		if (!u64(a[2], g)) {
			return this->_send_result(result_client_error, "bad number");
		}
		rdb->history_discard_g(a[1], g, "discarded by the operator", result);
	} else {
		return this->_fence_report(rdb);
	}
	string line = "STAT history_result " + result + "\r\n" + extra.str();
	this->_connection->write(line.c_str(), line.size());
	return this->_send_result(result_end);
}

/**
 *	fence_report <hid> <g> <part> <V1> <wait_ms>
 *
 *	Sent to the OLD master right after V1. In one answer: V1 is applied and this
 *	node is no longer the partition's active master, what the forwards to the
 *	replicas have done (waited for, on this side, up to wait_ms: no polling by
 *	the operator), and the position L the successor and the replicas must reach.
 */
int op_history::_fence_report(storage_rocksdb* rdb) {
	const vector<string>& a = this->_args;
	uint64_t g = 0, partition = 0, v1 = 0, wait_ms = 0;
	if (!u64(a[2], g) || !u64(a[3], partition) || !u64(a[4], v1) || !u64(a[5], wait_ms)) {
		return this->_send_result(result_client_error, "bad number");
	}
	string result;
	ostringstream extra;
	do {
		const uint64_t stored = rdb->get_fence_gen();
		if (g == 0 || g < stored) {
			result = "refused:stale_leader";
			break;
		}
		if (g > stored) {
			result = "refused:not_installed";
			break;
		}
		if (this->_cluster == NULL || stats_object == NULL) {
			result = "refused:not_supported";
			break;
		}
		if (rdb->left_confirm_latched()) {
			// an old master's rejoin was confirmed by this node a moment ago: no other handover is fenced meanwhile (design 6.2)
			result = "refused:left_confirm_busy";
			break;
		}
		if (this->_cluster->get_node_map_version() < v1) {
			result = "not_fenced:map_version";
			break;
		}
		cluster::role r = cluster::role_proxy;
		cluster::state st = cluster::state_active;
		int own_partition = -1;
		const bool known = this->_cluster->get_own_assignment(r, st, own_partition);
		if (known && r == cluster::role_master && st == cluster::state_active && own_partition == (int)partition) {
			result = "not_fenced:still_master";
			break;
		}
		// a continuation-marked window (design 4.1): F1, the write gate closed and drained, BEFORE anything of L is read
		const bool marked = a.size() == 16;
		storage_rocksdb::left_window_args win;
		if (marked) {
			win.hid = a[1];
			win.gen = g;
			win.partition = partition;
			if (!u64(a[7], win.leader_epoch) || !u64(a[8], win.map_version)) {
				result = "refused:bad_args";
				break;
			}
			win.from_epoch = a[9];
			win.left_copy_id = a[10];
			win.left_master_id = a[11];
			win.left_incarnation = a[12];
			win.succ_master_id = a[13];
			win.succ_incarnation = a[14];
			win.succ_copy_id = a[15];
			string fr;
			if (rdb->left_fence_begin(win, fr) != 0) {
				result = fr;
				break;
			}
		}
		// the forwards (to the replicas, cross-cluster) this master queued are
		// part of what L covers: wait until none is in flight
		uint64_t forwarded = 0, crepl_in_flight = 0;
		const uint64_t now0 = wal_pin::now_ms();
		const uint64_t until = now0 + wait_ms;
		bool drained = false;
		for (;;) {
			stats_object->get_repl_in_flight(forwarded);
			stats_object->get_crepl_snapshot(crepl_in_flight);
			if (forwarded == 0 && crepl_in_flight == 0) {
				drained = true;
				break;
			}
			const uint64_t now = wal_pin::now_ms();
			if (now == 0 || now >= until) {
				break;
			}
			usleep(500);
		}
		storage_rocksdb::fence_snapshot snap;
		rdb->history_fence_snapshot(snap);
		// the generation can have moved while this waited
		if (!rdb->history_gen_is(g)) {
			result = "refused:stale_leader";
			break;
		}
		uint64_t failed = 0;
		stats_object->get_proxy_write_failed(failed);
		if (marked && drained) {
			// F3, F4: L read twice, the marker durable; only then is anything answered (F5)
			uint64_t last_lsn = 0;
			string fr;
			if (rdb->left_fence_finish(a[1], g, last_lsn, fr) != 0) {
				result = fr;
				break;
			}
			snap.latest_seq = last_lsn;
			extra << "STAT fence_marker_durable 1\r\n";
		}
		extra << "STAT fence_latest_seq " << snap.latest_seq << "\r\n"
			<< "STAT fence_epoch " << (snap.epoch.empty() ? string("-") : snap.epoch) << "\r\n"
			<< "STAT fence_master_id_now " << (snap.master_id_now.empty() ? string("-") : snap.master_id_now) << "\r\n"
			<< "STAT fence_incarnation " << (snap.incarnation.empty() ? string("-") : snap.incarnation) << "\r\n"
			<< "STAT fence_boot " << stats_object->get_reconstruction_record().boot_id << "\r\n"
			<< "STAT fence_drained " << (drained ? 1 : 0) << "\r\n"
			<< "STAT fence_in_flight " << forwarded << "\r\n"
			<< "STAT fence_crepl_in_flight " << crepl_in_flight << "\r\n"
			<< "STAT fence_proxy_write_dropped " << stats_object->get_proxy_write_dropped() << "\r\n"
			<< "STAT fence_proxy_write_failed " << failed << "\r\n"
			<< "STAT fence_node_map_version " << this->_cluster->get_node_map_version() << "\r\n";
		result = drained ? "fenced" : "not_drained";
	} while (0);
	string line = "STAT history_result " + result + "\r\n" + extra.str();
	this->_connection->write(line.c_str(), line.size());
	return this->_send_result(result_end);
}
#endif	// HAVE_LIBROCKSDB

}	// namespace flare
}	// namespace gree
