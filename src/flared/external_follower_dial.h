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
 *	Only the current master dials; a demotion (or a target removed from the
 *	configuration) closes the connection and every snapshot in flight, and
 *	nothing is dialed again until the node is master again.
 */
#ifndef	EXTERNAL_FOLLOWER_DIAL_H
#define	EXTERNAL_FOLLOWER_DIAL_H

#include <pthread.h>

#include <map>
#include <string>
#include <vector>

#include "standby_dial_policy.h"

namespace gree {
namespace flare {

class external_follower_dialer {
public:
	struct settings {
		std::vector<wal_standby::dial::target>	targets;
		int										interval_ms;
		std::string								cluster_id;
		settings(): interval_ms(5000) {}
	};

	static external_follower_dialer& instance();

	// startup and reload: starts the dial of a new target, stops the dial of a removed one
	void configure(const settings& s);
	// every node map change (cluster::_reconstruct_node_partition): never blocks
	void note_master(bool master, int partition);
	// at exit: closes everything and joins
	void stop_all();

	struct worker;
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
	std::map<std::string, worker*>			_workers;

	// asked by the workers
	bool _wanted(const wal_standby::dial::target& t, int& partition, std::string& cluster_id, int& interval_ms);
	void _drop_all_connections();
};

}	// namespace flare
}	// namespace gree

#endif	// EXTERNAL_FOLLOWER_DIAL_H
