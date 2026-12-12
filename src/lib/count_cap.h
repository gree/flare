/**
 *	count_cap.h
 *
 *	What this binary reports about the durable live-key count (design
 *	docs/design-durable-key-count.md 5.7.1). No RocksDB dependency: every flared
 *	reports it, whatever its storage engine.
 *
 *	  0  pre-S1 or unknown
 *	  1  S1: the merge operator is registered on every open path, counter
 *	     operations of a received batch are stripped, nothing is emitted
 *	  2  S2: emission. A copy that ever emitted carries the marker family with
 *	     `required_cap` 2, so a binary below 2 (an S1 rolled back onto it, a tool
 *	     that opens the directory) refuses to open it instead of writing counted keys
 *	     without their deltas. S2 pods report 2.
 *
 *	The same number is baked into every image built from this repo as the label
 *	`flare.io/count-cap` (test_live_count compares the Dockerfiles with it).
 */
#ifndef	COUNT_CAP_H
#define	COUNT_CAP_H

namespace gree {
namespace flare {
namespace live_count {

static const int kCountCap = 2;
static const char* const kCountCapLabel = "flare.io/count-cap";
static const char* const kCountCapStat = "count_cap";

}	// namespace live_count
}	// namespace flare
}	// namespace gree

#endif	// COUNT_CAP_H
