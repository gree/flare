/**
 *	op_repl_snapshot_request.cc
 *
 *	implementation of gree::flare::op_repl_snapshot_request (see the header)
 */
#include "op_repl_snapshot_request.h"

namespace gree {
namespace flare {

op_repl_snapshot_request::op_repl_snapshot_request(shared_connection c):
		op(c, "repl_snapshot_request") {
}

op_repl_snapshot_request::~op_repl_snapshot_request() {
}

int op_repl_snapshot_request::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	// the parser took the command word; what is left is "<partition> <session_gen> <attempt_id>"
	const string line = string("repl_snapshot_request ") + p;
	delete[] p;
	return wal_standby::dial::parse_snapshot_request(line, this->_request) ? 0 : -1;
}

int op_repl_snapshot_request::_run_server() {
	if (!this->_handler) {
		return this->_send_result(result_server_error, "not_a_dial_connection");
	}
	string why;
	if (!this->_handler(this->_request, why)) {
		return this->_send_result(result_server_error, why.empty() ? "refused" : why.c_str());
	}
	return this->_send_result(result_ok);
}

}	// namespace flare
}	// namespace gree
