/**
 *	snapshot_header.h
 *
 *	The first line of a `repl_snapshot` reply and the request word that asks for its extra words.
 *
 *	The previous release's receivers and tools read the line strictly: "SNAPSHOT <seq> <id> <nfiles>"
 *	with an optional fifth word "capture". The newer words (counts=<live keys>, total=<bytes>) are
 *	therefore sent only to a requester that asked with the request word "hdr=ext" (this release's
 *	receivers send it; the previous release's receivers and tools never do).
 */
#ifndef	SNAPSHOT_HEADER_H
#define	SNAPSHOT_HEADER_H

#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <string>

namespace gree {
namespace flare {

class snapshot_header {
public:
	static const char* request_word() { return "hdr=ext"; }

	// the request word that asks the source to send "KEEPALIVE" lines while it is busy before a FILE
	// header (its checksum pass over a large file is throttled and sends nothing for minutes). The
	// previous release's sources ignore the word; this release's receivers skip the lines.
	static const char* keepalive_word() { return "keepalive"; }
	static const char* keepalive_line() { return "KEEPALIVE\r\n"; }

	static bool request_wants_ext(const std::string& line) {
		return request_has_word(line, request_word());
	}

	static bool request_wants_keepalive(const std::string& line) {
		return request_has_word(line, keepalive_word());
	}

	// true when a word of the request line (after the command) is exactly `word`
	static bool request_has_word(const std::string& line, const char* word) {
		size_t i = 0;
		bool first = true;		// the command itself is not a word to look at
		while (i < line.size()) {
			while (i < line.size() && (line[i] == ' ' || line[i] == '\r' || line[i] == '\n')) {
				i++;
			}
			size_t j = i;
			while (j < line.size() && line[j] != ' ' && line[j] != '\r' && line[j] != '\n') {
				j++;
			}
			if (j > i) {
				if (!first && line.compare(i, j - i, word) == 0 && strlen(word) == j - i) {
					return true;
				}
				first = false;
			}
			i = j;
		}
		return false;
	}

	// counts_present: the live-key count could be stated exactly
	static std::string format(uint64_t seq, const std::string& master_id, size_t nfiles, bool capture,
			bool want_ext, bool counts_present, uint64_t counts, uint64_t total_bytes) {
		char buf[512];
		std::string s;
		snprintf(buf, sizeof(buf), "SNAPSHOT %llu %s %zu", (unsigned long long)seq, master_id.c_str(), nfiles);
		s = buf;
		if (capture) {
			s += " capture";
		}
		if (want_ext) {
			if (counts_present) {
				snprintf(buf, sizeof(buf), " counts=%llu", (unsigned long long)counts);
				s += buf;
			}
			snprintf(buf, sizeof(buf), " total=%llu", (unsigned long long)total_bytes);
			s += buf;
		}
		s += "\r\n";
		return s;
	}
};

}
}

#endif
