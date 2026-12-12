/**
 *	op_repl_left_confirm.h
 *
 *	The successor's side of the old master's rejoin (docs/design-old-master-continuation.md 6, 6.2, 7.3): the old master asks the
 *	master of its partition to confirm before it installs. Two ops of the node protocol:
 *
 *	  repl_left_confirm <hid> <grant_id> <d2> <left_copy_id> <L>
 *	      STAT left_confirm_result ok | refused:<why>
 *	      [ok only] STAT left_confirm_nonce <n>, STAT left_confirm_pin_lease_deadline_ms <ms>, STAT left_confirm_latch_ttl_ms <ms>,
 *	                STAT left_confirm_latest <seq>
 *	      END
 *	  repl_left_installed <hid> <grant_id>
 *	      STAT left_installed_result released | already | refused:<why>
 *	      END
 *
 *	The first takes the pin owner's lease and the confirm latch; while the latch is held this node begins no other handover
 *	(left_confirm_busy). The second ends the latch. Neither writes into the DB.
 */
#ifndef	OP_REPL_LEFT_CONFIRM_H
#define	OP_REPL_LEFT_CONFIRM_H

#include "op.h"
#include "storage.h"
#include "cluster.h"

#include <vector>

using namespace std;

namespace gree {
namespace flare {

class op_repl_left_confirm : public op {
protected:
	storage*	_storage;
	cluster*	_cluster;
	vector<string>	_args;

public:
	op_repl_left_confirm(shared_connection c, storage* st, cluster* cl);
	virtual ~op_repl_left_confirm();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

class op_repl_left_installed : public op {
protected:
	storage*	_storage;
	vector<string>	_args;

public:
	op_repl_left_installed(shared_connection c, storage* st);
	virtual ~op_repl_left_installed();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_LEFT_CONFIRM_H
