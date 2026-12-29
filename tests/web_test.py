#!/usr/bin/env python3
"""Tests of web/autoupgrade-web against a stand-in for deploy.sh.

    python3 tests/web_test.py
"""
import base64
import collections
import http.client
import importlib.machinery
import importlib.util
import io
import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import urllib.parse

TOP = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
WEB = os.path.join(TOP, "web", "autoupgrade-web")
PASSWORD = "a long enough password"

# deploy.sh as far as the daemon uses it: --export and --bg
STUB = r"""#!/bin/sh
case "$1" in
--export)
    printf 'meta\t%s\t%s\n' version "0.9.0 (abc1234)" now "$(date +%s)" access gate gate_user autoupgrade \
        hosts_file "$AU_T/hosts" status_file "$AU_T/status" rebooting_file "$AU_T/rebooting" conf "$AU_T/conf" runs_dir "$AU_T/runs" machine cc \
        watch_step 1 watch_step_rows 3 watch_max 2 backup_dir "$AU_T/backups" volume_days 7 backup_auto_days 0 backup_auto_hour 3
    printf 'fields\tkey\tkind\tdepth\tname\tpath\tsub\tstate\tos\tossev\tver\tvsev\tnext\tnsev\tsched\trunat\trun_at\trun_res\trsev\tboot\tpkgs\tbk_at\tbk_txt\tbsev\tsev\tnotes\tinfo\tsystem\tversion\tasof\tgroups\n'
    printf 'row\tgroup:lab\tgroup\t0\tlab\t\t1\n'
    printf 'row\tweb\thost\t1\tweb\tgroup:lab\t0\tok\t-\t0\t0.9.0\t-1\t1900000000\t0\tdaily 03:15 UTC\t03:15\t1796000000\tok\t0\t1795000000\t1796000000\t\t\t0\t1\t1:reboot due, r asks again || 0:running now\tnext=1900000000 gate=autoupgrade running=1\tAlpine Linux 3.24.1\t0.9.0 (abc1234)\t2026-12-01 10:00 UTC\tlab\n'
    printf 'row\tguest:web:g1\tguest\t2\tg1\tgroup:lab web\t0\t\n'
    printf 'row\tguest:web:g2\tguest\t2\tg2\tgroup:lab web\t0\tignored\n'
    printf 'row\tdb\thost\t0\tdb\t\t0\tunknown\t-\t0\t?\t1\t\t0\t-\t-\t\t\t0\t\t\t\t\t0\t1\t1:never asked\t-\t-\t-\t-\t\n'
    printf 'hostline\tweb root@10.0.0.2 port=2222 group=lab\n'
    printf 'hostline\tdb root@10.0.0.3\n'
    if [ -f "$AU_T/rebooting" ]; then awk '{ print "rebooting\t" $1 "\t" $2 }' "$AU_T/rebooting"; fi
    ;;
--reboots-check)
    echo "reboots-check" >>"$AU_T/started"
    rm -f "$AU_T/rebooting"
    ;;
--host-key-scan)
    printf 'as\t10.0.0.2\nstate\tunknown\naddress\t10.0.0.2\nport\t22\n'
    printf 'key\tssh-ed25519\tSHA256:Ve8WzEMcaipBnS23DyLegoA4XF7OpbXrIQqI1owVhYo\tscan\n'
    ;;
--hosts-get)
    printf 'hosts\t4242\t/x/hosts.conf\n# mine\nweb root@10.0.0.2\n'
    ;;
--hosts-put)
    cat >"$AU_T/hosts-put"
    echo "sum $2" >>"$AU_T/started"
    if grep -q colour "$AU_T/hosts-put"; then echo "deploy.sh: --hosts-put: not saved: the hosts file: unknown option 'colour=red' for web" >&2; exit 1; fi
    echo "saved /x/hosts.conf: 1 host(s); the file before is /x/hosts.conf.bak"
    ;;
--host-put)
    echo "line $2 $(cat)" >>"$AU_T/started"
    echo "saved the line of $2 in /x/hosts.conf; the file before is /x/hosts.conf.bak"
    ;;
--build-list)
    if [ -f "$AU_T/build" ]; then
        printf 'build\tautoupgrade-1.2.3-abc.tar\t1.2.3\tabc\t1700000000\t950000\tyes\tyes\n'
        printf 'build\tautoupgrade-1.2.2-old.tar\t1.2.2\told\t1600000000\t940000\tyes\tno\n'
    fi
    ;;
--build-use | --build-drop)
    echo "$1 $2" >>"$AU_T/started"
    echo "done with $2"
    ;;
--build-take)
    if [ "$2" != - ]; then
        echo "tar $(basename "$2") $(cat "$2") sig $(cat "$2.sig") mode $(stat -c %a "$2")" >>"$AU_T/started"
        : >"$AU_T/build"
        echo "took the build $(basename "$2") (1.2.3, abc): the one that is deployed from here now"
        exit 0
    fi
    cat >"$AU_T/build"
    if grep -q damaged "$AU_T/build"; then rm -f "$AU_T/build"; echo "deploy.sh: --build-take: the build is damaged or cut off" >&2; exit 1; fi
    echo "took the build autoupgrade-1.2.3-abc.tar (1.2.3, abc): the one that is deployed from here now"
    ;;
--host-key-check)
    printf 'host\tweb\tunknown\t10.0.0.2\t\nkey\tweb\tssh-ed25519\tSHA256:Ve8WzEMcaipBnS23DyLegoA4XF7OpbXrIQqI1owVhYo\tscan\n'
    printf 'host\tdb\tnone\t10.0.0.3\tdb (10.0.0.3 port 22) shows no host key\n'
    ;;
--host-key-trust)
    if [ "$2" = - ]; then
        cat >"$AU_T/trusted"
        echo "web: its key SHA256:Ve8WzEMcaipBnS23DyLegoA4XF7OpbXrIQqI1owVhYo is trusted here now, kept under 10.0.0.2 in /x/known_hosts"
        exit 0
    fi
    echo "trust $2 $3" >>"$AU_T/started"
    echo "$2: its key $3 is trusted here now, kept under 10.0.0.2 in /x/known_hosts"
    ;;
--activate)
    cat >"$AU_T/activated"
    echo "web is in /x/hosts.conf already: its line stays, its ssh host key is in /x/known_hosts"
    ;;
--conf-list)
    printf 'conf\tJOBS\t%s\t8\t1\t64\tRuns\tHosts worked on at a time\t%s\n' "$(cat "$AU_T/jobs" 2>/dev/null || echo 8)" "$([ -f "$AU_T/jobs" ] && echo set || echo default)"
    printf 'conf\tEOL_CHECK\tyes\tyes\tyes|no\t-\tOverview\tLook up the end of life\tdefault\n'
    printf 'fixed\tACCESS\tgate\tHow this control center reaches the hosts\n'
    printf 'file\t/etc/x/deploy.conf\n'
    ;;
--conf-set)
    echo "conf-set $*" >>"$AU_T/started"
    case "$2" in
    JOBS=99) echo "deploy.sh: --conf-set: JOBS takes a number from 1 to 64, not '99'" >&2; exit 1 ;;
    JOBS=*) echo "${2#JOBS=}" >"$AU_T/jobs"; echo "JOBS is ${2#JOBS=} now" ;;
    esac
    ;;
--watch)
    echo "watch $2 $3" >>"$AU_T/started"
    if [ "$2" = db ]; then echo "deploy.sh: db: no answer" >&2; exit 1; fi
    n=0
    while [ "$n" -lt 40 ]; do
        n=$((n + 1))
        echo "ts=$(date +%s) up=4000 load1=0.42 cpu=$((10 + n)).5 mem=37.2 swap=0.0 disk:/=61.3 disk:/var=12.0 rx:eth0=1000$n tx:eth0=2000$n wg:wg0=17"
        echo "not a line of it"
        echo "ts=1 evil=1 cpu=<script> disk:<b>=3 mem=1e9"
        sleep 0.6
    done
    ;;
--ignore | --unignore)
    echo "$*" >>"$AU_T/started"
    ;;
--log=listing)
    if [ "$2" = db ]; then echo "==> db: no log (its gate has no logs yet: a deploy brings them (0.9.125))"; exit 1; fi
    echo "#logs /var/log/autoupgrade"
    echo "1796000300 12 xen-watch.txt"
    echo "1796000200 38 20261211-013000-22.log"
    echo "1796000100 10 ../../etc/passwd"
    echo "1796000000 x bad.log"
    echo "not a line of it"
    ;;
--log=*)
    n=${1#--log=}
    if [ "$n" = nosuch.log ]; then echo "==> $2: no log (no log nosuch.log in /var/log/autoupgrade)"; exit 1; fi
    echo "==> $2: $n"
    printf 'second run\n<b>not markup</b>\nResult: OK - nothing to do\n'
    if [ "$n" = big.log ]; then head -c 3000000 /dev/zero | tr '\000' 'a'; printf '\nthe end\n'; fi
    ;;
--wg-peers)
    if [ "$2" = db ]; then echo "deploy.sh: the gate of db shows no peers yet: deploy 0.9.57 or newer to it" >&2; exit 1; fi
    k1=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
    k2=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
    printf 'at\t1796000100\nif\twg0\t1796000060\t%s\t51820\n' "$k1"
    printf 'peer\twg0\t%s\t192.0.2.1:51820\t10.0.0.0/24,fd00::/64\t1796000000\t1000\t2000\t25\n' "$k2"
    printf 'peer\twg0\t%s\t(none)\t(none)\t0\t0\t0\toff\n' "$k1"
    printf 'peer\twg0\t<script>\t(none)\t(none)\t0\t0\t0\toff\n'
    ;;
--backup-look)
    echo "$*" >>"$AU_T/started"
    ;;
--bg)
    shift
    id=20261201-100000-$$
    echo "stub $*" >"$AU_T/runs/$id.cmd"
    printf 'first line\n\033[32mok\033[0m second\n' >"$AU_T/runs/$id.log"
    echo 0 >"$AU_T/runs/$id.rc"
    echo "$*" >>"$AU_T/started"
    echo "$id"
    ;;
*)
    echo "stub: $*" >&2
    exit 2
    ;;
esac
"""


