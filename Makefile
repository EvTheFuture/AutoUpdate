PREFIX ?= /usr/local
DESTDIR ?=
SOURCES := VERSION tools/build.sh src/autoupgrade.sh src/lib/ORDER $(shell find src/lib -name "*.sh")

.PHONY: all dist lint test check install clean

all: dist

dist: dist/autoupgrade

dist/autoupgrade: $(SOURCES)
	tools/build.sh

# shellcheck is run on the merged file, so cross-library use is checked too
lint: dist
	shellcheck -s sh dist/autoupgrade tools/build.sh tests/run.sh tests/suite.sh

test: dist
	tests/run.sh

check: lint test

install: dist
	install -D -m 755 dist/autoupgrade $(DESTDIR)$(PREFIX)/sbin/autoupgrade
	install -D -m 644 etc/autoupgrade.conf.example $(DESTDIR)/etc/autoupgrade/autoupgrade.conf.example

clean:
	rm -rf dist
