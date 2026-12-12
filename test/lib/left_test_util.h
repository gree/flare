/**
 *	left_test_util.h
 *
 *	Helpers shared by the old master continuation cutter tests (stage 1). Header only.
 */
#ifndef	LEFT_TEST_UTIL_H
#define	LEFT_TEST_UTIL_H

#include <app.h>
#include <storage_rocksdb.h>
#include <string.h>
#include <string>

namespace left_test {

inline int set_string(gree::flare::storage* s, const std::string& key, const std::string& value, uint32_t expire = 0) {
	gree::flare::storage::entry e;
	e.key = key;
	e.flag = 0;
	e.expire = expire;
	e.version = 0;
	e.size = value.size();
	gree::flare::shared_byte data(new uint8_t[value.size() ? value.size() : 1]);
	memcpy(data.get(), value.data(), value.size());
	e.data = data;
	gree::flare::storage::result r;
	return s->set(e, r, 0);
}

// 0 = found, -1 = not found or an error
inline int get_string(gree::flare::storage* s, const std::string& key, std::string& out) {
	gree::flare::storage::entry e;
	e.key = key;
	gree::flare::storage::result r;
	int rc = s->get(e, r, 0);
	if (rc < 0 || r == gree::flare::storage::result_not_found) {
		return -1;
	}
	out.assign(reinterpret_cast<const char*>(e.data.get()), e.size);
	return 0;
}

inline int remove_key(gree::flare::storage* s, const std::string& key) {
	gree::flare::storage::entry e;
	e.key = key;
	e.version = 0;
	gree::flare::storage::result r;
	return s->remove(e, r, gree::flare::storage::behavior_skip_version);
}

}	// namespace left_test

#endif	// LEFT_TEST_UTIL_H
