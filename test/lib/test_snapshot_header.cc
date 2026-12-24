/**
 *	test_snapshot_header.cc
 *
 *	The first line of a repl_snapshot reply. The previous release's receivers and tools read
 *	"SNAPSHOT <seq> <id> <nfiles>[ capture]" strictly, so the newer words (counts=, total=) are
 *	sent only to a requester that asks (hdr=ext); this release's receivers ask.
 */
#include <cppcutter.h>

#include <snapshot_header.h>

#include <string>

using namespace std;
using namespace gree::flare;

namespace test_snapshot_header
{
	void test_request_without_the_word_is_the_previous_form()
	{
		// what the previous release's receiver, the python tool and the E2E capture send
		cut_assert_false(snapshot_header::request_wants_ext("repl_snapshot 0"));
		cut_assert_false(snapshot_header::request_wants_ext("repl_snapshot 0 capture 600"));
		cut_assert_false(snapshot_header::request_wants_ext("repl_snapshot 200 capture 10\r\n"));
		cut_assert_false(snapshot_header::request_wants_ext("repl_snapshot"));
		cut_assert_false(snapshot_header::request_wants_ext("repl_snapshot 0 hdr=extra"));
	}

	void test_request_with_the_word()
	{
		cut_assert_true(snapshot_header::request_wants_ext("repl_snapshot 0 hdr=ext"));
		cut_assert_true(snapshot_header::request_wants_ext("repl_snapshot 0 hdr=ext\r\n"));
		cut_assert_true(snapshot_header::request_wants_ext("repl_snapshot 0 capture 60 hdr=ext"));
		cut_assert_true(snapshot_header::request_wants_ext("repl_snapshot 0 capture hdr=ext"));
	}

	void test_the_previous_form_is_unchanged_for_a_requester_that_did_not_ask()
	{
		cut_assert_equal_string("SNAPSHOT 44 mid 5\r\n",
			snapshot_header::format(44, "mid", 5, false, false, true, 15402, 99).c_str());
		cut_assert_equal_string("SNAPSHOT 44 mid 5 capture\r\n",
			snapshot_header::format(44, "mid", 5, true, false, true, 15402, 99).c_str());
	}

	void test_the_asked_form_carries_counts_and_total()
	{
		cut_assert_equal_string("SNAPSHOT 44 mid 5 counts=15402 total=99\r\n",
			snapshot_header::format(44, "mid", 5, false, true, true, 15402, 99).c_str());
		cut_assert_equal_string("SNAPSHOT 44 mid 5 capture counts=15402 total=99\r\n",
			snapshot_header::format(44, "mid", 5, true, true, true, 15402, 99).c_str());
	}

	void test_no_count_when_none_can_be_stated()
	{
		// a master that does not arm the durable count: no counts= word, the receiver scans
		cut_assert_equal_string("SNAPSHOT 44 mid 5 total=99\r\n",
			snapshot_header::format(44, "mid", 5, false, true, false, 0, 99).c_str());
	}

	void test_keepalive_word_is_asked_for_only_as_a_whole_word()
	{
		cut_assert_false(snapshot_header::request_wants_keepalive("repl_snapshot 0 hdr=ext"));
		cut_assert_false(snapshot_header::request_wants_keepalive("repl_snapshot 0 keepalives"));
		cut_assert_true(snapshot_header::request_wants_keepalive("repl_snapshot 0 hdr=ext keepalive\r\n"));
		cut_assert_true(snapshot_header::request_wants_ext("repl_snapshot 0 hdr=ext keepalive"));
		cut_assert_equal_string("KEEPALIVE\r\n", snapshot_header::keepalive_line());
	}
}
