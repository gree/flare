#
#   Makefile.am
#
#   $Id$
#

# forward compatibility
datarootdir = @datarootdir@

# main
bin_PROGRAMS = flared
DEFS = -Wall $(FLARE_CXXFLAGS)
LDADD = ../lib/libflare.la

# src
flared_CPPFLAGS = -I../lib
flared_SOURCES = \
	flared.h flared.cc \
	ini_option.h ini_option.cc \
	handler_alarm.h handler_alarm.cc \
	handler_metrics.h handler_metrics.cc \
	handler_reaper.h handler_reaper.cc \
	handler_storage_check.h handler_storage_check.cc \
	handler_blob_gc.h handler_blob_gc.cc \
	handler_mysql_replication.h handler_mysql_replication.cc \
	handler_request.h handler_request.cc \
	op_parser_binary_node.h op_parser_binary_node.cc \
	op_parser_text_node.h op_parser_text_node.cc \
	op_stats_node.h op_stats_node.cc \
	external_follower_dial.h external_follower_dial.cc \
	op_show_node.h op_show_node.cc \
	stats_node.h stats_node.cc \
	status_node.h status_node.cc \
	show_node.h show_node.cc