def free_port():
    """A port nothing listens on."""
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class WebTest(unittest.TestCase):
    """The daemon, started once."""

    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp()
        os.mkdir(os.path.join(cls.dir, "runs"))
        cls.stub = os.path.join(cls.dir, "deploy.sh")

        with open(cls.stub, "w", encoding="utf-8") as handle:
            handle.write(STUB)

        cls.env = dict(
            os.environ, AU_T=cls.dir, AU_WEB_REBOOT_ASK="1", XDG_CONFIG_HOME=os.path.join(cls.dir, "config"),
            XDG_STATE_HOME=os.path.join(cls.dir, "state"), AU_WEB_PASSWORD=PASSWORD,
        )
        subprocess.run([sys.executable, WEB, "--add-user", "ann"], env=cls.env, check=True, capture_output=True)
        cls.port = free_port()
        cls.daemon = subprocess.Popen(
            [sys.executable, WEB, "--port", str(cls.port), "--deploy", cls.stub], env=cls.env,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )

        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", cls.port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.1)

        # The first look at the hosts
        time.sleep(1.5)

    @classmethod
    def tearDownClass(cls):
        cls.daemon.terminate()
        cls.daemon.wait(10)
        cls.daemon.stdout.close()
        shutil.rmtree(cls.dir)

    def ask(self, method, path, body=None, headers=None, raw=False):
        """A request; its status, headers and body (parsed unless raw)."""
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        send = {"Host": f"127.0.0.1:{self.port}"}

        if body is not None:
            send["Content-Type"] = "application/json"
            send["Origin"] = f"http://127.0.0.1:{self.port}"
            body = json.dumps(body)

        send.update(headers or {})
        connection.request(method, path, body=body, headers=send)
        response = connection.getresponse()
        data = response.read() if not raw else response
        heads = dict(response.getheaders())

        if raw:
            return response.status, heads, (connection, response)

        connection.close()

        try:
            return response.status, heads, json.loads(data)
        except ValueError:
            return response.status, heads, data

    def login(self):
        """A session: the headers to send with it, and its token."""
        status, heads, data = self.ask("POST", "/api/login", {"user": "ann", "password": PASSWORD})
        self.assertEqual(status, 200)
        cookie = heads["Set-Cookie"].split(";")[0]
        self.assertIn("HttpOnly", heads["Set-Cookie"])
        self.assertIn("SameSite=Strict", heads["Set-Cookie"])
        return {"Cookie": cookie, "X-AU-Token": data["csrf"]}

    def test_page_and_headers(self):
        status, heads, body = self.ask("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn(b"autoupgrade", body)
        self.assertIn("default-src 'none'", heads["Content-Security-Policy"])
        self.assertEqual(heads["X-Content-Type-Options"], "nosniff")
        self.assertEqual(heads["Server"].split()[0], "autoupgrade-web")

        for path in ("/app.js", "/app.css", "/icon.svg"):
            self.assertEqual(self.ask("GET", path)[0], 200)

        # The menu of a host: its place in the page, and the script and the
        # style sheet that fill it (the page allows no inline style: the
        # script places the menu through the style of the element)
        self.assertIn(b'<div id="menu" class="menu" role="menu"', body)
        script = self.ask("GET", "/app.js")[2]
        self.assertIn(b'document.addEventListener("contextmenu"', script)
        self.assertIn(b"function offersFor(row)", script)
        # A host with everything under it: on its row, in its menu, by a key
        self.assertIn(b"under.dataset.pickUnder = row.key", script)
        self.assertIn(b'"menu", "under", "m"', script)
        self.assertIn(b'key === "M"', script)
        self.assertNotIn(b'setAttribute("style"', script)
        self.assertIn(b".menu.sheet {", self.ask("GET", "/app.css")[2])
        # The lines of the tree lie over the fold button of a host in a group
        self.assertIn(b".rails {\n    pointer-events: none;", self.ask("GET", "/app.css")[2])

        self.assertEqual(self.ask("GET", "/../web-users")[0], 404)
        self.assertEqual(self.ask("GET", "/autoupgrade-web")[0], 404)

        # The page is told which version of its files it is, and the state
        # says the same one: a page from before an update can tell
        found = re.search(rb'<html lang="en" data-page="([0-9a-f]{16})">', body)
        self.assertIsNotNone(found)
        state = self.ask("GET", "/api/state", None, self.login())[2]
        self.assertEqual(state["page"], found.group(1).decode())
        self.assertEqual(heads["Cache-Control"], "no-store")

    def test_other_host_name_refused(self):
        self.assertEqual(self.ask("GET", "/", headers={"Host": "evil.example"})[0], 421)

    def test_needs_a_session(self):
        for path in ("/api/state", "/api/session", "/api/events", "/api/runs/20261201-100000-1/stream"):
            self.assertEqual(self.ask("GET", path)[0], 401)

        self.assertEqual(self.ask("POST", "/api/action", {"action": "refresh", "hosts": []})[0], 401)

    def test_login_and_state(self):
        self.assertEqual(self.ask("POST", "/api/login", {"user": "ann", "password": "wrong"})[0], 401)
        self.assertEqual(self.ask("POST", "/api/login", {"user": "nobody", "password": PASSWORD})[0], 401)
        session = self.login()
        status, _, state = self.ask("GET", "/api/state", headers=session)
        self.assertEqual(status, 200)
        self.assertEqual(state["meta"]["access"], "gate")
        self.assertEqual([row["key"] for row in state["rows"]], ["group:lab", "web", "guest:web:g1", "guest:web:g2", "db"])
        web = state["rows"][1]
        self.assertEqual(web["dest"], "root@10.0.0.2")
        self.assertEqual(web["opts"], {"port": "2222", "group": "lab"})
        self.assertEqual(web["next"], 1900000000)
        self.assertEqual(web["path"], ["group:lab"])
        self.assertEqual(web["info"]["gate"], "autoupgrade")
        # A key of the terminal is no part of a note here
        self.assertEqual(web["notes"], [{"sev": 1, "text": "reboot due"}, {"sev": 0, "text": "running now"}])
        self.assertIn("run_reboot", state["actions"])
        self.assertIn("reboot_force", state["actions"])

    def test_changing_requests_are_guarded(self):
        session = self.login()
        body = {"action": "refresh", "hosts": []}
        # Not from the page
        self.assertEqual(self.ask("POST", "/api/action", body, dict(session, Origin="http://evil.example"))[0], 403)
        self.assertEqual(self.ask("POST", "/api/action", body, dict(session, **{"Sec-Fetch-Site": "cross-site"}))[0], 403)
        # Without the token of the page
        self.assertEqual(self.ask("POST", "/api/action", body, {"Cookie": session["Cookie"]})[0], 403)
        # Not JSON
        status = self.ask("POST", "/api/action", body, dict(session, **{"Content-Type": "text/plain"}))[0]
        self.assertEqual(status, 415)

    def test_actions(self):
        session = self.login()
        post = lambda body: self.ask("POST", "/api/action", body, session)
        self.assertEqual(post({"action": "shell", "hosts": ["web"]})[0], 400)
        self.assertEqual(post({"action": "refresh", "hosts": ["nothere"]})[0], 400)
        self.assertEqual(post({"action": "refresh", "hosts": ["--all"]})[0], 400)
        self.assertEqual(post({"action": "run", "hosts": []})[0], 400)
        self.assertEqual(post({"action": "reboot", "hosts": ["web", "db"]})[0], 400)
        self.assertEqual(post({"action": "reboot_force", "hosts": ["web", "db"]})[0], 400)
        self.assertEqual((post({"action": "reboot_force", "hosts": ["web"]})[0],
                          post({"action": "reboot_force", "hosts": ["web"]})[2].get("stepup")), (403, True))

        # What changes a host asks for the password again
        status, _, data = post({"action": "run", "hosts": ["web"]})
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = post({"action": "run", "hosts": ["web"], "password": "wrong"})
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = post({"action": "run", "hosts": ["web"], "password": PASSWORD})
        self.assertEqual(status, 200)
        run = data["run"]
        # A guest is started by its name, asked for like a run
        self.assertEqual(post({"action": "guest_start", "hosts": ["/etc/xen/web.cfg"]})[0], 400)
        # For a short while it is not asked again
        self.assertEqual(post({"action": "run_reboot", "hosts": ["web", "db"]})[0], 200)
        self.assertEqual(post({"action": "refresh", "hosts": []})[0], 200)

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            started = handle.read().split("\n")

        self.assertEqual(started[:3], ["--run web", "--run=reboot-if-needed web db", "--refresh"])

        # The run is in the list, and its log is followed to its end
        time.sleep(1.5)
        state = self.ask("GET", "/api/state", headers=session)[2]
        self.assertIn(run, [item["id"] for item in state["runs"]])
        status, heads, (connection, response) = self.ask("GET", f"/api/runs/{run}/stream", headers=session, raw=True)
        self.assertEqual(status, 200)
        self.assertTrue(heads["Content-Type"].startswith("text/event-stream"))
        text = response.read().decode("utf-8")
        connection.close()
        self.assertIn("event: chunk", text)
        self.assertIn("first line", text)
        self.assertIn('event: end\nid: ', text)
        self.assertIn('"rc":"0"', text)
        self.assertEqual(self.ask("GET", "/api/runs/../../etc/stream", headers=session)[0], 404)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            audit = handle.read()

        self.assertIn(f"user=ann from=127.0.0.1 action=run hosts=web run={run}", audit)
        self.assertIn("action=run refused, wrong password", audit)

    def test_host_keys(self):
        session = self.login()
        post = lambda path, body: self.ask("POST", path, body, session)
        status, _, data = post("/api/hostkey", {"host": "web"})
        self.assertEqual(status, 200)
        self.assertEqual((data["state"], data["as"], data["port"]), ("unknown", "10.0.0.2", "22"))
        self.assertEqual(data["keys"][0]["type"], "ssh-ed25519")
        self.assertEqual(post("/api/hostkey", {"host": "nothere"})[0], 400)
        fp = data["keys"][0]["fingerprint"]
        self.assertEqual(post("/api/hostkey/trust", {"host": "web", "fingerprint": "SHA256:short"})[0], 400)
        # Trusting a key wants the password again
        status, _, data = post("/api/hostkey/trust", {"host": "web", "fingerprint": fp})
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = post("/api/hostkey/trust", {"host": "web", "fingerprint": fp, "password": PASSWORD})
        self.assertEqual(status, 200)
        self.assertIn("is trusted here now", data["message"])

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn(f"trust web {fp}", handle.read())

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            self.assertIn(f"hostkey host=web key={fp} trusted", handle.read())

    def test_all_host_keys(self):
        session = self.login()
        post = lambda path, body: self.ask("POST", path, body, session)
        status, _, data = post("/api/hostkeys", {})
        self.assertEqual(status, 200)
        self.assertEqual([(h["host"], h["state"]) for h in data["hosts"]], [("web", "unknown"), ("db", "none")])
        self.assertEqual(data["hosts"][0]["keys"][0]["where"], "scan")
        self.assertIn("shows no host key", data["hosts"][1]["why"])
        fp = data["hosts"][0]["keys"][0]["fingerprint"]
        self.assertEqual(post("/api/hostkeys/trust", {"keys": []})[0], 400)
        self.assertEqual(post("/api/hostkeys/trust", {"keys": [{"host": "nothere", "fingerprint": fp}]})[0], 400)
        self.assertEqual(post("/api/hostkeys/trust", {"keys": [{"host": "web", "fingerprint": "x"}]})[0], 400)
        keys = [{"host": "web", "fingerprint": fp}]
        status, _, data = post("/api/hostkeys/trust", {"keys": keys})
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = post("/api/hostkeys/trust", {"keys": keys, "password": PASSWORD})
        self.assertEqual(status, 200)
        self.assertTrue(data["ok"])

        with open(os.path.join(self.dir, "trusted"), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), f"web {fp}\n")

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            log = handle.read()

        self.assertIn(f"hostkey host=web key={fp} trusted", log)
        self.assertIn("hostkeys asked=1 exit=0", log)

    def test_hosts_file(self):
        session = self.login()
        post = lambda path, body: self.ask("POST", path, body, session)
        status, _, data = post("/api/hosts", {})
        self.assertEqual((status, data["sum"], data["path"], data["text"]), (200, "4242", "/x/hosts.conf", "# mine\nweb root@10.0.0.2\n"))
        self.assertEqual(post("/api/hosts", {"text": "web 10.0.0.2\n"})[0], 400)
        status, _, data = post("/api/hosts", {"text": "web 10.0.0.2\n", "sum": "4242"})
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = post("/api/hosts", {"text": "web 10.0.0.2 colour=red\n", "sum": "4242", "password": PASSWORD})
        self.assertEqual(status, 409)
        self.assertIn("unknown option 'colour=red'", data["error"])
        status, _, data = post("/api/hosts", {"text": "web 10.0.0.2\n", "sum": "4242", "password": PASSWORD})
        self.assertEqual((status, data["saved"]), (200, True))

        with open(os.path.join(self.dir, "hosts-put"), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "web 10.0.0.2\n")

        # The line of one host: the options of the hosts file, no others
        line = lambda body: post("/api/hosts/line", dict(body, password=PASSWORD))
        self.assertEqual(line({"host": "nothere", "dest": "10.0.0.2", "opts": {}})[0], 400)
        self.assertEqual(line({"host": "web", "dest": "10.0.0.2 x=1", "opts": {}})[0], 400)
        self.assertEqual(line({"host": "web", "dest": "10.0.0.2", "opts": {"colour": "red"}})[0], 400)
        self.assertEqual(line({"host": "web", "dest": "10.0.0.2", "opts": {"via": "a b"}})[0], 400)
        status, _, data = line({"host": "web", "dest": "root@10.0.0.2", "opts": {"on": "db", "port": "2200", "alt": ""}})
        self.assertEqual(status, 200)
        self.assertIn("saved the line of web", data["message"])

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            started = handle.read()

        self.assertIn("sum 4242", started)
        self.assertIn("line web root@10.0.0.2 port=2200 on=db", started)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            log = handle.read()

        self.assertIn("hosts file exit=0 saved", log)
        self.assertIn("host line host=web exit=0 line=root@10.0.0.2 port=2200 on=db", log)

    def test_build(self):
        session = self.login()
        post = lambda body: self.ask("POST", "/api/build", body, session)
        status, _, data = post({})
        self.assertEqual((status, data["build"]), (200, None))
        self.assertEqual(post({"text": "hello"})[0], 400)
        # A build is far larger than other bodies: taken from a session only
        text = "-----BEGIN AUTOUPGRADE BUILD-----\nname=autoupgrade-1.2.3-abc.tar sum=1\n" + "QUJD" * 40000 + "\n-----END AUTOUPGRADE BUILD-----\n"
        self.assertEqual(self.ask("POST", "/api/build", {"text": text})[0], 413)
        # No password again: the control center checks the signature
        status, _, data = post({"text": text.replace("QUJD", "damaged", 1)})
        self.assertEqual(status, 409)
        self.assertIn("damaged or cut off", data["error"])
        status, _, data = post({"text": text})
        self.assertEqual(status, 200)
        self.assertIn("took the build", data["message"])
        self.assertEqual(data["build"]["version"], "1.2.3")

        with open(os.path.join(self.dir, "build"), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), text)

        self.assertEqual([(b["version"], b["current"]) for b in data["builds"]], [("1.2.3", True), ("1.2.2", False)])

        # The build itself: its .tar and its signature, as files
        files = {"name": "autoupgrade-1.2.4-new.tar", "tar": base64.b64encode(b"TAR").decode(), "sig": base64.b64encode(b"SIG").decode()}
        self.assertEqual(post(dict(files, name="../evil.tar", password=PASSWORD))[0], 400)
        self.assertEqual(post(dict(files, sig="", password=PASSWORD))[0], 400)
        self.assertEqual(post(dict(files, tar="not base64!", password=PASSWORD))[0], 400)
        status, _, data = post(files)
        self.assertEqual(status, 200)
        self.assertIn("took the build autoupgrade-1.2.4-new.tar", data["message"])

        # One chosen, one removed: by the name of a build only
        change = lambda path, name: self.ask("POST", path, {"name": name, "password": PASSWORD}, session)
        self.assertEqual(change("/api/build/drop", "../../etc/passwd")[0], 400)
        status, _, data = change("/api/build/use", "autoupgrade-1.2.2-old.tar")
        self.assertEqual((status, data["message"]), (200, "done with autoupgrade-1.2.2-old.tar"))
        self.assertEqual(change("/api/build/drop", "autoupgrade-1.2.2-old.tar")[0], 200)

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            started = handle.read()

        self.assertIn("tar autoupgrade-1.2.4-new.tar TAR sig SIG mode 600", started)
        self.assertIn("--build-use autoupgrade-1.2.2-old.tar", started)
        self.assertIn("--build-drop autoupgrade-1.2.2-old.tar", started)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            log = handle.read()

        self.assertIn("build exit=0 took the build", log)
        self.assertIn("build drop name=autoupgrade-1.2.2-old.tar exit=0", log)

    def test_add_hosts(self):
        session = self.login()
        post = lambda body: self.ask("POST", "/api/activate", body, session)
        self.assertEqual(post({"text": "hello"})[0], 400)
        self.assertEqual(post({"text": "au-key v=1 as=10.9.9.9 hostkey=ssh-ed25519:AAAA sum=1"})[0], 403)
        text = "pasted:\nau-host v=1 name=web addr=10.0.0.2 port=22 user=autoupgrade hostkey=ssh-ed25519:AAAA sum=1\n"
        status, _, data = post({"text": text})
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = post({"text": text, "password": PASSWORD})
        self.assertEqual(status, 200)
        self.assertTrue(data["ok"])
        self.assertIn("its line stays", data["output"])

        with open(os.path.join(self.dir, "activated"), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), text)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            self.assertIn("activate hosts=web exit=0", handle.read())

    def test_backup_queue_run(self):
        session = self.login()
        runs = os.path.join(self.dir, "runs")
        queue = os.path.join(self.dir, "backup-queue")
        os.makedirs(runs, exist_ok=True)
        os.makedirs(queue, exist_ok=True)
        base = os.path.join(runs, "20260101-000001-77")

        for end, text in ((".cmd", "deploy.sh --backup-queue-run\n"), (".pid", f"{os.getpid()}\n"), (".log", "\n")):
            with open(base + end, "w", encoding="utf-8") as handle:
                handle.write(text)

        # A host the run is done with: in its results
        os.makedirs(base + ".d", exist_ok=True)

        with open(os.path.join(base + ".d", "hosts"), "w", encoding="utf-8") as handle:
            handle.write("1\tmail\t0\tdone, check ok\n")

        for name, text in (("running", "db\tauto\t1\tdb:medium\t\n"), ("queue", "web\tpreset\t0\t\t\n")):
            with open(os.path.join(queue, name), "w", encoding="utf-8") as handle:
                handle.write(text)

        # The run that takes the queue: the host it backs up now, those
        # that wait; it is not all hosts
        try:
            for _ in range(40):
                found = [run for run in self.ask("GET", "/api/state", None, session)[2].get("runs", []) if run["id"] == "20260101-000001-77"]

                if found:
                    break

                time.sleep(0.25)

            self.assertEqual({key: found[0][key] for key in ("what", "hosts", "queued", "queue", "alive", "done")},
                             {"what": "Back up (the queue)", "hosts": ["db"], "queued": ["web"], "queue": True, "alive": True,
                              "done": ["mail"]})
        finally:
            for end in (".cmd", ".pid", ".log"):
                os.remove(base + end)

            shutil.rmtree(queue)
            shutil.rmtree(base + ".d")

    def test_reboots_that_wait(self):
        session = self.login()
        runs = os.path.join(self.dir, "runs")
        os.makedirs(runs, exist_ok=True)
        base = os.path.join(runs, "20260101-000000-4242")
        soon = int(time.time()) + 100

        for end, text in ((".cmd", "deploy.sh --run=reboot-if-needed web db\n"), (".rc", "0\n"), (".log", "done\n"),
                          (".reboots", f"web {soon}\ndb {soon - 500}\n")):
            with open(base + end, "w", encoding="utf-8") as handle:
                handle.write(text)

        # The one that still waits; the one that is over is left out
        def waiting(want):
            # The state follows the files within a moment
            for _ in range(40):
                found = self.ask("GET", "/api/state", None, session)[2].get("reboots")

                if found == want:
                    break

                time.sleep(0.25)

            return found

        self.assertEqual(waiting([{"host": "web", "at": soon}]), [{"host": "web", "at": soon}])

        # Reboot now: with the password, and then it waits no more
        status, _, data = self.ask("POST", "/api/action", {"action": "reboot_now", "hosts": ["web"]}, session)
        self.assertEqual((status, data.get("stepup")), (403, True))
        status, _, data = self.ask("POST", "/api/action", {"action": "reboot_now", "hosts": ["web"], "password": PASSWORD}, session)
        self.assertEqual(status, 200)

        with open(base + ".reboots", encoding="utf-8") as handle:
            self.assertEqual(handle.read(), f"db {soon - 500}\n")

        self.assertEqual(waiting([]), [])

    def test_hosts_that_reboot(self):
        session = self.login()
        told = int(time.time())

        # state NAME WANT - that part of the state, once it is WANT
        def state(name, want):
            found = None

            for _ in range(60):
                found = self.ask("GET", "/api/state", None, session)[2].get(name)

                if found == want:
                    break

                time.sleep(0.25)

            return found

        self.assertEqual(state("rebooting", []), [])

        # deploy.sh noted that a host reboots now: the page is told, and
        # the daemon has deploy.sh ask until the host is back
        with open(os.path.join(self.dir, "rebooting"), "w", encoding="utf-8") as handle:
            handle.write(f"web\t{told}\t1795000000\n")

        self.assertEqual(state("rebooting", [{"host": "web", "at": told, "start": False}]), [{"host": "web", "at": told, "start": False}])
        self.assertEqual(state("rebooting", []), [])

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("reboots-check\n", handle.read())

    def test_a_run_that_ends(self):
        # A backup changes no file that is watched: the end of its run has
        # the overview asked again at the next look, not half a minute on
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        fleet = web.Fleet("/nonexistent")
        asked = []
        # What the runs are at each look: one goes on, is done with a
        # host, goes on, and ends; an older one is over all the time
        states = [(True, 0), (True, 0), (True, 1), (True, 1), (False, 0), (False, 0), (False, 0)]
        looks = []

        def export():
            asked.append(len(looks))
            return {"meta": {}, "rows": [], "rebooting": [], "error": ""}

        def runs(_where):
            alive, done = states[len(looks) - 1]
            return [{"id": "b", "alive": alive, "done": ["h"] * done}, {"id": "a", "alive": False}]

        fleet.export = export
        fleet.runs = runs
        fleet.reboots_ask = lambda rebooting, now: None
        fleet.refresh_by_itself = lambda data, now: None
        fleet.auto_backup = lambda meta, now: None
        fleet.meters.tend = lambda now, meta: None

        for _ in states:
            looks.append(1)
            fleet.poll()

        self.assertEqual(asked, [1, 4, 6])

    def test_change_during_a_look(self):
        # A file of deploy.sh that changes while a look at them goes on:
        # the next look asks anew (it was taken for seen, and showed half
        # a minute late)
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        name = os.path.join(self.dir, "look-status")

        with open(name, "w", encoding="utf-8") as handle:
            handle.write("one\n")

        fleet = web.Fleet("/nonexistent")
        asked = []

        def export():
            asked.append(1)
            return {"meta": {"status_file": name}, "rows": [], "rebooting": [], "error": ""}

        def runs(_where):
            # In the middle of the second look the file changes
            if len(looks) == 2:
                os.utime(name, ns=(2 * 10 ** 9, 2 * 10 ** 9))

            return []

        looks = []
        fleet.export = export
        fleet.runs = runs
        fleet.reboots_ask = lambda rebooting, now: None
        fleet.refresh_by_itself = lambda data, now: None
        fleet.auto_backup = lambda meta, now: None
        fleet.meters.tend = lambda now, meta: None

        # The first look asks. The second has nothing new when it begins,
        # and the file changes while it goes on: the third asks anew.
        # Then nothing changes any more
        for _ in range(5):
            looks.append(1)
            fleet.poll()

        self.assertEqual(len(asked), 2)

    def test_refresh_by_itself(self):
        # The rule alone, with a fleet that only notes what it would start
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        fleet = web.Fleet.__new__(web.Fleet)
        started = []
        fleet.start = lambda action, hosts: started.append((action, hosts))
        fleet.opened = False
        now = 1796300000

        def data(runs=(), every="60", on_open="45"):
            return {
                "meta": {"refresh_every": every, "refresh_on_open": on_open, "status_file": "/nonexistent"},
                "rows": [{"kind": "host", "key": "web"}, {"kind": "host", "key": "db"}, {"kind": "group", "key": "g"}],
                "runs": list(runs),
            }

        # Asked 50 minutes ago: nothing by itself, but a page that opens does it
        fleet.asked_all = now - 50 * 60
        fleet.refresh_by_itself(data(), now)
        self.assertEqual(started, [])
        fleet.opened = True
        fleet.refresh_by_itself(data(), now)
        self.assertEqual(started, [("refresh", [])])
        self.assertEqual(fleet.asked_all, now)
        self.assertFalse(fleet.opened)

        # An hour later it is due by itself; not while a run goes on
        del started[:]
        fleet.refresh_by_itself(data(runs=[{"alive": True, "what": "Deploy", "hosts": ["web"], "started": now}]), now + 3600)
        self.assertEqual(started, [])
        fleet.refresh_by_itself(data(), now + 3600)
        self.assertEqual(started, [("refresh", [])])

        # A refresh of all hosts that somebody started counts, one of a single host does not
        del started[:]
        fleet.asked_all = now
        later = now + 3000
        fleet.refresh_by_itself(data(runs=[{"alive": False, "what": "Refresh", "hosts": ["web"], "started": later}]), now + 3700)
        self.assertEqual(started, [("refresh", [])])
        del started[:]
        fleet.asked_all = now
        fleet.refresh_by_itself(data(runs=[{"alive": False, "what": "Refresh", "hosts": [], "started": later}]), now + 3700)
        self.assertEqual(started, [])
        self.assertEqual(fleet.asked_all, later)

        # Turned off
        fleet.asked_all = 0
        fleet.opened = True
        fleet.refresh_by_itself(data(every="0", on_open="0"), now)
        self.assertEqual(started, [])

    def test_runs_in_words(self):
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        self.assertEqual(web.describe_run("tools/deploy.sh --refresh"), {"what": "Refresh", "doing": "refreshing", "hosts": []})
        self.assertEqual(web.describe_run("deploy.sh web db"), {"what": "Deploy", "doing": "deploying", "hosts": ["web", "db"]})
        self.assertEqual(web.describe_run("deploy.sh --run=reboot-if-needed web")["what"], "Run, reboot if needed")
        self.assertEqual(web.describe_run("deploy.sh --odd web"), {"what": "", "doing": "working", "hosts": ["web"]})
        self.assertEqual(web.describe_run("deploy.sh --set SNAPSHOT=release web db"),
                         {"what": "Snapshot before a release upgrade: on", "doing": "changing a setting", "hosts": ["web", "db"]})
        self.assertEqual(web.describe_run("deploy.sh --run=release-upgrade,reboot-if-needed web")["what"], "Release upgrade, reboot if needed")
        self.assertEqual(web.describe_run("deploy.sh --run=release-upgrade web")["what"], "Release upgrade")
        self.assertEqual(web.describe_run("deploy.sh --set WG_WATCH=yes web"),
                         {"what": "WireGuard watchdog: on", "doing": "changing a setting", "hosts": ["web"]})
        # What the export says of snapshots: the column and the details
        data = web.parse_export(
            "fields\tkey\tkind\tsnap\tssev\n"
            "row\tweb\thost\ton\t-1\n"
            "row\tdb\thost\toff\t0\n"
            "snapline\tweb\tTaken\tbefore a release upgrade, on the host that holds its disks\n"
            "snapline\tweb\tLatest\t2026-12-02 18:13 UTC  root/vm/web@autoupgrade-20261202-181312 on zfshost\n"
        )
        rows = {row["key"]: row for row in data["rows"]}
        self.assertEqual((rows["web"]["snap"], rows["web"]["ssev"], rows["db"]["snap"]), ("on", -1, "off"))
        self.assertEqual(rows["web"]["snaps"][1], ["Latest", "2026-12-02 18:13 UTC  root/vm/web@autoupgrade-20261202-181312 on zfshost"])
        self.assertEqual(rows["db"]["snaps"], [])
        # Where the backups of each host are kept
        self.assertEqual(web.parse_export("bkdir\tweb\tweb-xen1\nbkdir\tdb\tdb\n")["bkdirs"], {"web": "web-xen1", "db": "db"})
        path = os.path.join(self.dir, "some.log")

        with open(path, "w", encoding="utf-8") as handle:
            handle.write("==> web\n\x1b[31mdeploy.sh: no signed build here\x1b[0m\n\n")

        self.assertEqual(web.last_line(path), "deploy.sh: no signed build here")

    def test_events(self):
        session = self.login()
        _, heads, (connection, response) = self.ask("GET", "/api/events", headers=session, raw=True)
        self.assertTrue(heads["Content-Type"].startswith("text/event-stream"))
        self.assertEqual(response.fp.readline(), b"event: state\n")
        data = json.loads(response.fp.readline()[len(b"data: "):])
        self.assertEqual(len(data["rows"]), 5)
        connection.close()

    def test_sample_lines(self):
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        sample = web.parse_sample("ts=1796300000 up=12 load1=0.50 cpu=3.5 mem=40.0 disk:/=61.3 rx:eth0=5 wg:wg0=17")
        self.assertEqual(sample["cpu"], 3.5)
        self.assertEqual(sample["disk"], {"/": 61.3})
        self.assertEqual(web.parse_sample("ts=1 disk:/media/usb=99 dro:/media/usb=1")["dro"], {"/media/usb": 1.0})
        self.assertEqual(sample["rx"], {"eth0": 5.0})
        self.assertEqual(sample["wg"], {"wg0": 17.0})
        sample = web.parse_sample("ts=5 wgup:wg0=1 wgs:wg0=2 wgp:wg0=3 wgf:wg0=0")
        self.assertEqual((sample["wgup"], sample["wgs"], sample["wgp"], sample["wgf"]), ({"wg0": 1.0}, {"wg0": 2.0}, {"wg0": 3.0}, {"wg0": 0.0}))
        # Only known keys with a number, and never without the time
        sample = web.parse_sample("ts=5 evil=1 cpu=<script> disk:<b>=3 mem=1e9 swap=-1 load1=nan up=1.")
        self.assertEqual(sample, {"ts": 5.0})
        self.assertIsNone(web.parse_sample("cpu=3.5 mem=1"))
        self.assertIsNone(web.parse_sample("deploy.sh: web: no answer"))
        self.assertIsNone(web.parse_sample("ts=x cpu=1"))
        # No more disks, interfaces or tunnels than a host can have
        many = web.parse_sample("ts=5 " + " ".join(f"disk:/d{n}=1" for n in range(100)))
        self.assertEqual(len(many["disk"]), 32)
        # The guests of a Xen dom0 and the devices a host serves them
        sample = web.parse_sample("ts=5 xcpus=16 xtot=65415 xfree=2210 xid:ha=5 xst:ha=2 xvc:ha=2 xmem:ha=2048 xcpu:ha=150.0 vrx:5=4000 vtx:5=200 vrd:5=25600 vwr:5=0 xid:<b>=1")
        self.assertEqual((sample["xcpus"], sample["xtot"], sample["xfree"]), (16.0, 65415.0, 2210.0))
        self.assertEqual((sample["xid"], sample["xst"], sample["xvc"], sample["xmem"], sample["xcpu"]), ({"ha": 5.0}, {"ha": 2.0}, {"ha": 2.0}, {"ha": 2048.0}, {"ha": 150.0}))
        self.assertEqual((sample["vrx"], sample["vtx"], sample["vrd"], sample["vwr"]), ({"5": 4000.0}, {"5": 200.0}, {"5": 25600.0}, {"5": 0.0}))
        many = web.parse_sample("ts=5 " + " ".join(f"xid:g{n}={n}" for n in range(300)))
        self.assertEqual(len(many["xid"]), 128)

        # Who is measured: the panel's host first and at the fast step,
        # no more hosts than WATCH_MAX, a page that went away not at all
        watch = web.Watch(None)
        meta = {"watch_step": "1", "watch_step_rows": "5", "watch_max": "2"}
        watch.want("tab00001", "", ["a", "b", "c"])
        watch.want("tab00002", "c", [])
        self.assertEqual(watch.wanted(time.time(), meta), {"c": 1, "a": 5, "b": 5})
        # The hosts of a dashboard are all measured, WATCH_MAX is for the rows
        watch.want("tab00004", "", ["x"], ["d1", "d2", "d3", "d4"])
        self.assertEqual(watch.wanted(time.time(), meta), {"c": 1, "d1": 5, "d2": 5, "d3": 5, "d4": 5, "a": 5, "b": 5})
        # The hosts measured along with a panel, and not without one
        watch.want("tab00005", "dom0", [], [], ["zfs", "net"])
        watch.want("tab00006", "", [], [], ["stray"])
        self.assertEqual(watch.wanted(time.time(), meta), {"c": 1, "dom0": 1, "d1": 5, "d2": 5, "d3": 5, "d4": 5, "zfs": 5, "net": 5, "a": 5, "b": 5})
        self.assertEqual(watch.wanted(time.time() + 60, meta), {})
        self.assertEqual(watch.subs, {})

        # What is kept of a host: all of the last five minutes, one in ten
        # seconds of the hour before, and a second page gets just that
        class Stream:
            stdout = io.StringIO("".join(f"ts={n} cpu={n % 100}\n" for n in range(1, 2001)))

            def wait(self):
                return 0

        ticks = iter(range(1000, 100000, 2))
        watch.clock = lambda: next(ticks)
        entry = {"samples": collections.deque(), "old": collections.deque(), "last": 0}
        watch.hosts["c"] = entry
        watch.read("c", entry, Stream())
        self.assertEqual(entry["samples"][-1]["at"], 1000 + 2 * 1999)
        self.assertEqual(len(entry["samples"]), 151)
        self.assertEqual(len(entry["old"]), 330)
        self.assertGreaterEqual(entry["old"][0]["at"], entry["samples"][-1]["at"] - 3600)
        watch.want("tab00003", "c", [])
        first = watch.news("tab00003", {}, 0)["c"]
        self.assertEqual(len(first), 481)
        self.assertEqual(watch.news("tab00003", {"c": first[-1]["seq"]}, 0), {})
        self.assertEqual(len(watch.news("tab00003", {"c": first[-3]["seq"]}, 0)["c"]), 2)

    def test_live_measurements(self):
        session = self.login()
        tab = "tab0000000000001"
        # Not without a session, not without the token, not for any host
        self.assertEqual(self.ask("POST", "/api/watch", {"tab": tab, "panel": "web"})[0], 401)
        self.assertEqual(self.ask("POST", "/api/watch", {"tab": tab, "panel": "web"}, {"Cookie": session["Cookie"]})[0], 403)
        self.assertEqual(self.ask("POST", "/api/watch", {"tab": "x", "panel": "web"}, session)[0], 400)
        self.assertEqual(self.ask("GET", "/api/metrics?tab=" + tab)[0], 401)
        self.assertEqual(self.ask("GET", "/api/metrics?tab=..", headers=session)[0], 400)
        status, _, data = self.ask("POST", "/api/watch", {"tab": tab, "panel": "web", "rows": ["db", "nohost", 7]}, session)
        self.assertEqual((status, data["max"]), (200, 2))
        self.assertEqual(self.ask("POST", "/api/watch", {"tab": tab, "panel": "web", "with": "db"}, session)[0], 400)

        _, heads, (connection, response) = self.ask("GET", "/api/metrics?tab=" + tab, headers=session, raw=True)
        self.assertTrue(heads["Content-Type"].startswith("text/event-stream"))
        seen = []
        ends = time.time() + 8

        while time.time() < ends and len(seen) < 3:
            line = response.fp.readline()

            if line.startswith(b"data: "):
                seen.append(json.loads(line[len(b"data: "):]))

        connection.close()
        self.assertEqual(len(seen), 3)
        self.assertEqual({one["host"] for one in seen}, {"web"})
        samples = [sample for one in seen for sample in one["samples"]]
        self.assertEqual(samples[0]["disk"], {"/": 61.3, "/var": 12.0})
        self.assertEqual(samples[0]["wg"], {"wg0": 17.0})
        known = {"ts", "up", "load1", "cpu", "mem", "swap", "disk", "rx", "tx", "wg", "seq", "at"}
        self.assertTrue(all(set(sample) <= known and sample["at"] > 1000 for sample in samples))
        # A host that says more than two lines a second is not listened
        # to that often: the line right after a line is left out
        self.assertNotIn(1.0, [sample["ts"] for sample in samples])
        # In order, none twice
        numbers = [sample["seq"] for sample in samples]
        self.assertEqual(numbers, sorted(set(numbers)))

        # The streams are opened within a second or two of the wish
        started = ""

        for _ in range(40):
            with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
                started = handle.read()

            if "watch web 1\n" in started and "watch db 3\n" in started:
                break

            time.sleep(0.1)

        # The panel's host at the fast step, a row at the slow one, and a
        # name that is no host not at all
        self.assertIn("watch web 1\n", started)
        self.assertIn("watch db 3\n", started)
        self.assertNotIn("nohost", started)

        # A second page gets what is kept, at once
        other = "tab0000000000002"
        self.ask("POST", "/api/watch", {"tab": other, "panel": "web"}, session)
        _, _, (connection, response) = self.ask("GET", "/api/metrics?tab=" + other, headers=session, raw=True)
        self.assertEqual(response.fp.readline(), b"event: metrics\n")
        first = json.loads(response.fp.readline()[len(b"data: "):])
        self.assertGreaterEqual(len(first["samples"]), 3)
        connection.close()

    def test_backups(self):
        """What is kept of a host: listed, looked into, downloaded after
        the password was given once in the session."""
        store = os.path.join(self.dir, "backups", "web", "self", "state")
        medium = os.path.join(store, "medium", "20261203-101500")
        volume = os.path.join(store, "volumes", "vg0__lv_images")
        os.makedirs(os.path.join(medium, "meta"))
        os.makedirs(volume)
        inner = os.path.join(self.dir, "inner")
        os.makedirs(os.path.join(inner, "etc"))

        with open(os.path.join(inner, "etc", "hostname"), "w", encoding="utf-8") as handle:
            handle.write("web\n")

        with tarfile.open(os.path.join(store, "20261202-080000.tar.gz"), "w:gz") as tar:
            tar.add(os.path.join(inner, "etc"), arcname="etc")

        with tarfile.open(os.path.join(medium, "medium.tar"), "w") as tar:
            tar.add(os.path.join(inner, "etc", "hostname"), arcname="./boot/vmlinuz-lts")

        for name, text in (("README.txt", "read me"), ("restore-usb.sh", "#!/bin/sh\n"), ("meta/info", "part=sdb1\nfstype=vfat\ndisk=sdb\n")):
            with open(os.path.join(medium, name), "w", encoding="utf-8") as handle:
                handle.write(text)

        with open(os.path.join(volume, "20261203-111500.ext4.ptcl.gz"), "wb") as handle:
            handle.write(b"image bytes")

        with open(os.path.join(volume, "state"), "w", encoding="utf-8") as handle:
            handle.write("at=1796300000\nerror=\n")

        with open(os.path.join(store, "volumes", "list"), "w", encoding="utf-8") as handle:
            handle.write("vg0/lv_images\t21474836480\text4\tpartclone.extfs\nvg0/lv_swap\t1073741824\tswap\t-\n")

        with open(os.path.join(store, "medium", "state"), "w", encoding="utf-8") as handle:
            handle.write("miss=the LVM volumes vg0/lv_swap (swap)\n")

        # What is no backup is not listed: a link out of the store, a name
        # that is none of ours
        os.symlink("/etc/passwd", os.path.join(store, "20261201-000000.tar.gz"))

        with open(os.path.join(store, "preset"), "w", encoding="utf-8") as handle:
            handle.write("days medium 0\n")

        session = self.login()
        self.assertEqual(self.ask("POST", "/api/backups", {"host": "web"})[0], 401)
        self.assertEqual(self.ask("POST", "/api/backups", {"host": "../x"}, session)[0], 400)
        status, _, data = self.ask("POST", "/api/backups", {"host": "web"}, session)
        self.assertEqual((status, data["unlocked"]), (200, False))
        self.assertEqual([one["id"] for one in data["settings"]], ["20261202-080000.tar.gz"])
        self.assertEqual((data["media"][0]["id"], data["media"][0]["what"]), ("medium/20261203-101500", "sdb1 (vfat) on sdb"))
        self.assertEqual([one["name"] for one in data["media"][0]["files"]], ["README.txt", "medium.tar", "restore-usb.sh", "meta/info"])
        self.assertEqual(data["miss"], "the LVM volumes vg0/lv_swap (swap)")
        self.assertEqual([(one["vol"], one["taken"], len(one["images"])) for one in data["volumes"]], [("vg0/lv_images", True, 1), ("vg0/lv_swap", False, 0)])
        self.assertEqual(data["volumes"][0]["images"][0]["id"], "volumes/vg0__lv_images/20261203-111500.ext4.ptcl.gz")
        self.assertNotIn("ids", data)
        # The names in a backup, nothing of its contents
        status, _, names = self.ask("POST", "/api/backups/names", {"host": "web", "id": "20261202-080000.tar.gz"}, session)
        self.assertEqual((status, names["names"]), (200, ["etc/", "etc/hostname"]))
        status, _, names = self.ask("POST", "/api/backups/names", {"host": "web", "id": "medium/20261203-101500"}, session)
        self.assertEqual(names["names"], ["./boot/vmlinuz-lts"])
        self.assertEqual(self.ask("POST", "/api/backups/names", {"host": "web", "id": "../../etc/passwd"}, session)[0], 404)
        self.assertEqual(self.ask("POST", "/api/backups/names", {"host": "web", "id": "volumes/vg0__lv_images/20261203-111500.ext4.ptcl.gz"}, session)[0], 409)
        # No download before the password was given again
        get = "/api/backups/get?host=web&id="
        status, _, data = self.ask("GET", get + "20261202-080000.tar.gz", headers=session)
        self.assertEqual((status, data.get("unlock")), (403, True))
        self.assertEqual(self.ask("GET", get + "20261202-080000.tar.gz")[0], 401)
        self.assertEqual(self.ask("POST", "/api/backups/unlock", {}, session)[0], 403)
        self.assertEqual(self.ask("POST", "/api/backups/unlock", {"password": "wrong"}, session)[0], 403)
        status, _, data = self.ask("POST", "/api/backups/unlock", {"password": PASSWORD}, session)
        self.assertEqual((status, data), (200, {"unlocked": True}))
        # Once in the session: another one asks for nothing more
        self.assertEqual(self.ask("POST", "/api/backups/unlock", {}, session)[0], 200)
        status, heads, body = self.ask("GET", get + "20261202-080000.tar.gz", headers=session)
        self.assertEqual((status, heads["Content-Disposition"]), (200, 'attachment; filename="web-20261202-080000.tar.gz"'))
        self.assertEqual(heads["Cache-Control"], "no-store")

        with open(os.path.join(store, "20261202-080000.tar.gz"), "rb") as handle:
            self.assertEqual(body, handle.read())

        self.assertEqual(self.ask("GET", get + "volumes/vg0__lv_images/20261203-111500.ext4.ptcl.gz", headers=session)[2], b"image bytes")
        self.assertEqual(self.ask("GET", get + "medium/20261203-101500/README.txt", headers=session)[2], b"read me")
        # A boot medium as a whole: its directory as one tar
        status, heads, body = self.ask("GET", get + "medium/20261203-101500", headers=session)
        self.assertEqual((status, heads["Content-Disposition"]), (200, 'attachment; filename="web-medium-20261203-101500.tar"'))

        with tarfile.open(fileobj=io.BytesIO(body)) as tar:
            self.assertEqual(sorted(name for name in tar.getnames() if not name.endswith("meta")),
                             ["web-medium-20261203-101500", "web-medium-20261203-101500/README.txt", "web-medium-20261203-101500/medium.tar",
                              "web-medium-20261203-101500/meta/info", "web-medium-20261203-101500/restore-usb.sh"])

        # Only what is listed: no path, no link, no other file of the store
        for bad in ("../web/20261202-080000.tar.gz", "/etc/passwd", "20261201-000000.tar.gz", "preset", "state", "medium", "volumes/list",
                    "medium/20261203-101500/../../state", "medium/20261203-101500/meta"):
            self.assertEqual(self.ask("GET", get + urllib.parse.quote(bad, safe=""), headers=session)[0], 404, bad)

        # The runs, each a whole backup: what its MANIFEST says of each
        # part, the run as a tar, a part of it
        run = os.path.join(os.path.dirname(store), "20261204-030000")
        os.makedirs(os.path.join(run, "medium"))
        os.makedirs(os.path.join(run, "extra"))
        os.link(os.path.join(store, "20261202-080000.tar.gz"), os.path.join(run, "system.tar.gz"))

        with open(os.path.join(run, "medium", "README.txt"), "w", encoding="utf-8") as handle:
            handle.write("read me")

        os.symlink("/etc/passwd", os.path.join(run, "extra", "x.tar.gz"))

        with open(os.path.join(run, "MANIFEST"), "w", encoding="utf-8") as handle:
            handle.write("# web, run 20261204-030000\nPART\tDONE\tTAKEN\tSIZE\tSHA256\tNOTE\n"
                         "system.tar.gz\tunchanged\t20261202-080000\t1K\t" + "a" * 64 + "\t\n"
                         "medium/\tnew\t20261204-030000\t3.2G\t-\tsdb1\n"
                         "extra/x.tar.gz\tnew\t20261204-030000\t1K\t-\t\n"
                         "volumes/vg0__lv_x\tcannot\t-\t-\t-\tswap\n"
                         "../../etc/passwd\tnew\t-\t-\t-\t\n"
                         "# 2026-12-05 03:00 UTC: looked again, nothing new\n")

        os.symlink(os.path.join(os.path.dirname(store), "20261204-030000"), os.path.join(os.path.dirname(store), "20261205-000000"))
        data = self.ask("POST", "/api/backups", {"host": "web"}, session)[2]
        self.assertEqual([one["run"] for one in data["runs"]], ["20261204-030000"])
        parts = data["runs"][0]["parts"]
        self.assertEqual([(one["part"], one["done"], one["taken"], one.get("id")) for one in parts], [
            ("system.tar.gz", "unchanged", "20261202-080000", "run/20261204-030000/system.tar.gz"),
            ("medium/", "new", "20261204-030000", "run/20261204-030000/medium"),
            ("extra/x.tar.gz", "new", "20261204-030000", None), ("volumes/vg0__lv_x", "cannot", "", None), ("../../etc/passwd", "new", "", None)])
        self.assertEqual(data["runs"][0]["notes"], ["2026-12-05 03:00 UTC: looked again, nothing new"])
        self.assertEqual(data["keep"], "3")
        status, _, body = self.ask("GET", get + "run/20261204-030000/system.tar.gz", headers=session)

        with open(os.path.join(store, "20261202-080000.tar.gz"), "rb") as handle:
            self.assertEqual((status, body), (200, handle.read()))

        status, _, names = self.ask("POST", "/api/backups/names", {"host": "web", "id": "run/20261204-030000/system.tar.gz"}, session)
        self.assertEqual(names["names"], ["etc/", "etc/hostname"])
        status, heads, body = self.ask("GET", get + "run/20261204-030000", headers=session)
        self.assertEqual((status, heads["Content-Disposition"]), (200, 'attachment; filename="web-run-20261204-030000.tar"'))

        with tarfile.open(fileobj=io.BytesIO(body)) as tar:
            self.assertIn("web-run-20261204-030000/system.tar.gz", tar.getnames())
            self.assertNotIn("web-run-20261204-030000/extra/x.tar.gz", tar.getnames())

        for bad in ("run/20261204-030000/extra/x.tar.gz", "run/20261205-000000", "run/20261204-030000/MANIFEST/../../../x"):
            self.assertEqual(self.ask("GET", get + urllib.parse.quote(bad, safe=""), headers=session)[0], 404, bad)

        self.assertEqual(self.ask("GET", "/api/backups/get?host=nohost&id=x", headers=session)[0], 400)
        # Another session has to give the password itself
        other = self.login()
        self.assertEqual(self.ask("GET", get + "20261202-080000.tar.gz", headers=other)[0], 403)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            audit = handle.read()

        self.assertIn("backup downloads unlocked for this session", audit)
        self.assertIn("backup download web medium/20261203-101500", audit)

    def test_backup_extra(self):
        """The paths a host names in BACKUP_EXTRA: rows of the dialog with
        their days (every backup by default), their backups listed and
        downloaded as the others."""
        store = os.path.join(self.dir, "backups", "web", "self", "state")
        folder = os.path.join(store, "extra", "srv__www")
        os.makedirs(folder)
        now = int(time.time())
        inner = os.path.join(self.dir, "inner-extra")
        os.makedirs(os.path.join(inner, "www"))

        with open(os.path.join(inner, "www", "index.html"), "w", encoding="utf-8") as handle:
            handle.write("page\n")

        with tarfile.open(os.path.join(folder, "20261204-080000.tar.gz"), "w:gz") as tar:
            tar.add(os.path.join(inner, "www"), arcname="srv/www")

        for name, text in (("extra/list", "/srv/www\t2048\n/nothere\t-\n/bad path\t1\n../x\t1\n"),
                           ("extra/srv__www/state", f"checked={now - 100}\nerror=\n")):
            with open(os.path.join(store, name), "w", encoding="utf-8") as handle:
                handle.write(text)

        try:
            session = self.login()
            status, _, data = self.ask("POST", "/api/backups", {"host": "web"}, session)
            self.assertEqual(status, 200)
            self.assertEqual([(one["path"], one["there"], one["bytes"], [f["id"] for f in one["files"]]) for one in data["extra"]], [
                ("/srv/www", True, 2048 * 1024, ["extra/srv__www/20261204-080000.tar.gz"]), ("/nothere", False, 0, [])])
            status, _, names = self.ask("POST", "/api/backups/names", {"host": "web", "id": "extra/srv__www/20261204-080000.tar.gz"}, session)
            self.assertEqual((status, names["names"]), (200, ["srv/www/", "srv/www/index.html"]))
            status, _, data = self.ask("POST", "/api/backup/look", {"hosts": ["web"]}, session)
            rows = [(row["item"], row["on"], row["days"], row["how"], row["why"], row["at"]) for row in data["rows"]]
            self.assertEqual(rows, [("system", True, 0, "tar", "", 0), ("/srv/www", True, 0, "tar", "", now - 100),
                                    ("/nothere", False, 0, "tar", "not there on the host", 0)])
            parts = [{"host": "web", "item": "/srv/www", "on": True, "days": 0}, {"host": "web", "item": "/nothere", "on": False, "days": 0},
                     {"host": "web", "item": "system", "on": True, "days": 0}]
            status, _, data = self.ask("POST", "/api/backup/take", {"hosts": ["web"], "parts": parts}, session)
            self.assertEqual((status, data["taken"]), (200, ["web:/srv/www"]))
            parts[1]["on"] = True
            self.assertEqual(self.ask("POST", "/api/backup/take", {"hosts": ["web"], "parts": parts}, session)[0], 400)
        finally:
            shutil.rmtree(os.path.join(store, "extra"))

    def test_backup_dialog(self):
        """What a backup takes: the look, the rows with ticks and days, the
        parts that are due, the preset when it is to be remembered."""
        store = os.path.join(self.dir, "backups", "db", "self", "state")
        os.makedirs(os.path.join(store, "medium"))
        os.makedirs(os.path.join(store, "volumes", "vg0__lv_images"))
        now = int(time.time())

        for name, text in (
                ("medium/look", "desc=sdb1 (vfat) on sdb\nkb=1000\nmiss=the volume group(s) on other disks: vgdata\n"),
                ("medium/state", f"changed={now - 100}\n"),
                ("volumes/list", "vg0/lv_images\t2147483648\text4\tpartclone.extfs\nvg0/lv_new\t1073741824\text4\tpartclone.extfs\n"
                                 "vg0/lv_swap\t1\tswap\t-\nvg0/lv_x\t5\txfs\t!partclone.xfs\n"),
                ("volumes/vg0__lv_images/state", f"at={now - 3 * 86400}\n")):
            with open(os.path.join(store, name), "w", encoding="utf-8") as handle:
                handle.write(text)

        session = self.login()
        self.assertEqual(self.ask("POST", "/api/backup/look", {"hosts": ["db"]})[0], 401)
        self.assertEqual(self.ask("POST", "/api/backup/look", {"hosts": ["nohost"]}, session)[0], 400)
        self.assertEqual(self.ask("POST", "/api/backup/look", {"hosts": []}, session)[0], 400)
        status, _, data = self.ask("POST", "/api/backup/look", {"hosts": ["db"]}, session)
        self.assertEqual(status, 200)
        self.assertEqual([(row["host"], row["item"], row["on"], row["days"], row["how"], row["why"]) for row in data["rows"]], [
            ("db", "system", True, 0, "tar", ""), ("db", "medium", True, 0, "tar", ""), ("db", "vg0/lv_images", True, 7, "ext4", ""), ("db", "vg0/lv_new", True, 7, "ext4", ""),
            ("db", "vg0/lv_swap", False, 7, "swap", "swap"),
            ("db", "vg0/lv_x", False, 7, "xfs", "no partclone on the host (apk add partclone)")])
        self.assertEqual(data["miss"], [{"host": "db", "miss": "the volume group(s) on other disks: vgdata"}])
        self.assertEqual((data["rows"][1]["bytes"], data["rows"][2]["at"], data["rows"][3]["at"]), (1024000, now - 3 * 86400, 0))

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("--backup-look db", handle.read())

        # Taken: what is ticked and old enough. The volume of three days
        # ago is skipped with its seven days
        parts = [{"host": "db", "item": "medium", "on": True, "days": 0}, {"host": "db", "item": "vg0/lv_images", "on": True, "days": 7},
                 {"host": "db", "item": "vg0/lv_new", "on": True, "days": 7}, {"host": "db", "item": "vg0/lv_swap", "on": False, "days": 7},
                 {"host": "db", "item": "vg0/lv_x", "on": False, "days": 7}, {"host": "db", "item": "system", "on": True, "days": 0}]
        status, _, data = self.ask("POST", "/api/backup/take", {"hosts": ["db"], "parts": parts}, session)
        self.assertEqual((status, data["taken"]), (200, ["db:medium", "db:vg0/lv_new"]))
        self.assertFalse(os.path.exists(os.path.join(store, "preset")))

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("--backup --only=db:medium,db:vg0/lv_new --keep=db:3 db", handle.read())

        # Its days set to one for this backup: taken now. Remembered: the
        # preset of the host, an unticked part as never
        parts[1]["days"] = 1
        parts[2]["on"] = False
        parts[5]["keep"] = 5
        status, _, data = self.ask("POST", "/api/backup/take", {"hosts": ["db"], "parts": parts, "remember": True}, session)
        self.assertEqual((status, data["taken"]), (200, ["db:medium", "db:vg0/lv_images"]))

        with open(os.path.join(store, "preset"), encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "days medium 0\ndays vg0/lv_images 1\ndays vg0/lv_new never\ndays system 0\nkeep 5\n")

        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(store, "preset")).st_mode), 0o600)
        rows = self.ask("POST", "/api/backup/look", {"hosts": ["db"]}, session)[2]["rows"]
        self.assertEqual(rows[0]["keep"], 5)
        self.assertEqual([(row["item"], row["on"], row["days"]) for row in rows],
                         [("system", True, 0), ("medium", True, 0), ("vg0/lv_images", True, 1), ("vg0/lv_new", False, 7), ("vg0/lv_swap", False, 7),
                          ("vg0/lv_x", False, 7)])
        # Nothing ticked: not even the system
        none = [dict(part, on=False) for part in parts]
        self.assertEqual(self.ask("POST", "/api/backup/take", {"hosts": ["db"], "parts": none}, session)[2]["taken"], ["db:-system"])

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("--backup --only=db:-system --keep=db:5 db\n", handle.read())

        # Only parts the look found, each once, with days that are days
        bad = lambda body: self.ask("POST", "/api/backup/take", body, session)[0]
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:2]}), 409)
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:2] + [dict(parts[2], item="vg0/lv_none")] + parts[3:]}), 400)
        self.assertEqual(bad({"hosts": ["db"], "parts": [parts[0], parts[0]] + parts[2:]}), 400)
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:2] + [dict(parts[2], days=5000)] + parts[3:]}), 400)
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:2] + [dict(parts[2], days="7")] + parts[3:]}), 400)
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:2] + [dict(parts[2], host="web")] + parts[3:]}), 400)
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:5] + [dict(parts[5], keep=0)]}), 400)
        self.assertEqual(bad({"hosts": ["db"], "parts": parts[:5] + [dict(parts[5], keep="3")]}), 400)
        # A volume that cannot be taken cannot be ticked
        status, _, data = self.ask("POST", "/api/backup/take", {"hosts": ["db"], "parts": parts[:3] + [dict(parts[3], on=True)] + parts[4:]}, session)
        self.assertEqual((status, data["error"]), (400, "vg0/lv_swap of db cannot be taken: swap"))
        self.assertEqual(bad({"hosts": ["nohost"], "parts": []}), 400)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            self.assertIn("action=backup hosts=db only=db:medium,db:vg0/lv_images remember=True run=", handle.read())

    def test_backup_progress_and_schedule(self):
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        # What a run fetches, from the file deploy.sh writes next to its log
        path = os.path.join(self.dir, "p.progress")

        with open(path, "w", encoding="utf-8") as handle:
            handle.write("0 3\nmini\tfetching the boot medium\t31\t128.3M of 412.0M\nnvme\tfetching the volume vg0/lv (20.0G)\t\t1.42G here\nother\n")

        self.assertEqual(web.fetch_of(path), ([
            {"host": "mini", "step": "fetching the boot medium", "percent": 31, "sizes": "128.3M of 412.0M"},
            {"host": "nvme", "step": "fetching the volume vg0/lv (20.0G)", "percent": None, "sizes": "1.42G here"}], {}))
        self.assertEqual(web.fetch_of(path + ".none"), ([], {}))
        # From 0.9.70: how far the run is, and of each file the host, speed,
        # time left and which file
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("0 2 42 190 12371968\nmini\tfetching /usr/local\t31\t128.3M of 412.0M\t57\t12371968\t25\t3/4\n")

        self.assertEqual(web.fetch_of(path), ([
            {"host": "mini", "step": "fetching /usr/local", "percent": 31, "sizes": "128.3M of 412.0M", "host_percent": 57,
             "rate": 12371968, "eta": 25, "file": "3/4"}], {"percent": 42, "eta": 190, "rate": 12371968}))
        # The backup by itself: in its hour, every so many days, once
        web.state_dir = lambda: os.path.join(self.dir, "auto")
        fleet = web.Fleet("x")
        fleet.hosts = lambda: {"b", "a"}
        started = []
        said = []
        fleet.start = lambda action, hosts, more=(): started.append((action, hosts)) or "run1"
        fleet.audit = lambda who, address, words: said.append((who, words))
        now = time.time()
        hour = str(time.localtime(now).tm_hour)
        fleet.auto_backup({"backup_auto_days": "0", "backup_auto_hour": hour}, now)
        fleet.auto_backup({"backup_auto_days": "1", "backup_auto_hour": str((int(hour) + 5) % 24)}, now)
        self.assertEqual(started, [])
        fleet.auto_backup({"backup_auto_days": "1", "backup_auto_hour": hour}, now)
        fleet.auto_backup({"backup_auto_days": "1", "backup_auto_hour": hour}, now + 600)
        # No names: deploy.sh takes every host whose backups are kept here
        self.assertEqual(started, [("backup", [])])
        self.assertEqual(said, [("schedule", "action=backup hosts=all by the schedule run=run1")])
        fleet.auto_backup({"backup_auto_days": "1", "backup_auto_hour": hour}, now + 86400)
        self.assertEqual(len(started), 2)
        fleet.auto_backup({"backup_auto_days": "3", "backup_auto_hour": hour}, now + 2 * 86400)
        self.assertEqual(len(started), 2)

        # A check of the hosts that reboot ended: the next look asks
        # deploy.sh anew. The check is quick, and what it changed can be
        # in the stamp of the files a look takes when it is done, with the
        # answer of before still shown (found on a fast shell in CI)
        class Ended:
            def poll(self):
                return 0

        fleet.asking = Ended()
        fleet.again = False
        fleet.reboots_ask([{"host": "a", "at": 1}], now)
        self.assertEqual((fleet.asking, fleet.again), (None, True))

    def test_guest_ignore(self):
        """A guest a host found: ignored, shown again, only one of the
        overview."""
        session = self.login()
        self.assertEqual(self.ask("POST", "/api/guests/ignore", {"key": "guest:web:x", "ignore": True})[0], 401)

        for bad in ({"key": "guest:web:nosuch", "ignore": True}, {"key": "guest:../x:y", "ignore": True},
                    {"key": "web", "ignore": True}, {"key": "guest:web:g1", "ignore": "yes"}):
            self.assertEqual(self.ask("POST", "/api/guests/ignore", bad, session)[0], 400, bad)

        rows = {row["key"]: row for row in self.ask("GET", "/api/state", None, session)[2]["rows"]}
        self.assertEqual((rows["guest:web:g1"]["ignored"], rows["guest:web:g2"]["ignored"]), (False, True))
        status, _, data = self.ask("POST", "/api/guests/ignore", {"key": "guest:web:g1", "ignore": True}, session)
        self.assertEqual((status, data), (200, {"key": "guest:web:g1", "ignored": True}))

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("--ignore guest:web:g1", handle.read())

        self.ask("POST", "/api/guests/ignore", {"key": "guest:web:g1", "ignore": False}, session)

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("--unignore guest:web:g1", handle.read())

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            self.assertIn("guest guest:web:g1 ignored", handle.read())

    def test_logs(self):
        """The logs of a host: the files of its log directory, one of
        them to read and to download. Hosts of the overview and plain
        names only; every read is in the audit log."""
        session = self.login()
        self.assertEqual(self.ask("POST", "/api/logs", {"host": "web"})[0], 401)
        self.assertEqual(self.ask("POST", "/api/logs", {"host": "nosuch"}, session)[0], 400)
        status, _, data = self.ask("POST", "/api/logs", {"host": "web"}, session)
        self.assertEqual(status, 200)
        self.assertEqual(data, {"dir": "/var/log/autoupgrade", "files": [
            {"name": "xen-watch.txt", "at": 1796000300, "size": 12},
            {"name": "20261211-013000-22.log", "at": 1796000200, "size": 38},
        ]})
        status, _, data = self.ask("POST", "/api/logs", {"host": "db"}, session)
        self.assertEqual(status, 409)
        self.assertEqual(data["error"], "its gate has no logs yet: a deploy brings them (0.9.125)")

        # One log
        self.assertEqual(self.ask("POST", "/api/log", {"host": "web", "name": "x.log"})[0], 401)

        for name in ("../x.log", "a/b.log", "/etc/passwd", ".hidden", "", 7, "a b.log"):
            self.assertEqual(self.ask("POST", "/api/log", {"host": "web", "name": name}, session)[0], 400, name)

        self.assertEqual(self.ask("POST", "/api/log", {"host": "nosuch", "name": "x.log"}, session)[0], 400)
        status, _, data = self.ask("POST", "/api/log", {"host": "web", "name": "20261211-013000-22.log"}, session)
        self.assertEqual(status, 200)
        self.assertEqual(data, {"name": "20261211-013000-22.log", "size": 56, "cut": False,
                                "text": "second run\n<b>not markup</b>\nResult: OK - nothing to do\n"})
        status, _, data = self.ask("POST", "/api/log", {"host": "web", "name": "nosuch.log"}, session)
        self.assertEqual(status, 409)
        self.assertEqual(data["error"], "no log nosuch.log in /var/log/autoupgrade")

        # A long one: the end of it, from a whole line
        status, _, data = self.ask("POST", "/api/log", {"host": "web", "name": "big.log"}, session)
        self.assertEqual((status, data["cut"], data["size"]), (200, True, 3000065))
        self.assertEqual(data["text"], "the end\n")

        # As a file
        self.assertEqual(self.ask("GET", "/api/logs/get?host=web&name=x.log")[0], 401)
        cookie = {"Cookie": session["Cookie"]}
        self.assertEqual(self.ask("GET", "/api/logs/get?host=web&name=..%2Fx.log", headers=cookie)[0], 400)
        self.assertEqual(self.ask("GET", "/api/logs/get?host=nosuch&name=x.log", headers=cookie)[0], 400)
        self.assertEqual(self.ask("GET", "/api/logs/get?host=web&name=nosuch.log", headers=cookie)[0], 409)
        status, heads, data = self.ask("GET", "/api/logs/get?host=web&name=big.log", headers=cookie)
        self.assertEqual(status, 200)
        self.assertEqual(heads["Content-Disposition"], 'attachment; filename="web-big.log"')
        self.assertEqual(heads["Content-Type"], "text/plain; charset=utf-8")
        self.assertEqual(heads["X-Content-Type-Options"], "nosniff")
        self.assertEqual(len(data), 3000065)
        self.assertTrue(data.startswith(b"second run\n"))
        status, heads, _ = self.ask("GET", "/api/logs/get?host=web&name=xen-watch", headers=cookie)
        self.assertEqual(heads["Content-Disposition"], 'attachment; filename="web-xen-watch.txt"')

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            audit = handle.read()

        self.assertIn("log read web 20261211-013000-22.log", audit)
        self.assertIn("log download web big.log", audit)
        self.assertNotIn("nosuch.log", audit)

        # The page has it: in the menu of a host, by a key, with copy
        script = self.ask("GET", "/app.js")[2]
        self.assertIn(b'menuItem("Logs", "menu", "logs", "l")', script)
        self.assertIn(b'api("/api/log", { host: key, name })', script)
        self.assertIn(b"navigator.clipboard.writeText", script)
        self.assertIn(b".log-row {", self.ask("GET", "/app.css")[2])

    def test_wg_peers(self):
        """The peers of a host's WireGuard interfaces: hosts of the
        overview only, and only what is well formed."""
        session = self.login()
        self.assertEqual(self.ask("POST", "/api/wg", {"host": "web"})[0], 401)
        self.assertEqual(self.ask("POST", "/api/wg", {"host": "nosuch"}, session)[0], 400)
        self.assertEqual(self.ask("POST", "/api/wg", {"host": "../web"}, session)[0], 400)
        status, _, data = self.ask("POST", "/api/wg", {"host": "web"}, session)
        self.assertEqual(status, 200)
        self.assertEqual(data["at"], 1796000100)
        one = data["ifs"]["wg0"]
        self.assertEqual((one["looked"], one["port"], one["key"]), (1796000060, 51820, "A" * 43 + "="))
        self.assertEqual(one["peers"], [
            {"key": "B" * 43 + "=", "endpoint": "192.0.2.1:51820", "allowed": ["10.0.0.0/24", "fd00::/64"],
             "handshake": 1796000000, "rx": 1000, "tx": 2000, "keepalive": 25},
            {"key": "A" * 43 + "=", "endpoint": "", "allowed": [], "handshake": 0, "rx": 0, "tx": 0, "keepalive": 0},
        ])
        status, _, data = self.ask("POST", "/api/wg", {"host": "db"}, session)
        self.assertEqual(status, 409)
        self.assertIn("deploy 0.9.57 or newer", data["error"])

    def test_settings(self):
        session = self.login()
        self.assertEqual(self.ask("POST", "/api/settings", {})[0], 401)
        status, _, data = self.ask("POST", "/api/settings", {}, session)
        self.assertEqual(status, 200)
        self.assertEqual(data["settings"][0], {
            "key": "JOBS", "value": "8", "default": "8", "group": "Runs", "text": "Hosts worked on at a time",
            "set": False, "min": 1, "max": 64,
        })
        self.assertEqual(data["settings"][1]["choices"], ["yes", "no"])
        self.assertEqual(data["fixed"], [{"key": "ACCESS", "value": "gate", "text": "How this control center reaches the hosts"}])
        self.assertEqual((data["file"], data["saved"]), ("/etc/x/deploy.conf", False))
        # Changing one takes the password again, and only numbers and words
        self.assertEqual(self.ask("POST", "/api/settings", {"values": {"JOBS": "4"}}, session)[0], 403)
        bad = lambda values: self.ask("POST", "/api/settings", {"values": values, "password": PASSWORD}, session)[0]
        self.assertEqual(bad({"JOBS": "4; id"}), 400)
        self.assertEqual(bad({"SIGN_KEY": "/etc/passwd"}), 400)
        self.assertEqual(bad({"jobs": "4"}), 400)
        self.assertEqual(bad({"JOBS": 4}), 400)
        self.assertEqual(bad({}), 400)
        # What deploy.sh refuses is said
        status, _, data = self.ask("POST", "/api/settings", {"values": {"JOBS": "99"}, "password": PASSWORD}, session)
        self.assertEqual(status, 409)
        self.assertIn("JOBS takes a number from 1 to 64", data["error"])
        status, _, data = self.ask("POST", "/api/settings", {"values": {"JOBS": "4"}, "password": PASSWORD}, session)
        self.assertEqual((status, data["saved"]), (200, True))
        self.assertEqual((data["settings"][0]["value"], data["settings"][0]["set"]), ("4", True))

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("conf-set --conf-set JOBS=4\n", handle.read())

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            self.assertIn("settings exit=0 JOBS=4", handle.read())

    def test_host_routes(self):
        loader = importlib.machinery.SourceFileLoader("auweb", WEB)
        web = importlib.util.module_from_spec(importlib.util.spec_from_loader("auweb", loader))
        loader.exec_module(web)
        # More routes than two: the first other one in the fields it had,
        # the further ones as their words
        opts = web.host_opts(
            "wait=1 alt=root@10.99.91.101 alt-wait=2 alt=root@192.168.31.20 alt-via=root@10.99.90.9 on=big".split()
        )
        self.assertEqual(opts, {
            "wait": "1", "alt": "root@10.99.91.101", "alt-wait": "2", "on": "big",
            "routes": "alt=root@192.168.31.20 alt-via=root@10.99.90.9",
        })
        # One other route, written the other way round, is one route
        self.assertEqual(web.host_opts("alt-via=root@gw alt=10.0.0.5".split()), {"alt-via": "root@gw", "alt": "10.0.0.5"})

        session = self.login()

        def line(data):
            return self.ask("POST", "/api/hosts/line", dict(data, password=PASSWORD), session)

        base = {"host": "web", "dest": "root@10.0.0.2"}
        self.assertEqual(line(dict(base, opts={"routes": "alt=10.0.0.7"}))[0], 400)
        self.assertEqual(line(dict(base, opts={"alt": "10.0.0.9", "routes": "alt-via=root@gw"}))[0], 400)
        self.assertEqual(line(dict(base, opts={"alt": "10.0.0.9", "routes": "alt=10.0.0.7 on=db"}))[0], 400)
        status, _, _ = line(dict(base, opts={
            "alt": "10.0.0.9", "alt-wait": "2", "on": "db", "routes": "alt=10.0.0.7 alt-via=root@gw alt-wait=3",
        }))
        self.assertEqual(status, 200)

        with open(os.path.join(self.dir, "started"), encoding="utf-8") as handle:
            self.assertIn("line web root@10.0.0.2 alt=10.0.0.9 alt-wait=2 alt=10.0.0.7 alt-via=root@gw alt-wait=3 on=db", handle.read())

    def test_dashboard(self):
        session = self.login()
        # Nothing chosen yet; the session says what there is
        _, _, data = self.ask("GET", "/api/session", headers=session)
        self.assertEqual(data["dashboard"], {"hosts": [], "start": False})
        self.assertEqual(self.ask("POST", "/api/dashboard", {"hosts": ["web"]})[0], 401)
        self.assertEqual(self.ask("POST", "/api/dashboard", {"hosts": "web"}, session)[0], 400)
        status, _, data = self.ask("POST", "/api/dashboard", {"hosts": ["web", "nohost"]}, session)
        self.assertEqual(status, 400)
        self.assertIn("nohost", data["error"])
        status, _, data = self.ask("POST", "/api/dashboard", {"hosts": ["db", "web", "db"], "start": True}, session)
        self.assertEqual((status, data["dashboard"]), (200, {"hosts": ["db", "web"], "start": True}))
        # Kept for the user: another session of theirs has it, a login says it
        status, _, data = self.ask("POST", "/api/login", {"user": "ann", "password": PASSWORD})
        self.assertEqual(data["dashboard"], {"hosts": ["db", "web"], "start": True})
        path = os.path.join(self.dir, "config", "autoupgrade", "web-dashboards.json")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

        with open(os.path.join(self.dir, "state", "autoupgrade", "web-audit.log"), encoding="utf-8") as handle:
            self.assertIn("dashboard hosts=2 start=True", handle.read())

        # Its hosts are measured for a page that shows it
        tab = "tab0000000000009"
        self.ask("POST", "/api/watch", {"tab": tab, "dash": ["web", "nohost"]}, session)
        _, _, (connection, response) = self.ask("GET", "/api/metrics?tab=" + tab, headers=session, raw=True)
        self.assertEqual(response.fp.readline(), b"event: metrics\n")
        self.assertEqual(json.loads(response.fp.readline()[len(b"data: "):])["host"], "web")
        connection.close()
        self.ask("POST", "/api/dashboard", {"hosts": [], "start": False}, session)

    def test_logout(self):
        session = self.login()
        self.assertEqual(self.ask("POST", "/api/logout", {}, session)[0], 200)
        self.assertEqual(self.ask("GET", "/api/state", headers=session)[0], 401)

    def test_users_file_and_listen(self):
        path = os.path.join(self.dir, "config", "autoupgrade", "web-users")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

        with open(path, encoding="utf-8") as handle:
            line = handle.read()

        self.assertTrue(line.startswith("ann:scrypt:"))
        self.assertNotIn(PASSWORD, line)
        done = subprocess.run(
            [sys.executable, WEB, "--listen", "0.0.0.0", "--deploy", self.stub], env=self.env, capture_output=True,
            text=True, check=False,
        )
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("this machine only for now", done.stderr)

    def test_z_lockout(self):
        # Last: it locks the address of the tests out
        for _ in range(5):
            self.assertEqual(self.ask("POST", "/api/login", {"user": "bob", "password": "x"})[0], 401)

        status, _, data = self.ask("POST", "/api/login", {"user": "bob", "password": "x"})
        self.assertEqual(status, 429)
        self.assertIn("too many failed logins", data["error"])
        self.assertEqual(self.ask("POST", "/api/login", {"user": "ann", "password": PASSWORD})[0], 429)


if __name__ == "__main__":
    unittest.main(verbosity=1)
