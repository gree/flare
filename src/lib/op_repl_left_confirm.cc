/**
 *	op_repl_left_confirm.cc
 *
 *	implementation of gree::flare::op_repl_left_confirm / op_repl_left_installed (see the header)
 */
#include "op_repl_left_confirm.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

#include <cstdlib>
#include <sstream>

namespace gree {
namespace flare {

namespace {
int read_words(shared_connection c, vector<string>& out, size_t n) {
	char* p;
	if (c->readline(&p) < 0) {
		return -1;
	}
	istringstream in(p);
	delete[] p;
	string a;
	while (in >> a) {
		out.push_back(a);
	}
	return out.size() == n ? 0 : -1;
}
}	// anonymous namespace

op_repl_left_confirm::op_repl_left_confirm(shared_connection c, storage* st, cluster* cl):
		op(c, "repl_left_confirm"),
		_storage(st),
		_cluster(cl) {
}

op_repl_left_confirm::~op_repl_left_confirm() {
}

int op_repl_left_confirm::_parse_text_server_parameters() {
	return read_words(this->_connection, this->_args, 5);
}

int op_repl_left_confirm::_run_server() {
#ifdef HAVE_LIBROCKSDB
	storage_rocksdb* rdb = this->_storage ? dynamic_cast<storage_rocksdb*>(this->_storage) : NULL;
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "not_supported");
	}
	const vector<string>& a = this->_args;
	char* end = NULL;
	const uint64_t last_lsn = strtoull(a[4].c_str(), &end, 10);
	if (a[4].empty() || end == NULL || *end != '\0') {
		return this->_send_result(result_client_error, "bad number");
	}
	int64_t master_partition = -1;
	if (this->_cluster != NULL) {
		cluster::role r = cluster::role_proxy;
		cluster::state st = cluster::state_prepare;
		int partition = -1;
		if (this->_cluster->get_own_assignment(r, st, partition) && r == cluster::role_master && st == cluster::state_active && partition >= 0) {
			master_partition = partition;
		}
	}
	string result;
	storage_rocksdb::left_confirm_reply out;
	rdb->left_confirm(a[0], a[1], a[2], a[3], last_lsn, master_partition, result, out);
	ostringstream s;
	s << "STAT left_confirm_result " << result << "\r\n";
	if (result == "ok") {
		s << "STAT left_confirm_nonce " << out.nonce << "\r\n"
			<< "STAT left_confirm_pin_lease_deadline_ms " << out.pin_lease_deadline_ms << "\r\n"
			<< "STAT left_confirm_latch_ttl_ms " << out.latch_ttl_ms << "\r\n"
			<< "STAT left_confirm_latest " << out.latest << "\r\n";
	}
	const string line = s.str();
	this->_connection->write(line.c_str(), line.size());
	return this->_send_result(result_end);
#else
	(void)this->_storage;
	(void)this->_cluster;
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

op_repl_left_installed::op_repl_left_installed(shared_connection c, storage* st):
		op(c, "repl_left_installed"),
		_storage(st) {
}

op_repl_left_installed::~op_repl_left_installed() {
}

int op_repl_left_installed::_parse_text_server_parameters() {
	return read_words(this->_connection, this->_args, 2);
}

int op_repl_left_installed::_run_server() {
#ifdef HAVE_LIBROCKSDB
	storage_rocksdb* rdb = this->_storage ? dynamic_cast<storage_rocksdb*>(this->_storage) : NULL;
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "not_supported");
	}
	string result;
	rdb->left_installed(this->_args[0], this->_args[1], result);
	const string line = "STAT left_installed_result " + result + "\r\n";
	this->_connection->write(line.c_str(), line.size());
	return this->_send_result(result_end);
#else
	(void)this->_storage;
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

}	// namespace flare
}	// namespace gree
