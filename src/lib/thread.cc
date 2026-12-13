/*
 * Flare
 * --------------
 * Copyright (C) 2008-2014 GREE, Inc.
 * 
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 * 
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 * 
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 */
/**
 *	thread.cc
 *
 *	implementation of gree::flare::thread
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include <boost/lexical_cast.hpp>
#include "app.h"
#include "thread.h"
#include "thread_pool.h"
#include "thread_handler.h"

namespace gree {
namespace flare {

void (*thread::enqueue_before_lock_hook)(thread* t) = NULL;

// {{{ global functions
void* thread_run(void* p) {
	thread* tmp = (thread*)p;
	shared_thread t = tmp->get_shared_thread();

	// signal mask
	sigset_t ss;
	sigfillset(&ss);
	sigdelset(&ss, SIGUSR1);
#if __APPLE__
	sigdelset(&ss, SIGPIPE);
#endif
	if (pthread_sigmask(SIG_SETMASK, &ss, NULL) < 0) {
		log_err("pthread_sigmask() failed: %s (%d)", util::strerror(errno), errno);
	}

	bool is_pool = false;
	thread::shutdown_request r;
	do {
		try {
			t->wait();
			if ((r = t->is_shutdown_request())) {
				throw r;
			}

			t->run();
			if ((r = t->is_shutdown_request())) {
				throw r;
			}

			t->clean(is_pool);
			// we do not have to check if graceful or not here (thread::clean() clears shutdown request if graceful)
			if (t->is_shutdown_request()) {
				break;
			}
		} catch (thread::shutdown_request e) {
			if (e == thread::shutdown_request_graceful) {
				t->notify_shutdown();
				t->clean(is_pool);
			} else {
				break;
			}
		}
	} while (is_pool);

	t->notify_shutdown();

	return (void*)0;
}
// }}}

// {{{ ctor/dtor
/**
 *	ctor for thread
 */
thread::thread(thread_pool* t):
		_thread_pool(t),
		_id(0),
		_thread_id(0),
		_trigger(false),
		_shutdown(false),
		_shutdown_request(shutdown_request_none),
		_running(false),
		_thread_handler(NULL),
		_is_delete_thread_handler(false),
		_queue_open(false),
		_queue_owner_id(0) {
	this->_info.id = 0;
	this->_info.thread_id = 0;
	this->_info.type = 0;
	this->_info.peer_name = "";
	this->_info.peer_port = 0;
	this->_info.op = "";
	this->_info.timestamp = 0;
	this->_info.state = "";
	this->_info.info = "";
	pthread_mutex_init(&this->_mutex_trigger, NULL);
	pthread_cond_init(&this->_cond_trigger, NULL);
	pthread_mutex_init(&this->_mutex_shutdown, NULL);
	pthread_cond_init(&this->_cond_shutdown, NULL);
	pthread_mutex_init(&this->_mutex_queue, NULL);
	pthread_cond_init(&this->_cond_queue, NULL);
	pthread_mutex_init(&this->_mutex_running, NULL);
	pthread_cond_init(&this->_cond_running, NULL);
	pthread_rwlock_init(&this->_mutex_info, NULL);
}

/**
 *	"host:port" of this thread's peer (empty when it has none)
 */
string thread::_abandon_dest() {
	pthread_rwlock_rdlock(&this->_mutex_info);
	string r = this->_info.peer_name.empty() ? string("")
		: this->_info.peer_name + ":" + boost::lexical_cast<string>(this->_info.peer_port);
	pthread_rwlock_unlock(&this->_mutex_info);
	return r;
}

/**
 *	dtor for thread
 */
