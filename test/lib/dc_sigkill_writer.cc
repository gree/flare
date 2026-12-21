// The writer child of test_storage_rocksdb::test_durable_count_sigkill_under_concurrent_writers.
//
// It is a program of its own, started with fork+exec, and not a bare fork() of the test process: the test
// process is multi-threaded (RocksDB's default Env keeps background threads for flush and compaction,
// the earlier tests leave their pools behind), and a forked child inherits the pool's state without
// the threads. Its open or its writes then wait for a flush that no thread will ever run.
//
// usage: dc_sigkill_writer DIR SYNC(0|1) FD
// It opens DIR, starts four writer threads, and writes one byte to FD at each stage:
//   'o' the open returned, 'w' the first write has landed. Then it writes until it is killed.
// exit status: 3 the open failed, 4 the pipe write failed, 2 bad arguments.

#include <storage_rocksdb.h>

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <boost/lexical_cast.hpp>

#include <string>

using namespace gree::flare;
using std::string;

namespace {
	struct writer_arg {
		storage_rocksdb* s;
		int id;
	};

	int set_key(storage* s, const string& key, const string& value) {
		storage::entry e;
		e.key = key;
		e.flag = 0;
		e.expire = 0;
		e.version = 0;
		e.size = value.size();
		shared_byte data(new uint8_t[value.size()]);
		memcpy(data.get(), value.data(), value.size());
		e.data = data;
		storage::result r;
		return s->set(e, r, 0);
	}

	int remove_key(storage* s, const string& key) {
		storage::entry e;
		e.key = key;
		e.version = 0;
		storage::result r;
		return s->remove(e, r, storage::behavior_skip_version);
	}

	void* writer_main(void* p) {
		writer_arg* a = static_cast<writer_arg*>(p);
		unsigned seed = 1234u + a->id;
		for (;;) {
			const int k = rand_r(&seed) % 4000;
			const string key = "w" + boost::lexical_cast<string>(a->id) + "-" + boost::lexical_cast<string>(k);
			if (rand_r(&seed) % 3 == 0) {
				remove_key(a->s, key);
			} else {
				set_key(a->s, key, "value");
			}
		}
		return NULL;
	}

	bool stage(int fd, char c) {
		return write(fd, &c, 1) == 1;
	}
}

int main(int argc, char** argv) {
	if (argc != 4) {
		return 2;
	}
	const char* dir = argv[1];
	const bool sync = atoi(argv[2]) != 0;
	const int fd = atoi(argv[3]);
	storage_rocksdb* c = new storage_rocksdb(dir, 32, 4, 16, 4, 2, 86400, 1024, sync);
	if (c->open() < 0) {
		return 3;
	}
	if (!stage(fd, 'o')) { return 4; }
	pthread_t th[4];
	writer_arg a[4];
	for (int i = 0; i < 4; i++) {
		a[i].s = c;
		a[i].id = i;
		pthread_create(&th[i], NULL, writer_main, &a[i]);
	}
	// tell the parent once a write has landed: a fixed wait would kill a child whose open was slow
	// (a loaded machine) before it wrote anything
	while (c->count() == 0) { usleep(1000); }
	if (!stage(fd, 'w')) { return 4; }
	for (;;) { sleep(1); }
	return 0;
}
