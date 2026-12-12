/**
 *	op_history.h
 *
 *	History continuation across an ordered handover
 *	(docs/design-handover-history-continuation.md, 6th revision). Sent by
 *	the operator only; nothing active changes until the commit, which flared
 *	makes itself when it accepts the map naming the prepared successor
 *	(replica) or is promoted (successor).
 *
 *	syntax: history promote_prepare <hid> <partition> <successor> <deadline_ms>
 *	            [<old_last_lsn> <left_master_id> <left_incarnation> <leader_epoch>]   (F1: the old master's fence evidence, all or nothing)
 *	        history prepare <hid> <partition> <successor> <from_epoch> <to_epoch> <seq> <master_id> <deadline_ms> <incarnation>
 *	        history arm <hid> <map_version>     (bind to the exact V2 map)
 *	        history discard <hid>
 *	        (the 100 ms window's lines carry the leader generation g; see op_history.cc)
 *	        history seal <hid> <g> <L> <left_master_id> <left_incarnation> <wait_ms> <commit_deadline> <arm_version> <S|-> <master_id'|-> <pod_uid|->
 *	            [<left_copy_id> <d01_map_version> <d01>]          (a continuation-marked window: successor only, all three or none)
 *	        The old master's side of a continuation-marked window (docs/design-old-master-continuation.md 4.1):
 *	        history left_pending <hid> <g> <part> <leader_epoch> <map_version> <E> <left_copy_id> <left_master_id>
 *	            <left_incarnation> <succ_master_id> <succ_incarnation> <succ_copy_id>         (P0)
 *	        history fence_report <hid> <g> <part> <V1> <wait_ms> marked <leader_epoch> <map_version> <E> <left_copy_id>
 *	            <left_master_id> <left_incarnation> <succ_master_id> <succ_incarnation> <succ_copy_id>    (F1..F5)
 *	        history left_pending_cancel <hid> <g>              (before the fence only)
 *	        history left_fence_release | left_fence_release_begin | left_fence_release_commit ...   (do not exist: refused:release_unsupported)
 *	reply:  STAT history_result <prepared|already|discarded|refused:...|failed:...>
 *	        [STAT history_to_epoch / history_seq / history_master_id] (promote_prepare)
 *	        END
 */
#ifndef	OP_HISTORY_H
#define	OP_HISTORY_H

#include <vector>

#include "op.h"
#include <sstream>
#include "storage.h"
#include "cluster.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

using namespace std;

namespace gree {
namespace flare {

class op_history : public op {
protected:
	storage*	_storage;
	cluster*	_cluster;
	vector<string>	_args;

public:
	op_history(shared_connection c, storage* st, cluster* cl = NULL);
	virtual ~op_history();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
#ifdef HAVE_LIBROCKSDB
	int _run_server_window(storage_rocksdb* rdb);
	int _fence_report(storage_rocksdb* rdb);
	void _left_rejoin_attempt(storage_rocksdb* rdb, ostringstream& extra);
#endif
};

}	// namespace flare
}	// namespace gree

#endif	// OP_HISTORY_H
