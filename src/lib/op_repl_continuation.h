/**
 *	op_repl_continuation.h
 *
 *	The non-applying probe an external WAL follower reads the evidence of a
 *	planned handover with (docs/design-wal-standby-chain.md §4). It returns
 *	identifiers and numbers only: no WAL batch, no key, no value. It takes a
 *	read lock, writes nothing and does not enter the external follower
 *	registry.
 *
 *	syntax: repl_continuation <from_epoch> [copy]
 *	        `copy` (the old master's rejoin, design 6): the reply carries two more lines after EPOCH, `COPY <copy_id>` and
 *	        `REASON <epoch reason>`; without it the reply is byte for byte what it always was
 *	reply:  EPOCH <epoch> <latest> <incarnation> <master_id>
 *	        CONTINUATION none <why>
 *	      | CONTINUATION v1 <hid> <from_epoch> <to_epoch> <seq> <left_master_id> <left_incarnation>
 *	            <master_id> <incarnation> <old_last_lsn> <caught_up> <leader_epoch> <map_version> completed
 *	        NEXT <base> | NEXT none
 *	        END
 */
#ifndef	OP_REPL_CONTINUATION_H
#define	OP_REPL_CONTINUATION_H

#include "op.h"
#include "storage.h"

using namespace std;

namespace gree {
namespace flare {

class op_repl_continuation : public op {
protected:
	storage*	_storage;
	string		_from_epoch;
	bool		_with_copy;

public:
	op_repl_continuation(shared_connection c, storage* st);
	virtual ~op_repl_continuation();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_REPL_CONTINUATION_H
