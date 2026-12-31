PREFIX ?= /usr/local
DESTDIR ?=

.PHONY: all dist lint test check install uninstall install-client uninstall-client deploy clean FORCE

all: dist

dist: dist/autoupgrade

# Always rebuilt: the build is instant and embeds the git commit, which make
# cannot track through file times
dist/autoupgrade: FORCE
	tools/build.sh

FORCE:

# check OPTIONS,FILES - shellcheck; on GitHub what it finds becomes
# annotations of the commit too, which are to read without the log
check = shellcheck $(1) $(2) || { [ -z "$$GITHUB_ACTIONS" ] || shellcheck -f gcc $(1) $(2) | sed -n 's/^\([^:]*\):\([0-9]*\):\([0-9]*\): [a-z]*: /::error file=\1,line=\2,col=\3::/p'; exit 1; }

# shellcheck is run on the merged file, so cross-library use is checked too
lint: dist
	$(call check,-s bash,etc/bash-completion/autoupgrade tools/deploy-completion.bash)
	$(call check,-s sh,dist/autoupgrade tools/build.sh tools/check-report.sh tools/configure.sh tools/deploy.sh tools/install.sh tools/install-client.sh tools/xen-net-setup.sh tools/host-deploy.sh tools/gate-install.sh tools/gate-setup.sh tools/jump-setup.sh tools/router.sh tools/router-watch.sh tools/wg-watch-setup.sh extras/wg-watch/wg-watch extras/gate/autoupgrade-gate extras/gate/autoupgrade-gate-root extras/gate/autoupgrade-gate-router extras/gate/autoupgrade-router-backup extras/gate/autoupgrade-host-watch extras/xen-net/xen-vif-reattach extras/xen-net/xen-pci-wait extras/xen-net/xen-pci-wait.initd extras/xen-net/xen-driver-online extras/xen-net/xen-driver-online.initd extras/xen-net/xen-driver-start.initd extras/xen-net/vif-reup etc/openrc/autoupgrade-postboot.initd extras/xen-net/autoupgrade-xen.initd extras/openrc/autoupgrade-web.initd tests/run.sh tests/suite.sh)
	python3 -B -c 'import ast, sys; [ast.parse(open(f, encoding="utf-8").read(), f) for f in sys.argv[1:]]' web/autoupgrade-web tests/web_test.py
	if command -v node >/dev/null 2>&1; then node --check web/static/app.js; fi

test: dist
	tests/run.sh

check: lint test

install: dist
	tools/install.sh

uninstall:
	tools/install.sh --uninstall

# deploy.sh for the users of this machine: autoupgrade-deploy in PREFIX
install-client:
	tools/install-client.sh --prefix $(PREFIX)

uninstall-client:
	tools/install-client.sh --prefix $(PREFIX) --uninstall

# make deploy HOST="root@10.0.0.5 root@pikvm" [ARGS="--check --no-schedule"]
deploy:
	tools/deploy.sh $(ARGS) $(HOST)

clean:
	rm -rf dist
