PREFIX ?= /usr/local
DESTDIR ?=

.PHONY: all dist lint test check install clean FORCE

all: dist

dist: dist/autoupgrade

# Always rebuilt: the build is instant and embeds the git commit, which make
# cannot track through file times
dist/autoupgrade: FORCE
	tools/build.sh

FORCE:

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
