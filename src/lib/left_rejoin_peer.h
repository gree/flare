/**
 *	left_rejoin_peer.h
 *
 *	Old master continuation (docs/design-old-master-continuation.md, section 6): the three questions the old
 *	master asks the master of its partition (the successor), as an interface, so the storage's rejoin driver
 *	(storage_rocksdb::left_rejoin_attempt) does not know about sockets:
 *
 *	  probe     `repl_continuation <E> copy`  the identity, the record the successor committed for this window, the
 *	            first batch above S
 *	  confirm   `repl_left_confirm ...`       H4: the successor's confirmation (pin owner, latch)
 *	  installed `repl_left_installed ...`     the latch is released
 *
 *	left_peer_tcp (left_rejoin_peer.cc) asks the master of the partition in the node map over the node protocol;
 *	the cutter tests wire a fake that calls the successor's storage directly.
 */
#ifndef	LEFT_REJOIN_PEER_H
#define	LEFT_REJOIN_PEER_H

#include <stdint.h>
#include <string>
#include <vector>

using namespace std;

namespace gree {
namespace flare {

class left_peer {
public:
	virtual ~left_peer() {}
	// the reply lines of `repl_continuation <from_epoch> copy`, without the closing END. false = no whole answer.
	virtual bool probe(const string& from_epoch, vector<string>& lines) = 0;
	// the reply lines of `repl_left_confirm <hid> <grant_id> <d2> <left_copy_id> <L>`. false = no whole answer.
	virtual bool confirm(const string& hid, const string& grant_id, const string& d2, const string& left_copy_id,
		uint64_t last_lsn, vector<string>& lines) = 0;
	// `repl_left_installed <hid> <grant_id>`. Best effort: the latch ends by itself.
	virtual bool installed(const string& hid, const string& grant_id, vector<string>& lines) = 0;
};

class cluster;

// the master of this node's partition, asked over the node protocol (short deadlines, never retried here)
left_peer* new_left_peer_tcp(cluster* cl, int partition);

}	// namespace flare
}	// namespace gree

#endif	// LEFT_REJOIN_PEER_H
