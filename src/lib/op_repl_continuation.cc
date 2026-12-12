/**
 *	op_repl_continuation.cc
 *
 *	implementation of gree::flare::op_repl_continuation (see the header)
 */
#include "op_repl_continuation.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

#include <sstream>

namespace gree {
namespace flare {

op_repl_continuation::op_repl_continuation(shared_connection c, storage* st):
		op(c, "repl_continuation"),
		_storage(st),
		_with_copy(false) {
}

op_repl_continuation::~op_repl_continuation() {
}

int op_repl_continuation::_parse_text_server_parameters() {
	char* p;
	if (this->_connection->readline(&p) < 0) {
		return -1;
	}
	istringstream in(p);
	delete[] p;
	string epoch, opt, extra;
	if (!(in >> epoch)) {
		return -1;
	}
	if (in >> opt) {
		if (opt != "copy" || (in >> extra)) {
			return -1;
		}
		this->_with_copy = true;
	}
	this->_from_epoch = epoch;
	return 0;
}

int op_repl_continuation::_run_server() {
#ifdef HAVE_LIBROCKSDB
	if (this->_storage->get_type() != storage::type_rocksdb) {
		return this->_send_result(result_server_error, "not_supported");
	}
	storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(this->_storage);
	if (rdb == NULL) {
		return this->_send_result(result_server_error, "internal_error");
	}
	// an empty or placeholder epoch is never answered for (no way around the
	// expected_epoch of repl_sync_wal)
	if (this->_from_epoch.empty() || this->_from_epoch == "-") {
		return this->_send_result(result_server_error, "bad_epoch");
	}
	storage_rocksdb::continuation_probe_result r;
	const int rc = rdb->continuation_probe(this->_from_epoch, r);
	if (rc == -2) {
		return this->_send_result(result_server_error, "identity_changed");
	}
	if (rc != 0) {
		return this->_send_result(result_server_error, "generations_unavailable");
	}
	ostringstream s;
	s << "EPOCH " << r.epoch << " " << r.latest << " " << r.incarnation << " " << r.master_id << "\r\n";
	if (this->_with_copy) {
		s << "COPY " << (r.copy_id.empty() ? string("-") : r.copy_id) << "\r\n"
			<< "REASON " << (r.epoch_reason.empty() ? string("-") : r.epoch_reason) << "\r\n";
	}
	if (r.has_record) {
		s << "CONTINUATION " << r.record << "\r\n";
		if (r.next_known) {
			s << "NEXT " << r.next_base << "\r\n";
		} else {
			s << "NEXT none\r\n";
		}
	} else {
		s << "CONTINUATION none " << (r.why.empty() ? "absent" : r.why) << "\r\n";
	}
	const string out = s.str();
	this->_connection->write(out.c_str(), out.size());
	return this->_send_result(result_end);
#else
	(void)this->_storage;
	return this->_send_result(result_server_error, "not_compiled");
#endif
}

}	// namespace flare
}	// namespace gree
