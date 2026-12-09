/**
 *	external_follower_dial.h
 *
 *	REVERSE DIAL of the external WAL standby (docs/WAL_STANDBY_FOLLOW.md): while
 *	this node is a partition master it opens a TCP connection to every standby
 *	registered with `external-follower-dial`, names itself with one hello line
 *	and then SERVES that connection exactly as it serves an accepted one: the
 *	standby is the client of repl_sync_wal / repl_continuation / stats, and asks
 *	for a snapshot with repl_snapshot_request, which the master answers by
 *	dialing a second connection for it (standby_dial_policy.h has the lines).
 *
 *	Only the current master dials. A target removed from the configuration, or the node
 *	becoming master of another partition, closes the connection and every snapshot in flight.
 *	A DEMOTION by a planned handover does not close the control connection: the node RETIRES
 *	(standby_retire_policy.h): its last position S is read inside the write section that applied
 *	the demoting map, the standby reads up to S over the same connection, the master says
 *	TAIL_END <S>, the standby answers repl_retired_ack <S>, the connection closes. The retiring
 *	ends at the first of: the ack, a connection error, drain-ms, the pinned WAL growing past
 *	pin-bytes, the standby being too far from S, the process stopping, a newer retiring. Every
 *	send has a deadline, the WAL pin is released by every exit, and nothing a handover waits for
 *	(writes, the map, preStop) waits for it. Nothing is dialed again until the node is master again.
 */
#ifndef	EXTERNAL_FOLLOWER_DIAL_H
#define	EXTERNAL_FOLLOWER_DIAL_H

#include <pthread.h>

#include <map>
#include <string>
#include <vector>

#include <boost/shared_ptr.hpp>

#include "standby_dial_policy.h"
#include "standby_retire_policy.h"

namespace gree {
namespace flare {

class external_follower_dialer {
public:
	struct settings {
		std::vector<wal_standby::dial::target>	targets;
		int										interval_ms;
		std::string								cluster_id;
		wal_standby::dial::retire_limits		retire;			// the tail drain's limits (external-follower-retire-*)
		settings(): interval_ms(5000) {}
	};

	static external_follower_dialer& instance();

	// startup and reload: starts the dial of a new target, stops the dial of a removed one
	void configure(const settings& s);
	// every node map change (cluster::_reconstruct_node_partition), inside the write section that applied the map: never
	// waits for a connection. A demotion fixes S and starts the retiring, a re-promotion is the rollback map (R3).
	void note_master(bool master, int partition);
	// at exit: closes everything and joins
	void stop_all();

	struct worker;
	typedef boost::shared_ptr<worker> shared_worker;
private:
	external_follower_dialer();
	~external_follower_dialer();
	external_follower_dialer(const external_follower_dialer&);
	external_follower_dialer& operator=(const external_follower_dialer&);

	friend struct worker;
	pthread_mutex_t							_mu;
	settings								_settings;
	bool									_master;
	int										_partition;
	bool									_stopping;
	std::map<std::string, shared_worker>	_workers;
	pthread_t								_reaper;
	bool									_reaper_started;
	int										_reaper_stop;		// flag_get / flag_set only

	// asked by the workers
	bool _wanted(const wal_standby::dial::target& t, int& partition, std::string& cluster_id, int& interval_ms);
	wal_standby::dial::retire_limits _retire_limits();
	void _drop_all_connections();
	std::vector<shared_worker> _all_workers();
	// the limits of every retiring are looked at here (a connection thread may be blocked in a read or a send)
	static void* _reaper_entry(void* self);
	void _reaper_loop();
};

}	// namespace flare
}	// namespace gree

#endif	// EXTERNAL_FOLLOWER_DIAL_H
