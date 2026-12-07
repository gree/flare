/**
 *	external_follower_dial.cc
 *
 *	implementation of gree::flare::external_follower_dialer (see the header)
 */
#include "external_follower_dial.h"

#include <errno.h>
#include <netinet/tcp.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <set>

#include <boost/bind.hpp>
#include <boost/lexical_cast.hpp>

#include "connection_tcp.h"
#include "external_follower.h"
#include "flared.h"
#include "logger.h"
#include "op_parser.h"
#include "op_parser_binary_node.h"
#include "op_parser_text_node.h"
#include "op_repl_snapshot_request.h"
#include "stats.h"
#include "thread.h"
#ifdef HAVE_LIBROCKSDB
#include "storage_rocksdb.h"
#endif

namespace gree {
namespace flare {

namespace dial = wal_standby::dial;

namespace {

const int kConnectMs = 3000;
const int kHelloReadMs = 15000;
// After the hello is answered the standby decides when to speak (it may sit in its re-seed wait or
// receive a snapshot for a long time on another connection); a dead peer is found by TCP keepalive.
const int kSessionReadMs = 3600 * 1000;
const int kSnapshotRequestReadMs = 60 * 1000;

// TEST SEAMS (FLARE_TEST_DIAL_*, inert unless the variable names a file that exists)
bool seam_file_present(const char* env) {
	const char* f = getenv(env);
	struct stat sb;
	return f != NULL && *f != '\0' && stat(f, &sb) == 0;
}

int flag_get(const int* f) { return __atomic_load_n(f, __ATOMIC_SEQ_CST); }
void flag_set(int* f) { __atomic_store_n(f, 1, __ATOMIC_SEQ_CST); }

// What this node says about the history it serves; false = it cannot name it now.
bool read_identity(dial::identity& id) {
#ifdef HAVE_LIBROCKSDB
	storage* st = singleton<flared>::instance().get_storage();
	if (st == NULL || st->get_type() != storage::type_rocksdb) {
		return false;
	}
	storage_rocksdb* rdb = dynamic_cast<storage_rocksdb*>(st);
	if (rdb == NULL || rdb->is_restored_unverified()) {
		return false;
	}
	id.epoch = rdb->get_source_epoch();
	id.incarnation = rdb->get_incarnation();
	id.master_id = rdb->get_master_id();
	return id.complete();
#else
	(void)id;
	return false;
#endif
}

void set_keepalive(int sock) {
	if (sock < 0) {
		return;
	}
	int on = 1;
	setsockopt(sock, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof(on));
	int idle = 30, intvl = 10, cnt = 3;
	setsockopt(sock, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
	setsockopt(sock, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
	setsockopt(sock, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
}

string chomp(const char* p) {
	string s(p);
	while (!s.empty() && (s[s.size() - 1] == '\n' || s[s.size() - 1] == '\r')) {
		s.erase(s.size() - 1);
	}
	return s;
}

}	// namespace

struct external_follower_dialer::worker {
	external_follower_dialer*	owner;
	dial::target				t;
	pthread_t					th;
	bool						started;
	int							stop;			// flag_get / flag_set only
	pthread_mutex_t				mu;
	pthread_cond_t				cv;
	shared_connection_tcp		control;		// under mu
	std::set<shared_connection_tcp>	snaps;		// under mu
	int							snap_threads;	// under mu
	uint64_t					session_gen;	// the standby's answer to this connection's hello (worker thread only)
	shared_thread				thr;			// stands in for a pool thread: ops record their state in it

	worker(external_follower_dialer* o, const dial::target& tg): owner(o), t(tg), th(), started(false), stop(0),
			snap_threads(0), session_gen(0), thr(new gree::flare::thread(NULL)) {
		pthread_mutex_init(&this->mu, NULL);
		pthread_cond_init(&this->cv, NULL);
	}
	~worker() {
		pthread_cond_destroy(&this->cv);
		pthread_mutex_destroy(&this->mu);
	}

	static void* entry(void* self) {
		static_cast<worker*>(self)->run();
		return NULL;
	}

	bool stopped() { return flag_get(&this->stop) != 0; }

	// sleeps up to `ms`, in short steps; false = stop requested
	bool nap(int ms) {
		for (int left = ms; left > 0; left -= 50) {
			if (this->stopped()) {
				return false;
			}
			usleep((left < 50 ? left : 50) * 1000);
		}
		return !this->stopped();
	}

	void drop_connections(bool include_control) {
		pthread_mutex_lock(&this->mu);
		if (include_control && this->control) {
			this->control->shutdown_both();
		}
		for (std::set<shared_connection_tcp>::iterator i = this->snaps.begin(); i != this->snaps.end(); ++i) {
			(*i)->shutdown_both();
		}
		pthread_mutex_unlock(&this->mu);
	}

	shared_connection_tcp dial_connection() {
		connection_tcp* c = new connection_tcp(this->t.host, this->t.port);
		c->set_connect_timeout_ms(kConnectMs);
		c->set_connect_retry_limit(1);
		c->set_read_timeout(kHelloReadMs);
		// counted as the registered standby, not as the address a NAT shows
		c->set_dial_label(this->t.label());
		shared_connection_tcp sp(c);
		if (sp->open() < 0) {
			return shared_connection_tcp();
		}
		set_keepalive(sp->get_sock());
		return sp;
	}

	// Serves requests on `c` as an accepted connection is served. Only the ops a follower needs
	// (`allowed`); anything else ends the connection. `once`: one request (the snapshot connection).
	void serve(shared_connection_tcp c, const char* const* allowed, size_t n_allowed, bool once, bool is_control) {
		for (;;) {
			op* p = op_parser::parse_server<op_parser_binary_node, op_parser_text_node>(shared_connection(c));
			if (p == NULL) {
				return;
			}
			bool ok = false;
			for (size_t i = 0; i < n_allowed; i++) {
				ok = ok || p->get_ident() == allowed[i];
			}
			if (!ok) {
				log_warning("reverse dial to %s: refused a request this connection does not serve (%s)", this->t.label().c_str(), p->get_ident().c_str());
				delete p;
				return;
			}
			op_repl_snapshot_request* sr = dynamic_cast<op_repl_snapshot_request*>(p);
			if (sr != NULL) {
				sr->set_handler(boost::bind(&worker::on_snapshot_request, this, _1, _2));
			}
			p->set_thread(this->thr);
			this->thr->set_state("accept");
			this->thr->set_op(p->get_ident());
			stats_object->request_begin();
			p->run_server();
			stats_object->request_end();
			delete p;
			this->thr->set_state("wait");
			this->thr->set_op("");
			if (once || this->stopped()) {
				return;
			}
			if (is_control && !this->keep_serving()) {
				return;
			}
		}
	}

	// the control connection goes on while this node is the master and the target is configured; a
	// test seam delays the CLOSE after a demotion (a slow old master)
	bool keep_serving() {
		int partition = 0, interval = 0;
		std::string cid;
		if (this->owner->_wanted(this->t, partition, cid, interval)) {
			return true;
		}
		return seam_file_present("FLARE_TEST_DIAL_CLOSE_DELAY_FILE");
	}

	void run() {
		int failures = 0;
		while (!this->stopped()) {
			int partition = -1, interval = 5000;
			std::string cluster_id;
			if (!this->owner->_wanted(this->t, partition, cluster_id, interval)) {
				failures = 0;
				this->nap(100);
				continue;
			}
			dial::hello h;
			h.partition = partition;
			h.cluster_id = cluster_id;
			if (!read_identity(h.id)) {
				// the history cannot be named now: not a dial failure of the standby's, try again
				this->nap(500);
				continue;
			}
			external_follower_registry& efr = external_follower_registry::instance();
			shared_connection_tcp c = this->dial_connection();
			if (!c) {
				efr.note_dial_failure(this->t.label());
				failures++;
				log_notice("reverse dial to %s:%d: cannot connect (attempt %d)", this->t.host.c_str(), this->t.port, failures);
				this->nap(dial::next_dial_delay_ms(failures, interval));
				continue;
			}
			pthread_mutex_lock(&this->mu);
			this->control = c;
			pthread_mutex_unlock(&this->mu);
			// a demotion between the check and the registration must not leave the connection open
			if (!this->keep_serving() || this->stopped()) {
				this->release(c);
				continue;
			}
			bool adopted = false;
			{
				const string line = dial::format_hello(h);
				char* reply = NULL;
				if (c->writeline(line.c_str()) >= 0 && c->readline(&reply) >= 0 && reply != NULL) {
					adopted = dial::parse_hello_ok(chomp(reply), this->session_gen);
					delete[] reply;
				}
			}
			if (!adopted) {
				efr.note_dial_failure(this->t.label());
				failures++;
				log_notice("reverse dial to %s:%d: the standby did not adopt the connection (attempt %d)", this->t.host.c_str(), this->t.port, failures);
				this->release(c);
				this->nap(dial::next_dial_delay_ms(failures, interval));
				continue;
			}
			failures = 0;
			efr.note_dial(this->t.label(), true);
			log_notice("reverse dial to %s:%d: connected, session %llu (partition %d, epoch %s)", this->t.host.c_str(), this->t.port,
				(unsigned long long)this->session_gen, partition, h.id.epoch.c_str());
			c->set_read_timeout(kSessionReadMs);
			static const char* const allowed[] = { "repl_sync_wal", "repl_continuation", "stats", "repl_snapshot_request" };
			this->serve(c, allowed, sizeof(allowed) / sizeof(allowed[0]), false, true);
			efr.note_dial(this->t.label(), false);
			log_notice("reverse dial to %s:%d: the connection ended", this->t.host.c_str(), this->t.port);
			// a demotion also ends the snapshots in flight: they belong to this session
			this->drop_connections(false);
			this->release(c);
			this->nap(dial::next_dial_delay_ms(0, interval));
		}
		this->drop_connections(true);
	}

	void release(shared_connection_tcp c) {
		c->close();
		pthread_mutex_lock(&this->mu);
		if (this->control == c) {
			this->control.reset();
		}
		pthread_mutex_unlock(&this->mu);
	}

	// repl_snapshot_request on the control connection: dial a second one for the snapshot
	bool on_snapshot_request(const dial::snapshot_request& r, string& why) {
		int partition = -1, interval = 0;
		std::string cluster_id;
		if (!this->owner->_wanted(this->t, partition, cluster_id, interval)) {
			why = "not_master";
			return false;
		}
		if (r.partition != partition) {
			why = "partition_mismatch";
			return false;
		}
		if (r.session_gen != this->session_gen) {
			why = "session_mismatch";
			return false;
		}
		snap_arg* a = new snap_arg();
		a->w = this;
		a->hello.base.partition = partition;
		a->hello.base.cluster_id = cluster_id;
		a->hello.session_gen = r.session_gen;
		a->hello.attempt_id = r.attempt_id;
		if (!read_identity(a->hello.base.id)) {
			delete a;
			why = "identity_unavailable";
			return false;
		}
		// TEST SEAM (FLARE_TEST_DIAL_SNAPSHOT_DUP=1): two snapshot connections for one attempt
		const char* dup_env = getenv("FLARE_TEST_DIAL_SNAPSHOT_DUP");
		const bool dup = dup_env != NULL && strcmp(dup_env, "1") == 0;
		pthread_mutex_lock(&this->mu);
		if (this->snap_threads > 0 && !dup) {
			pthread_mutex_unlock(&this->mu);
			delete a;
			why = "busy";
			return false;
		}
		const int copies = dup ? 2 : 1;
		int started_n = 0;
		for (int i = 0; i < copies; i++) {
			snap_arg* b = new snap_arg(*a);
			pthread_t t;
			pthread_attr_t attr;
			pthread_attr_init(&attr);
			pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
			this->snap_threads++;
			if (pthread_create(&t, &attr, &worker::snap_entry, b) != 0) {
				this->snap_threads--;
				delete b;
			} else {
				started_n++;
			}
			pthread_attr_destroy(&attr);
		}
		pthread_mutex_unlock(&this->mu);
		delete a;
		if (started_n == 0) {
			why = "thread_failed";
			return false;
		}
		return true;
	}

	struct snap_arg {
		worker*				w;
		dial::snapshot_hello	hello;
		snap_arg(): w(NULL) {}
	};

	static void* snap_entry(void* arg) {
		snap_arg* a = static_cast<snap_arg*>(arg);
		a->w->snapshot(a->hello);
		pthread_mutex_lock(&a->w->mu);
		a->w->snap_threads--;
		pthread_cond_broadcast(&a->w->cv);
		pthread_mutex_unlock(&a->w->mu);
		delete a;
		return NULL;
	}

	// One snapshot connection: hello, then the standby's `repl_snapshot` request, served as usual.
	void snapshot(const dial::snapshot_hello& h) {
		// TEST SEAM (FLARE_TEST_DIAL_SNAPSHOT_DELAY_FILE): connect only after the file is gone, and
		// then even when this node is no longer the master (a late snapshot of an old master)
		bool delayed = false;
		while (seam_file_present("FLARE_TEST_DIAL_SNAPSHOT_DELAY_FILE") && !this->stopped()) {
			delayed = true;
			usleep(100 * 1000);
		}
		int partition = 0, interval = 0;
		std::string cid;
		if (!delayed && (!this->owner->_wanted(this->t, partition, cid, interval) || this->stopped())) {
			return;
		}
		shared_connection_tcp c = this->dial_connection();
		if (!c) {
			log_notice("reverse dial to %s:%d: the snapshot connection cannot be opened", this->t.host.c_str(), this->t.port);
			return;
		}
		pthread_mutex_lock(&this->mu);
		this->snaps.insert(c);
		pthread_mutex_unlock(&this->mu);
		if (!delayed && !this->owner->_wanted(this->t, partition, cid, interval)) {
			// demoted while connecting
			c->shutdown_both();
		} else {
			const string line = dial::format_snapshot_hello(h);
			if (c->writeline(line.c_str()) >= 0) {
				c->set_read_timeout(kSnapshotRequestReadMs);
				static const char* const allowed[] = { "repl_snapshot" };
				this->serve(c, allowed, 1, true, false);
			}
		}
		c->close();
		pthread_mutex_lock(&this->mu);
		this->snaps.erase(c);
		pthread_mutex_unlock(&this->mu);
	}

	void start() {
		this->started = pthread_create(&this->th, NULL, &worker::entry, this) == 0;
		if (!this->started) {
			log_err("reverse dial to %s:%d: cannot start the thread", this->t.host.c_str(), this->t.port);
		}
	}

	// stop, close everything, wait for the thread and its snapshot threads
	void shutdown() {
		flag_set(&this->stop);
		this->drop_connections(true);
		if (this->started) {
			pthread_join(this->th, NULL);
			this->started = false;
		}
		pthread_mutex_lock(&this->mu);
		while (this->snap_threads > 0) {
			for (std::set<shared_connection_tcp>::iterator i = this->snaps.begin(); i != this->snaps.end(); ++i) {
				(*i)->shutdown_both();
			}
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_nsec += 100 * 1000000L;
			if (ts.tv_nsec >= 1000000000L) {
				ts.tv_sec++;
				ts.tv_nsec -= 1000000000L;
			}
			pthread_cond_timedwait(&this->cv, &this->mu, &ts);
		}
		pthread_mutex_unlock(&this->mu);
	}
};

// {{{ the dialer
external_follower_dialer::external_follower_dialer(): _master(false), _partition(-1), _stopping(false) {
	pthread_mutex_init(&this->_mu, NULL);
}

external_follower_dialer::~external_follower_dialer() {
	pthread_mutex_destroy(&this->_mu);
}

external_follower_dialer& external_follower_dialer::instance() {
	static external_follower_dialer* d = new external_follower_dialer();		// never destroyed: worker threads outlive static destruction
	return *d;
}

bool external_follower_dialer::_wanted(const dial::target& t, int& partition, std::string& cluster_id, int& interval_ms) {
	pthread_mutex_lock(&this->_mu);
	bool configured = false;
	for (size_t i = 0; i < this->_settings.targets.size(); i++) {
		configured = configured || this->_settings.targets[i] == t;
	}
	const bool r = dial::dial_wanted(this->_master, this->_partition, configured && !this->_settings.cluster_id.empty(), this->_stopping);
	partition = this->_partition;
	cluster_id = this->_settings.cluster_id;
	interval_ms = this->_settings.interval_ms;
	pthread_mutex_unlock(&this->_mu);
	return r;
}

void external_follower_dialer::_drop_all_connections() {
	std::vector<worker*> ws;
	pthread_mutex_lock(&this->_mu);
	for (std::map<std::string, worker*>::iterator i = this->_workers.begin(); i != this->_workers.end(); ++i) {
		ws.push_back(i->second);
	}
	pthread_mutex_unlock(&this->_mu);
	// TEST SEAM (FLARE_TEST_DIAL_CLOSE_DELAY_FILE): the control connection of a demoted master stays
	// open while the file exists (its worker closes it once the file is gone)
	const bool keep_control = seam_file_present("FLARE_TEST_DIAL_CLOSE_DELAY_FILE");
	for (size_t i = 0; i < ws.size(); i++) {
		ws[i]->drop_connections(!keep_control);
	}
}

void external_follower_dialer::configure(const settings& s) {
	std::vector<worker*> stop_list;
	std::vector<worker*> start_list;
	pthread_mutex_lock(&this->_mu);
	this->_settings = s;
	if (!this->_stopping) {
		for (std::map<std::string, worker*>::iterator i = this->_workers.begin(); i != this->_workers.end();) {
			bool keep = false;
			for (size_t k = 0; k < s.targets.size(); k++) {
				keep = keep || s.targets[k] == i->second->t;
			}
			if (keep) {
				++i;
			} else {
				stop_list.push_back(i->second);
				this->_workers.erase(i++);
			}
		}
		for (size_t k = 0; k < s.targets.size(); k++) {
			const std::string key = s.targets[k].host + ":" + boost::lexical_cast<std::string>(s.targets[k].port);
			if (this->_workers.count(key) == 0) {
				worker* w = new worker(this, s.targets[k]);
				this->_workers[key] = w;
				start_list.push_back(w);
			}
		}
	}
	pthread_mutex_unlock(&this->_mu);
	// outside the lock: the workers take it
	for (size_t i = 0; i < stop_list.size(); i++) {
		log_notice("reverse dial to %s:%d: removed from the configuration, closing", stop_list[i]->t.host.c_str(), stop_list[i]->t.port);
		stop_list[i]->shutdown();
		delete stop_list[i];
	}
	for (size_t i = 0; i < start_list.size(); i++) {
		start_list[i]->start();
	}
}

void external_follower_dialer::note_master(bool master, int partition) {
	bool drop = false;
	pthread_mutex_lock(&this->_mu);
	drop = this->_master && (!master || partition != this->_partition);
	this->_master = master;
	this->_partition = master ? partition : -1;
	pthread_mutex_unlock(&this->_mu);
	if (drop) {
		this->_drop_all_connections();
	}
}

void external_follower_dialer::stop_all() {
	std::vector<worker*> ws;
	pthread_mutex_lock(&this->_mu);
	this->_stopping = true;
	for (std::map<std::string, worker*>::iterator i = this->_workers.begin(); i != this->_workers.end(); ++i) {
		ws.push_back(i->second);
	}
	this->_workers.clear();
	pthread_mutex_unlock(&this->_mu);
	for (size_t i = 0; i < ws.size(); i++) {
		ws[i]->shutdown();
		delete ws[i];
	}
}
// }}}

}	// namespace flare
}	// namespace gree
