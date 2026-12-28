# Build the in-process GTK3 bridge used for live reload on Xournal++ 1.3.8.
#
# Usage:
#   make            build xppui.so
#   make clean      remove build outputs
#   make test       run the unit and integration test suites

CC ?= cc
LUA_BIN ?= lua5.4
CFLAGS ?= -O2 -Wall -Wextra
GTK_CFLAGS := $(shell pkg-config --cflags gtk+-3.0)
GTK_LIBS := $(shell pkg-config --libs gtk+-3.0)

.PHONY: all clean test ui-bridge

all: ui-bridge

ui-bridge: xppui.so

xppui.so: ui_bridge.c
	$(CC) $(CFLAGS) -fPIC -shared -fvisibility=hidden $(GTK_CFLAGS) -o $@ $< $(GTK_LIBS)

test: xppui.so
	$(LUA_BIN) tests/run_unit.lua
	bash tests/run_integration.sh
	LUA_BIN=$(LUA_BIN) bash tests/run_embedded_stub.sh
	bash tests/run_xournalpp_integration.sh

clean:
	rm -f xppui.so tests/fake_xournalpp