thread::~thread() {
	if (this->_thread_queue.size() > 0) {
		log_warning("thread has not-yet-processing queues [size=%d] -> clean up and unref()", this->_thread_queue.size());
		while (this->_thread_queue.size() > 0) {
			shared_thread_queue q = this->_thread_queue.front();
			q->on_abandoned(this->_abandon_dest());
			q->sync_unref();
			this->_thread_queue.pop();
			stats_object->decrement_total_thread_queue();
		}
	}

	if (this->_is_delete_thread_handler) {
		log_debug("deleting thread_handler object", 0);
		delete this->_thread_handler;
		this->_thread_handler = NULL;
	}
	log_debug("thread is completely shutdown", 0);
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
/**
 *	preparing thread (creating thread and make it wait for signal)
 *
 *	(should be called from parent thread)
 */
int thread::startup(weak_thread myself, int stack_size) {
	this->_myself = myself;

	pthread_t thread_id;
	pthread_attr_t thr_attr;
	pthread_attr_init(&thr_attr);
	if (pthread_attr_setstacksize(&thr_attr, stack_size * 1024) != 0) {
		log_warning("pthread_attr_setstacksize() failed (perhaps stack size is too small) -> trying minimum stack size (%d -> %d)", stack_size * 1024, PTHREAD_STACK_MIN);
		pthread_attr_setstacksize(&thr_attr, PTHREAD_STACK_MIN);
	}
	pthread_attr_setdetachstate(&thr_attr, PTHREAD_CREATE_DETACHED);
	if (pthread_create(&thread_id, &thr_attr, thread_run, (void*)this) != 0) {
		log_err("pthread_create() failed: %s", strerror(errno), errno);
		return -1;
	}
	this->_thread_id = thread_id;
	this->_info.thread_id = thread_id;

	log_debug("thread created (thread_id=%u)", this->_thread_id);

	return 0;
}

/**
 *	setup proc for each execution
 */
int thread::setup(int type, unsigned int id) {

	pthread_rwlock_wrlock(&this->_mutex_info);
	this->_id = id;
	this->_info.id = id;
	this->_info.type = type;
	this->_info.timestamp = stats_object->get_timestamp();
	this->_info.state = "setup";
	pthread_rwlock_unlock(&this->_mutex_info);
	
	return 0;
}

/**
 *	wait for trigger
 *	
 *	(should be called from child thread)
 */
int thread::wait() {
	pthread_mutex_lock(&this->_mutex_trigger);
	if (this->_trigger) {
		log_info("trigger flag has been already set -> skip pthread_cond_wait()", 0);
	} else {
		log_debug("waiting for trigger signal", 0);
		pthread_cond_wait(&this->_cond_trigger, &this->_mutex_trigger);
	}
	this->_trigger = false;
	log_debug("trigger signal received", 0);
	pthread_mutex_unlock(&this->_mutex_trigger);

	return 0;
}

/**
 *	send a trigger signal
 *
 *	(should be called from parent thread)
 */
int thread::trigger(thread_handler* th, bool request_delete, bool async) {
	log_debug("sending trigger signal (thread_id=%u)", this->_thread_id);

	if (th != NULL) {
		this->_thread_handler = th;
		this->_is_delete_thread_handler = request_delete;
	}
	
	pthread_mutex_lock(&this->_mutex_trigger);
	// a fail safe flag in case we send signal before waiting
	this->_trigger = true;
	pthread_cond_signal(&this->_cond_trigger);
	pthread_mutex_unlock(&this->_mutex_trigger);

	if (async == false) {
		pthread_mutex_lock(&this->_mutex_running);
		if (this->_running == false) {
			pthread_cond_wait(&this->_cond_running, &this->_mutex_running);
		}
		pthread_mutex_unlock(&this->_mutex_running);
	}

	return 0;
}

/**
 *	run thread w/ specified method
 *
 *	(should be called from child thread)
 */
int thread::run() {
	if (this->_thread_handler == NULL) {
		log_warning("thread handler object is not set -> skip running", 0);
		return -1;
	}

	pthread_rwlock_rdlock(&this->_mutex_info);
	const unsigned int run_id = this->_id;
	pthread_rwlock_unlock(&this->_mutex_info);
	pthread_mutex_lock(&this->_mutex_queue);
	this->_queue_open = true;
	this->_queue_owner_id = run_id;
	pthread_mutex_unlock(&this->_mutex_queue);
	pthread_mutex_lock(&this->_mutex_running);
	this->_running = true;
	pthread_mutex_unlock(&this->_mutex_running);
	pthread_cond_signal(&this->_cond_running);
	log_debug("setting running flag=%d", this->_running);

	this->_thread_handler->run();

	// Closed under the queue lock BEFORE clean() drains it: enqueue() checks
	// _running without a lock, so an item could otherwise be pushed after
	// the drain — left on a pooled thread, never run and never counted
	// (a tracked forward stayed in flight for good), or run by the next
	// handler this thread is given (a cross-cluster forward sent to a new
	// destination after a reload). Review 2026-10-12.
	pthread_mutex_lock(&this->_mutex_queue);
	this->_queue_open = false;
	this->_queue_owner_id = 0;
	pthread_mutex_unlock(&this->_mutex_queue);

	pthread_mutex_lock(&this->_mutex_running);
	this->_running = false;
	pthread_mutex_unlock(&this->_mutex_running);
	log_debug("setting running flag=%d", this->_running);

	if (this->_is_delete_thread_handler) {
		log_debug("deleting thread_handler object", 0);
		delete this->_thread_handler;
	}
	this->_thread_handler = NULL;
	this->_is_delete_thread_handler = false;

	return 0;
}

/**
 *	clean up *current* thread activity
 */
int thread::clean(bool& is_pool) {
	pthread_mutex_lock(&this->_mutex_trigger);
	this->_trigger = false;
	pthread_mutex_unlock(&this->_mutex_trigger);
	if (this->_shutdown_request == shutdown_request_graceful) {
		// clear shutdown flag makes main loop to continue processing
		this->_shutdown_request = shutdown_request_none;
	}

	// clean up thread_queue if we have (this should not be happen, though)
	pthread_mutex_lock(&this->_mutex_queue);
	if (this->_thread_queue.size() > 0) {
		log_warning("thread has not-yet-processing queues [size=%d] -> clean up and unref()", this->_thread_queue.size());
		while (this->_thread_queue.size() > 0) {
			shared_thread_queue q = this->_thread_queue.front();
			q->on_abandoned(this->_abandon_dest());
			q->sync_unref();
			this->_thread_queue.pop();
			stats_object->decrement_total_thread_queue();
		}
	}
	pthread_mutex_unlock(&this->_mutex_queue);

	int r = this->_thread_pool->clean(this, is_pool);

	return r;
}

/**
 *	clean up internal data (should be called *after* thread object is removed from map, and *before* adding to thread_pool)
 */
int thread::clean_internal() {
	log_debug("cleaning internal data", 0);

	pthread_rwlock_wrlock(&this->_mutex_info);
	this->_id = 0;
	this->_info.id = 0;
	this->_info.type = 0;
	this->_info.peer_name = "";
	this->_info.peer_port = 0;
	this->_info.op = "";
	this->_info.timestamp = 0;
	this->_info.state = "";
	this->_info.info = "";
	pthread_rwlock_unlock(&this->_mutex_info);

	return 0;
}

/**
 *	shutdown thread
 */
int thread::shutdown(bool graceful, bool async) {
	log_info("shutting down thread (thread_id=%u, running=%d, graceful=%d, async=%d)", this->_thread_id, this->_running, graceful, async);

	this->_shutdown_request = graceful ? shutdown_request_graceful : shutdown_request_force;
	this->trigger(NULL);

	if (this->_running) {
		log_debug("sending SIGUSR1 to %u", this->_thread_id);
		pthread_kill(this->_thread_id, SIGUSR1);
		pthread_cond_broadcast(&this->_cond_queue);
	}

	if (async) {
		log_info("asynchronous shutdown request -> skip waiting", 0);
		return 0;
	}

	pthread_mutex_lock(&this->_mutex_shutdown);
	if (this->_shutdown) {
		// shutdown flag is already set -> skip waiting
		log_debug("thread is now exiting -> skip waiting", 0);
	} else {
		log_debug("waiting for thread to exit (thread_id=%u, timeout=%d)", this->_thread_id, thread::shutdown_timeout);
		struct timeval now;
		struct timespec timeout;
		gettimeofday(&now, NULL);
		timeout.tv_sec = now.tv_sec + thread::shutdown_timeout;
		timeout.tv_nsec = now.tv_usec * 1000;
		int r = pthread_cond_timedwait(&this->_cond_shutdown, &this->_mutex_shutdown, &timeout);
		if (r == ETIMEDOUT) {
			log_warning("thread shutdown timeout (thread_id=%u, timeout=%d)", this->_thread_id, thread::shutdown_timeout);
		} else {
			log_debug("thread seems to be exiting (thread_id=%u)", this->_thread_id);
		}
	}
	pthread_mutex_unlock(&this->_mutex_shutdown);

	return 0;
}

/**
 *	notify current thread is shutting down
 */
int thread::notify_shutdown() {
	log_debug("thread is shutting down (thread_id=%u)", this->_thread_id);
	pthread_mutex_lock(&this->_mutex_shutdown);
	this->_shutdown = true;
	pthread_mutex_unlock(&this->_mutex_shutdown);

	pthread_cond_signal(&this->_cond_shutdown);

	return 0;
}

/**
 *	dequeue from current thread queue
 */
int thread::dequeue(shared_thread_queue& q, int timeout) {
	pthread_mutex_lock(&this->_mutex_queue);

	log_debug("thread_queue: %d", this->_thread_queue.size());
	if (this->_thread_queue.size() > 0) {
		q = this->_thread_queue.front();
		this->_thread_queue.pop();
		stats_object->decrement_total_thread_queue();
		pthread_mutex_unlock(&this->_mutex_queue);
		return 0;
	}

	log_debug("wait for queue (timeout=%d)", timeout);
	int r = 0;
	if (timeout != 0) {
		struct timeval now;
		struct timespec ts;
		gettimeofday(&now, NULL);
		ts.tv_sec = now.tv_sec + timeout;
		ts.tv_nsec = now.tv_usec * 1000;
		r = pthread_cond_timedwait(&this->_cond_queue, &this->_mutex_queue, &ts);
	} else {
		pthread_cond_wait(&this->_cond_queue, &this->_mutex_queue);
	}

	if (r == 0) {
		if (this->_thread_queue.size() == 0) {
			log_debug("signal received but queue size = 0 (maybe shutdown request)", 0);
			r = -1;
		} else {
			log_debug("signal received -> pop queue", 0);
			q = this->_thread_queue.front();
			this->_thread_queue.pop();
			stats_object->decrement_total_thread_queue();
		}
	} else {
		log_debug("waiting for queue timed out (timeout=%d, retval=%d)", timeout, r);
	}
	pthread_mutex_unlock(&this->_mutex_queue);

	return r;
}

/**
 *	enqueue to current thread queue
 */
int thread::enqueue(shared_thread_queue& q, const uint32_t max_total_thread_queue, const unsigned int expected_id) {
	if (thread::enqueue_before_lock_hook != NULL) {
		thread::enqueue_before_lock_hook(this);
	}

	// Decided under the queue lock only (review 2026-10-13: the unlocked
	// _running read is gone). Open = a handler of this thread is running
	// and takes items; with expected_id, it must be the SAME run the caller
	// found: a caller that copied the active map, then lost the CPU while
	// the thread was cleaned and reused for another handler (after a reload,
	// another destination), would otherwise hand its item to that handler.
	pthread_mutex_lock(&this->_mutex_queue);
	if (!this->_queue_open || (expected_id != 0 && this->_queue_owner_id != expected_id)) {
		const bool reused = this->_queue_open;
		const unsigned int owner = this->_queue_owner_id;
		pthread_mutex_unlock(&this->_mutex_queue);
		if (reused) {
			log_warning("refusing to enqueue: the thread was reused for another handler since the caller found it [expected id=%u, now id=%u, ident=%s]", expected_id, owner, q->get_ident().c_str());
		} else {
			log_warning("trying to enqueue to a thread whose handler is not running [id=%u, thread_id=%u, ident=%s]", this->_id, this->_thread_id, q->get_ident().c_str());
		}
		// -2: not taken by THIS run (closed or reused); another thread of the
		// same kind may take it (-1 below: the total queue limit refused it)
		return -2;
	}
	// Admission is one atomic step on the shared count: a slot is reserved
	// only while fewer than the cap are taken, so producers enqueueing to
	// different threads at once cannot all see the same room. Nothing is
	// counted for an item that is not pushed (refused here, or -2 above); the
	// slot is released on dequeue and on thread clean-up.
	if (max_total_thread_queue > 0) {
		if (!stats_object->reserve_total_thread_queue(max_total_thread_queue)) {
			pthread_mutex_unlock(&this->_mutex_queue);
			static AtomicCounter rejected(0);
			if (rejected.incr() % 1000 == 1) {
				log_err("too many thread queues [%u] (max-total-thread-queue reached; logged every 1000th rejection)", max_total_thread_queue);
			}
			return -1;
		}
	} else {
		stats_object->increment_total_thread_queue();
	}
	this->_thread_queue.push(q);
	pthread_mutex_unlock(&this->_mutex_queue);
	pthread_cond_signal(&this->_cond_queue);
	log_debug("pushed queue and signal sent (ident=%s)", q->get_ident().c_str());

	return 0;
}

thread::thread_info thread::get_thread_info() {
	thread_info info;

	pthread_rwlock_rdlock(&this->_mutex_info);
	pthread_mutex_lock(&this->_mutex_queue);
	this->_info.queue_size = this->_thread_queue.size();
	if (this->_info.queue_size > 0) {
		shared_thread_queue q = this->_thread_queue.front();
		this->_info.queue_behind = stats_object->get_timestamp() - q->get_timestamp();
	} else {
		this->_info.queue_behind = 0;
	}
	info = this->_info;
	pthread_mutex_unlock(&this->_mutex_queue);
	pthread_rwlock_unlock(&this->_mutex_info);

	return info;
}
// }}}

// {{{ protected methods
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
