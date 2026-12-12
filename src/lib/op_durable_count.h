/**
 *	op_durable_count.h
 *
 *	Durable live-key count (docs/durable-key-count-s2.md): the operator arms (or
 *	disarms) this node after the S1 gate proved every reader capable. There is no
 *	operator-facing switch: this is the channel of the operator's automatic,
 *	ordered enable (standbys and replicas first, masters last).
 *
 *	syntax: durable_count arm <token>     token = v1:<floor>:<inventoryRev>:<hash>
 *	        durable_count disarm
 *	        durable_count status
 *	reply:  STAT durable_count_result <armed|already|disarmed|refused:<reason>|failed|off|armed|ready>
 *	        END
 */
#ifndef	OP_DURABLE_COUNT_H
#define	OP_DURABLE_COUNT_H

#include "op.h"
#include "cluster.h"
#include "storage.h"

using namespace std;

namespace gree {
namespace flare {

class op_durable_count : public op {
protected:
	cluster*	_cluster;
	storage*	_storage;
	string		_verb;
	string		_token;

public:
	op_durable_count(shared_connection c, cluster* cl, storage* st);
	virtual ~op_durable_count();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_DURABLE_COUNT_H
