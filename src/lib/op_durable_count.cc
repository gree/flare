/**
 *	op_durable_count.cc
 *
 *	implementation of gree::flare::op_durable_count (see the header)
 */
#include "op_durable_count.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

namespace gree {
namespace flare {

op_durable_count::op_durable_count(shared_connection c, cluster* cl, storage* st):
		op(c, "durable_count"),
		_cluster(cl),
		_storage(st) {
}

op_durable_count::~op_durable_count() {
}

int op_durable_count::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	char q[BUFSIZ];
	int n = util::next_word(p, q, sizeof(q));
	this->_verb = q;
	n += util::next_word(p+n, q, sizeof(q));
	this->_token = q;
	delete[] p;
	if (this->_verb == "arm" ? this->_token.empty() : (this->_verb != "disarm" && this->_verb != "status")) {
		log_warning("durable_count: usage durable_count arm <token> | disarm | status", 0);
		return -1;
	}
	return 0;
}

int op_durable_count::_run_server() {
#ifdef HAVE_LIBROCKSDB
	storage_rocksdb* rdb = this->_storage ? dynamic_cast<storage_rocksdb*>(this->_storage) : NULL;
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "not_supported");
	}
	string result;
	if (this->_verb == "arm") {
		rdb->durable_count_arm(this->_token, result);
	} else if (this->_verb == "disarm") {
		rdb->durable_count_disarm(result);
	} else {
		result = rdb->durable_count_state();
	}
	char line[BUFSIZ];
	snprintf(line, sizeof(line), "STAT durable_count_result %s\r\n", result.c_str());
	this->_connection->write(line, strlen(line));
	return this->_send_result(result_end);
#else
	(void)this->_cluster;
	(void)this->_storage;
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

}	// namespace flare
}	// namespace gree
