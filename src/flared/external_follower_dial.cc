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
#include "op_repl_retired_ack.h"
#include "op_repl_sync_wal.h"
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
// While a snapshot of the session is in flight a read deadline does not end the session (see serve).
const int kSessionReadMs = 3600 * 1000;
const int kSnapshotRequestReadMs = 60 * 1000;
// A standby that holds a new master's hello (repl_dial_wait) answers within its own hold limit (30 s by default);
// the dialing master waits that long and a margin, and stays connected meanwhile (it does not dial again).
const int kHelloWaitMs = 45 * 1000;

// TEST SEAMS (FLARE_TEST_DIAL_*, inert unless the variable names a file that exists)
bool seam_file_present(const char* env) {
	const char* f = getenv(env);
	struct stat sb;
	return f != NULL && *f != '\0' && stat(f, &sb) == 0;
}

// TEST SEAM (FLARE_TEST_DIAL_SESSION_READ_MS_FILE, unset in production): the file's number (ms) replaces the
// control connection's read deadline; read before every wait, so a running session takes it at its next request
int session_read_ms() {
	const char* f = getenv("FLARE_TEST_DIAL_SESSION_READ_MS_FILE");
	if (f != NULL && *f != '\0') {
		FILE* fp = fopen(f, "r");
		if (fp != NULL) {
			int ms = 0;
			const int n = fscanf(fp, "%d", &ms);
			fclose(fp);
			if (n == 1 && ms > 0) {
				return ms;
			}
		}
	}
	return kSessionReadMs;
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

uint64_t mono_ms() {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return static_cast<uint64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

#ifdef HAVE_LIBROCKSDB
storage_rocksdb* rocksdb_or_null() {
	storage* st = singleton<flared>::instance().get_storage();
	if (st == NULL || st->get_type() != storage::type_rocksdb) {
		return NULL;
	}
	return dynamic_cast<storage_rocksdb*>(st);
}
#endif

// the WAL files' bytes now (~0 = cannot be read)
uint64_t wal_bytes_now() {
#ifdef HAVE_LIBROCKSDB
	storage_rocksdb* r = rocksdb_or_null();
	return r != NULL ? r->wal_total_bytes() : dial::pin_bytes_unknown();
#else
	return dial::pin_bytes_unknown();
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
	dial::seed_wait				seed;			// under mu: snapshots in flight per session generation, and the served-unanswered generation
	uint64_t					session_gen;	// the standby's answer to this connection's hello (worker thread only)
	shared_thread				thr;			// stands in for a pool thread: ops record their state in it
	// TAIL DRAIN (standby_retire_policy.h); all under mu
	bool						adopted;		// the control connection is adopted by the standby (S has something to be read by)
	dial::identity				session_id;		// the history this session was opened for (the hello's)
	uint64_t					last_req_lsn;	// the position the standby last asked from
	dial::retire_session		retire;
	bool						retire_open;	// begun and not yet reported as ended
	uint64_t					retire_began_ms;
	bool						retire_began;	// the pin was taken (a retiring that never began reports no duration)
	uint64_t					retire_last_measure_ms;

	worker(external_follower_dialer* o, const dial::target& tg): owner(o), t(tg), th(), started(false), stop(0),
			snap_threads(0), seed(), session_gen(0), thr(new gree::flare::thread(NULL)), adopted(false), last_req_lsn(0),
			retire(boost::bind(&worker::pin_acquire, this), boost::bind(&worker::pin_release, this)),
			retire_open(false), retire_began_ms(0), retire_began(false), retire_last_measure_ms(0) {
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

	// {{{ the tail drain
	// the WAL pin of a retiring: file deletions are held while the standby reads the tail (released by every exit)
	bool pin_acquire() {
#ifdef HAVE_LIBROCKSDB
		storage_rocksdb* r = rocksdb_or_null();
		return r != NULL && r->disable_file_deletions() >= 0;
#else
		return false;
#endif
	}
	bool pin_release() {
#ifdef HAVE_LIBROCKSDB
		storage_rocksdb* r = rocksdb_or_null();
		if (r != NULL) {
			r->enable_file_deletions();
		}
#endif
		return true;
	}

	bool retire_active() {
		pthread_mutex_lock(&this->mu);
		const bool a = this->retire.active();
		pthread_mutex_unlock(&this->mu);
		return a;
	}
	uint64_t retire_s() {
		pthread_mutex_lock(&this->mu);
		const uint64_t v = this->retire.active() ? this->retire.machine().s() : 0;
		pthread_mutex_unlock(&this->mu);
		return v;
	}

	// An end that has just happened (the ack, a limit, an error, a rollback, a newer retiring) is reported ONCE:
	// the counters of the registry (the alert's limit_exceeded) and the log. The pin was released by the transition.
	void report_retire_end() {
		external_follower_registry& efr = external_follower_registry::instance();
		pthread_mutex_lock(&this->mu);
		if (!this->retire_open || this->retire.active()) {
			pthread_mutex_unlock(&this->mu);
			return;
		}
		this->retire_open = false;
		const dial::retire_reason r = this->retire.machine().reason();
		const bool began = this->retire_began;
		const uint64_t ms = began ? mono_ms() - this->retire_began_ms : 0;
		const uint64_t s = this->retire.machine().s();
		const uint64_t pos = this->retire.machine().standby_pos();
		pthread_mutex_unlock(&this->mu);
		efr.note_retire_end(this->t.label(), dial::retire_reason_name(r), ms, began);
		if (r == dial::retire_acked) {
			log_notice("reverse dial to %s:%d: retired — the standby has S=%llu durably (%llu ms)", this->t.host.c_str(), this->t.port,
				(unsigned long long)s, (unsigned long long)ms);
		} else {
			log_warning("reverse dial to %s:%d: retiring ended without the standby's ack (%s) after %llu ms: S=%llu, the standby asked from %llu; "
				"it cannot continue the chain from here and is held by its rules (HOLD_COPY) unless the new master's receipt covers it",
				this->t.host.c_str(), this->t.port, dial::retire_reason_name(r), (unsigned long long)ms,
				(unsigned long long)s, (unsigned long long)pos);
		}
	}

	// The demotion (cluster::_reconstruct_node_partition, inside the write section that applied the demoting map: no
	// write is accepted any more, every accepted one is in the WAL): S is the latest sequence NOW. Never waits for
	// the standby: a connection that cannot retire is closed as it was before the tail drain.
	void begin_retire(uint64_t map_version) {
		pthread_mutex_lock(&this->mu);
		const bool have = this->adopted && this->control;
		const dial::identity id = this->session_id;
		const uint64_t pos = this->last_req_lsn;
		pthread_mutex_unlock(&this->mu);
		if (!have) {
			// no adopted session to hand anything to (a held hello, a dial in progress): as before, it ends
			this->drop_connections(true);
			return;
		}
		uint64_t s = 0;
		std::string hid;
#ifdef HAVE_LIBROCKSDB
		storage_rocksdb* r = rocksdb_or_null();
		if (r != NULL) {
			s = r->get_latest_sequence_number();
			hid = r->get_wal_pin_status().hid;
		}
#endif
		dial::retire_binding b;
		b.hid = hid;
		b.attempt = map_version;
		b.id = id;
		const dial::retire_limits limits = this->owner->_retire_limits();
		external_follower_registry& efr = external_follower_registry::instance();
		pthread_mutex_lock(&this->mu);
		const bool superseded = this->retire.active();
		const dial::retire_reason why = this->retire.start(b, s, pos, limits, mono_ms(), dial::pin_bytes_unknown());
		const bool ended_old = this->retire_open;
		this->retire_open = true;
		this->retire_began = why == dial::retire_none;
		this->retire_began_ms = mono_ms();
		pthread_mutex_unlock(&this->mu);
		(void)superseded;
		if (ended_old) {
			// the earlier retiring was still open: it ended as superseded (its pin went with the new start)
			efr.note_retire_end(this->t.label(), dial::retire_reason_name(dial::retire_superseded), 0, true);
		}
		if (why != dial::retire_none) {
			// not begun (no S, the standby too far from S, no pin): reported, and the connection ends now
			report_retire_end();
			log_warning("reverse dial to %s:%d: demoted, no tail is handed over (%s): S=%llu, the standby asked from %llu",
				this->t.host.c_str(), this->t.port, dial::retire_reason_name(why), (unsigned long long)s, (unsigned long long)pos);
			this->drop_connections(true);
			return;
		}
		efr.note_retire_begin(this->t.label());
		log_notice("reverse dial to %s:%d: demoted — retiring: the standby reads up to S=%llu (it asked from %llu), at most %d ms (hid %s, map %llu)",
			this->t.host.c_str(), this->t.port, (unsigned long long)s, (unsigned long long)pos, limits.drain_ms,
			hid.empty() ? "-" : hid.c_str(), (unsigned long long)map_version);
		// a snapshot in flight belongs to the session the standby is leaving; the control connection goes on
		this->drop_connections(false);
	}

	// the node became master of ANOTHER partition: nothing of the old partition's tail is handed over
	void end_retire_for_other_partition() {
		pthread_mutex_lock(&this->mu);
		if (this->retire.active()) {
			this->retire.fail(dial::retire_other_partition);
		}
		pthread_mutex_unlock(&this->mu);
		report_retire_end();
	}

	// This node is master of the partition again: a rollback map (R3) lifts the retiring of the SAME handover only
	void repromoted(uint64_t map_version) {
		if (!this->retire_active()) {
			return;
		}
		std::string hid;
		dial::identity id_now;
#ifdef HAVE_LIBROCKSDB
		storage_rocksdb* r = rocksdb_or_null();
		if (r != NULL) {
			hid = r->get_wal_pin_status().hid;
		}
#endif
		const bool named = read_identity(id_now);
		pthread_mutex_lock(&this->mu);
		const dial::rollback_effect e = named ? this->retire.repromoted(hid, map_version, id_now) : dial::rollback_ignored;
		if (e == dial::rollback_dissolved) {
			this->retire_open = false;
		}
		pthread_mutex_unlock(&this->mu);
		if (e == dial::rollback_dissolved) {
			external_follower_registry::instance().note_retire_end(this->t.label(), "rollback", 0, true);
			log_notice("reverse dial to %s:%d: the rollback map of the same handover: retiring is lifted, the connection goes on as an ordinary follow",
				this->t.host.c_str(), this->t.port);
		} else if (e == dial::rollback_ignored) {
			log_notice("reverse dial to %s:%d: a map that is not this handover's rollback: retiring goes on", this->t.host.c_str(), this->t.port);
		}
	}

	// the limits (reaper thread, every 100 ms): the deadline always, the pinned WAL about once a second
	void retire_tick() {
		if (!this->retire_active()) {
			return;
		}
		const uint64_t now = mono_ms();
		pthread_mutex_lock(&this->mu);
		const bool measure = now >= this->retire_last_measure_ms + 1000;
		if (measure) {
			this->retire_last_measure_ms = now;
		}
		pthread_mutex_unlock(&this->mu);
		const uint64_t bytes = measure ? wal_bytes_now() : dial::pin_bytes_unknown();
		pthread_mutex_lock(&this->mu);
		const dial::retire_reason r = this->retire.tick(now, bytes);
		pthread_mutex_unlock(&this->mu);
		if (r != dial::retire_none) {
			// the connection thread may be blocked in a read or a send: end the connection under it
			report_retire_end();
			this->drop_connections(true);
		}
	}

	// the connection thread's own exit from the serve loop: whatever ended it, the pin goes and the end is reported
	void retire_fail_on_exit() {
		pthread_mutex_lock(&this->mu);
		if (this->retire.active()) {
			if (this->retire.machine().remaining_ms(mono_ms()) == 0) {
				this->retire.tick(mono_ms(), dial::pin_bytes_unknown());
			} else {
				this->retire.fail(this->stopped() ? dial::retire_shutdown : dial::retire_conn_error);
			}
		}
		pthread_mutex_unlock(&this->mu);
		report_retire_end();
	}

	// repl_retired_ack <S> on the control connection
	bool on_retired_ack(uint64_t s, string& why) {
		pthread_mutex_lock(&this->mu);
		const dial::retire_machine::ack_verdict v = this->retire.ack(s);
		pthread_mutex_unlock(&this->mu);
		if (v == dial::retire_machine::ack_accepted) {
			report_retire_end();
			return true;
		}
		why = v == dial::retire_machine::ack_not_retiring ? "not_retiring"
			: (v == dial::retire_machine::ack_wrong_s ? "ack_mismatch" : "ack_before_tail_end");
		return false;
	}

	// a send or a read of a retiring connection ends at the retiring's own deadline
	void arm_retire_deadlines(const shared_connection_tcp& c) {
		pthread_mutex_lock(&this->mu);
		const int left = this->retire.active() ? this->retire.machine().remaining_ms(mono_ms()) : -1;
		pthread_mutex_unlock(&this->mu);
		if (left < 0) {
			c->clear_deadlines();			// not retiring (or lifted by a rollback): the ordinary session
			return;
		}
		c->set_deadline_from_now(left > 0 ? left : 1);
		c->set_write_deadline_from_now(left > 0 ? left : 1);
	}
	// }}}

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
			if (is_control) {
				c->set_read_timeout(session_read_ms());
			}
			op* p = op_parser::parse_server<op_parser_binary_node, op_parser_text_node>(shared_connection(c));
			if (p == NULL) {
				// the standby says nothing on the control connection while it receives a snapshot on the
				// second one, so a read deadline there is not a dead peer (keepalive finds that): it ends the
				// session only when no snapshot of this session is in flight
				if (is_control && !this->stopped() && this->control_read_timed_out_during_snapshot(c)) {
					continue;
				}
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
			op_repl_retired_ack* ra = dynamic_cast<op_repl_retired_ack*>(p);
			if (ra != NULL) {
				ra->set_handler(boost::bind(&worker::on_retired_ack, this, _1, _2));
			}
			// a retiring master serves up to S and says TAIL_END (only here: an in-cluster follower never sees it)
			op_repl_sync_wal* sw = dynamic_cast<op_repl_sync_wal*>(p);
			if (sw != NULL && is_control) {
				const uint64_t s = this->retire_s();
				if (s > 0) {
					sw->set_retire_tail(s);
				}
			}
			if (is_control && dial::request_ends_seed_wait(p->get_ident())) {
				// the standby speaks again: the seed (transfer and load) is over for this session
				pthread_mutex_lock(&this->mu);
				this->seed.answered(this->session_gen);
				pthread_mutex_unlock(&this->mu);
			}
			p->set_thread(this->thr);
			this->thr->set_state("accept");
			this->thr->set_op(p->get_ident());
			if (is_control) {
				// every send of a retiring connection ends at the retiring's deadline
				this->arm_retire_deadlines(c);
			}
			stats_object->request_begin();
			p->run_server();
			stats_object->request_end();
			if (sw != NULL && is_control) {
				pthread_mutex_lock(&this->mu);
				this->last_req_lsn = sw->get_request_lsn();
				this->retire.note_position(sw->get_request_lsn());
				if (sw->get_tail_end_sent()) {
					this->retire.tail_end_sent();
				}
				pthread_mutex_unlock(&this->mu);
			}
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

	bool control_read_timed_out_during_snapshot(shared_connection_tcp c) {
		pthread_mutex_lock(&this->mu);
		const bool seeding = this->seed.in_progress_for(this->session_gen);
		pthread_mutex_unlock(&this->mu);
		return dial::session_survives_read_end(c->get_errno(), seeding, c->is_available());
	}

	// the control connection goes on while this node is the master and the target is configured; a
	// test seam delays the CLOSE after a demotion (a slow old master)
	bool keep_serving() {
		int partition = 0, interval = 0;
		std::string cid;
		if (this->owner->_wanted(this->t, partition, cid, interval)) {
			return true;
		}
		// demoted: the connection stays while the tail is being handed over
		if (this->retire_active()) {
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
			bool unserved = false;
			{
				const string line = dial::format_hello(h);
				char* reply = NULL;
				if (c->writeline(line.c_str()) >= 0 && c->readline(&reply) >= 0 && reply != NULL) {
					const dial::hello_reply_kind k = dial::parse_hello_reply(chomp(reply), this->session_gen);
					delete[] reply;
					reply = NULL;
					if (k == dial::hello_reply_wait) {
						// The standby holds this hello until it has read the old master's tail (its hold limit is 30 s):
						// the connection stays, nothing else is dialed, and its answer is the next line. A demotion of this
						// node meanwhile (the handover was rolled back) closes it through the control registration.
						log_notice("reverse dial to %s:%d: the standby holds this connection until it has read the old master's tail", this->t.host.c_str(), this->t.port);
						c->set_read_timeout(kHelloWaitMs);
						if (c->readline(&reply) >= 0 && reply != NULL) {
							adopted = dial::parse_hello_ok(chomp(reply), this->session_gen);
							delete[] reply;
						}
					} else {
						adopted = k == dial::hello_reply_ok;
						unserved = k == dial::hello_reply_unserved;
					}
				}
			}
			if (unserved) {
				// a standby process of another partition: not a failure of the standby, asked again at the backoff's pace
				efr.note_dial_unserved(this->t.label());
				failures++;
				log_notice("reverse dial to %s:%d: the standby process there does not follow partition %d", this->t.host.c_str(), this->t.port, partition);
				this->release(c);
				this->nap(dial::next_dial_delay_ms(failures, interval));
				continue;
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
			pthread_mutex_lock(&this->mu);
			this->adopted = true;
			this->session_id = h.id;
			this->last_req_lsn = 0;
			pthread_mutex_unlock(&this->mu);
			efr.note_dial(this->t.label(), true);
			log_notice("reverse dial to %s:%d: connected, session %llu (partition %d, epoch %s)", this->t.host.c_str(), this->t.port,
				(unsigned long long)this->session_gen, partition, h.id.epoch.c_str());
			c->set_read_timeout(session_read_ms());
			static const char* const allowed[] = { "repl_sync_wal", "repl_continuation", "stats", "repl_snapshot_request", "repl_retired_ack" };
			this->serve(c, allowed, sizeof(allowed) / sizeof(allowed[0]), false, true);
			// the end of a retiring (an ack, a limit, a broken connection, the process stopping): the pin goes, the end is reported
			this->retire_fail_on_exit();
			pthread_mutex_lock(&this->mu);
			this->adopted = false;
			pthread_mutex_unlock(&this->mu);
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
		pthread_mutex_lock(&this->mu);
		const bool retiring = dial::retire_refuses_snapshot(this->retire.machine());
		pthread_mutex_unlock(&this->mu);
		if (retiring) {
			// the history this node serves ends at S and the standby is about to leave it: no copy of it is taken now
			why = "retiring";
			return false;
		}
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
			this->seed.snapshot_started(r.session_gen);
			if (pthread_create(&t, &attr, &worker::snap_entry, b) != 0) {
				this->snap_threads--;
				this->seed.snapshot_ended(r.session_gen, false);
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
		// the standby now verifies and loads the copy, silent on the control connection until its next request;
		// tied to this snapshot's session: a later session does not inherit it
		a->w->seed.snapshot_ended(a->hello.session_gen, true);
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
		// a retiring is cut here, at the start of the process's drain: its pin goes now and nothing waits for the standby
		this->retire_fail_on_exit();
		this->drop_connections(true);
		if (this->started) {
			pthread_join(this->th, NULL);
			this->started = false;
		}
		this->retire_fail_on_exit();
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
external_follower_dialer::external_follower_dialer(): _master(false), _partition(-1), _stopping(false), _reaper(), _reaper_started(false), _reaper_stop(0) {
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

dial::retire_limits external_follower_dialer::_retire_limits() {
	pthread_mutex_lock(&this->_mu);
	const dial::retire_limits l = this->_settings.retire;
	pthread_mutex_unlock(&this->_mu);
	return l;
}

std::vector<external_follower_dialer::shared_worker> external_follower_dialer::_all_workers() {
	std::vector<shared_worker> ws;
	pthread_mutex_lock(&this->_mu);
	for (std::map<std::string, shared_worker>::iterator i = this->_workers.begin(); i != this->_workers.end(); ++i) {
		ws.push_back(i->second);
	}
	pthread_mutex_unlock(&this->_mu);
	return ws;
}

void external_follower_dialer::_drop_all_connections() {
	const std::vector<shared_worker> ws = this->_all_workers();
	// TEST SEAM (FLARE_TEST_DIAL_CLOSE_DELAY_FILE): the control connection of a demoted master stays
	// open while the file exists (its worker closes it once the file is gone)
	const bool keep_control = seam_file_present("FLARE_TEST_DIAL_CLOSE_DELAY_FILE");
	for (size_t i = 0; i < ws.size(); i++) {
		ws[i]->drop_connections(!keep_control);
	}
}

void* external_follower_dialer::_reaper_entry(void* self) {
	static_cast<external_follower_dialer*>(self)->_reaper_loop();
	return NULL;
}

// The retirings' limits are judged here, not by the connection threads: those may be inside a read or a send
// (the end is a shutdown of the socket under them). Never holds the dialer's lock across a storage call.
void external_follower_dialer::_reaper_loop() {
	while (!flag_get(&this->_reaper_stop)) {
		const std::vector<shared_worker> ws = this->_all_workers();
		for (size_t i = 0; i < ws.size(); i++) {
			ws[i]->retire_tick();
		}
		usleep(100 * 1000);
	}
}

void external_follower_dialer::configure(const settings& s) {
	std::vector<shared_worker> stop_list;
	std::vector<shared_worker> start_list;
	bool start_reaper = false;
	pthread_mutex_lock(&this->_mu);
	this->_settings = s;
	if (!this->_stopping) {
		for (std::map<std::string, shared_worker>::iterator i = this->_workers.begin(); i != this->_workers.end();) {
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
				shared_worker w(new worker(this, s.targets[k]));
				this->_workers[key] = w;
				start_list.push_back(w);
			}
		}
		if (!this->_reaper_started && !this->_workers.empty()) {
			this->_reaper_started = true;
			start_reaper = true;
		}
	}
	pthread_mutex_unlock(&this->_mu);
	// outside the lock: the workers take it
	for (size_t i = 0; i < stop_list.size(); i++) {
		log_notice("reverse dial to %s:%d: removed from the configuration, closing", stop_list[i]->t.host.c_str(), stop_list[i]->t.port);
		stop_list[i]->shutdown();
	}
	for (size_t i = 0; i < start_list.size(); i++) {
		start_list[i]->start();
	}
	if (start_reaper) {
		if (pthread_create(&this->_reaper, NULL, &external_follower_dialer::_reaper_entry, this) != 0) {
			log_err("reverse dial: cannot start the retiring watcher thread", 0);
			pthread_mutex_lock(&this->_mu);
			this->_reaper_started = false;
			pthread_mutex_unlock(&this->_mu);
		}
	}
}

void external_follower_dialer::note_master(bool master, int partition) {
	// the version of the map being installed (told by cluster.cc just before this call)
	const uint64_t map_version = external_follower_registry::instance().last_map_version();
	bool was_dialing = false, now_dialing = false;
	int prev_partition = -1;
	pthread_mutex_lock(&this->_mu);
	was_dialing = this->_master && this->_partition >= 0;
	prev_partition = this->_partition;
	now_dialing = master && partition >= 0;
	this->_master = master;
	this->_partition = master ? partition : -1;
	pthread_mutex_unlock(&this->_mu);
	if (was_dialing && !now_dialing) {
		// the demotion of a planned handover (the placeholder map, or no longer a master): the connection RETIRES
		const std::vector<shared_worker> ws = this->_all_workers();
		for (size_t i = 0; i < ws.size(); i++) {
			ws[i]->begin_retire(map_version);
		}
	} else if (was_dialing && now_dialing && partition != prev_partition) {
		// master of another partition: nothing of the old one is handed over
		const std::vector<shared_worker> ws = this->_all_workers();
		for (size_t i = 0; i < ws.size(); i++) {
			ws[i]->end_retire_for_other_partition();
		}
		this->_drop_all_connections();
	} else if (!was_dialing && now_dialing) {
		// master again: the rollback map of a handover that did not finish lifts the retiring of that handover
		const std::vector<shared_worker> ws = this->_all_workers();
		for (size_t i = 0; i < ws.size(); i++) {
			ws[i]->repromoted(map_version);
		}
	}
}

void external_follower_dialer::stop_all() {
	std::vector<shared_worker> ws;
	bool join_reaper = false;
	pthread_mutex_lock(&this->_mu);
	this->_stopping = true;
	for (std::map<std::string, shared_worker>::iterator i = this->_workers.begin(); i != this->_workers.end(); ++i) {
		ws.push_back(i->second);
	}
	this->_workers.clear();
	join_reaper = this->_reaper_started;
	this->_reaper_started = false;
	pthread_mutex_unlock(&this->_mu);
	// every retiring is cut first: the pins go, nothing waits for a standby
	for (size_t i = 0; i < ws.size(); i++) {
		ws[i]->shutdown();
	}
	if (join_reaper) {
		flag_set(&this->_reaper_stop);
		pthread_join(this->_reaper, NULL);
	}
}
// }}}

}	// namespace flare
}	// namespace gree
