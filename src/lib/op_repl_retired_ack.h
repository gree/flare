/**
 *	op_repl_retired_ack.h
 *
 *	Reverse dial, tail drain (docs/WAL_STANDBY_FOLLOW.md): the standby tells the RETIRING old master,
 *	over the connection the master dialed, that it has applied the master's last position S durably:
 *
 *	  repl_retired_ack <S>
 *	  -> OK              the master ends its retiring (and closes the connection)
 *	  -> SERVER_ERROR <why>
 *
 *	It means something only on a dial control connection: the dialer installs the handler (it knows
 *	its retiring). On any other connection there is no handler and the request is refused.
 */
#ifndef	OP_REPL_RETIRED_ACK_H
#define	OP_REPL_RETIRED_ACK_H

#include <boost/function.hpp>

#include "op.h"
#include "standby_retire_policy.h"

using namespace std;

namespace gree {
namespace flare {

class op_repl_retired_ack : public op {
public:
	// false + why = refuse (SERVER_ERROR why); true = accepted (OK)
	typedef boost::function<bool (uint64_t, string&)> handler_type;

protected:
	uint64_t		_s;
	handler_type	_handler;

public:
	explicit op_repl_retired_ack(shared_connection c);
	virtual ~op_repl_retired_ack();

	void set_handler(handler_type h) { this->_handler = h; }
	uint64_t get_s() const { return this->_s; }

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_RETIRED_ACK_H
