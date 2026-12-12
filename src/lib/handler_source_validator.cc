/**
 *	handler_source_validator.cc
 *
 *	R3: see handler_source_validator.h.
 */
#include "handler_source_validator.h"
#include "connection_tcp.h"
#include "op_meta.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

namespace gree {
namespace flare {

handler_source_validator::handler_source_validator(shared_thread t, cluster* cl):
		thread_handler(t),
		_cluster(cl) {
}

handler_source_validator::~handler_source_validator() {
}

int handler_source_validator::run() {
	this->_thread->set_state("source_check");
	while (!this->_thread->is_shutdown_request()) {
		this->_cluster->wait_source_check(this->_cluster->get_source_check_interval_ms());
		if (this->_thread->is_shutdown_request()) {
			break;
		}
		this->_check_once();
	}
	return 0;
}

void handler_source_validator::probe(const string& node_key, cluster* cl, source_probe& p) {
	p = source_probe();
	string host;
	int port = 0;
	if (cl->from_node_key(node_key, host, port) < 0 || host.empty()) {
		return;
	}
	connection_tcp* t = new connection_tcp(host, port);
	t->set_connect_timeout_ms(3000);
	t->set_connect_retry_limit(1);
	t->set_read_timeout(5000);
	shared_connection c(t);
	if (c->open() < 0) {
		return;
	}
	t->set_deadline_from_now(8000);
	op_meta* meta = new op_meta(c, NULL, NULL);
	bool wal = false;
	string id;
	uint64_t lsn = 0;
	const int rc = meta->run_client_features(wal, id, lsn);
	p.source_epoch = meta->get_peer_source_epoch();
	p.epoch_token = meta->get_peer_epoch_token();
	delete meta;
	if (rc != 0 || id.empty()) {
		return;
	}
	p.master_id = id;
	p.complete = true;
}

void handler_source_validator::_check_once() {
	cluster::role r;
	cluster::state st;
	int partition = -1;
#ifdef HAVE_LIBROCKSDB
	{
		// The old master's rejoin (docs/design-old-master-continuation.md 6): a copy frozen as a FENCED old master is decided every
		// tick, so that a grant that came while the successor could not be asked is acted on, and a grant that never comes runs out
		// into a sticky HOLD after left_grant_wait_ms. Nothing else about this copy is looked at here: a copy without that
		// evidence (every copy of an unmarked window) costs one atomic read.
		storage_rocksdb* lrdb = dynamic_cast<storage_rocksdb*>(this->_cluster->get_storage());
		if (lrdb != NULL && lrdb->get_left_guard_state() == left_guard::st_fenced) {
			cluster::role lr = cluster::role_proxy;
			cluster::state ls = cluster::state_prepare;
			int lp = -1;
			const bool known = this->_cluster->get_own_assignment(lr, ls, lp);
			const bool slave_prepare = known && lr == cluster::role_slave && ls == cluster::state_prepare && lp >= 0;
			if (slave_prepare) {
				left_peer* peer = new_left_peer_tcp(this->_cluster, lp);
				storage_rocksdb::left_rejoin_result res;
				lrdb->left_rejoin_attempt(*peer, slave_prepare, lp, res);
				delete peer;
				if (res.kind == "installed") {
					this->_cluster->resume_after_left_guard();
				}
			}
		}
	}
#endif
	if (!this->_cluster->get_own_assignment(r, st, partition) || r != cluster::role_slave || partition < 0) {
		return;
	}
	const source_binding b = this->_cluster->get_read_source();
#ifdef HAVE_LIBROCKSDB
	// COPY RETENTION (design §8): a retained old copy is deleted only when
	// its attempt was verified, the live copy is the one that replaced it,
	// the read source is bound eligible to the recorded history, and this
	// replica is Active in its OWN map. Otherwise it stays (approval).
	{
		storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(this->_cluster->get_storage());
		if (rdb != NULL && !rdb->list_retained().empty()) {
			string report;
			rdb->reap_retained(b.master_id, b.source_epoch, b.st == source_binding::eligible, st == cluster::state_active, report);
			if (!report.empty()) {
				log_info("retained copies kept: %s", report.c_str());
			}
		}
	}
#endif
	if (b.st == source_binding::none || b.st == source_binding::needs_rebuild) {
		return;
	}
	const string current = this->_cluster->get_partition_master_key(partition);
	source_probe p;
	if (!current.empty() && !b.master_id.empty()) {
		handler_source_validator::probe(current, this->_cluster, p);
#ifdef HAVE_LIBROCKSDB
		storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(this->_cluster->get_storage());
		if (rdb != NULL && p.complete && p.source_epoch != b.source_epoch) {
			p.continued_source_behind = rdb->continuation_source_behind(p.source_epoch);
			p.continued_left_master_id = p.master_id != b.master_id && rdb->continuation_left_master_id(p.master_id);
		}
#endif
	}
	const source_decision d = decide_source(b, current, p);
	if (d == decision_keep) {
		return;
	}
	ostringstream why;
	switch (d) {
	case decision_rebind:
		why << "partition master " << current << " has the copy's lineage " << b.master_id << " and history "
			<< (b.source_epoch.empty() ? string("(legacy: lineage only)") : b.source_epoch);
		break;
	case decision_wait_unknown:
		if (current.empty()) why << "the partition has no master in the accepted map";
		else if (!p.complete) why << "the partition master " << current << " could not be probed (Unknown)";
		else why << "the partition master " << current << " answered without a comparable source epoch (copy: "
			<< (b.source_epoch.empty() ? string("legacy") : b.source_epoch) << ")";
		break;
	case decision_needs_rebuild:
		if (p.master_id != b.master_id) why << "lineage differs: copy " << b.master_id << ", master " << current << " " << p.master_id;
		else why << "history differs: copy " << b.source_epoch << ", master " << current << " " << p.source_epoch;
		break;
	default:
		break;
	}
	this->_cluster->apply_source_decision(b.generation, current, d, why.str());
}

}	// namespace flare
}	// namespace gree
