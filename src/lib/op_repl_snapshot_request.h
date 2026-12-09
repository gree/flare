/**
 *	op_repl_snapshot_request.h
 *
 *	Reverse dial (docs/WAL_STANDBY_FOLLOW.md): the standby asks the master, over
 *	the connection the master dialed, for a snapshot:
 *
 *	  repl_snapshot_request <partition> <session_gen> <attempt_id>
 *	  -> OK            the master dials a SECOND connection and serves one repl_snapshot on it
 *	  -> SERVER_ERROR <why>
 *
 *	It means something only on a dial control connection: the dialer installs the
 *	handler (it knows its own session). On any other connection there is no
 *	handler and the request is refused, so a normal client cannot make the node
 *	connect anywhere.
 */
#ifndef	OP_REPL_SNAPSHOT_REQUEST_H
#define	OP_REPL_SNAPSHOT_REQUEST_H

#include <boost/function.hpp>

#include "op.h"
#include "standby_dial_policy.h"

using namespace std;

namespace gree {
namespace flare {

class op_repl_snapshot_request : public op {
public:
	// false + why = refuse (SERVER_ERROR why); true = accepted (OK)
	typedef boost::function<bool (const wal_standby::dial::snapshot_request&, string&)> handler_type;

protected:
	wal_standby::dial::snapshot_request	_request;
	handler_type						_handler;

public:
	explicit op_repl_snapshot_request(shared_connection c);
	virtual ~op_repl_snapshot_request();

	void set_handler(handler_type h) { this->_handler = h; }
	const wal_standby::dial::snapshot_request& get_request() const { return this->_request; }

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_SNAPSHOT_REQUEST_H
