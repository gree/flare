/**
 *	op_repl_retired_ack.cc
 *
 *	implementation of gree::flare::op_repl_retired_ack (see the header)
 */
#include "op_repl_retired_ack.h"

namespace gree {
namespace flare {

op_repl_retired_ack::op_repl_retired_ack(shared_connection c):
		op(c, "repl_retired_ack"),
		_s(0) {
}

op_repl_retired_ack::~op_repl_retired_ack() {
}

int op_repl_retired_ack::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	// the parser took the command word; what is left is "<S>"
	const string line = string("repl_retired_ack ") + p;
	delete[] p;
	return wal_standby::dial::parse_retired_ack(line, this->_s) ? 0 : -1;
}

int op_repl_retired_ack::_run_server() {
	if (!this->_handler) {
		return this->_send_result(result_server_error, "not_a_dial_connection");
	}
	string why;
	if (!this->_handler(this->_s, why)) {
		return this->_send_result(result_server_error, why.empty() ? "refused" : why.c_str());
	}
	return this->_send_result(result_ok);
}

}	// namespace flare
}	// namespace gree
