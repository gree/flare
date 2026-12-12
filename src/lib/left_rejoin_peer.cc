/**
 *	left_rejoin_peer.cc
 *
 *	left_peer over the node protocol (see left_rejoin_peer.h): the master of this node's partition in the node map is dialled for each
 *	question, with short deadlines, and asked one line. Nothing is retried here (the driver is called again by its tick) and nothing is
 *	cached (the master of the partition can change between two questions; the driver's decision binds what it read).
 */
#include "left_rejoin_peer.h"
#include "cluster.h"
#include "connection_tcp.h"

#include <sstream>

namespace gree {
namespace flare {

namespace {
class left_peer_tcp : public left_peer {
public:
	left_peer_tcp(cluster* cl, int partition): _cluster(cl), _partition(partition) {}
	virtual ~left_peer_tcp() {}
	virtual bool probe(const string& from_epoch, vector<string>& lines) {
		return this->_ask("repl_continuation " + from_epoch + " copy", lines);
	}
	virtual bool confirm(const string& hid, const string& grant_id, const string& d2, const string& left_copy_id,
			uint64_t last_lsn, vector<string>& lines) {
		ostringstream o;
		o << "repl_left_confirm " << hid << " " << grant_id << " " << d2 << " " << left_copy_id << " " << last_lsn;
		return this->_ask(o.str(), lines);
	}
	virtual bool installed(const string& hid, const string& grant_id, vector<string>& lines) {
		return this->_ask("repl_left_installed " + hid + " " + grant_id, lines);
	}
private:
	// one line out, the reply lines in until END (the lines keep no line ending); false when anything is short of a whole answer
	bool _ask(const string& request, vector<string>& lines) {
		lines.clear();
		if (this->_cluster == NULL || this->_partition < 0) {
			return false;
		}
		const string master = this->_cluster->get_partition_master_key(this->_partition);
		string host;
		int port = 0;
		if (master.empty() || this->_cluster->from_node_key(master, host, port) < 0 || host.empty()) {
			return false;
		}
		connection_tcp* t = new connection_tcp(host, port);
		t->set_connect_timeout_ms(3000);
		t->set_connect_retry_limit(1);
		t->set_read_timeout(5000);
		shared_connection c(t);
		if (c->open() < 0) {
			return false;
		}
		t->set_deadline_from_now(8000);
		const string out = request + "\r\n";
		if (c->write(out.c_str(), out.size()) < 0) {
			return false;
		}
		for (int i = 0; i < 64; i++) {
			char* p = NULL;
			if (c->readline(&p) < 0) {
				return false;
			}
			string line(p);
			delete[] p;
			while (!line.empty() && (line[line.size() - 1] == '\n' || line[line.size() - 1] == '\r')) {
				line.erase(line.size() - 1);
			}
			if (line == "END") {
				return true;
			}
			if (line.compare(0, 12, "SERVER_ERROR") == 0 || line.compare(0, 12, "CLIENT_ERROR") == 0 || line == "ERROR") {
				return false;
			}
			lines.push_back(line);
		}
		return false;
	}
	cluster* _cluster;
	int _partition;
};
}	// anonymous namespace

left_peer* new_left_peer_tcp(cluster* cl, int partition) {
	return new left_peer_tcp(cl, partition);
}

}	// namespace flare
}	// namespace gree
