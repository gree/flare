/**
 *	op_prewarm.cc
 *
 *	implementation of gree::flare::op_prewarm (see the header)
 */
#include "op_prewarm.h"
#include "app.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

#include <cstdlib>
#include <sstream>

namespace gree {
namespace flare {

static const uint64_t kCancelWaitMs = 1500;

op_prewarm::op_prewarm(shared_connection c, storage* st):
		op(c, "prewarm"),
		_storage(st),
		_budget_mb(0),
		_deadline_ms(0),
		_rate_kbps(0) {
}

op_prewarm::~op_prewarm() {
}

static bool parse_u64(const string& s, uint64_t& v) {
	char* end = NULL;
	if (s.empty() || s[0] == '-') {
		return false;
	}
	v = strtoull(s.c_str(), &end, 10);
	return end != NULL && *end == '\0';
}

int op_prewarm::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	istringstream in(p);
	delete[] p;
	string budget, deadline, rate, extra;
	in >> this->_action;
	if (this->_action == "start") {
		in >> budget >> deadline >> rate;
		if (!parse_u64(budget, this->_budget_mb) || !parse_u64(deadline, this->_deadline_ms)) {
			return -1;
		}
		if (!rate.empty() && !parse_u64(rate, this->_rate_kbps)) {
			return -1;
		}
	} else if (this->_action != "cancel" && this->_action != "status") {
		return -1;
	}
	if (in >> extra) {
		return -1;
	}
	return 0;
}

int op_prewarm::_run_server() {
#ifdef HAVE_LIBROCKSDB
	storage_rocksdb* rdb = this->_storage ? dynamic_cast<storage_rocksdb*>(this->_storage) : NULL;
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "not_supported");
	}
	if (this->_action == "start") {
		string err;
		if (rdb->prewarm_start(this->_budget_mb, this->_deadline_ms, this->_rate_kbps, err) < 0) {
			return this->_send_result(result_server_error, ("prewarm_" + err).c_str());
		}
	} else if (this->_action == "cancel") {
		// returns once the run has stopped (the reply's state is then done/aborted); if it did not stop within
		// the bound the reply says `running` and the caller keeps polling `status`
		rdb->prewarm_cancel_wait(kCancelWaitMs);
	}
	const cache_prewarm::stats_t s = rdb->prewarm_stats();
	static const char* names[] = { "idle", "running", "done", "aborted" };
	ostringstream o;
	o << "STAT prewarm_state " << names[s.state] << "\r\n"
	  << "STAT prewarm_reason " << (s.reason.empty() ? "none" : s.reason) << "\r\n"
	  << "STAT prewarm_bytes_read " << s.bytes_read << "\r\n"
	  << "STAT prewarm_bytes_skipped_cached " << s.bytes_skipped_cached << "\r\n"
	  << "STAT prewarm_bytes_budget " << s.bytes_budget << "\r\n"
	  << "STAT prewarm_files_total " << s.files_total << "\r\n"
	  << "STAT prewarm_files_done " << s.files_done << "\r\n"
	  << "STAT prewarm_files_missing " << s.files_missing << "\r\n"
	  << "STAT prewarm_rate_kbps " << s.rate_kbps << "\r\n"
	  << "STAT prewarm_elapsed_ms " << s.elapsed_ms << "\r\n";
	const string line = o.str();
	this->_connection->write(line.c_str(), line.size());
	return this->_send_result(result_end);
#else
	(void)this->_storage;
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

}	// namespace flare
}	// namespace gree
