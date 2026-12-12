/**
 *	op_prewarm.h
 *
 *	Page-cache prewarm of the data CF (cache_prewarm.h), asked of the successor
 *	before a planned handover (docs/switch-latency-analysis.md, improvement 2).
 *
 *	bounds (cache_prewarm::kMax*): budget_mb <= 1048576 (1 TiB), deadline_ms <= 86400000 (24 h),
 *	rate_kbps <= 16777216 (16 GiB/s); a malformed or larger value (also >= 2^64) is CLIENT_ERROR
 *	prewarm_out_of_range|prewarm_bad_argument <name>, nothing is clamped.
 *
 *	syntax: prewarm start <budget_mb> <deadline_ms> [<rate_kbps>]
 *	                                  (budget_mb 0 = the block cache size, capped by free memory;
 *	                                   deadline_ms 0 = none; rate_kbps 0/absent = 51200)
 *	        prewarm cancel                (returns after the run has stopped, at most 1.5 s; the reply state is
 *	                                       then done/aborted — `running` means it had not stopped yet: poll status)
 *	        prewarm status
 *	reply:  STAT prewarm_state <idle|running|done|aborted>
 *	        STAT prewarm_reason <completed|budget|cancelled|deadline|memory|memory_unknown|...|none>
 *	        STAT prewarm_bytes_read / prewarm_bytes_skipped_cached / prewarm_bytes_budget
 *	        STAT prewarm_files_total / prewarm_files_done / prewarm_files_missing
 *	        STAT prewarm_rate_kbps / prewarm_elapsed_ms
 *	        END
 *	`start` returns at once (the run is on its own thread); poll `status`.
 *	SERVER_ERROR prewarm_running | prewarm_no_files | prewarm_memory_unknown | not_supported
 */
#ifndef	OP_PREWARM_H
#define	OP_PREWARM_H

#include "op.h"
#include "storage.h"

using namespace std;

namespace gree {
namespace flare {

class op_prewarm : public op {
protected:
	storage*	_storage;
	string		_action;
	uint64_t	_budget_mb;
	uint64_t	_deadline_ms;
	uint64_t	_rate_kbps;
	string		_error;		// a bad argument: answered as CLIENT_ERROR by _run_server

public:
	op_prewarm(shared_connection c, storage* st);
	virtual ~op_prewarm();

protected:
	virtual int _parse_text_server_parameters();
	virtual int _run_server();
};

}	// namespace flare
}	// namespace gree

#endif	// OP_PREWARM_H
