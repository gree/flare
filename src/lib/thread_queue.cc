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
 *	thread_queue.cc
 *
 *	implementation of gree::flare::thread_queue
 *
 *	@author	Masaki Fujimoto <fujimoto@php.net>
 *
 *	$Id$
 */
#include <time.h>
#include <stdint.h>

#include "thread_queue.h"
#include "app.h"

namespace gree {
namespace flare {

// {{{ ctor/dtor
/**
 *	ctor for thread_queue
 */
thread_queue::thread_queue():
		_ident(""),
		_sync(false),
		_sync_ref_count(0),
		_success(false) {
	pthread_mutex_init(&this->_mutex_sync, NULL);
	{
		// monotonic: sync_until() takes a monotonic deadline
		pthread_condattr_t ca;
		pthread_condattr_init(&ca);
		pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
		pthread_cond_init(&this->_cond_sync, &ca);
		pthread_condattr_destroy(&ca);
	}
	this->_timestamp = stats_object->get_timestamp();
}

/**
 *	ctor for thread_queue
 */
thread_queue::thread_queue(string ident):
		_ident(ident),
		_sync(false),
		_sync_ref_count(0),
		_success(false) {
	pthread_mutex_init(&this->_mutex_sync, NULL);
	{
		// monotonic: sync_until() takes a monotonic deadline
		pthread_condattr_t ca;
		pthread_condattr_init(&ca);
		pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
		pthread_cond_init(&this->_cond_sync, &ca);
		pthread_condattr_destroy(&ca);
	}
	this->_timestamp = stats_object->get_timestamp();
}

/**
 *	dtor for thread_queue
 */
thread_queue::~thread_queue() {
	pthread_mutex_destroy(&this->_mutex_sync);
	pthread_cond_destroy(&this->_cond_sync);
}
// }}}

// {{{ operator overloads
// }}}

// {{{ public methods
int thread_queue::run(shared_connection c) {
	this->_success = true;

	return 0;
}

/**
 *	wait for queue process
 */
int thread_queue::sync() {
	if (this->_sync == false) {
		return 0;
	}

	pthread_mutex_lock(&this->_mutex_sync);
	log_debug("waiting for sync signal... (current ref count = %d)", this->_sync_ref_count);
	if (this->_sync_ref_count == 0) {
		log_debug("sync ref count is already 0 -> skip waiting", 0);
	} else {
		pthread_cond_wait(&this->_cond_sync, &this->_mutex_sync);
		log_debug("sync signal received", 0);
	}
	pthread_mutex_unlock(&this->_mutex_sync);

	return 0;
}

/**
 *	wait for queue process, at most until deadline_ms (CLOCK_MONOTONIC, in
 *	milliseconds). true = the queue was processed (or never waited on),
 *	false = the deadline passed first: the item stays queued and is processed
 *	later; the caller no longer waits for it.
 */
bool thread_queue::sync_until(uint64_t deadline_ms) {
	if (this->_sync == false) {
		return true;
	}

	struct timespec ts;
	ts.tv_sec = deadline_ms / 1000;
	ts.tv_nsec = (deadline_ms % 1000) * 1000000;
	pthread_mutex_lock(&this->_mutex_sync);
	while (this->_sync_ref_count > 0) {
		struct timespec now;
		clock_gettime(CLOCK_MONOTONIC, &now);
		if ((uint64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000 >= deadline_ms) {
			break;
		}
		pthread_cond_timedwait(&this->_cond_sync, &this->_mutex_sync, &ts);
	}
	const bool done = this->_sync_ref_count == 0;
	pthread_mutex_unlock(&this->_mutex_sync);

	return done;
}

/**
 *	add sync ref count
 */
int thread_queue::sync_ref() {
	this->_sync = true;

	pthread_mutex_lock(&this->_mutex_sync);
	this->_sync_ref_count++;
	log_debug("sync ref count++ (%d)", this->_sync_ref_count);
	pthread_mutex_unlock(&this->_mutex_sync);

	return 0;
}

/**
 *	remove sync ref count
 */
int thread_queue::sync_unref() {
	if (this->_sync == false) {
		return 0;
	}

	volatile bool flag;
	pthread_mutex_lock(&this->_mutex_sync);
	this->_sync_ref_count--;
	flag = this->_sync_ref_count == 0 ? true : false;
	log_debug("sync ref count-- (%d)%s", this->_sync_ref_count, this->_sync_ref_count == 0 ? " (-> sending signal)" : "");
	pthread_mutex_unlock(&this->_mutex_sync);

	if (flag) {
		pthread_cond_signal(&this->_cond_sync);
	}

	return 0;
}
// }}}

// {{{ protected methods
// }}}

// {{{ private methods
// }}}

}	// namespace flare
}	// namespace gree

// vim: foldmethod=marker tabstop=2 shiftwidth=2 autoindent
