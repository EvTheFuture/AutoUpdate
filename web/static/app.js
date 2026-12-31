// autoupgrade-web: the page. It asks the daemon over /api and listens to
// its event stream; nothing is loaded again. Text from the hosts is put in
// as text, never as markup.
"use strict";

(function () {
    const $ = (id) => document.getElementById(id);

    const state = {
        csrf: "",
        user: "",
        data: null,
        // Seconds the daemon's clock is ahead of this one
        skew: 0,
        picked: new Set(),
        closed: new Set(),
        guestsOpen: new Set(),
        showIgnored: false,
        filter: "all",
        tag: "",
        query: "",
        // What the side panel shows: {type: "host", key}, {type: "runs"} or {type: "run", id}
        panel: null,
        // "fleet": the overview, "dash": the dashboard
        view: "fleet",
        // The hosts this user has on the dashboard, and whether a login opens it
        dash: { hosts: [], start: false },
        moreOpen: false,
        events: null,
        follow: null,
        pending: null,
    };

    const LABELS = {
        refresh: "Refresh",
        deploy: "Deploy",
        run: "Run now",
        run_reboot: "Run, reboot if needed",
        reboot: "Reboot",
        reboot_force: "Reboot, forced",
        cancel_reboot: "Cancel reboot",
        reboot_now: "Reboot now",
        start_waiting: "Start waiting guests",
        guest_start: "Start guest",
        backup: "Back up",
        release: "Release upgrade",
        release_reboot: "Release upgrade, reboot if needed",
        snapshot_on: "Snapshot: turn on",
        snapshot_off: "Snapshot: turn off",
        wg_watch_on: "WireGuard watchdog: turn on",
        wg_watch_off: "WireGuard watchdog: turn off",
    };

    // What is asked before an action starts; an action without an entry
    // changes nothing on a host and starts at once
    const QUESTIONS = {
        deploy: (v) => `Deploy autoupgrade ${v} to`,
        run: () => "Deploy and run autoupgrade now on",
        run_reboot: () => "Deploy, run autoupgrade now and reboot when needed on",
        reboot: () => "Reboot now",
        reboot_force: () => "Force a reboot now of",
        cancel_reboot: () => "Cancel the reboot autoupgrade waits to do on",
        reboot_now: () => "Do not wait: reboot now",
        start_waiting: () => "Start the guests that wait on",
        guest_start: () => "Have the host it is on start",
        release: () => "Upgrade to the next release of the system (a snapshot first, where that is on), then run autoupgrade on",
        release_reboot: () => "Upgrade to the next release of the system (a snapshot first, where that is on), run autoupgrade and reboot when needed on",
        snapshot_on: () => "Turn the snapshot before a release upgrade on (a deploy that sets SNAPSHOT=release) on",
        snapshot_off: () => "Turn the snapshot before a release upgrade off (a deploy that sets SNAPSHOT=no) on",
        wg_watch_on: () => "Install the WireGuard watchdog (a deploy that sets WG_WATCH=yes; it looks at the tunnels every minute and brings a stuck one back) on",
        wg_watch_off: () => "Take the WireGuard watchdog away (a deploy that sets WG_WATCH=no) on",
    };

    const FILTERS = [
        ["all", "All hosts", () => true, ""],
        ["look", "Need attention", (r) => r.sev >= 1, "warn"],
        ["bad", "Problems", (r) => r.sev === 2, "bad"],
        ["reboot", "Reboot waiting", (r) => (r.info.rsched === "1" || r.info.pending === "1") && !(state.data.rebooting || []).some((one) => one.host === r.key), "warn"],
        ["old", "Older version", (r) => r.vsev === 1, "warn"],
    ];

    // The keyboard shortcuts as the help shows them: a group, then
    // [keys, what they do]
    const KEYS = [
        ["Moving", [
            [["↑", "↓"], "the host above, below"],
            [["Home", "End"], "the first host, the last"],
            [["→", "+"], "open what is under the row"],
            [["←", "-"], "close it"],
            [["*"], "open every row"],
            [["Enter", "i"], "the details of the host"],
            [["x"], "the menu of the host: a few facts and what can be done (also a right click, or a long press)"],
            [["l"], "the logs of the host: every file of autoupgrade's log directory, to read, copy and download"],
            [["Esc"], "close the details, leave the search"],
        ]],
        ["Showing", [
            [["/"], "find a host"],
            [["1"], "all hosts"],
            [["2"], "need attention"],
            [["3"], "problems"],
            [["4"], "reboot waiting"],
            [["5"], "older version"],
            [["L"], "live view: CPU, memory and disk of the hosts on screen"],
            [["M"], "the dashboard, and back to the overview"],
            [["S"], "the settings of the control center"],
            [["v"], "the runs"],
            [["k"], "the host keys"],
            [["g"], "the signed builds"],
            [["e"], "edit the host's line of the hosts file"],
            [["E"], "the hosts file"],
            [["?"], "these keys"],
        ]],
        ["Picking", [
            [["Space"], "pick the host, then the next"],
            [["m"], "pick the host and everything under it, or none of them"],
            [["a"], "pick all shown, or none of them"],
            [["c"], "no host picked"],
        ]],
        ["Acting", [
            [["r"], "refresh"],
            [["R"], "refresh all hosts"],
            [["d"], "deploy"],
            [["D"], "deploy to every host with an older version"],
            [["u"], "run now"],
            [["b"], "run, reboot if needed"],
            [["p"], "back up settings"],
            [["C"], "cancel reboot"],
            [["W"], "start waiting guests"],
            [["U"], "release upgrade (a snapshot first, where that is on)"],
            [["B"], "release upgrade, reboot if needed"],
            [["z"], "the snapshot before a release upgrade on or off"],
            [["w"], "the WireGuard watchdog on or off"],
            [["O"], "reboot the host (only it, never the picked ones)"],
        ]],
    ];

    const KEY_ACTIONS = {
        r: "refresh",
        d: "deploy",
        u: "run",
        b: "run_reboot",
        p: "backup",
        C: "cancel_reboot",
        W: "start_waiting",
        O: "reboot",
        U: "release",
        B: "release_reboot",
        z: "snapshot",
        w: "wg_watch",
    };

    // The key of each action, for the menu of a host
    const ACTION_KEYS = { snapshot_on: "z", snapshot_off: "z", wg_watch_on: "w", wg_watch_off: "w" };

    for (const [key, action] of Object.entries(KEY_ACTIONS)) {
        ACTION_KEYS[action] = ACTION_KEYS[action] || key;
    }

    const COLUMNS = [
        ["os", "OS", false],
        ["ver", "Version", false],
        ["next", "Next run", false],
        ["last", "Last run", false],
        ["up", "Up", true],
        ["pkgs", "Pkgs", true],
        ["bkp", "Backup", true],
        ["snap", "Snap", true],
    ];

    const ANSI = ["", "red", "green", "yellow", "blue", "magenta", "cyan", ""];

    // --- small helpers ----------------------------------------------------

    function el(tag, cls, text) {
        const node = document.createElement(tag);

        if (cls) {
            node.className = cls;
        }

        if (text !== undefined) {
            node.textContent = text;
        }

        return node;
    }

    function now() {
        return Date.now() / 1000 + state.skew;
    }

    // A length of time as the overview has it: 40s, 12m, 5h, 3d
    function span(seconds) {
        const s = Math.max(0, Math.floor(seconds));

        if (s < 60) {
            return s + "s";
        }

        if (s < 3600) {
            return Math.floor(s / 60) + "m";
        }

        if (s < 172800) {
            return Math.floor(s / 3600) + "h";
        }

        return Math.floor(s / 86400) + "d";
    }

    function age(at) {
        return span(now() - at);
    }

    function clock(at) {
        return new Date(at * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hour12: false });
    }

    function stamp(at) {
        return new Date(at * 1000).toLocaleString([], {
            year: "numeric", month: "short", day: "numeric", hour: "2-digit", minute: "2-digit", hour12: false,
        });
    }

    // The next run of a host: a time that has passed comes round again
    function nextRun(row) {
        let at = row.next;
        const step = row.sched.startsWith("daily") ? 86400 : (/^(Sun|Mon|Tue|Wed|Thu|Fri|Sat) /.test(row.sched) ? 604800 : 0);

        while (at && step && at <= now()) {
            at += step;
        }

        return at && at > now() ? at : null;
    }

    function toast(text, bad, button, onButton) {
        const node = el("div", "toast" + (bad ? " bad" : ""), text);

        if (button) {
            const press = el("button", "btn quiet", button);
            press.type = "button";
            press.addEventListener("click", () => {
                node.remove();
                onButton();
            });
            node.appendChild(press);
        }

        $("toasts").appendChild(node);
        setTimeout(() => node.remove(), bad ? 9000 : 5000);
    }

    async function api(path, body) {
        const options = { credentials: "same-origin", headers: {} };

        if (body !== undefined) {
            options.method = "POST";
            options.headers["Content-Type"] = "application/json";
            options.headers["X-AU-Token"] = state.csrf;
            options.body = JSON.stringify(body);
        }

        let response;

        try {
            response = await fetch(path, options);
        } catch (error) {
            return { ok: false, status: 0, data: { error: "the control center does not answer" } };
        }

        let data = {};

        try {
            data = await response.json();
        } catch (error) {
            data = {};
        }

        if (response.status === 401 && path !== "/api/login") {
            showLogin();
        }

        return { ok: response.ok, status: response.status, data };
    }

    // --- logging in and out ---------------------------------------------------

    function showLogin(message) {
        if (state.events) {
            state.events.close();
            state.events = null;
        }

        stopFollow();
        liveStop();
        state.csrf = "";
        state.data = null;
        $("app").hidden = true;
        $("login").hidden = false;
        $("login-password").value = "";
        $("login-error").hidden = !message;
        $("login-error").textContent = message || "";
        $("login-user").focus();
    }

    async function login(event) {
        event.preventDefault();
        const answer = await api("/api/login", { user: $("login-user").value.trim(), password: $("login-password").value });

        if (!answer.ok) {
            showLogin(answer.data.error || "that did not work");
            return;
        }

        enter(answer.data);
    }

    // The page as it was loaded, named by the server (a sum over its
    // files). When the control center was updated, the server names
    // another one: right after a login the page is loaded anew, later the
    // bar says so and a click on it does
    const PAGE = document.documentElement.dataset.page || "";

    function pageCheck(served) {
        if (!PAGE || !served || served === PAGE) {
            return;
        }

        let tried = "";

        try {
            tried = sessionStorage.getItem("page-reloaded") || "";
        } catch (error) {
            tried = served;
        }

        // Nothing is open yet right after a login: no question needed.
        // Once only for a version, should the browser hand out the old one
        if (state.fresh && tried !== served) {
            try {
                sessionStorage.setItem("page-reloaded", served);
            } catch (error) {
                return;
            }

            location.reload();
            return;
        }

        if (!state.outdated) {
            state.outdated = true;
            toast("The control center was updated: reload the page for its new version (click \"updated\" in the bar)");
        }
    }

    function enter(session) {
        state.csrf = session.csrf;
        state.user = session.user;
        state.fresh = true;
        $("login").hidden = true;
        $("app").hidden = false;
        $("btn-logout").replaceChildren("Log out", el("span", "who-name", " " + session.user));
        state.dash = session.dashboard || { hosts: [], start: false };
        // The dashboard first, for who set it so
        state.view = state.dash.start && state.dash.hosts.length ? "dash" : "fleet";
        showView();
        listen();
    }

    function listen() {
        if (state.events) {
            state.events.close();
        }

        const events = new EventSource("/api/events");
        state.events = events;
        events.addEventListener("state", (event) => {
            const data = JSON.parse(event.data);
            pageCheck(data.page);

            // A server that just started may not have named its page yet
            if (data.page) {
                state.fresh = false;
            }

            take(data);
            $("live").classList.toggle("off", Boolean(state.outdated));
            $("live").textContent = state.outdated ? "updated: reload" : "live";
            $("live").title = state.outdated ? "The control center was updated: click to load the new page" : "Live updates";
        });
        events.addEventListener("auth", () => showLogin("logged out after a while without use"));
        events.onerror = () => {
            $("live").classList.add("off");
            $("live").textContent = "reconnecting";
            // A session that ended shows as an error here too
            api("/api/session");
        };
    }

    // --- the state ---------------------------------------------------------------

    function take(data) {
        state.data = data;
        runsNews(data.runs);
        rebootsNews();
        renderReboots();
        renderAsked();
        // The clock of the control center as it was when this was sent
        // (the state itself may be older than that)
        state.skew = (Number(data.clock) || Number(data.meta.now) || Date.now() / 1000) - Date.now() / 1000;

        // What is gone from the hosts file is not picked any more
        const known = new Set(data.rows.filter((r) => r.kind === "host").map((r) => r.key));

        for (const key of [...state.picked]) {
            if (!known.has(key)) {
                state.picked.delete(key);
            }
        }

        render();
    }

    // The tags of a host: tags= on its line of the hosts file
    function tagsOf(row) {
        return ((row.opts || {}).tags || "").split(",").filter(Boolean);
    }

    // The rows of the list: all, or with a tag chosen the hosts that have
    // it, with their groups; a host above one stays only with the tag
    // itself. The groups count and pick what is shown
    function treeRows() {
        const rows = state.data.rows;

        if (!state.tag) {
            return rows;
        }

        const keep = new Set();
        const count = new Map();

        for (const row of rows) {
            if (row.kind === "host" && tagsOf(row).includes(state.tag)) {
                keep.add(row.key);

                for (const key of row.path.filter((one) => one.startsWith("group:"))) {
                    keep.add(key);
                    count.set(key, (count.get(key) || 0) + 1);
                }
            } else if (row.kind === "guest" && !(row.path[row.path.length - 1] || "group:").startsWith("group:")
                && keep.has(row.path[row.path.length - 1])) {
                keep.add(row.key);
            }
        }

        const left = rows.filter((row) => keep.has(row.key)).map((row) => {
            const path = row.path.filter((key) => keep.has(key));
            return { ...row, path, depth: path.length };
        });

        for (const row of left) {
            row.sub = row.kind === "group" ? count.get(row.key)
                : left.filter((one) => one.path[one.path.length - 1] === row.key).length;
        }

        return left;
    }

    function treeHosts() {
        return treeRows().filter((row) => row.kind === "host");
    }

    function hosts() {
        return state.data ? state.data.rows.filter((r) => r.kind === "host") : [];
    }

    function rowOf(key) {
        return hosts().find((r) => r.key === key);
    }

    function render() {
        if (!state.data) {
            return;
        }

        const meta = state.data.meta;
        const way = meta.access === "gate" ? `through the gate as ${meta.gate_user}` : "as root";
        // The control center's own version, and the one a deploy installs:
        // through the gate that is the signed build in use, which may be
        // an older one
        const own = meta.program ? " " + meta.program.replace(/ .*/, "") : "";
        const behind = meta.program && meta.version && newerVersion(meta.program, meta.version)
            ? ", older than this control center: sign a build and take it in Builds" : "";
        $("bar-way").textContent = meta.machine
            ? `${meta.machine}${own}, hosts reached ${way}, deploys ${meta.version || "nothing yet"}${behind}` : "";
        $("notice").hidden = !state.data.error;
        $("notice").textContent = state.data.error ? "deploy.sh says: " + state.data.error : "";
        const active = state.data.runs.filter((run) => run.alive).length;
        $("runs-count").hidden = active === 0;
        $("runs-count").textContent = active + " running";
        $("btn-runs").classList.toggle("is-busy", active > 0);
        renderChips();
        renderFleet();
        renderDash();
        renderTray();
        renderPanel(false);
    }

    function renderChips() {
        const chips = $("chips");
        chips.replaceChildren();

        // The last host with the tag lost it
        if (state.tag && !hosts().some((row) => tagsOf(row).includes(state.tag))) {
            state.tag = "";
        }

        for (const [id, label, test, tone] of FILTERS) {
            // The first one is every host there is, tag or not
            const every = id === "all";
            const count = (every ? hosts() : treeHosts()).filter(test).length;

            if (id !== "all" && count === 0 && state.filter !== id) {
                continue;
            }

            const chip = el("button", "chip " + tone, label);
            chip.type = "button";
            chip.dataset.filter = id;
            chip.setAttribute("aria-pressed", String(state.filter === id && !(every && state.tag)));
            chip.appendChild(el("b", "", String(count)));
            chips.appendChild(chip);
        }

        // The tags of the hosts file: one shows only the hosts with it
        const tags = new Map();

        for (const tag of hosts().flatMap(tagsOf)) {
            tags.set(tag, (tags.get(tag) || 0) + 1);
        }

        for (const tag of [...tags.keys()].sort()) {
            const chip = el("button", "chip tag", "@" + tag);
            chip.type = "button";
            chip.dataset.tag = tag;
            chip.title = state.tag === tag ? "Show every host again" : `Only the hosts with the tag ${tag}`;
            chip.setAttribute("aria-pressed", String(state.tag === tag));
            chip.appendChild(el("b", "", String(tags.get(tag))));
            chips.appendChild(chip);
        }

        // One press for what an upload of a build is for: the build in
        // use to every host that has an older one
        const older = olderHosts().length;

        if (older) {
            const all = el("button", "btn chip-act", `Deploy to the ${older} with an older version`);
            all.type = "button";
            all.id = "deploy-older";
            all.title = "Deploy " + ((state.data.meta.version || "").split(" ")[0] || "the build in use") + " to them (D)";
            chips.appendChild(all);
        }
    }

    // True when the version of a ("0.9.26 (17ae2fc)") is above the one of b
    function newerVersion(a, b) {
        const x = a.split(" ")[0].split(".").map(Number);
        const y = b.split(" ")[0].split(".").map(Number);

        for (let i = 0; i < Math.max(x.length, y.length); i += 1) {
            if ((x[i] || 0) !== (y[i] || 0)) {
                return (x[i] || 0) > (y[i] || 0);
            }
        }

        return false;
    }

    // The hosts with an older version than the one a deploy installs
    function olderHosts() {
        return treeHosts().filter((r) => r.vsev === 1).map((r) => r.key);
    }

    function deployOlder() {
        const keys = olderHosts();

        if (!keys.length) {
            toast(`No host has an older version than ${state.data.meta.version || "the one here"}.`);
            return;
        }

        start("deploy", keys);
    }

    // --- the hosts ------------------------------------------------------------------

    function shownRows() {
        const rows = treeRows();
        const query = state.query.trim().toLowerCase();
        const test = FILTERS.find((f) => f[0] === state.filter)[2];

        // A filter or a search: the hosts that fit, without the tree
        if (state.filter !== "all" || query) {
            return rows
                .filter((r) => r.kind === "host" && test(r))
                .filter((r) => !query || [r.name, r.key, r.os, r.system, ...r.notes.map((n) => n.text)].join(" ").toLowerCase().includes(query))
                .map((r) => ({ row: r, flat: true }));
        }

        return foldGuests(rows.filter((r) => r.path.every((key) => !state.closed.has(key)))).map((r) => ({ row: r, flat: false }));
    }

    // The guests of a dom0 that are not in the hosts file, in one line
    // under it, until that line is opened
    function foldGuests(rows) {
        const count = new Map();
        const ignored = new Map();

        for (const row of rows) {
            if (row.kind === "guest") {
                const parent = row.path[row.path.length - 1] || "";
                const into = row.ignored ? ignored : count;
                into.set(parent, (into.get(parent) || 0) + 1);
            }
        }

        const said = new Set();
        const out = [];

        for (const row of rows) {
            if (row.kind !== "guest") {
                out.push(row);
                continue;
            }

            const parent = row.path[row.path.length - 1] || "";

            if (!said.has(parent)) {
                said.add(parent);
                const n = count.get(parent) || 0;
                const off = ignored.get(parent) || 0;
                out.push({
                    kind: "guests", key: "guests:" + parent, parent, depth: row.depth, path: row.path, sub: 0, ignoredCount: off,
                    name: n ? `${n} guest${n === 1 ? "" : "s"} not in the hosts file` : `${off} ignored guest${off === 1 ? "" : "s"}`,
                });
            }

            // An ignored one only when they are asked for
            if (state.guestsOpen.has(parent) && (!row.ignored || state.showIgnored)) {
                out.push(row);
            }
        }

        return out;
    }

    // The reboots that wait, as the terminal asks about them: cancel,
    // now, or let them wait. Those answered here are not asked again
    const waved = new Set();

    // When all hosts were last asked, for the bar: "asked 12m ago"
    function renderAsked() {
        const at = state.data && state.data.asked_all;
        $("bar-asked").textContent = at ? `asked ${age(at)} ago` : "";
    }

    // A host whose answer is older than three times the refresh that
    // happens by itself: said in its notes
    function oldAnswer(row) {
        const every = Number((state.data.meta || {}).refresh_every) || 0;
        const at = Date.parse((row.asof || "").replace(/^(\S+) (\S+) UTC$/, "$1T$2:00Z")) / 1000;

        if (row.kind !== "host" || !every || !at || now() - at < every * 180) {
            return [];
        }

        return [{ sev: 1, text: `asked ${age(at)} ago` }];
    }

    // The hosts that were told to reboot now and are not back yet: the
    // control center asks them again every few seconds
    function rebootingHosts() {
        return (state.data && state.data.rebooting) || [];
    }

    function isRebooting(key) {
        return rebootingHosts().some((one) => one.host === key);
    }

    function waitingReboots() {
        return ((state.data && state.data.reboots) || [])
            .filter((one) => one.at > now() - 2 && !waved.has(one.host + ":" + one.at) && !isRebooting(one.host));
    }

    // "40s", "2m 05s"
    function seconds(count) {
        return count < 60 ? count + "s" : Math.floor(count / 60) + "m " + String(count % 60).padStart(2, "0") + "s";
    }

    function renderReboots() {
        const list = waitingReboots();
        const gone = rebootingHosts();
        const bar = $("reboots");
        bar.hidden = (list.length === 0 && gone.length === 0) || $("app").hidden;

        if (bar.hidden) {
            return;
        }

        const nameOf = (key) => (rowOf(key) || {}).name || key;
        const texts = [];

        // Hosts that reboot, and guests that were started just now
        for (const [word, some] of [["Rebooting... ", gone.filter((one) => !one.start)], ["Starting... ", gone.filter((one) => one.start)]]) {
            if (!some.length) {
                continue;
            }

            texts.push(word + some.map((one) => `${nameOf(one.host)} ${seconds(Math.max(0, Math.round(now() - one.at)))}`).join(", ") +
                " (asked again every 10 s until up)");
        }

        if (list.length) {
            texts.push("Reboot scheduled: " + list.map((one) => {
                const left = Math.max(0, Math.round(one.at - now()));
                return `${nameOf(one.host)} ${left <= 0 ? "now" : "in " + seconds(left)}`;
            }).join(", "));
        }

        $("reboots-text").textContent = texts.join(". ");
        $("reboots-cancel").textContent = list.length === 1 ? "Cancel it" : "Cancel them";

        // Nothing to answer while they only reboot
        for (const id of ["reboots-cancel", "reboots-now", "reboots-wait"]) {
            $(id).hidden = list.length === 0;
        }
    }

    // The hosts that rebooted at the last news, to say when one is back
    const awaited = new Set();

    function rebootsNews() {
        const still = new Set(rebootingHosts().map((one) => one.host));

        for (const key of [...awaited]) {
            if (still.has(key)) {
                continue;
            }

            awaited.delete(key);
            const row = rowOf(key) || {};

            if (row.state === "ok" || row.state === "router") {
                toast(`${row.name || key} is up again`);
            } else {
                toast(`${row.name || key} did not come up; it is no longer asked`, true);
            }
        }

        for (const key of still) {
            awaited.add(key);
        }
    }

    // One of the three answers; the reboots are not asked about again
    function answerReboots(what) {
        const list = waitingReboots();
        const hosts = list.map((one) => one.host);

        // Now: asked once more first, and the bar stays until it started
        if (what === "now") {
            start("reboot_now", hosts);
            return;
        }

        for (const one of list) {
            waved.add(one.host + ":" + one.at);
        }

        renderReboots();

        if (what === "cancel") {
            send("cancel_reboot", hosts, "").then((answer) => {
                if (!answer.ok && answer.status !== 401) {
                    toast(answer.data.error || "the reboot was not cancelled", true);
                } else if (answer.ok) {
                    toast("Cancelling the reboot");
                }
            });
        }
    }

    // What a host is doing in a run that is going on here: "refreshing",
    // "deploying", ...; nothing when no run has it
    function busyOf(key) {
        for (const run of (state.data ? state.data.runs : [])) {
            // A host the run is done with is not busy any more
            if (run.alive && (run.done || []).includes(key)) {
                continue;
            }

            if (run.alive && ((run.hosts.length === 0 && !run.queue) || run.hosts.includes(key))) {
                return run.doing;
            }

            // Its backup waits in the queue
            if (run.alive && run.queue && (run.queued || []).includes(key)) {
                return "backup queued";
            }
        }

        return "";
    }

    // A run in words: what it does and to which hosts
    function runName(run) {
        if (!run.what) {
            return run.cmd;
        }

        const waiting = run.queue && run.queued && run.queued.length ? `, ${run.queued.length} waiting` : "";

        if (run.hosts.length === 0) {
            return run.what + (run.queue ? waiting : " all hosts");
        }

        const names = run.hosts.map((key) => (rowOf(key) || {}).name || key);
        return run.what + " " + (names.length > 3 ? names.length + " hosts" : names.join(", ")) + waiting;
    }

    // The runs that were going on at the last news, to say how they ended
    const going = new Set();

    function runsNews(runs) {
        for (const run of runs) {
            if (run.alive) {
                going.add(run.id);
            } else if (going.delete(run.id)) {
                if (run.rc === "0") {
                    toast(runName(run) + ": done");
                } else {
                    toast(`${runName(run)} failed${run.why ? ": " + run.why : ""}`, true, "Show its log", () => openPanel({ type: "run", id: run.id }));
                }
            }
        }
    }

    // The hosts the filter, the search and the folds show now
    function shownHosts() {
        return shownRows().filter((item) => item.row.kind === "host").map((item) => item.row.key);
    }

    // All the hosts shown picked, or none of them: picks them all, or
    // leaves them all when every one of them is picked already
    // The host of a row (a group has none) and every host under it,
    // folded or not, shown or not
    function withUnder(rows, key) {
        return rows.filter((row) => row.key === key || row.path.includes(key)).map((row) => row.key);
    }

    // All of them picked, or none when they all are
    function allOrNone(picked, keys) {
        const all = keys.length > 0 && keys.every((key) => picked.has(key));

        for (const key of keys) {
            if (all) {
                picked.delete(key);
            } else {
                picked.add(key);
            }
        }
    }

    function pickUnder(key) {
        allOrNone(state.picked, withUnder(treeHosts(), key));
        render();
    }

    function pickShown() {
        // With a tag chosen every host that has it, in a folded group too
        const whole = state.tag && state.filter === "all" && !state.query.trim();
        allOrNone(state.picked, whole ? treeHosts().map((row) => row.key) : shownHosts());
        render();
    }

    // What is under a row: how many hosts need you, how many want a look
    function inside(key) {
        let bad = 0;
        let warn = 0;

        for (const row of treeHosts()) {
            if (row.path.includes(key)) {
                bad += row.sev === 2 ? 1 : 0;
                warn += row.sev === 1 ? 1 : 0;
            }
        }

        return { bad, warn };
    }

    function cell(name, label, wideOnly) {
        const node = el("div", "c" + (wideOnly ? " wide-only" : ""));
        node.dataset.label = label + " ";
        node.dataset.cell = name;
        node.setAttribute("role", "cell");
        return node;
    }

    const OS_TONE = { "-1": "t-good", 1: "t-1", 2: "t-2", 3: "t-info" };
    const OS_WHY = {
        "-1": "supported: the newest release",
        1: "out of support soon",
        2: "out of support",
        3: "supported; a newer release is out",
    };

    function tone(sev) {
        return sev === 2 ? "t-2" : (sev === 1 ? "t-1" : "");
    }

    function fillCells(row, cells) {
        const os = cells.os;
        // The release as the overview has it, or the system without
        // what is in brackets
        const system = row.system && row.system !== "-" ? row.system.replace(/ *[(,].*$/, "") : "-";
        // The release: green the newest, blue supported with a newer one
        // out, yellow out of support soon, red out of support
        const release = el("span", OS_TONE[row.ossev] || "", row.os && row.os !== "-" ? row.os : system);

        if (OS_WHY[row.ossev]) {
            release.title = OS_WHY[row.ossev];
        }

        os.appendChild(release);
        cells.ver.appendChild(el("span", tone(row.vsev), row.ver || "-"));
        const next = nextRun(row);

        if (next) {
            cells.next.appendChild(el("span", tone(row.nsev), span(next - now())));
            cells.next.appendChild(el("span", "dim", clock(next)));
        } else {
            cells.next.appendChild(el("span", tone(row.nsev) || "dim", row.sched === "none" ? "none" : "-"));
        }

        if (row.run_at) {
            cells.last.appendChild(el("span", "", age(row.run_at)));
            cells.last.appendChild(el("span", tone(row.rsev) || "dim", row.run_res));
        } else {
            cells.last.appendChild(el("span", "dim", row.run_res || "-"));
        }

        cells.up.appendChild(el("span", "", row.boot ? age(row.boot) : "-"));
        cells.pkgs.appendChild(el("span", "", row.pkgs ? age(row.pkgs) : "-"));
        cells.bkp.appendChild(el("span", tone(row.bsev), row.bk_at ? age(row.bk_at) : (row.bk_txt || "-")));
        // A snapshot before a release upgrade: on, off, or not said yet
        const snap = el("span", row.snap === "on" ? (row.ssev === 1 ? "t-1" : "t-good") : "dim", row.snap || "-");
        snap.title = row.snap === "on"
            ? (row.ssev === 1 ? "on, but no host is known that holds its disks" : "a snapshot is taken before a release upgrade")
            : (row.snap === "off" ? "no snapshot before a release upgrade" : "the host has not said yet");
        cells.snap.appendChild(snap);
    }

    function foldButton(row, flat) {
        if (flat || row.sub === 0) {
            return el("span", "fold none");
        }

        const closed = state.closed.has(row.key);
        const fold = el("button", "fold", closed ? "+" : "−");
        fold.type = "button";
        fold.dataset.fold = row.key;
        fold.dataset.fid = row.key + ":fold";
        fold.setAttribute("aria-expanded", String(!closed));
        fold.setAttribute("aria-label", (closed ? "Show what is under " : "Hide what is under ") + row.name);
        return fold;
    }

    // The lines down from the hosts a row is under; none from a group,
    // which has no station of its own
    function rails(row, flat) {
        const node = el("span", "rails");

        for (const key of flat ? [] : row.path) {
            node.appendChild(el("i", key.startsWith("group:") ? "gap" : ""));
        }

        return node;
    }

    function insideText(row) {
        const node = el("div", "inside");
        const count = inside(row.key);
        node.appendChild(el("span", "", row.sub + (row.sub === 1 ? " host" : " hosts")));

        if (count.bad) {
            node.appendChild(el("span", "t-2", count.bad + (count.bad === 1 ? " problem" : " problems")));
        }

        if (count.warn) {
            node.appendChild(el("span", "t-1", count.warn + " to look at"));
        }

        return node;
    }

    function buildRow(row, flat) {
        const depth = "d" + (flat ? 0 : Math.min(row.depth, 6));

        if (row.kind === "guests") {
            const node = el("div", `row is-guest guests ${depth}`);
            node.setAttribute("role", "row");
            node.appendChild(el("div", "pick"));
            const who = el("div", "who");
            const open = state.guestsOpen.has(row.parent);
            const fold = el("button", "fold", open ? "−" : "+");
            fold.type = "button";
            fold.dataset.foldGuests = row.parent;
            fold.dataset.fid = row.key + ":fold";
            fold.setAttribute("aria-expanded", String(open));
            fold.setAttribute("aria-label", (open ? "Hide " : "Show ") + row.name);
            who.appendChild(fold);
            const name = el("button", "name guests-name", row.name);
            name.type = "button";
            name.dataset.foldGuests = row.parent;
            who.appendChild(name);
            node.appendChild(who);
            const inside = el("div", "inside", open ? "a in the terminal adds one" : "");

            // The ignored ones: shown on asking, for all the dom0s at once
            if (row.ignoredCount) {
                const toggle = el("button", "btn quiet guests-ignored",
                    state.showIgnored ? "Hide the ignored" : `Show ${row.ignoredCount} ignored`);
                toggle.type = "button";
                toggle.dataset.showIgnored = row.parent;
                inside.appendChild(toggle);
            }

            node.appendChild(inside);
            return node;
        }

        if (row.kind !== "host") {
            const node = el("div", `row ${row.kind === "group" ? "group" : "is-guest"} ${depth}`);
            node.setAttribute("role", "row");

            // A group: its box picks every host in it, or none when all are
            const pick = el(row.kind === "group" ? "label" : "div", "pick");

            if (row.kind === "group") {
                const under = treeHosts().filter((one) => one.path.includes(row.key)).map((one) => one.key);
                const some = under.filter((key) => state.picked.has(key)).length;
                const box = el("input");
                box.type = "checkbox";
                box.dataset.pickGroup = row.key;
                box.dataset.fid = row.key + ":pick";
                box.checked = under.length > 0 && some === under.length;
                box.indeterminate = some > 0 && some < under.length;
                box.disabled = under.length === 0;
                box.setAttribute("aria-label", "Pick every host of " + row.name);
                pick.appendChild(box);
            }

            node.appendChild(pick);
            const who = el("div", "who");
            who.appendChild(foldButton(row, flat));

            if (row.kind === "guest") {
                who.appendChild(el("span", "node"));
            }

            who.appendChild(el("span", "name", row.name));
            node.appendChild(who);

            if (row.kind === "group") {
                node.appendChild(insideText(row));
            } else {
                // A guest: ignore it, or show it again
                const inside = el("div", "inside", row.ignored ? "ignored" : "a guest that is not in the hosts file");
                const button = el("button", "btn quiet guest-ignore", row.ignored ? "Show again" : "Ignore");
                button.type = "button";
                button.dataset.ignoreGuest = row.key;
                button.dataset.ignore = row.ignored ? "0" : "1";
                inside.appendChild(button);
                node.appendChild(inside);
                node.classList.toggle("ignored", Boolean(row.ignored));
            }

            return node;
        }

        const node = el("div", `row host sev-${row.sev} ${depth}`);
        node.setAttribute("role", "row");
        node.dataset.key = row.key;
        node.classList.toggle("asked-never", row.state === "unknown");
        node.classList.toggle("is-running", row.info.running === "1");
        const busy = busyOf(row.key);
        node.classList.toggle("is-busy", Boolean(busy));
        node.classList.toggle("picked", state.picked.has(row.key));
        node.classList.toggle("open", Boolean(state.panel && state.panel.type === "host" && state.panel.key === row.key));

        const pick = el("label", "pick");
        const box = el("input");
        box.type = "checkbox";
        box.checked = state.picked.has(row.key);
        box.dataset.pick = row.key;
        box.dataset.fid = row.key + ":pick";
        box.setAttribute("aria-label", "Pick " + row.name);
        pick.appendChild(box);
        node.appendChild(pick);

        const who = el("div", "who");
        who.appendChild(rails(row, flat));
        who.appendChild(foldButton(row, flat));
        who.appendChild(el("span", "node"));
        const name = el("button", "name", row.name);
        name.type = "button";
        name.dataset.fid = row.key + ":name";
        name.title = row.key;
        who.appendChild(name);

        // One with hosts under it: picks it with all of them
        const family = withUnder(treeHosts(), row.key);

        if (family.length > 1) {
            const all = family.every((key) => state.picked.has(key));
            const under = el("button", "pick-under", "all " + family.length);
            under.type = "button";
            under.dataset.pickUnder = row.key;
            under.dataset.fid = row.key + ":under";
            under.setAttribute("aria-pressed", String(all));
            under.title = `${all ? "Unpick" : "Pick"} ${row.name} and the ${family.length - 1} under it (m)`;
            under.setAttribute("aria-label", `Pick ${row.name} and the ${family.length - 1} under it`);
            who.appendChild(under);
        }

        node.appendChild(who);

        const cells = el("div", "cells");
        const byName = {};

        for (const [id, label, wideOnly] of COLUMNS) {
            byName[id] = cell(id, label, wideOnly);
            cells.appendChild(byName[id]);
        }

        fillCells(row, byName);
        node.appendChild(cells);

        const notes = el("div", "notes");

        const meters = rowMeters(row.key);

        if (meters) {
            notes.appendChild(meters);
        }

        if (busy) {
            notes.appendChild(el("span", "note busy", busy));
        }

        for (const note of row.notes.concat(oldAnswer(row))) {
            notes.appendChild(el("span", "note s" + note.sev, note.text));
        }

        node.appendChild(notes);
        return node;
    }

    function renderFleet() {
        const fleet = $("fleet");
        const focused = document.activeElement && document.activeElement.dataset ? document.activeElement.dataset.fid : "";
        const list = shownRows();
        const head = el("div", "row head");
        head.setAttribute("role", "row");

        // Picks every host shown, or none of them when all are picked
        const keys = list.filter((item) => item.row.kind === "host").map((item) => item.row.key);
        const some = keys.filter((key) => state.picked.has(key)).length;
        const pickAll = el("label", "pick");
        const box = el("input");
        box.type = "checkbox";
        box.dataset.pickAll = "1";
        box.dataset.fid = "head:pick";
        box.checked = keys.length > 0 && some === keys.length;
        box.indeterminate = some > 0 && some < keys.length;
        box.disabled = keys.length === 0;
        box.setAttribute("aria-label", "Pick all hosts shown");
        pickAll.appendChild(box);
        head.appendChild(pickAll);
        head.appendChild(el("div", "who", "Host"));
        const labels = el("div", "cells");

        for (const column of COLUMNS) {
            labels.appendChild(el("div", "c", column[1]));
        }

        head.appendChild(labels);
        head.appendChild(el("div", "notes", "Notes"));
        fleet.replaceChildren(head, ...list.map((item) => buildRow(item.row, item.flat)));

        const shownButton = $("pick-shown");
        shownButton.textContent = keys.length > 0 && some === keys.length ? "Unpick all shown" : `Pick all shown (${keys.length})`;
        shownButton.disabled = keys.length === 0;

        const none = list.length === 0;
        fleet.hidden = none;
        $("empty").hidden = !none;

        if (none) {
            $("empty").textContent = hosts().length === 0
                ? "No hosts yet. They are in the hosts file of this control center (autoupgrade-deploy --activate adds one)."
                : "No host fits. Choose All hosts, or clear the search.";
        }

        if (focused) {
            const again = fleet.querySelector(`[data-fid="${CSS.escape(focused)}"]`);

            if (again) {
                again.focus();
            }
        }

        if (live.rows) {
            liveWish();
        }
    }

    function renderTray() {
        const count = state.picked.size;
        $("tray").hidden = count === 0;

        if (count === 0) {
            return;
        }

        $("tray-count").textContent = count + " picked";
        const actions = $("tray-actions");
        actions.replaceChildren();

        for (const name of ["refresh", "deploy", "run", "run_reboot", "cancel_reboot", "backup"]) {
            const button = el("button", "btn", LABELS[name]);
            button.type = "button";
            button.dataset.action = name;
            actions.appendChild(button);
        }
    }

    // --- the panel at the side ---------------------------------------------------------

    // "412 MB", "1.3 GB", "800 KB" for a number of KiB
    function sizeText(kib) {
        if (kib >= 1048576) {
            return (kib / 1048576).toFixed(1) + " GB";
        }

        return kib >= 1024 ? Math.floor(kib / 1024) + " MB" : Math.floor(kib) + " KB";
    }

    // The md arrays and ZFS pools of a host: "ok", or what is wrong with
    // them (SEV:TEXT, "~" for a space and ";" for a comma in it)
    function disksFact(info) {
        const disks = info.disks || "-";

        if (disks === "-") {
            return "";
        }

        if (disks === "ok") {
            return "ok";
        }

        return disks.split(",").map((one) => one.slice(2).replace(/~/g, " ").replace(/;/g, ",")).join("; ");
    }

    // The size of the logs of a host and how fast they grow, from two
    // answers at least half an hour apart
    function logsFact(info) {
        const size = Number(info.logkb);
        const before = Number(info.logkb0);
        const span = Number(info.logat) - Number(info.logat0);

        if (!/^[0-9]+$/.test(info.logkb || "")) {
            return "";
        }

        // Logs are rotated: what they gained over the last week says how
        // fast they grow (the oldest of the points kept, a week old)
        const first = (info.logh || "").split(",")[0].split(":").map(Number);
        const had = first.length === 2 && first[0] > 0 ? Number(info.logat) - first[0] : 0;

        if (had >= 561600) {
            const day = (size - first[1]) / had * 86400;
            const free = Number(info.logfree);
            let text = `${sizeText(size)}, ${day < 0 ? "-" : "+"}${sizeText(Math.abs(day))} a day over the last ${Math.round(had / 86400)} days (log rotation counted in)`;

            if (day > 0 && free >= 0) {
                text += `, their disk is full in ${free / day > 3650 ? "years" : Math.floor(free / day) + " day(s)"} at that rate`;
            }

            return text;
        }

        if (!/^[0-9]+$/.test(info.logkb0 || "") || !(span >= 1800)) {
            return sizeText(size) + ", how fast they grow is known after a second answer half an hour later";
        }

        const hour = (size - before) / span * 3600;
        return `${sizeText(size)}, ${hour < 0 ? "-" : "+"}${sizeText(Math.abs(hour))} an hour now; what they gain in a week, log rotation counted in, is known in ${7 - Math.floor(had / 86400)} day(s)`;
    }

    // The WireGuard watchdog of a host: on, and of every interface it has
    // looked at how it is and how often it was brought back since the boot
    function wgWatch(info) {
        const list = (info.wgw || "-").split(",");

        if (list[0] !== "on") {
            return "";
        }

        if (list.length === 1) {
            return "on, no interface looked at yet";
        }

        return "on, " + list.slice(1).map((one) => {
            const [name, status, count, last, since, nokeep] = one.split(":");
            let how = "works";

            if (status === "failed") {
                how = `no handshake for ${age(Number(since))}, could not be brought back`;
            } else if (status === "stuck") {
                how = "no handshake, the watchdog is at it";
            } else if (status === "partly") {
                how = "a peer without a handshake, the others work";
            }

            if (Number(count) > 0) {
                how += `, brought back ${count} time(s) since the boot (last ${age(Number(last))} ago)`;
            }

            if (Number(nokeep) > 0) {
                how += `, ${nokeep} peer(s) without a keepalive`;
            }

            return `${name}: ${how}`;
        }).join("; ");
    }

    // A Xen dom0: the guest kernel compressions its loader unpacks itself;
    // a guest: what a deploy told it about its dom0, and whether the
    // hypervisor is still the one it was told for
    function xenLoader(info) {
        const spaced = (list) => list.split(",").join(", ");
        const version = (id) => (id || "").replace(/-[^-]*$/, "");
        const load = info.xload || "-";
        const told = (info.xtold || "-").split("/");

        if (load === "?") {
            return "not known which guest kernels it unpacks itself (libxenguest not found); guests unpack theirs";
        }

        if (load === "none") {
            return "unpacks no guest kernel itself; guests unpack theirs";
        }

        if (load !== "-") {
            return `unpacks ${spaced(load)} guest kernels itself (Xen ${version(info.xhv)}); guests keep those as packaged`;
        }

        if (told.length !== 3) {
            return "";
        }

        if (told[2] === info.xhv) {
            return `of ${told[0]} unpacks ${spaced(told[1])}: such kernels stay as packaged here`;
        }

        return `of ${told[0]} was Xen ${version(told[2])} when a deploy told, it is ${version(info.xhv)} now: kernels are unpacked here until the next deploy`;
    }

    function fact(list, label, value, mono) {
        if (!value) {
            return;
        }

        list.appendChild(el("dt", "", label));
        list.appendChild(el("dd", mono ? "mono" : "", value));
    }

    function openPanel(panel) {
        stopFollow();

        // The form of a host starts anew with each panel
        edit.dirty = false;

        // A host's key is looked at anew each time its panel opens
        if (panel.type === "host") {
            delete looked[panel.key];
        }

        state.panel = panel;
        renderPanel(true);
        renderFleet();
        liveWish();
    }

    function closePanel() {
        stopFollow();
        state.panel = null;
        $("panel").hidden = true;
        $("app").classList.remove("with-panel");
        renderFleet();
        liveWish();
    }

    // changed: the panel shows something else than before (not only news
    // of the same thing)
    function renderPanel(changed) {
        const panel = state.panel;
        $("panel").hidden = !panel;
        $("app").classList.toggle("with-panel", Boolean(panel));

        if (!panel) {
            return;
        }

        $("panel-back").hidden = panel.type !== "run";

        if (panel.type === "host") {
            // What is being typed into its line is not undone by news
            if (changed || !edit.dirty) {
                renderHost(panel.key);
            }
        } else if (panel.type === "hosts") {
            if (changed) {
                renderHostsFile();
            }
        } else if (panel.type === "keys") {
            renderKeys(changed);
        } else if (panel.type === "build") {
            if (changed) {
                renderBuild();
                showBuild(api("/api/build", {}));
            }
        } else if (panel.type === "settings") {
            if (changed) {
                renderSettings();
            }
        } else if (panel.type === "backups") {
            if (changed) {
                renderBackups(panel.key);
            }
        } else if (panel.type === "logs") {
            if (changed) {
                renderLogs(panel.key, panel.name || "");
            }
        } else if (panel.type === "runs") {
            renderRuns();
        } else if (changed) {
            renderRun(panel.id);
        } else {
            runHeading(panel.id);
        }
    }

    // What can be done with a host, in the order it is offered (the
    // details and the menu of the host)
    function offersFor(row) {
        const offer = ["refresh", "deploy", "run", "run_reboot"];

        // A guest that does not run: that first, the rest needs it running
        if (row.off) {
            offer.unshift("guest_start");
        }

        if ((row.info.rsched === "1" || row.info.pending === "1") && !isRebooting(row.key)) {
            offer.push("cancel_reboot");
        }

        if (row.info.waiting && row.info.waiting !== "-") {
            offer.push("start_waiting");
        }

        offer.push("backup", "release", "release_reboot");

        // The snapshot before a release upgrade, once the host has said
        if (row.snap === "on" || row.snap === "off") {
            offer.push(row.snap === "on" ? "snapshot_off" : "snapshot_on");
        }

        // The WireGuard watchdog, once the host has said whether it has
        // one; on a router it takes root, which no web has
        if (row.info.wgw && row.state !== "router") {
            offer.push(row.info.wgw.startsWith("on") ? "wg_watch_off" : "wg_watch_on");
        }

        offer.push("reboot", "reboot_force");
        return offer;
    }

    function renderHost(key) {
        const row = rowOf(key);
        const body = $("panel-body");

        if (!row) {
            closePanel();
            return;
        }

        const meta = state.data.meta;
        $("panel-title").textContent = row.name;
        body.replaceChildren();

        if (row.notes.length) {
            const notes = el("div", "panel-notes");

            for (const note of row.notes) {
                notes.appendChild(el("span", "note s" + note.sev, note.text));
            }

            body.appendChild(notes);
        }

        const actions = el("div", "panel-actions");

        for (const name of offersFor(row)) {
            const button = el("button", "btn" + (name === "reboot" || name === "reboot_force" ? " danger" : ""), LABELS[name]);
            button.type = "button";
            button.dataset.action = name;
            button.dataset.host = row.key;
            actions.appendChild(button);
        }

        body.appendChild(actions);
        body.appendChild(liveBox(row));

        const facts = el("dl", "facts");
        const opts = row.opts || {};
        let where = row.dest || "";

        if (where && meta.access === "gate") {
            where = meta.gate_user + "@" + where.replace(/^.*@/, "");
        }

        fact(facts, "Address", where + (opts.port ? " port " + opts.port : "") + (opts.via ? " via " + opts.via : ""), true);
        fact(facts, "System", row.system !== "-" ? row.system : "");
        fact(facts, "autoupgrade", row.version !== "-" ? row.version + (row.vsev === 1 ? `, older than ${meta.version} here`
            : (meta.version && newerVersion(row.version, meta.version) ? `, newer than ${meta.version}, the one deployed from here` : "")) : "not installed");
        const next = nextRun(row);
        fact(facts, "Daily run", row.sched && row.sched !== "-" ? row.sched + (next ? `, which is ${clock(next)} here, in ${span(next - now())}` : "") : "");
        fact(facts, "Last run", row.run_at ? `${stamp(row.run_at)}, ${row.run_res}` : row.run_res);
        fact(facts, "Up since", row.boot ? `${stamp(row.boot)} (${age(row.boot)})` : "");
        fact(facts, "Packages changed", row.pkgs ? `${stamp(row.pkgs)} (${age(row.pkgs)} ago)` : "");
        fact(facts, "Backup here", row.bk_at ? `${stamp(row.bk_at)} (${age(row.bk_at)} old)` : row.bk_txt);
        const kept = el("button", "btn quiet", "Browse and download");
        kept.type = "button";
        kept.dataset.backups = key;
        const keptAt = el("dd", "");
        keptAt.appendChild(kept);
        facts.append(el("dt", "", "Backups kept"), keptAt);
        fact(facts, "Xen loader", xenLoader(row.info));
        fact(facts, "WireGuard watchdog", wgWatch(row.info));
        fact(facts, "Arrays and pools", disksFact(row.info));
        fact(facts, "Logs", logsFact(row.info));
        const logs = el("button", "btn quiet", "Browse, copy and download");
        logs.type = "button";
        logs.dataset.logs = key;
        const logsAt = el("dd", "");
        logsAt.appendChild(logs);
        facts.append(el("dt", "", "Logs of autoupgrade"), logsAt);

        // Snapshots, as the terminal's details say them: the setting, the
        // latest ones, the way back
        (row.snaps || []).forEach(([label, text], index) => {
            fact(facts, index === 0 ? "Snapshots" : " ", (label ? label + ": " : "") + text, !label || label === "Roll back");
        });
        fact(facts, "Time zone", row.info.tz ? `${row.info.tz}${row.info.tzoff ? " (" + row.info.tzoff + ")" : ""}` : "");
        const gateWords = {
            ok: "works (its last test from here went through)",
            fail: "set up, but its last test from here failed",
            yes: "set up, not tested from here yet",
            no: "not set up",
        };
        const gateUser = row.info.gate && row.info.gate !== "-" ? ", user " + row.info.gate : "";
        fact(facts, "Restricted way in", gateWords[row.gate] ? gateWords[row.gate] + gateUser : "");
        fact(facts, "Groups", opts.group || "");
        fact(facts, "Tags", tagsOf(row).join(", "));
        fact(facts, "Runs on", opts.on || "");
        fact(facts, "Asked", row.asof !== "-" ? row.asof : "never");
        body.appendChild(facts);
        body.appendChild(hostEditPart(row));
        body.appendChild(hostKeyPart(row));

        const keys = Object.keys(row.info).sort();

        if (keys.length) {
            const more = el("details", "more");
            more.open = state.moreOpen;
            more.addEventListener("toggle", () => {
                state.moreOpen = more.open;
            });
            more.appendChild(el("summary", "", "Everything the host said"));
            const raw = el("dl", "facts");

            for (const name of keys) {
                fact(raw, name, row.info[name], true);
            }

            more.appendChild(raw);
            body.appendChild(more);
        }
    }

    // --- live measurements ----------------------------------------------------------------

    // The page says which hosts it shows (the one of the panel, and in the
    // live view the first ones on screen); the control center measures
    // those and sends what it gets over a stream of its own. Nothing is
    // measured for a page nobody looks at.
    const live = {
        tab: "",
        source: null,
        rows: false,
        wish: "",
        sent: 0,
        max: 8,
        // host: its samples, the oldest first, an hour at most
        samples: new Map(),
        box: null,
        boxHost: "",
        opened: 0,
        // Every interface in the panel, not only the four busiest
        allNets: false,
        allGuests: false,
        // WireGuard interfaces whose peers are shown ("host/wg0"), and
        // what each host said of its peers: { got, data, error, busy }
        wgOpen: new Set(),
        wgPeers: new Map(),
    };
    const SVG = "http://www.w3.org/2000/svg";
    // The first version whose hosts can be measured
    const LIVE_SINCE = "0.9.34";

    function svg(tag, attrs) {
        const node = document.createElementNS(SVG, tag);

        for (const [name, value] of Object.entries(attrs || {})) {
            node.setAttribute(name, value);
        }

        return node;
    }

    function liveStop() {
        if (live.source) {
            live.source.close();
            live.source = null;
        }

        live.wish = "";
    }

    function narrow() {
        return window.matchMedia("(max-width: 62rem)").matches;
    }

    // The hosts of the live view: the first ones on screen, no more than
    // the control center measures at once
    function liveRows() {
        const out = [];

        if (!live.rows || narrow() || state.view !== "fleet") {
            return out;
        }

        for (const node of $("fleet").querySelectorAll(".row.host")) {
            const box = node.getBoundingClientRect();

            if (box.bottom > 0 && box.top < window.innerHeight) {
                out.push(node.dataset.key);
            }

            if (out.length >= live.max) {
                break;
            }
        }

        return out;
    }

    // Tell the control center what this page shows, when that changed and
    // now and then (it forgets a page that says nothing)
    function liveWish() {
        const seen = !document.hidden && state.data && !$("app").hidden;
        const panel = seen && state.panel && state.panel.type === "host" ? state.panel.key : "";
        const rows = seen ? liveRows() : [];
        const dash = seen && state.view === "dash" ? state.dash.hosts : [];
        const along = panel ? alongOf(panel) : [];

        if (!panel && !rows.length && !dash.length) {
            liveStop();
            return;
        }

        const wish = JSON.stringify([panel, rows, dash, along]);

        if (wish !== live.wish || Date.now() - live.sent > 20000) {
            live.wish = wish;
            live.sent = Date.now();
            api("/api/watch", { tab: live.tab, panel, rows, dash, with: along }).then((answer) => {
                if (answer.ok && answer.data.max) {
                    live.max = answer.data.max;
                }
            });
        }

        if (live.source) {
            return;
        }

        const source = new EventSource("/api/metrics?tab=" + live.tab);
        live.source = source;
        // A stream that starts (again) gets what is kept from its start
        source.onopen = () => live.samples.clear();
        source.addEventListener("metrics", (event) => {
            const data = JSON.parse(event.data);
            const list = live.samples.get(data.host) || [];
            const last = list.length ? list[list.length - 1].seq : 0;

            for (const sample of data.samples) {
                if (sample.seq > last) {
                    list.push(sample);
                }
            }

            while (list.length && list[0].at < list[list.length - 1].at - 3600) {
                list.shift();
            }

            live.samples.set(data.host, list);
            paintLive(data.host);
        });
        source.addEventListener("auth", liveStop);
    }

    function latest(host) {
        const list = live.samples.get(host) || [];
        return list.length ? list[list.length - 1] : null;
    }

    // Seconds without a measurement after which a host counts as silent
    function silentAfter(step) {
        return Math.max(20, 4 * step);
    }

    function percent(value) {
        return value === undefined ? "-" : Math.round(value) + "%";
    }

    // "840 bit/s", "15 kbit/s", "2.1 Mbit/s" for bytes a second
    function rate(bytes) {
        const bits = bytes * 8;

        if (bits >= 1e9) {
            return (bits / 1e9).toFixed(1) + " Gbit/s";
        }

        if (bits >= 1e6) {
            return (bits / 1e6).toFixed(1) + " Mbit/s";
        }

        return bits >= 1000 ? Math.round(bits / 1000) + " kbit/s" : Math.round(bits) + " bit/s";
    }

    // How full something is: a bar of a hundred parts
    function meter(value, cls) {
        const node = svg("svg", { viewBox: "0 0 100 6", preserveAspectRatio: "none", class: "meter " + (cls || ""), "aria-hidden": "true" });
        node.appendChild(svg("rect", { class: "meter-back", width: 100, height: 6 }));
        node.appendChild(svg("rect", { class: "meter-fill", width: Math.max(0, Math.min(100, value || 0)), height: 6 }));
        return node;
    }

    function fullTone(value, warn, bad) {
        return value >= bad ? "t-2" : (value >= warn ? "t-1" : "");
    }

    // The colour of a file system of disksOf: none when it is read-only
    function diskTone(disk) {
        return disk[2] ? "" : fullTone(disk[1], 90, 97);
    }

    // The last SPAN seconds as lines that move to the left, from 0 at the
    // bottom to TOP: one line for each of SERIES ([pick(sample), class]),
    // the first with the area under it when AREA. A gap in the
    // measurements is a gap in the line
    function graph(list, series, spanOf, top, gap, area) {
        const width = 300;
        const height = 56;
        const end = now();
        const node = svg("svg", { viewBox: `0 0 ${width} ${height}`, preserveAspectRatio: "none", class: "graph", "aria-hidden": "true" });
        node.appendChild(svg("line", { class: "graph-mid", x1: 0, x2: width, y1: height / 2, y2: height / 2 }));

        series.forEach(([pick, cls], index) => {
            let part = [];
            let before = 0;

            const draw = () => {
                if (part.length > 1) {
                    const first = part[0].split(",")[0];
                    const last = part[part.length - 1].split(",")[0];

                    if (area && index === 0) {
                        node.appendChild(svg("polygon", { class: "graph-area", points: `${first},${height} ${part.join(" ")} ${last},${height}` }));
                    }

                    node.appendChild(svg("polyline", { class: "graph-line " + cls, points: part.join(" ") }));
                }

                part = [];
            };

            for (const sample of list) {
                const value = pick(sample);

                if (value === undefined || sample.at < end - spanOf) {
                    continue;
                }

                if (before && sample.at - before > gap) {
                    draw();
                }

                const x = width - (end - sample.at) / spanOf * width;
                const y = height - 1 - Math.min(value, top) / top * (height - 2);
                part.push(x.toFixed(1) + "," + y.toFixed(1));
                before = sample.at;
            }

            draw();
        });

        return node;
    }

    // "412 MB", "1.3 GB", "2.4 TB" for a number of KiB of a disk
    function diskSize(kib) {
        const units = [["TB", 1024 * 1024 * 1024], ["GB", 1024 * 1024], ["MB", 1024]];

        for (const [unit, size] of units) {
            if (kib >= size) {
                const value = kib / size;
                return (value >= 100 ? Math.round(value) : value.toFixed(1)) + " " + unit;
            }
        }

        return Math.round(kib) + " KB";
    }

    // "34 GB used, 16 GB free of 50 GB" for a file system of a sample, or
    // "" when the host does not say (before 0.9.36)
    function diskRoom(sample, mount) {
        const size = (sample.dsize || {})[mount];
        const used = (sample.dused || {})[mount];
        const free = (sample.dfree || {})[mount];

        if (size === undefined || free === undefined) {
            return "";
        }

        return (used === undefined ? "" : diskSize(used) + " used, ") + `${diskSize(free)} free of ${diskSize(size)}`;
    }

    // The file systems of a sample as [mount, percent, read-only]: the
    // ones that can fill first, and of them the fullest first. One that
    // is mounted read-only does not fill: it is never the fullest one and
    // gets no colour
    function disksOf(sample) {
        const fixed = sample.dro || {};

        return Object.entries(sample.disk || {})
            .map(([mount, full]) => [mount, full, Boolean(fixed[mount])])
            .sort((a, b) => (a[2] - b[2]) || (b[1] - a[1]));
    }

    // The guests of a Xen dom0 from its newest measurements SAMPLE: the
    // dom0 itself first, then by name. What goes over the network devices
    // and disks of a guest is seen by the host that serves them, the dom0
    // or a driver domain, under the id of the guest: OTHERS are the
    // newest measurements of the driver domains. busy is the part of its
    // own processors a guest uses, cpu the percent of one processor
    function guestsOf(sample, others) {
        const ids = sample.xid || {};
        const sources = [sample].concat(others || []);
        const sum = (kind, id) => {
            let total;

            for (const one of sources) {
                const value = (one[kind] || {})[id];

                if (value !== undefined) {
                    total = (total || 0) + value;
                }
            }

            return total;
        };
        const order = (a, b) => ((b === "Domain-0") - (a === "Domain-0")) || a.localeCompare(b, undefined, { numeric: true });

        return Object.keys(ids).sort(order).map((name) => {
            const id = String(ids[name]);
            const vcpus = (sample.xvc || {})[name] || 1;
            const cpu = (sample.xcpu || {})[name];

            return {
                name,
                id: ids[name],
                state: (sample.xst || {})[name] || 0,
                vcpus,
                mem: (sample.xmem || {})[name],
                cpu,
                busy: cpu === undefined ? undefined : Math.min(100, cpu / vcpus),
                rx: sum("vrx", id),
                tx: sum("vtx", id),
                rd: sum("vrd", id),
                wr: sum("vwr", id),
            };
        });
    }

    // What a backup does with a part of a host that is ticked ON, whose
    // backup was made AT (0: never) and may get DAYS old, at the time NOW:
    // [taken, words]
    function takeDoes(on, at, days, now, medium) {
        if (!on) {
            return [false, "left out"];
        }

        if (!at) {
            return [true, "taken: no backup yet"];
        }

        const old = now - at;
        const words = old < 7200 ? `${Math.floor(old / 60)} min` : (old < 172800 ? `${Math.floor(old / 3600)} h` : `${Math.floor(old / 86400)} days`);

        if (old >= days * 86400) {
            return [true, `taken: backup ${words} old` + (medium ? ", sent if changed" : "")];
        }

        return [false, `skipped: backup ${words} old`];
    }

    // The driver domains a dom0 names in the deps word of its info,
    // "GUEST:DOMAIN+~DOMAIN,GUEST:DOMAIN" (~: the network only)
    function backendsOf(deps) {
        const names = new Set();

        for (const one of (deps || "").split(",")) {
            for (const name of (one.split(":")[1] || "").split("+")) {
                if (name.replace(/^~/, "")) {
                    names.add(name.replace(/^~/, ""));
                }
            }
        }

        return [...names];
    }

    // Of the guests the ones to show while the list is folded: the three
    // that use the most processor time, and every one that is paused,
    // shut down, crashed or dying; in the order they came in
    function guestsFolded(guests) {
        const busiest = guests.filter((one) => one.cpu !== undefined).sort((a, b) => b.cpu - a.cpu).slice(0, 3);

        return guests.filter((one) => one.state >= 3 || busiest.includes(one));
    }

    // The WireGuard interfaces of a sample: every one the host has
    // (wgup, from 0.9.41) and the ones its watchdog looks after
    function wgNames(sample) {
        return [...new Set([...Object.keys(sample.wgup || {}), ...Object.keys(sample.wg || {}), ...Object.keys(sample.wgs || {})])]
            .sort((a, b) => a.localeCompare(b, undefined, { numeric: true }));
    }

    // What there is to say of a WireGuard interface, and how bad it is:
    // [words, "" or t-1 or t-2]. Whether it is up comes from the host
    // itself; its peers and what the watchdog says only where that is on
    function wgState(sample, name) {
        const up = (sample.wgup || {})[name];
        const status = (sample.wgs || {})[name];
        const peers = (sample.wgp || {})[name];
        const fresh = (sample.wgf || {})[name];

        if (up === 0) {
            return ["down", "t-2"];
        }

        const answer = peers === undefined ? ""
            : (peers === 0 ? "no peers" : (fresh === peers ? (peers === 1 ? "its peer answers" : `all ${peers} peers answer`) : `${fresh} of ${peers} peers answer`));

        if (status === undefined) {
            return [up === 1 ? "up" : "", ""];
        }

        if (status === 3) {
            return ["no peer answers, the watchdog could not bring it back", "t-2"];
        }

        if (status === 2) {
            return ["no peer answers, the watchdog is at it", "t-2"];
        }

        if (status === 1) {
            return [`up, ${answer || "some peers do not answer"}`, "t-1"];
        }

        return [`up${answer ? ", " + answer : ""}`, ""];
    }

    // What a host said of its WireGuard peers, asked again when it is
    // older than 30 s (the watchdog looks once a minute)
    function wgPeersOf(host) {
        const had = live.wgPeers.get(host);

        if (!had || (!had.busy && Date.now() / 1000 - had.got > 30)) {
            const asking = Object.assign({}, had || {}, { busy: true, got: (had || {}).got || 0 });
            live.wgPeers.set(host, asking);
            api("/api/wg", { host }).then((answer) => {
                live.wgPeers.set(host, answer.ok
                    ? { got: Date.now() / 1000, data: answer.data, busy: false }
                    : { got: Date.now() / 1000, data: (had || {}).data, error: answer.data.error || "no answer", busy: false });
                paintPanel();
            });
            return asking;
        }

        return had;
    }

    // A length of time as wg says it: "1 minute, 40 seconds"
    function wgSpan(seconds) {
        const parts = [];
        let left = Math.max(0, Math.floor(seconds));

        for (const [size, word] of [[86400, "day"], [3600, "hour"], [60, "minute"], [1, "second"]]) {
            const n = Math.floor(left / size);
            left -= n * size;

            if (n || (size === 1 && !parts.length)) {
                parts.push(`${n} ${word}${n === 1 ? "" : "s"}`);
            }
        }

        return parts.join(", ");
    }

    // Bytes as wg says them: 1.95 KiB, 3.40 MiB
    function wgBytes(n) {
        const units = ["B", "KiB", "MiB", "GiB", "TiB"];
        let value = n;
        let unit = 0;

        while (value >= 1024 && unit < units.length - 1) {
            value /= 1024;
            unit++;
        }

        return unit ? `${value.toFixed(2)} ${units[unit]}` : `${n} B`;
    }

    // One WireGuard interface and its peers, laid out as "wg show" has
    // them, with how old that is
    function wgShow(host, name) {
        const box = el("div", "wg-show");
        const had = wgPeersOf(host);
        const data = had && had.data;
        const one = data && data.ifs && data.ifs[name];
        // The time on the host now: as it said, and since it said it
        const hostNow = data ? data.at + Math.max(0, Date.now() / 1000 - had.got) : 0;
        const pair = (parent, key, value, tone) => {
            const row = el("div", "wg-row");
            row.appendChild(el("span", "wg-key", key));
            row.appendChild(el("span", "mono " + (tone || ""), value));
            parent.appendChild(row);
        };
        const head = (word, value) => {
            const row = el("div", "wg-head");
            row.appendChild(el("span", "wg-word", word));
            row.appendChild(el("span", "mono", value));
            box.appendChild(row);
        };

        if (had && had.error) {
            box.appendChild(el("p", "t-1", had.error));
        }

        if (!one) {
            if (!had || had.busy) {
                box.appendChild(el("p", "dim", "asking the host..."));
            } else if (!had.error) {
                box.appendChild(el("p", "dim", "The watchdog has not written its peers down yet: it does so at its next look, within a minute (from 0.9.57 on the host)."));
            }

            return box;
        }

        head("interface:", name);
        const own = el("div", "wg-pairs");
        pair(own, "public key", one.key);
        pair(own, "listening port", String(one.port));
        box.appendChild(own);

        // The newest handshake first, as wg orders them
        [...one.peers].sort((a, b) => b.handshake - a.handshake).forEach((peer) => {
            head("peer:", peer.key);
            const rows = el("div", "wg-pairs");

            if (peer.endpoint) {
                pair(rows, "endpoint", peer.endpoint);
            }

            pair(rows, "allowed ips", peer.allowed.length ? peer.allowed.join(", ") : "(none)");

            if (peer.handshake) {
                const age = hostNow - peer.handshake;
                pair(rows, "latest handshake", `${wgSpan(age)} ago`, age > 180 ? "t-1" : "");
            } else {
                pair(rows, "latest handshake", "none yet", "t-1");
            }

            if (peer.rx || peer.tx) {
                pair(rows, "transfer", `${wgBytes(peer.rx)} received, ${wgBytes(peer.tx)} sent`);
            }

            if (peer.keepalive) {
                pair(rows, "persistent keepalive", `every ${wgSpan(peer.keepalive)}`);
            }

            box.appendChild(rows);
        });

        if (one.looked) {
            box.appendChild(el("p", "wg-note", `As the watchdog saw it ${span(Math.max(0, hostNow - one.looked))} ago; it looks once a minute. Transfer is as of then, the handshake ages are now.`));
        }

        return box;
    }

    // By name, numbers in a name by their value (eth2 before eth10)
    function byName(a, b) {
        return a.localeCompare(b, undefined, { numeric: true });
    }

    // The network interfaces of a host, the ones with the most traffic
    // in the last five minutes first (by name where there is none)
    function busyInterfaces(list) {
        const sums = new Map();
        const from = now() - 300;

        for (const sample of list) {
            if (sample.at < from) {
                continue;
            }

            for (const name of Object.keys(sample.rx || {})) {
                sums.set(name, (sums.get(name) || 0) + sample.rx[name] + ((sample.tx || {})[name] || 0));
            }
        }

        return [...sums.keys()].sort((a, b) => sums.get(b) - sums.get(a) || a.localeCompare(b));
    }

    // One interface: its name, what goes in and out right now, and both
    // as lines of the last five minutes on a scale of its own
    function netLine(list, sample, name, spanOf, gap) {
        const node = el("div", "net");
        const head = el("div", "net-head");
        const from = now() - (spanOf || 300);
        let peak = 0;

        for (const one of list) {
            if (one.at >= from) {
                peak = Math.max(peak, (one.rx || {})[name] || 0, (one.tx || {})[name] || 0);
            }
        }

        head.appendChild(el("span", "mono net-name", name));
        head.appendChild(el("span", "mono dim net-peak", "top " + rate(peak)));
        node.appendChild(head);
        // Under the name, in columns that are the same for every
        // interface: what comes in, what goes out
        const going = el("div", "mono net-now");
        going.appendChild(el("span", "net-in", "in"));
        going.appendChild(el("span", "net-in net-value", rate((sample.rx || {})[name] || 0)));
        going.appendChild(el("span", "net-out", "out"));
        going.appendChild(el("span", "net-out net-value", rate((sample.tx || {})[name] || 0)));
        node.appendChild(going);
        const lines = graph(list, [[(one) => (one.rx || {})[name], "is-in"], [(one) => (one.tx || {})[name], "is-out"]], spanOf || 300, Math.max(peak, 125), gap || 15, false);
        lines.classList.add("graph-net");
        node.appendChild(lines);
        return node;
    }

    // A percentage with its line of the last SPAN seconds (five minutes
    // unless said)
    function gauge(label, value, list, pick, tone, spanOf, gap) {
        const node = el("div", "gauge");
        const head = el("div", "gauge-head");
        head.appendChild(el("span", "gauge-name", label));
        head.appendChild(el("span", "gauge-value " + (tone || ""), percent(value)));
        node.appendChild(head);
        node.appendChild(graph(list, [[pick, ""]], spanOf || 300, 100, gap || 15, true));
        return node;
    }

    function liveFact(list, label, nodes, cls) {
        if (!nodes.length) {
            return;
        }

        list.appendChild(el("dt", cls || "", label));
        const value = el("dd", "live-lines" + (cls ? " " + cls : ""));
        value.append(...nodes);
        list.appendChild(value);
    }

    // The live part of a host's panel. It is one node for as long as the
    // panel shows the host, so news of the host do not make it flicker
    function liveBox(row) {
        if (!live.box || live.boxHost !== row.key) {
            live.box = el("section", "livebox");
            live.boxHost = row.key;
            live.opened = Date.now();
            // The box is drawn anew every second: one listener on it,
            // not one on a button that is gone by then
            live.box.addEventListener("click", (event) => {
                if (event.target.closest && event.target.closest(".nets-more")) {
                    live.allNets = !live.allNets;
                    paintPanel();
                }

                if (event.target.closest && event.target.closest(".guests-more")) {
                    live.allGuests = !live.allGuests;
                    paintPanel();
                }

                const wg = event.target.closest && event.target.closest(".wg-more");

                if (wg) {
                    const key = live.boxHost + "/" + wg.dataset.wg;

                    if (live.wgOpen.has(key)) {
                        live.wgOpen.delete(key);
                    } else {
                        live.wgOpen.add(key);
                    }

                    paintPanel();
                }
            });
        }

        paintPanel();
        return live.box;
    }

    // The driver domains of a dom0 that are hosts here: they are measured
    // along with it, for what its guests send and store through them
    function alongOf(key) {
        const row = rowOf(key);
        const backends = backendsOf(row && row.info ? row.info.deps : "");

        if (!backends.length) {
            return [];
        }

        return hosts().filter((one) => one.key !== key && (one.path || []).includes(key)
            && backends.some((name) => one.name === name || one.name.split(".")[0] === name)).map((one) => one.key).slice(0, 8);
    }

    // "4.0 MB/s" for bytes a second of a disk
    function bytesRate(bytes) {
        return diskSize(bytes / 1024) + "/s";
    }

    // What a Xen dom0 calls the state of a guest, and its colour
    const GUEST_STATES = [["", ""], ["", ""], ["", ""], ["paused", "t-1"], ["shut down", "t-1"], ["crashed", "t-2"], ["dying", "t-1"]];

    // The guests of a dom0 and its processors and memory in a sentence:
    // "11 guests, CPU 3.4 of 16, 47.5 GB of 63.9 GB given, 2.1 GB free"
    function guestsWords(sample, all) {
        const guests = all.filter((one) => one.name !== "Domain-0");
        const words = [`${guests.length} guest${guests.length === 1 ? "" : "s"}`];
        const cpu = all.reduce((total, one) => total + (one.cpu || 0), 0) / 100;
        const given = all.reduce((total, one) => total + (one.mem || 0), 0);

        if (all.some((one) => one.cpu !== undefined)) {
            words.push(`CPU ${cpu.toFixed(1)}` + (sample.xcpus ? ` of ${sample.xcpus}` : ""));
        }

        if (sample.xtot) {
            words.push(`${diskSize(given * 1024)} of ${diskSize(sample.xtot * 1024)} given, ${diskSize((sample.xfree || 0) * 1024)} free`);
        }

        return words.join(", ");
    }

    // One guest in a line: its name, how busy its processors are, its
    // memory, and what goes over its network devices and disks
    function guestLine(one) {
        const line = el("div", "guest");
        const name = el("span", "mono guest-name", one.name === "Domain-0" ? "dom0" : one.name);
        const [word, tone] = GUEST_STATES[one.state] || ["", ""];
        line.appendChild(name);

        if (word) {
            name.appendChild(el("span", "guest-state " + tone, word));
        }

        const cpu = el("span", "guest-cpu");
        cpu.appendChild(meter(one.busy, ""));
        cpu.appendChild(el("span", "mono", percent(one.busy)));
        cpu.title = one.cpu === undefined
            ? "no number yet: it takes two looks of the dom0"
            : `${Math.round(one.cpu)}% of one processor, it has ${one.vcpus}`;
        line.appendChild(cpu);
        line.appendChild(el("span", "mono guest-mem", one.mem === undefined ? "-" : diskSize(one.mem * 1024)));
        const net = el("span", "mono guest-io");
        const disk = el("span", "mono guest-io");

        if (one.rx !== undefined) {
            net.append(el("span", "net-in", "in"), el("span", "net-in net-value", rate(one.rx)), el("span", "net-out", "out"), el("span", "net-out net-value", rate(one.tx || 0)));
        }

        if (one.rd !== undefined) {
            disk.append(el("span", "dim", "rd"), el("span", "net-value", bytesRate(one.rd)), el("span", "dim", "wr"), el("span", "net-value", bytesRate(one.wr || 0)));
            disk.title = "what it reads from its disks and writes to them";
        }

        net.title = "what it receives over the network and sends";
        line.append(el("span", "guest-break"), net, disk);
        return line;
    }

    // The guests of a dom0 in its panel: a sentence, and under it the
    // busiest three and the ones that are not running, or all of them
    function guestsBox(key, sample) {
        const node = el("div", "guests");
        const row = rowOf(key);

        if (!sample.xid) {
            if (row && /Xen dom0/.test(row.system || "")) {
                node.appendChild(el("p", "dim guests-hint", "No numbers of the guests: they come from the autoupgrade-xen service of the dom0, with 0.9.46 or newer there."));
            }

            return node;
        }

        const along = alongOf(key);
        const others = along.map(latest).filter((one) => one && Math.abs(sample.at - one.at) < 30);
        const all = guestsOf(sample, others);
        const shown = live.allGuests || all.length <= 5 ? all : guestsFolded(all);
        const head = el("div", "nets-head");
        const words = el("span", "guests-words");
        words.appendChild(el("span", "gauge-name", "Guests"));
        words.appendChild(el("span", "mono", guestsWords(sample, all)));
        head.appendChild(words);

        if (all.length > 5) {
            const more = el("button", "btn quiet guests-more", live.allGuests ? "the busiest" : `all ${all.length}`);
            more.type = "button";
            head.appendChild(more);
        }

        node.appendChild(head);
        shown.forEach((one) => node.appendChild(guestLine(one)));

        if (live.allGuests || all.length <= 5) {
            const backends = backendsOf(row && row.info ? row.info.deps : "");
            const missing = backends.filter((name) => !along.some((host) => {
                const other = rowOf(host);
                return other && (other.name === name || other.name.split(".")[0] === name);
            }));
            let hint = "";

            if (along.length) {
                hint = "Network and disks as the hosts that serve them see it: here and " + along.map((host) => (rowOf(host) || {}).name || host).join(", ") + ".";
            }

            if (missing.length) {
                hint += (hint ? " " : "") + `Not measured: ${missing.join(", ")} (no host here), so what its guests send or store through it is not shown.`;
            }

            if (hint) {
                node.appendChild(el("p", "dim guests-hint", hint));
            }
        }

        return node;
    }

    function paintPanel() {
        const panel = state.panel;

        if (!live.box || !panel || panel.type !== "host" || panel.key !== live.boxHost || !state.data) {
            return;
        }

        const row = rowOf(panel.key);
        const step = Number(state.data.meta.watch_step) || 2;
        const list = live.samples.get(panel.key) || [];
        const sample = latest(panel.key);
        const head = el("div", "livebox-head");
        head.appendChild(el("h3", "", "Live"));
        const quiet = sample ? now() - sample.at : (Date.now() - live.opened) / 1000;
        const silent = quiet > silentAfter(step);
        live.box.classList.toggle("is-silent", silent);

        if (!sample) {
            const old = row && row.version && row.version !== "-" && newerVersion(LIVE_SINCE, row.version);
            let words = "asking the host...";

            if (old) {
                words = `needs autoupgrade ${LIVE_SINCE} or newer on the host: a deploy brings it`;
            } else if (silent) {
                words = "no measurements: is the host reachable, and deployed to since " + LIVE_SINCE + "?";
            }

            head.appendChild(el("span", old || silent ? "t-1" : "dim", words));
            live.box.replaceChildren(head);
            return;
        }

        head.appendChild(el("span", silent ? "t-1" : "dim", silent
            ? `no measurements for ${span(quiet)}`
            : `every ${step} s, the last five minutes`));
        const gauges = el("div", "gauges");
        gauges.appendChild(gauge("CPU", sample.cpu, list, (one) => one.cpu, ""));
        gauges.appendChild(gauge("Memory", sample.mem, list, (one) => one.mem, fullTone(sample.mem || 0, 90, 97)));
        const facts = el("dl", "facts");

        if (sample.load1 !== undefined) {
            liveFact(facts, "Load", [el("span", "mono", sample.load1.toFixed(2) + (sample.swap ? `, swap ${percent(sample.swap)} used` : ""))]);
        }

        liveFact(facts, "Disks", disksOf(sample).map((disk) => {
            const [mount, full, fixed] = disk;
            const line = el("span", "live-line");
            line.appendChild(meter(full, diskTone(disk)));
            line.appendChild(el("span", "mono " + diskTone(disk), percent(full)));
            line.appendChild(el("span", "mono", mount));
            const room = diskRoom(sample, mount);

            if (room || fixed) {
                line.appendChild(el("span", "mono dim", [room, fixed ? "read-only" : ""].filter(Boolean).join(", ")));
            }

            return line;
        }));
        liveFact(facts, "WireGuard", wgNames(sample).map((name) => {
            const block = el("div", "wg-if");
            const line = el("span", "live-line");
            const [words, tone] = wgState(sample, name);
            line.appendChild(el("span", "mono wg-name", name));
            line.appendChild(el("span", tone || "t-good", words));
            const quietFor = (sample.wg || {})[name];
            const watched = (sample.wgs || {})[name] !== undefined || quietFor !== undefined;

            if (quietFor !== undefined) {
                line.appendChild(el("span", "mono " + (quietFor > 180 ? "t-1" : "dim"), `handshake ${span(quietFor)} ago`));
                const most = Math.max(300, ...list.map((one) => (one.wg || {})[name] || 0));
                const hour = graph(list, [[(one) => (one.wg || {})[name], ""]], 3600, most, 90, false);
                hour.classList.add("graph-small");
                line.appendChild(hour);
            }

            block.appendChild(line);

            // Its peers as "wg show" has them: the watchdog writes them
            // down, wg itself needs root
            if (watched) {
                const open = live.wgOpen.has(panel.key + "/" + name);
                const peers = (sample.wgp || {})[name];
                const more = el("button", "btn quiet wg-more", open ? "Hide peers" : (peers ? `Show ${peers === 1 ? "the peer" : `all ${peers} peers`}` : "Show peers"));
                more.type = "button";
                more.dataset.wg = name;
                more.setAttribute("aria-expanded", open ? "true" : "false");
                block.appendChild(more);

                if (open) {
                    block.appendChild(wgShow(panel.key, name));
                }
            } else if ((sample.wgup || {})[name] === 1) {
                block.appendChild(el("span", "wg-note", "Its peers are shown once the WireGuard watchdog is on (w)."));
            }

            return block;
        }), "fact-wide");
        // The network: every interface a graph, by name. Of many, the
        // four with the most traffic unless all are asked for
        const busy = busyInterfaces(list);
        const ifs = busy;
        const nets = el("div", "nets");

        if (ifs.length) {
            const title = el("div", "nets-head");
            title.appendChild(el("span", "gauge-name", "Network"));

            if (ifs.length > 4) {
                const more = el("button", "btn quiet nets-more", live.allNets ? "the four busiest" : `all ${ifs.length}`);
                more.type = "button";
                title.appendChild(more);
            }

            nets.appendChild(title);
            busy.slice(0, live.allNets ? busy.length : 4).sort(byName).forEach((name) => nets.appendChild(netLine(list, sample, name)));
        }

        live.box.replaceChildren(head, gauges, guestsBox(panel.key, sample), nets, facts);
    }

    // CPU, memory and the fullest disk of a host, for its row in the
    // live view; null for a host that is not measured
    function rowMeters(key) {
        const sample = live.rows ? latest(key) : null;

        if (!sample) {
            return null;
        }

        const step = Number(state.data.meta.watch_step_rows) || 5;
        const node = el("span", "meters");
        node.dataset.meters = key;

        if (now() - sample.at > silentAfter(step)) {
            node.classList.add("is-silent");
            node.title = `no measurements for ${span(now() - sample.at)}`;
        }

        for (const [label, value, tone] of [["cpu", sample.cpu, ""], ["mem", sample.mem, fullTone(sample.mem || 0, 90, 97)]]) {
            if (value !== undefined) {
                node.appendChild(el("span", "meters-name", label));
                node.appendChild(meter(value, tone));
                node.appendChild(el("span", "meters-value " + tone, percent(value)));
            }
        }

        const disks = disksOf(sample);

        if (disks.length) {
            const tone = diskTone(disks[0]);
            const full = el("span", "meters-value " + tone, percent(disks[0][1]));
            const room = diskRoom(sample, disks[0][0]);
            full.title = (disks[0][2] ? "read-only, the only kind there is: " : "the fullest file system: ") + disks[0][0] + (room ? ", " + room : "");
            node.appendChild(el("span", "meters-name", "disk"));
            node.appendChild(full);
        }

        return node;
    }

    // New measurements of a host: its panel, its row and its tile
    function paintLive(host) {
        if (state.panel && state.panel.type === "host" && state.panel.key === host) {
            paintPanel();
        }

        paintRow(host);
        paintTile(host);
    }

    // --- the dashboard -------------------------------------------------------------------

    // The hosts a user chose, a tile each, measured for as long as the
    // dashboard is shown. A tile is one node per host, filled anew when
    // there is news of the host
    const tiles = new Map();

    function showView() {
        const dash = state.view === "dash";
        $("view-fleet").hidden = dash;
        $("view-dash").hidden = !dash;
        $("btn-dash").setAttribute("aria-pressed", String(dash));
        $("btn-live").hidden = dash;
        renderDash();

        if (state.data) {
            liveWish();
        }
    }

    function toggleView() {
        state.view = state.view === "dash" ? "fleet" : "dash";
        showView();
    }

    function renderDash() {
        if (state.view !== "dash" || !state.data) {
            return;
        }

        const shown = state.dash.hosts.filter((key) => rowOf(key));
        const step = Number(state.data.meta.watch_step_rows) || 5;
        $("dash-count").textContent = shown.length
            ? `${shown.length} ${shown.length === 1 ? "host" : "hosts"}, measured every ${step} s, the lines go back up to an hour` : "";
        $("dash-start").checked = state.dash.start;
        $("dash-empty").hidden = shown.length > 0;

        for (const key of [...tiles.keys()]) {
            if (!shown.includes(key)) {
                tiles.delete(key);
            }
        }

        for (const key of shown) {
            if (!tiles.has(key)) {
                tiles.set(key, el("article", "tile"));
            }
        }

        $("dash-grid").replaceChildren(...shown.map((key) => tiles.get(key)));
        shown.forEach(paintTile);
    }

    function paintTile(key) {
        const node = tiles.get(key);
        const row = rowOf(key);

        if (!node || !row || state.view !== "dash") {
            return;
        }

        const step = Number(state.data.meta.watch_step_rows) || 5;
        const list = live.samples.get(key) || [];
        const sample = latest(key);
        const busy = busyOf(key);
        node.className = `tile sev-${row.sev}`;
        node.classList.toggle("asked-never", row.state === "unknown");
        node.classList.toggle("is-running", row.info.running === "1");
        node.classList.toggle("is-busy", Boolean(busy));
        const head = el("div", "tile-head");
        head.appendChild(el("span", "node"));
        const name = el("button", "name", row.name);
        name.type = "button";
        name.dataset.tile = key;
        name.title = "The details of " + row.name;
        head.appendChild(name);
        const system = row.os && row.os !== "-" ? row.os : (row.system !== "-" ? row.system.replace(/ *[(,].*$/, "") : "");
        // Two guests may have one name: the host it runs on tells them apart
        const where = (row.opts || {}).on ? `on ${row.opts.on.replace(/\..*/, "")}` : "";
        head.appendChild(el("span", "dim tile-system", [where, system, row.boot ? `up ${age(row.boot)}` : ""].filter(Boolean).join(", ")));
        const parts = [head];

        if (!sample) {
            const old = row.version && row.version !== "-" && newerVersion(LIVE_SINCE, row.version);
            parts.push(el("p", old ? "t-1 tile-words" : "dim tile-words",
                old ? `needs autoupgrade ${LIVE_SINCE} or newer for measurements: a deploy brings it` : "no measurements yet"));
        } else {
            const quiet = now() - sample.at;
            const silent = quiet > silentAfter(step);
            const gauges = el("div", "gauges");
            // The lines show what there is, from five minutes up to the
            // hour that is kept (one sample in ten seconds of it: a gap
            // is more than a few of those)
            const shown = Math.min(3600, Math.max(300, now() - list[0].at));
            gauges.appendChild(gauge("CPU", sample.cpu, list, (one) => one.cpu, "", shown, 45));
            gauges.appendChild(gauge("Memory", sample.mem, list, (one) => one.mem, fullTone(sample.mem || 0, 90, 97), shown, 45));
            gauges.classList.toggle("is-silent-part", silent);
            parts.push(gauges);

            if (silent) {
                parts.push(el("p", "t-1 tile-words", `no measurements for ${span(quiet)}`));
            }

            const ifs = busyInterfaces(list);

            if (ifs.length) {
                parts.push(netLine(list, sample, ifs[0], shown, 45));
            }

            if (sample.xid) {
                parts.push(el("div", "mono tile-guests", guestsWords(sample, guestsOf(sample, []))));
            }

            const disks = disksOf(sample);

            if (disks.length) {
                const [mount, full, fixed] = disks[0];
                const line = el("div", "live-line tile-disk");
                line.appendChild(meter(full, diskTone(disks[0])));
                line.appendChild(el("span", "mono " + diskTone(disks[0]), percent(full)));
                line.appendChild(el("span", "mono", mount));
                const room = diskRoom(sample, mount);

                if (room || fixed) {
                    line.appendChild(el("span", "mono dim", [room, fixed ? "read-only" : ""].filter(Boolean).join(", ")));
                }

                line.title = disks.length > 1 ? `the fullest of ${disks.length} file systems, the read-only ones not counted` : "";
                parts.push(line);
            }
        }

        const notes = el("div", "tile-notes");

        if (busy) {
            notes.appendChild(el("span", "note busy", busy));
        }

        for (const note of row.notes.filter((one) => one.sev > 0).slice(0, 4)) {
            notes.appendChild(el("span", "note s" + note.sev, note.text));
        }

        if (notes.childElementCount) {
            parts.push(notes);
        }

        node.replaceChildren(...parts);
    }

    async function saveDash(hosts, start) {
        const answer = await api("/api/dashboard", { hosts, start });

        if (answer.ok) {
            state.dash = answer.data.dashboard;
            // What was asked for the hosts before is told anew
            live.wish = "";
            renderDash();
            liveWish();
        }

        return answer;
    }

    // The dialog that chooses the hosts: every host of the overview, in
    // its order, with a box
    function chooseDash() {
        const list = $("dash-pick-list");
        list.replaceChildren();
        $("dash-pick-error").hidden = true;

        for (const row of hosts()) {
            const line = el("label", "dash-pick-host");
            const box = el("input");
            box.type = "checkbox";
            box.value = row.key;
            box.checked = state.dash.hosts.includes(row.key);
            line.appendChild(box);
            line.appendChild(el("span", "mono", row.name));
            line.appendChild(el("span", "dim", row.os && row.os !== "-" ? row.os : ""));
            list.appendChild(line);
        }

        $("dash-pick").showModal();
    }

    function paintRow(host) {
        const row = $("fleet").querySelector(`.row.host[data-key="${CSS.escape(host)}"] .notes`);
        const fresh = rowMeters(host);

        if (!row) {
            return;
        }

        const old = row.querySelector(".meters");

        if (old && fresh) {
            old.replaceWith(fresh);
        } else if (old) {
            old.remove();
        } else if (fresh) {
            row.prepend(fresh);
        }
    }

    function toggleLive() {
        live.rows = !live.rows;
        $("btn-live").setAttribute("aria-pressed", String(live.rows));
        $("btn-live").title = live.rows
            ? `Live view is on: CPU, memory and the fullest disk of the first ${live.max} hosts on screen (L)`
            : "Live view: CPU, memory and the fullest disk of the hosts on screen (L)";
        renderFleet();
    }

    // --- the key a host is known by ---------------------------------------------------

    // What was found out about a host's key, kept while the panel is open
    const looked = {};

    function hostKeyPart(row) {
        const part = el("section", "hostkey");
        part.appendChild(el("h3", "", "Host key"));
        const seen = looked[row.key];

        if (!seen) {
            part.appendChild(el("p", "dim", "Whether this control center knows the key the host shows."));
            const look = el("button", "btn", "Check host key");
            look.type = "button";
            look.dataset.hostkey = row.key;
            part.appendChild(look);
            return part;
        }

        if (seen.busy) {
            part.appendChild(el("p", "dim", "Asking the host for its key..."));
            return part;
        }

        if (seen.error) {
            part.appendChild(el("p", "t-2", seen.error));
            const again = el("button", "btn", "Check again");
            again.type = "button";
            again.dataset.hostkey = row.key;
            part.appendChild(again);
            return part;
        }

        const shown = seen.keys.filter((k) => k.where === "scan");
        const known = seen.keys.filter((k) => k.where === "known");
        const where = `${seen.address}${seen.port !== "22" ? " port " + seen.port : ""}`;

        if (seen.state === "known") {
            part.appendChild(el("p", "t-good", `Known here, and the host shows the same key (kept as ${seen.as}).`));
        } else if (seen.state === "changed") {
            part.appendChild(el("p", "t-2", `The host shows another key than the one known here for ${seen.as}. `
                + "That happens when a host was installed anew, and when someone stands in its place: it is not taken from here."));
            part.appendChild(keyList("Known here", known, row, false));
            part.appendChild(keyList("Shown now", shown, row, false));
            part.appendChild(el("p", "dim", `If the change is expected: on this control center, as the user it runs as, ssh-keygen -R '${seen.as}', then check again.`));
        } else {
            part.appendChild(el("p", "t-1", `Not known here yet. ${where} shows the keys below. Compare one with a fingerprint from a place you trust before you trust it:`));
            const how = el("ul", "how");
            how.appendChild(el("li", "", `on the laptop: ssh-keygen -lF ${seen.address}${seen.port !== "22" ? " (or [" + seen.address + "]:" + seen.port + ")" : ""}`));
            how.appendChild(el("li", "", "on the host itself: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"));
            part.appendChild(how);
            part.appendChild(keyList("Shown now", shown, row, true));
        }

        return part;
    }

    function keyList(title, keys, row, trust) {
        const list = el("div", "keys");
        list.appendChild(el("p", "dim", title));
        const order = [...keys].sort((a, b) => (a.type === "ssh-ed25519" ? -1 : 0) - (b.type === "ssh-ed25519" ? -1 : 0));

        for (const key of order) {
            const line = el("div", "key");
            line.appendChild(el("span", "key-type", key.type));
            line.appendChild(el("code", "key-fp", key.fingerprint));

            if (trust) {
                const button = el("button", "btn", "Trust");
                button.type = "button";
                button.dataset.trust = key.fingerprint;
                button.dataset.host = row.key;
                line.appendChild(button);
            }

            list.appendChild(line);
        }

        return list;
    }

    async function lookAtKey(key) {
        looked[key] = { busy: true };
        renderPanel(false);
        const answer = await api("/api/hostkey", { host: key });

        if (answer.status === 401) {
            return;
        }

        looked[key] = answer.ok ? answer.data : { error: answer.data.error || "the key could not be fetched" };
        renderPanel(false);
    }

    function trustKey(key, fingerprint) {
        const seen = looked[key] || {};
        const type = ((seen.keys || []).find((k) => k.fingerprint === fingerprint) || {}).type || "";
        ask({
            title: "Trust this host key",
            text: `Trust this ${type} key as the key of ${(rowOf(key) || {}).name || key}? Only when it is the same as the one you compared it with.`,
            items: [fingerprint],
            note: "From then on the control center talks to the host only when it shows this key.",
            ok: "Trust it",
            run: (password) => api("/api/hostkey/trust", password ? { host: key, fingerprint, password } : { host: key, fingerprint }),
            done: (answer) => {
                toast(answer.data.message || "trusted", false, "Refresh it", () => send("refresh", [key], ""));
                lookAtKey(key);
            },
        });
    }

    // --- the host keys of all hosts -------------------------------------------------------

    // The last look at every host's key: busy, error, or hosts; and the
    // keys picked to be trusted, by host
    const check = { busy: false, error: "", hosts: null, picked: new Map() };

    // The key of a host to offer: ed25519 when it shows one
    function offered(keys) {
        const shown = keys.filter((k) => k.where === "scan");
        return shown.find((k) => k.type === "ssh-ed25519") || shown[0] || null;
    }

    async function checkAll() {
        check.busy = true;
        check.error = "";
        renderPanel(false);
        const answer = await api("/api/hostkeys", {});
        check.busy = false;

        if (answer.status === 401) {
            return;
        }

        if (answer.ok) {
            check.hosts = answer.data.hosts;
            check.picked = new Map();

            // Every key not known yet is picked to start with
            for (const host of check.hosts) {
                const key = host.state === "unknown" ? offered(host.keys) : null;

                if (key) {
                    check.picked.set(host.host, key.fingerprint);
                }
            }
        } else {
            check.error = answer.data.error || "the host keys could not be fetched";
        }

        renderPanel(false);
    }

    function hostLine(host, extra) {
        const line = el("div", "key");
        line.appendChild(el("span", "key-host", (rowOf(host.host) || {}).name || host.host));

        if (extra) {
            line.appendChild(extra);
        }

        return line;
    }

    function renderKeys(changed) {
        const body = $("panel-body");
        $("panel-title").textContent = "Host keys";

        // Typing in the paste box is not undone by news of the hosts
        if (!changed && body.contains(document.activeElement) && document.activeElement.id === "add-text") {
            return;
        }

        const pasted = $("add-text") ? $("add-text").value : "";
        body.replaceChildren();

        if (changed && !check.busy) {
            checkAll();
            return;
        }

        const part = el("section", "hostkeys");
        part.appendChild(el("p", "dim", "ssh here talks only to hosts whose key it knows. "
            + "Here every host is asked for its key and the keys not known yet can be trusted at once."));

        if (check.busy) {
            part.appendChild(el("p", "dim", "Asking every host for its key..."));
        } else if (check.error) {
            part.appendChild(el("p", "t-2", check.error));
        } else if (check.hosts) {
            const by = (state) => check.hosts.filter((h) => h.state === state);
            const unknown = by("unknown");
            const changedKeys = by("changed");
            const none = by("none");
            const known = by("known");
            part.appendChild(el("p", "", `${known.length} known, ${unknown.length} not known yet, `
                + `${changedKeys.length} changed, ${none.length} could not be asked.`));

            if (unknown.length) {
                const list = el("div", "keys");
                list.appendChild(el("h3", "", "Not known yet"));

                for (const host of unknown) {
                    const key = offered(host.keys);
                    const pick = el("label", "key-pick");
                    const box = el("input");
                    box.type = "checkbox";
                    box.dataset.keyPick = host.host;
                    box.dataset.fp = key.fingerprint;
                    box.checked = check.picked.has(host.host);
                    pick.appendChild(box);
                    pick.appendChild(el("span", "key-host", (rowOf(host.host) || {}).name || host.host));
                    pick.appendChild(el("span", "key-type", key.type));
                    pick.appendChild(el("code", "key-fp", key.fingerprint));
                    list.appendChild(pick);
                }

                const go = el("button", "btn primary", `Trust the ${check.picked.size} picked key${check.picked.size === 1 ? "" : "s"}`);
                go.type = "button";
                go.id = "keys-trust";
                go.disabled = check.picked.size === 0;
                list.appendChild(go);
                list.appendChild(el("p", "dim", "Trust them when this network is yours and nothing stands between: "
                    + "the first key a host shows is taken as its key. To be sure of one, compare it with "
                    + "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub on the host."));
                part.appendChild(list);
            }

            if (changedKeys.length) {
                const list = el("div", "keys");
                list.appendChild(el("h3", "t-2", "Changed: never taken from here"));

                for (const host of changedKeys) {
                    list.appendChild(hostLine(host, el("code", "key-fp", `ssh-keygen -R '${host.as}'`)));
                }

                list.appendChild(el("p", "dim", "A host installed anew shows a new key, and so does one that someone stands in for. "
                    + "When the change is expected: run the command shown on this control center, as the user it runs as, then check again."));
                part.appendChild(list);
            }

            if (none.length) {
                const list = el("div", "keys");
                list.appendChild(el("h3", "", "Could not be asked"));

                for (const host of none) {
                    list.appendChild(hostLine(host, el("span", "dim", host.why || "no answer")));
                }

                part.appendChild(list);
            }
        }

        const again = el("button", "btn", "Check again");
        again.type = "button";
        again.id = "keys-check";
        again.disabled = check.busy;
        part.appendChild(again);
        body.appendChild(part);

        // Hosts by their texts, from the laptop or a deploy with the gate
        const add = el("details", "add-hosts");
        add.open = Boolean(pasted);
        add.appendChild(el("summary", "", "Add hosts and keys by their texts"));
        renderAdd(add);
        body.appendChild(add);
        $("add-text").value = pasted;
    }

    function trustPicked() {
        const keys = [...check.picked].map(([host, fingerprint]) => ({ host, fingerprint }));

        if (!keys.length) {
            return;
        }

        ask({
            title: "Trust host keys",
            text: `Trust the key ${keys.length === 1 ? "this host shows" : "these " + keys.length + " hosts show"} now?`,
            items: keys.map((k) => `${(rowOf(k.host) || {}).name || k.host}  ${k.fingerprint}`),
            note: "Each host is asked again, and only the key with the same fingerprint is taken.",
            ok: "Trust them",
            run: (password) => api("/api/hostkeys/trust", password ? { keys, password } : { keys }),
            done: (answer) => {
                const hosts = keys.map((k) => k.host);
                toast(answer.data.ok ? "Trusted" : (answer.data.output || "Not all of them were taken").split("\n").pop(),
                    !answer.data.ok, "Refresh them", () => send("refresh", hosts, ""));
                checkAll();
            },
        });
    }

    // --- the settings of the control center -------------------------------------------------

    // The settings that are numbers or choices (deploy.conf), as a form.
    // What names a file or a key is shown and not changed here
    // "20261203-101500.tar.gz" or "medium/20261203-101500": when it was
    // made (the names are in UTC)
    function backupWhen(id) {
        const m = /([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})/.exec(id);

        if (!m) {
            return "";
        }

        const at = Date.UTC(m[1], m[2] - 1, m[3], m[4], m[5], m[6]) / 1000;
        return `${stamp(at)} (${age(at)} old)`;
    }

    // One backup in a line: when, how large, what, and its buttons.
    // names: its file names can be shown
    function backupLine(host, id, size, what, names, label) {
        const line = el("div", "bk-line");
        line.appendChild(el("span", "bk-when", backupWhen(id)));
        line.appendChild(el("span", "mono bk-size", size === null ? "" : diskSize(size / 1024)));
        line.appendChild(el("span", "dim bk-what", what));
        const acts = el("span", "bk-acts");

        if (names) {
            const show = el("button", "btn quiet", "Files");
            show.type = "button";
            show.dataset.bkNames = id;
            show.dataset.host = host;
            acts.appendChild(show);
        }

        const get = el("a", "btn quiet", label || "Download");
        get.href = `/api/backups/get?host=${encodeURIComponent(host)}&id=${encodeURIComponent(id)}`;
        get.dataset.bkGet = "1";
        acts.appendChild(get);
        line.appendChild(acts);
        return line;
    }

    // A size in bytes, as short as it can be read
    function bytesText(bytes) {
        return bytes < 1024 ? `${bytes} B` : sizeText(bytes / 1024);
    }

    // Text to the clipboard: the way of today, and the older one where
    // that is not allowed (a page that is not served over TLS)
    async function copyText(text) {
        try {
            await navigator.clipboard.writeText(text);
            return true;
        } catch (error) {
            const area = el("textarea", "offscreen");
            area.value = text;
            area.setAttribute("readonly", "");
            document.body.appendChild(area);
            area.select();
            let done = false;

            try {
                done = document.execCommand("copy");
            } catch (again) {
                done = false;
            }

            area.remove();
            return done;
        }
    }

    // The logs of a host: every file of autoupgrade's log directory, the
    // newest first, with its time and size; and one of them (name), to
    // read, to copy and to download. The host is asked each time
    async function renderLogs(key, name) {
        const row = rowOf(key);
        const body = $("panel-body");
        const title = row ? row.name : key;
        $("panel-title").textContent = name ? `${title}: ${name}` : `${title}: logs`;
        body.replaceChildren(el("p", "dim", name ? "Reading the log from the host..." : "Asking the host for its logs..."));
        const answer = name ? await api("/api/log", { host: key, name }) : await api("/api/logs", { host: key });
        const now = state.panel;

        if (!now || now.type !== "logs" || now.key !== key || (now.name || "") !== name) {
            return;
        }

        const part = el("section", "backups logs");
        const tools = el("div", "log-tools");
        const back = el("button", "btn quiet", name ? "All logs" : "The host");
        back.type = "button";

        if (name) {
            back.dataset.logs = key;
        } else {
            back.dataset.openHost = key;
        }

        tools.appendChild(back);
        part.appendChild(tools);
        state.logText = "";

        if (!answer.ok) {
            if (answer.status !== 401) {
                part.appendChild(el("p", "t-2", answer.data.error || "the host could not be asked"));
                body.replaceChildren(part);
            }

            return;
        }

        const data = answer.data;

        if (!name) {
            part.appendChild(el("p", "dim", `Every file of autoupgrade's log directory on the host (${data.dir}), the newest first. `
                + "Reading or downloading one is written to the audit log."));

            if (!data.files.length) {
                part.appendChild(el("p", "dim", "No log there yet."));
            }

            for (const file of data.files) {
                const line = el("button", "log-row");
                line.type = "button";
                line.dataset.logs = key;
                line.dataset.logName = file.name;
                line.appendChild(el("span", "log-when", file.at ? stamp(file.at) : ""));
                line.appendChild(el("span", "log-size dim", bytesText(file.size)));
                line.appendChild(el("span", "mono log-name", file.name));
                part.appendChild(line);
            }

            body.replaceChildren(part);
            return;
        }

        state.logText = data.text;
        const copy = el("button", "btn quiet", "Copy");
        copy.type = "button";
        copy.dataset.logCopy = "1";
        tools.appendChild(copy);
        const get = el("a", "btn quiet", "Download");
        get.href = `/api/logs/get?host=${encodeURIComponent(key)}&name=${encodeURIComponent(name)}`;
        get.setAttribute("download", "");
        tools.appendChild(get);
        part.appendChild(el("p", "dim", bytesText(data.size)
            + (data.cut ? ". The end of it is shown and copied; the download has all of it." : "")));
        const pre = el("pre", "log");
        part.appendChild(pre);
        logPainter(pre)(data.text);
        body.replaceChildren(part);
    }

    // The backups this control center keeps of a host: its settings, its
    // boot media, the images of its volumes, to look into and to download
    async function renderBackups(key) {
        const row = rowOf(key);
        const body = $("panel-body");
        $("panel-title").textContent = `${row ? row.name : key}: backups`;
        body.replaceChildren(el("p", "dim", "Looking what is kept..."));
        const answer = await api("/api/backups", { host: key });

        if (!state.panel || state.panel.type !== "backups" || state.panel.key !== key) {
            return;
        }

        if (!answer.ok) {
            if (answer.status !== 401) {
                body.replaceChildren(el("p", "t-2", answer.data.error || "the backups could not be listed"));
            }

            return;
        }

        const data = answer.data;
        state.backups = { unlocked: data.unlocked };
        const part = el("section", "backups");
        const back = el("button", "btn quiet", "The host");
        back.type = "button";
        back.dataset.openHost = key;
        part.appendChild(back);
        part.appendChild(el("p", "dim", "Kept on this control center. A download asks for the password once in a session and is written to the audit log."));

        if (data.error) {
            part.appendChild(el("p", "t-2", `The last backup failed: ${data.error}`));
        }

        if (data.miss) {
            part.appendChild(el("p", "t-1", `In no backup: ${data.miss}`));
        }

        part.appendChild(el("h3", "settings-group", `Runs, the newest first (${data.keep} kept)`));
        part.appendChild(el("p", "dim", "Each run is a whole backup. A part that was not taken in it is the very file "
            + "of the run it was taken in (a hard link: no room twice); its MANIFEST says which."));

        if (!data.runs.length) {
            part.appendChild(el("p", "dim", "None kept yet."));
        }

        for (const run of data.runs) {
            part.appendChild(backupLine(key, run.id, null,
                `${run.parts.filter((one) => one.done === "new").length} new, ${run.parts.length} part(s)`, false, "Download all (tar)"));
            const list = el("div", "bk-parts");

            for (const one of run.parts) {
                const line = el("div", "bk-part");
                line.appendChild(el("span", "mono bk-pname", one.part));
                const tone = one.done === "new" ? "t-good" : one.done === "failed" ? "t-2" : one.done === "unchanged" || one.done === "migrated" ? "" : "t-1";
                line.appendChild(el("span", tone + " bk-done", one.done));
                const from = one.taken && one.done !== "new" ? `of ${backupWhen(one.taken)}` : "";
                line.appendChild(el("span", "dim bk-what", [one.size !== "-" ? one.size : "", from, one.note].filter(Boolean).join(", ")));
                const acts = el("span", "bk-acts");

                if (one.id && /\.tar(\.gz)?$|\/medium$/.test(one.id)) {
                    const show = el("button", "btn quiet", "Files");
                    show.type = "button";
                    show.dataset.bkNames = one.id;
                    show.dataset.host = key;
                    acts.appendChild(show);
                }

                if (one.id) {
                    const get = el("a", "btn quiet", one.part.endsWith("/") ? "Download (tar)" : "Download");
                    get.href = `/api/backups/get?host=${encodeURIComponent(key)}&id=${encodeURIComponent(one.id)}`;
                    get.dataset.bkGet = "1";
                    acts.appendChild(get);
                }

                line.appendChild(acts);
                list.appendChild(line);
            }

            for (const note of run.notes) {
                list.appendChild(el("p", "dim", note));
            }

            part.appendChild(list);
        }

        body.replaceChildren(part);
    }

    // The names of the files in a backup, under its line; again hides them
    async function backupNames(button) {
        const line = button.closest(".bk-line, .bk-part");
        const next = line.nextElementSibling;

        if (next && next.classList.contains("bk-names")) {
            next.remove();
            return;
        }

        const box = el("pre", "bk-names mono", "Reading...");
        line.after(box);
        const answer = await api("/api/backups/names", { host: button.dataset.host, id: button.dataset.bkNames });

        if (answer.ok) {
            box.textContent = answer.data.names.join("\n") + (answer.data.more ? "\n... and more" : "");
        } else {
            box.textContent = answer.data.error || "the names could not be read";
        }
    }

    // A download: the password once in a session, then the browser takes
    // the file
    function backupGet(link) {
        if (state.backups && state.backups.unlocked) {
            window.location.assign(link.href);
            return;
        }

        ask({
            title: "Download backups",
            text: "Backups hold the secrets of a host. The password again, once for this session; every download is written to the audit log.",
            ok: "Unlock and download",
            run: (password) => api("/api/backups/unlock", password ? { password } : {}),
            done: () => {
                state.backups = { unlocked: true };
                window.location.assign(link.href);
            },
        });
    }

    async function renderSettings(loaded) {
        const body = $("panel-body");
        $("panel-title").textContent = "Settings";
        let data = loaded;

        if (!data) {
            body.replaceChildren(el("p", "dim", "Loading the settings..."));
            const answer = await api("/api/settings", {});

            if (!answer.ok || !state.panel || state.panel.type !== "settings") {
                if (answer.status !== 401 && !answer.ok) {
                    body.replaceChildren(el("p", "t-2", answer.data.error || "the settings could not be read"));
                }

                return;
            }

            data = answer.data;
        }

        const part = el("section", "settings");
        part.appendChild(el("p", "dim", `The settings of this control center, kept in ${data.file}. `
            + "An empty field is the default again."));
        let group = "";
        let fields = null;

        for (const one of data.settings) {
            if (one.group !== group) {
                group = one.group;
                part.appendChild(el("h3", "settings-group", group));
                fields = el("div", "settings-fields");
                part.appendChild(fields);
            }

            const line = el("label", "setting");
            const words = el("span", "setting-words");
            words.appendChild(el("span", "setting-text", one.text));
            const limits = one.choices ? one.choices.join(" or ") : `${one.min} to ${one.max}`;
            words.appendChild(el("span", "dim mono setting-key", `${one.key}, ${limits}, default ${one.default}`));
            line.appendChild(words);
            let input;

            if (one.choices) {
                input = el("select", "setting-input");

                for (const choice of one.choices) {
                    const option = el("option", "", choice);
                    option.value = choice;
                    input.appendChild(option);
                }

                input.value = one.value;
            } else {
                input = el("input", "setting-input");
                input.type = "number";
                input.min = one.min;
                input.max = one.max;
                input.inputMode = "numeric";
                input.placeholder = one.default;
                // A setting that is not set shows its default as the hint
                input.value = one.set ? one.value : "";
            }

            input.dataset.setting = one.key;
            input.dataset.was = one.choices ? one.value : (one.set ? one.value : "");
            line.appendChild(input);
            fields.appendChild(line);
        }

        const save = el("button", "btn primary", "Save the settings");
        save.type = "button";
        save.id = "settings-save";
        part.appendChild(save);
        const error = el("p", "form-error");
        error.id = "settings-error";
        error.hidden = true;
        part.appendChild(error);

        if (data.fixed.length) {
            part.appendChild(el("h3", "settings-group", "Set on the terminal"));
            part.appendChild(el("p", "dim", "What decides which machines are reached, with which keys, and where files are written "
                + "is not changed from the web: the file itself, or S in autoupgrade-deploy."));
            const facts = el("dl", "facts");

            for (const one of data.fixed) {
                fact(facts, one.text, `${one.value}  (${one.key})`, true);
            }

            part.appendChild(facts);
        }

        body.replaceChildren(part);
    }

    function saveSettings() {
        const values = {};
        const error = $("settings-error");
        error.hidden = true;

        for (const input of $("panel-body").querySelectorAll("[data-setting]")) {
            const value = input.value.trim();

            if (value === input.dataset.was) {
                continue;
            }

            if (input.type === "number" && value !== "" && (!/^[0-9]+$/.test(value) || Number(value) < Number(input.min) || Number(value) > Number(input.max))) {
                error.hidden = false;
                error.textContent = `${input.dataset.setting} takes a number from ${input.min} to ${input.max}`;
                input.focus();
                return;
            }

            values[input.dataset.setting] = value;
        }

        const changed = Object.keys(values);

        if (!changed.length) {
            toast("Nothing was changed");
            return;
        }

        ask({
            title: "Save the settings",
            text: `Change ${changed.length === 1 ? "this setting" : "these " + changed.length + " settings"} of the control center?`,
            items: changed.map((key) => `${key} = ${values[key] === "" ? "its default" : values[key]}`),
            note: "",
            ok: "Save them",
            run: (password) => api("/api/settings", password ? { values, password } : { values }),
            done: (answer) => {
                toast("Settings saved");

                if (state.panel && state.panel.type === "settings") {
                    renderSettings(answer.data);
                }
            },
        });
    }

    // --- the hosts file --------------------------------------------------------------------

    // The line of a host as the form has it: what each field is for
    const HOST_FIELDS = [
        ["dest", "Address", "[user@]address, as ssh takes it"],
        ["port", "Port", "of its sshd, when not 22"],
        ["wait", "Wait", "seconds to wait for it to answer"],
        ["via", "Jump host", "[user@]jump[:port]; several with commas"],
        ["alt", "Second address", "tried when the first does not answer"],
        ["alt-via", "Second jump host", "the jump host of the second route"],
        ["alt-wait", "Second wait", "seconds to wait on the second route"],
        ["routes", "Further routes", "tried after it, in this order: alt=address [alt-via=jump] [alt-wait=seconds] for each"],
        ["gate-user", "Gate user", "restricted user, if not the usual"],
        ["on", "On", "the host it runs on (its dom0)"],
        ["group", "Group", "the group it is shown under; eu/fra1 is fra1 inside eu"],
        ["tags", "Tags", "kvm,prod: chosen above the list, across the groups"],
        ["snap", "Snapshots", "host:dataset[,dataset] (ZFS)"],
    ];

    // The form of the host in the panel: open, and typed into
    const edit = { open: false, dirty: false };

    function hostEditPart(row) {
        const part = el("details", "host-edit");
        part.open = edit.open;
        part.appendChild(el("summary", "", "Edit its line of the hosts file"));
        const form = el("div", "fields");

        for (const [id, label, hint] of HOST_FIELDS) {
            const field = el("label", "field");
            field.appendChild(el("span", "field-name", label));
            const input = el("input");
            input.type = "text";
            input.dataset.opt = id;
            input.dataset.fid = "edit:" + id;
            input.value = id === "dest" ? (row.dest || "") : ((row.opts || {})[id] || "");
            input.placeholder = hint;
            input.autocomplete = "off";
            input.spellcheck = false;
            field.appendChild(input);
            form.appendChild(field);
        }

        part.appendChild(form);
        const save = el("button", "btn primary", "Save its line");
        save.type = "button";
        save.id = "edit-save";
        save.dataset.host = row.key;
        part.appendChild(save);
        part.appendChild(el("p", "dim", "An empty field leaves that option out. The name stays: the hosts file itself, "
            + "or --rename in the terminal, changes it. What the host itself is set to do (its autoupgrade.conf) is not here."));
        return part;
    }

    function saveHostLine(key) {
        const opts = {};
        let dest = "";

        for (const input of $("panel-body").querySelectorAll(".host-edit input")) {
            const value = input.value.trim();

            if (input.dataset.opt === "dest") {
                dest = value;
            } else if (value) {
                opts[input.dataset.opt] = value;
            }
        }

        const words = [dest, ...Object.entries(opts).map(([k, v]) => `${k}=${v}`)].join(" ");
        ask({
            title: "Save the line of this host",
            text: `Write this as the line of ${(rowOf(key) || {}).name || key} into the hosts file?`,
            items: [words],
            note: "It is saved only when it would do; the file before is kept next to it.",
            ok: "Save it",
            run: (password) => api("/api/hosts/line", password ? { host: key, dest, opts, password } : { host: key, dest, opts }),
            done: (answer) => {
                edit.dirty = false;
                toast(answer.data.message || "saved", false, "Refresh it", () => send("refresh", [key], ""));
            },
        });
    }

    // The whole file: its text and the checksum it was loaded with
    const file = { sum: "", path: "" };

    async function renderHostsFile() {
        const body = $("panel-body");
        $("panel-title").textContent = "Hosts file";
        body.replaceChildren(el("p", "dim", "Loading the hosts file..."));
        const answer = await api("/api/hosts", {});

        if (!answer.ok || !state.panel || state.panel.type !== "hosts") {
            if (answer.status !== 401 && !answer.ok) {
                body.replaceChildren(el("p", "t-2", answer.data.error || "the hosts file could not be read"));
            }

            return;
        }

        file.sum = answer.data.sum;
        file.path = answer.data.path;
        body.replaceChildren();
        const part = el("section", "hostkeys");
        part.appendChild(el("p", "dim", `${file.path}: a host a line, NAME [USER@]ADDRESS and its options `
            + "(port= wait= via= alt= alt-via= alt-wait= gate-user= on= group= tags= snap=); # starts a comment."));
        const area = el("textarea", "paste hosts-text");
        area.id = "hosts-text";
        area.rows = 24;
        area.wrap = "off";
        area.spellcheck = false;
        area.value = answer.data.text;
        area.setAttribute("aria-label", "The hosts file");
        part.appendChild(area);
        const save = el("button", "btn primary", "Save the hosts file");
        save.type = "button";
        save.id = "hosts-save";
        part.appendChild(save);
        part.appendChild(el("p", "dim", "It is saved only when every line would do, and put in columns. "
            + "The file before is kept next to it (.bak). A new host still needs its host key (Host keys) and, "
            + "for the gate, a deploy from the machine with root."));
        body.appendChild(part);
    }

    function saveHostsFile() {
        const text = $("hosts-text").value;
        ask({
            title: "Save the hosts file",
            text: "Put this text in the place of the hosts file?",
            items: [],
            note: "It is saved only when every line would do; the file before is kept next to it.",
            ok: "Save it",
            run: (password) => api("/api/hosts", password ? { text, sum: file.sum, password } : { text, sum: file.sum }),
            done: (answer) => {
                file.sum = answer.data.sum;
                $("hosts-text").value = answer.data.text;
                toast("Hosts file saved");
            },
        });
    }

    // --- the signed build ------------------------------------------------------------------

    function renderBuild() {
        const body = $("panel-body");
        $("panel-title").textContent = "Builds";
        body.replaceChildren();
        const part = el("section", "hostkeys");
        const has = el("p", "", "Looking for the signed builds here...");
        has.id = "build-has";
        part.appendChild(has);
        const list = el("div", "keys");
        list.id = "build-list";
        part.appendChild(list);
        part.appendChild(el("h3", "", "Upload a build"));
        part.appendChild(el("p", "dim", "A deploy from this page installs the build in use; each host checks its signature. "
            + "A new version is signed where the signing key is (autoupgrade-deploy --sign, or Y in the overview of the terminal) "
            + "and lies in ~/.local/share/autoupgrade/builds there. Choose either:"));
        const how = el("ul", "how");
        how.appendChild(el("li", "", "the build and its signature: both files at once, autoupgrade-....tar and autoupgrade-....tar.sig"));
        how.appendChild(el("li", "", "or the one .aubuild file that Y writes (its text can be pasted below instead)"));
        part.appendChild(how);
        const file = el("input");
        file.type = "file";
        file.id = "build-file";
        file.multiple = true;
        file.accept = ".tar,.sig,.aubuild,text/plain";
        file.setAttribute("aria-label", "The files of the build");
        part.appendChild(file);
        const area = el("textarea", "paste");
        area.id = "build-text";
        area.rows = 4;
        area.spellcheck = false;
        area.placeholder = "-----BEGIN AUTOUPGRADE BUILD-----  (Ctrl+Enter uploads it)";
        area.setAttribute("aria-label", "The text of the build");
        part.appendChild(area);
        const go = el("button", "btn primary", "Upload this build");
        go.type = "button";
        go.id = "build-go";
        part.appendChild(go);
        body.appendChild(part);
    }

    function bytes(n) {
        return n >= 1048576 ? (n / 1048576).toFixed(1) + " MB" : Math.max(1, Math.round(n / 1024)) + " KB";
    }

    async function showBuild(asked) {
        const answer = await asked;
        const has = $("build-has");

        if (!has || !answer.ok) {
            return;
        }

        const builds = answer.data.builds || [];
        const build = answer.data.build;
        has.textContent = build
            ? `In use: ${build.version} (${build.rev}), signed ${age(build.stamp)} ago. A deploy from this page installs it.`
            : "No signed build is in use here: a deploy from this page has nothing to install.";
        has.className = build ? "" : "t-1";
        const list = $("build-list");
        list.replaceChildren();

        for (const one of builds) {
            const line = el("div", "key build");
            const what = el("span", "key-host", `${one.version} (${one.rev})`);
            line.appendChild(what);
            line.appendChild(el("span", "dim", `signed ${age(one.stamp)} ago, ${bytes(one.size)}${one.signed ? "" : ", no signature"}`));
            const act = el("span", "build-acts");

            if (one.current) {
                act.appendChild(el("span", "t-good", "in use"));
            } else if (one.signed) {
                const use = el("button", "btn", "Use");
                use.type = "button";
                use.dataset.buildUse = one.name;
                act.appendChild(use);
            }

            const drop = el("button", "btn danger", "Delete");
            drop.type = "button";
            drop.dataset.buildDrop = one.name;
            drop.dataset.current = one.current ? "1" : "";
            act.appendChild(drop);
            line.appendChild(act);
            line.title = one.name;
            list.appendChild(line);
        }
    }

    function changeBuild(name, drop, current) {
        ask({
            title: drop ? "Delete this build" : "Use this build",
            text: drop ? "Remove this build and its signature from here?" : "Deploy this build from here from now on?",
            items: [name],
            note: drop
                ? (current ? "It is the one in use: the newest that is left takes its place." : "The hosts that have it keep it.")
                : "A host takes no build that was signed before the one it has.",
            ok: drop ? "Delete it" : "Use it",
            run: (password) => api(drop ? "/api/build/drop" : "/api/build/use", password ? { name, password } : { name }),
            done: (answer) => {
                toast(answer.data.message || "done", false, "Deploy to older hosts", deployOlder);
                showBuild(Promise.resolve(answer));
            },
        });
    }

    // A file as base64, for a body of JSON
    async function base64Of(file) {
        const data = new Uint8Array(await file.arrayBuffer());
        let text = "";

        for (let at = 0; at < data.length; at += 0x8000) {
            text += String.fromCharCode.apply(null, data.subarray(at, at + 0x8000));
        }

        return btoa(text);
    }

    async function takeBuild() {
        const files = [...$("build-file").files];
        const tar = files.find((f) => f.name.endsWith(".tar"));
        const sig = files.find((f) => f.name.endsWith(".tar.sig"));
        const text = $("build-text").value;
        let body;
        let name;

        if (tar || sig) {
            if (!tar || !sig || sig.name !== tar.name + ".sig") {
                toast("Choose the build and its signature together: autoupgrade-....tar and the .tar.sig of the same name.", true);
                return;
            }

            name = tar.name;
            body = { name, tar: await base64Of(tar), sig: await base64Of(sig) };
        } else if (text.includes("-----BEGIN AUTOUPGRADE BUILD-----")) {
            name = (text.match(/name=(autoupgrade-[A-Za-z0-9._-]+\.tar)/) || ["", "a build"])[1];
            body = { text };
        } else {
            toast("No build there: choose the .tar with its .tar.sig, or the .aubuild file, or paste its text.", true);
            return;
        }

        ask({
            title: "Upload this build",
            text: "Take this build and deploy it from here from now on?",
            items: [name],
            note: "Taken only when its signature is from the signing key; each host checks it again when it is installed.",
            ok: "Upload it",
            run: (password) => api("/api/build", password ? Object.assign({ password }, body) : body),
            done: (answer) => {
                toast(answer.data.message || "taken", false, "Deploy to older hosts", deployOlder);
                $("build-text").value = "";
                $("build-file").value = "";
                showBuild(Promise.resolve(answer));
            },
        });
    }

    // --- adding hosts ----------------------------------------------------------------------

    function renderAdd(body) {
        body.appendChild(el("p", "", "Paste the texts of hosts (au-host v=1 ...) or of host keys alone (au-key v=1 ...), one or many. "
            + "A deploy with the gate ends with one per host; on the laptop, autoupgrade-deploy --host-keys gives one for every host "
            + "and router it knows, and --host-key-scan ADDRESS the one of a single machine."));
        body.appendChild(el("p", "dim", "A text of a host adds it to the hosts file here (a host that is there keeps its line) and trusts the key in it; "
            + "a text of a key trusts that key, unless another one is known for the name."));
        const area = el("textarea", "paste");
        area.id = "add-text";
        area.rows = 8;
        area.spellcheck = false;
        area.setAttribute("aria-label", "The texts of the hosts");
        body.appendChild(area);
        const go = el("button", "btn", "Add them");
        go.type = "button";
        go.id = "add-go";
        body.appendChild(go);
        const out = el("pre", "log");
        out.id = "add-out";
        out.hidden = true;
        body.appendChild(out);
    }

    function addHosts() {
        const text = $("add-text").value;
        const count = (text.match(/au-(host|key) v=1 /g) || []).length;

        if (!count) {
            toast("No text of a host or a host key there: they start with au-host v=1 or au-key v=1.", true);
            return;
        }

        const found = [...text.matchAll(/au-(?:host v=1 name|key v=1 as)=([^\s]+)/g)].map((m) => m[1]);
        ask({
            title: "Add hosts",
            text: `Take ${count === 1 ? "this text" : "these " + count + " texts"} and trust the host key in each?`,
            items: found,
            note: "",
            ok: "Add them",
            run: async (password) => {
                const answer = await api("/api/activate", password ? { text, password } : { text });
                const out = $("add-out");

                if (answer.ok && out) {
                    out.hidden = false;
                    out.textContent = answer.data.output || "";
                }

                // The dialog stays open with the whole reason: the texts
                // are still there to be corrected behind it
                if (answer.ok && !answer.data.ok) {
                    return { ok: false, status: answer.status, data: { error: (count === 1 ? "It was not added:" : "Not all of them were added:")
                        + "\n" + (answer.data.output || "no reason was given") } };
                }

                return answer;
            },
            done: () => toast("Added"),
        });
    }

    function runWord(run) {
        if (run.alive) {
            return "running";
        }

        return run.rc === "0" ? "done" : (run.rc === "?" ? "ended, result unknown" : "failed (exit " + run.rc + ")");
    }

    function renderRuns() {
        const body = $("panel-body");
        $("panel-title").textContent = "Runs";
        body.replaceChildren();

        if (state.data.runs.length === 0) {
            body.appendChild(el("p", "run-state", "No runs yet. What you start here, or with u, b and d in the terminal, shows up in this list."));
            return;
        }

        const list = el("ul", "runs");

        for (const run of state.data.runs) {
            const item = el("li");
            const button = el("button", "run " + (run.alive ? "is-running" : (run.rc === "0" ? "sev-0" : "sev-2")));
            button.type = "button";
            button.dataset.run = run.id;
            button.title = run.cmd;
            button.appendChild(el("span", "node"));
            const what = el("span", "cmd", runName(run));

            if (run.why) {
                what.appendChild(el("span", "why", run.why));
            }

            button.appendChild(what);
            button.appendChild(el("span", "when", (run.started ? age(run.started) + " ago, " : "") + runWord(run)));
            item.appendChild(button);
            list.appendChild(item);
        }

        body.appendChild(list);
    }

    function runHeading(id) {
        const run = state.data.runs.find((r) => r.id === id);
        const line = $("run-state");

        if (line && run) {
            line.textContent = `${runName(run)} (${run.cmd}): ${runWord(run)}`;
            line.className = "run-state" + (!run.alive && run.rc !== "0" ? " t-2" : "");
        }

        // What it fetches right now: a bar for every host
        const bars = $("run-fetch");

        if (bars) {
            const rows = ((run && run.fetch) || []).map((one) => {
                const row = el("div", "fetch");
                const name = rowOf(one.host);
                row.appendChild(el("span", "mono fetch-host", name ? name.name : one.host));
                row.appendChild(meter(one.percent === null ? 0 : one.percent, ""));
                row.appendChild(el("span", "mono fetch-pct", one.percent === null ? "" : `${one.percent}%`));
                row.appendChild(el("span", "mono dim", one.sizes));
                // How fast, how long the file still takes, which file of
                // how many of the host
                const more = [rateText(one.rate), etaText(one.eta), one.file ? `file ${one.file} (${one.host_percent}% of the host)` : ""];
                row.appendChild(el("span", "mono dim", more.filter(Boolean).join(", ")));
                row.appendChild(el("span", "dim", one.step.replace(/^fetching /, "")));
                return row;
            });
            const whole = run && run.whole;

            // All of the run: weighted by what each host fetches
            if (whole && whole.percent !== null && rows.length) {
                const row = el("div", "fetch");
                row.appendChild(el("span", "mono fetch-host", "all"));
                row.appendChild(meter(whole.percent, ""));
                row.appendChild(el("span", "mono fetch-pct", `${whole.percent}%`));
                row.appendChild(el("span", "mono dim", [rateText(whole.rate), etaText(whole.eta)].filter(Boolean).join(", ")));
                rows.unshift(row);
            }

            bars.replaceChildren(...rows);
        }
    }

    // Bytes a second in words: "11.8 MB/s"
    function rateText(rate) {
        if (!rate) {
            return "";
        }

        return rate >= 1048576 ? `${(rate / 1048576).toFixed(1)} MB/s` : `${Math.round(rate / 1024)} KB/s`;
    }

    // Seconds left in words: "~3m10s left"
    function etaText(eta) {
        if (eta === null || eta === undefined) {
            return "";
        }

        if (eta >= 3600) {
            return `~${Math.floor(eta / 3600)}h${String(Math.floor((eta % 3600) / 60)).padStart(2, "0")}m left`;
        }

        return eta >= 60 ? `~${Math.floor(eta / 60)}m${String(eta % 60).padStart(2, "0")}s left` : `~${eta}s left`;
    }

    // What a terminal would show of a log: its lines, with the moves a
    // program makes to write over what it wrote before (the progress board
    // of a deploy is drawn again in place: cursor up, a line anew, erase).
    // The colour codes stay in the lines. push(text) returns the lines,
    // which of them changed, and how many were dropped at the top
    function termLines(most) {
        const lines = [""];
        const token = /\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]|\r|\n|[^\x1b\r\n]+/y;
        let row = 0;
        // At the start of the line: what is written next replaces it
        let home = true;
        let rest = "";

        return function push(text) {
            const dirty = new Set();
            let dropped = 0;
            let at = 0;
            rest += text;
            token.lastIndex = 0;

            for (let match = token.exec(rest); match !== null; match = token.exec(rest)) {
                const word = match[0];
                const move = /^\x1b\[([0-9]*)([A-Za-z])$/.exec(word);
                at = token.lastIndex;

                if (word === "\n") {
                    row += 1;
                    home = true;

                    if (row === lines.length) {
                        lines.push("");
                    }
                } else if (word === "\r") {
                    home = true;
                } else if (move && move[2] === "A") {
                    row = Math.max(0, row - (Number(move[1]) || 1));
                } else if (move && move[2] === "B") {
                    row += Number(move[1]) || 1;

                    while (row >= lines.length) {
                        lines.push("");
                    }
                } else if (move && move[2] === "K") {
                    if (home && lines[row] !== "") {
                        lines[row] = "";
                        dirty.add(row);
                    }
                } else if (move && move[2] === "J") {
                    lines.length = row + 1;

                    if (home && lines[row] !== "") {
                        lines[row] = "";
                        dirty.add(row);
                    }
                } else if (word[0] !== "\x1b" || word.endsWith("m")) {
                    // Text, or a colour: onto the line, or in its place
                    lines[row] = home ? word : lines[row] + word;
                    home = false;
                    dirty.add(row);
                }
            }

            // A sequence cut in two by the chunks waits for its rest; one
            // that never ends is dropped
            rest = rest.slice(at);

            if (rest.length > 64) {
                rest = rest.slice(1);
            }

            if (lines.length > most) {
                dropped = lines.length - most;
                lines.splice(0, dropped);
                row = Math.max(0, row - dropped);
            }

            return { lines, dirty, dropped };
        };
    }

    // A log with the colours of a terminal: what is painted, line by line
    function logPainter(pre) {
        const screen = termLines(5000);

        function paint(node, raw) {
            const shown = raw.replace(/\r+$/, "");
            const text = shown.slice(shown.lastIndexOf("\r") + 1)
                .replace(/\x1b\[[0-9;?]*[A-Za-ln-z]/g, "")
                .replace(/\x1b[()][A-Z0-9]/g, "");
            const parts = text.split(/\x1b\[([0-9;]*)m/);
            let classes = [];
            node.replaceChildren();

            for (let i = 0; i < parts.length; i += 1) {
                if (i % 2 === 1) {
                    for (const code of parts[i].split(";").map(Number)) {
                        if (code === 0 || code === 39 || code === 22) {
                            classes = code === 39 ? classes.filter((c) => c === "a-bold" || c === "a-dim") : [];
                        } else if (code === 1) {
                            classes.push("a-bold");
                        } else if (code === 2) {
                            classes.push("a-dim");
                        } else if ((code >= 30 && code <= 37) || (code >= 90 && code <= 97)) {
                            const colour = ANSI[code % 10];
                            classes = classes.filter((c) => c === "a-bold" || c === "a-dim");

                            if (colour) {
                                classes.push("a-" + colour);
                            }
                        }
                    }

                    continue;
                }

                if (parts[i] === "") {
                    continue;
                }

                if (classes.length) {
                    node.appendChild(el("span", classes.join(" "), parts[i]));
                } else {
                    node.appendChild(document.createTextNode(parts[i]));
                }
            }

            if (!node.firstChild) {
                node.appendChild(document.createTextNode("​"));
            }
        }

        return function push(text) {
            const now = screen(text);
            // The empty line the cursor waits on after the last one is not shown
            const count = now.lines.length - (now.lines[now.lines.length - 1] === "" ? 1 : 0);

            for (let i = 0; i < now.dropped && pre.firstChild; i += 1) {
                pre.removeChild(pre.firstChild);
            }

            while (pre.childNodes.length > count) {
                pre.removeChild(pre.lastChild);
            }

            while (pre.childNodes.length < count) {
                now.dirty.add(pre.childNodes.length);
                pre.appendChild(el("div"));
            }

            for (const index of now.dirty) {
                if (index < count) {
                    paint(pre.childNodes[index], now.lines[index]);
                }
            }
        };
    }

    function stopFollow() {
        if (state.follow) {
            state.follow.close();
            state.follow = null;
        }
    }

    function renderRun(id) {
        const body = $("panel-body");
        $("panel-title").textContent = "Run";
        body.replaceChildren();
        const line = el("p", "run-state", "");
        line.id = "run-state";
        body.appendChild(line);
        const bars = el("div", "run-fetch");
        bars.id = "run-fetch";
        body.appendChild(bars);
        const pre = el("pre", "log");
        body.appendChild(pre);
        runHeading(id);

        const push = logPainter(pre);
        const follow = new EventSource(`/api/runs/${encodeURIComponent(id)}/stream`);
        state.follow = follow;
        follow.addEventListener("chunk", (event) => {
            const near = body.scrollHeight - body.scrollTop - body.clientHeight < 80;
            push(JSON.parse(event.data).text);

            if (near) {
                body.scrollTop = body.scrollHeight;
            }
        });
        follow.addEventListener("end", () => {
            stopFollow();
            runHeading(id);
        });
        follow.addEventListener("auth", () => showLogin("logged out after a while without use"));
    }

    // --- doing something ------------------------------------------------------------------

    function names(keys) {
        return keys.map((key) => {
            const row = rowOf(key);
            return row && row.name !== key ? `${row.name} (${key})` : key;
        });
    }

    // A backup: the hosts are asked what is on their boot devices, then
    // the dialog shows every part with its tick, its days and what this
    // backup does with it. Hosts that have nothing but settings are
    // backed up without a question
    async function takeAsk(keys) {
        const dialog = $("take");
        state.take = { keys, rows: [], clock: 0 };
        $("take-text").textContent = `Asking ${keys.length === 1 ? "the host" : `${keys.length} hosts`} what is on the boot device. Nothing is fetched yet.`;
        $("take-rows").replaceChildren();
        $("take-error").hidden = true;
        $("take-ok").disabled = true;
        $("take-remember").checked = false;
        $("take-remember-row").hidden = true;
        dialog.querySelector(".take-tools").hidden = true;
        dialog.showModal();
        const answer = await api("/api/backup/look", { hosts: keys });

        if (state.take.keys !== keys || !dialog.open) {
            return;
        }

        if (!answer.ok) {
            $("take-text").textContent = "";
            $("take-error").textContent = answer.data.error || "the hosts could not be asked";
            $("take-error").hidden = false;
            return;
        }

        if (!answer.data.rows.length) {
            dialog.close();
            send("backup", keys, "");
            return;
        }

        state.take.rows = answer.data.rows;
        state.take.clock = answer.data.clock;
        $("take-text").textContent = "What is ticked is taken when its backup is older than its days (0 takes it at every backup): "
            + "the system of each host, the boot medium and volumes of diskless ones, the paths of BACKUP_EXTRA. "
            + "Each backup is a run, a whole backup of the host; the oldest go past the runs it keeps.";
        const list = $("take-rows");

        answer.data.rows.forEach((row, index) => {
            const line = el("label", "take-row");
            const tick = el("input", "");
            tick.type = "checkbox";
            tick.checked = row.on;
            tick.disabled = Boolean(row.why);
            tick.dataset.take = index;
            const name = rowOf(row.host);
            const what = el("span", "take-what");
            what.appendChild(el("span", "mono", `${name ? name.name : row.host}  ${takeLabel(row)}`));
            what.appendChild(el("span", "dim", `${diskSize(row.bytes / 1024)}, ${row.how}`));
            const days = el("input", "take-days");
            days.type = "number";
            days.min = 0;
            days.max = 3650;
            days.inputMode = "numeric";
            days.value = row.days;
            days.disabled = Boolean(row.why);
            days.dataset.takeDays = index;
            days.title = "days its backup may get old before it is taken again";
            const every = el("span", "take-every");
            every.append(days, el("span", "dim", "days"));
            const does = el("span", "take-does", "");
            does.dataset.takeDoes = index;
            line.append(tick, what, every, does);

            // The runs of the host kept, on the row of its system
            if (row.item === "system") {
                const keep = el("input", "take-days");
                keep.type = "number";
                keep.min = 1;
                keep.max = 1000;
                keep.inputMode = "numeric";
                keep.value = row.keep || 3;
                keep.dataset.takeKeep = index;
                keep.title = "runs (whole backups) of this host kept; the oldest go";
                const kept = el("span", "take-every take-keep");
                kept.append(el("span", "dim", "keeps"), keep, el("span", "dim", "runs"));
                line.append(kept);
            }
            line.classList.toggle("cannot", Boolean(row.why));
            list.appendChild(line);
        });

        // What the hosts said is in no backup
        for (const one of answer.data.miss || []) {
            const name = rowOf(one.host);
            list.appendChild(el("p", "t-1 take-miss", `In no backup, ${name ? name.name : one.host}: ${one.miss}`));
        }

        dialog.querySelector(".take-tools").hidden = false;
        $("take-remember-row").hidden = false;
        $("take-ok").disabled = false;
        takePaint();
    }

    // What the dialog says of each part, from its tick and its days
    // The name of a part of a host in the dialog
    function takeLabel(row) {
        if (row.item === "system") {
            return row.how === "apkovl" ? "system (the apkovl)" : "system (/etc, packages)";
        }

        return row.item === "medium" ? "boot medium" : row.item;
    }

    function takePaint() {
        const take = state.take;

        take.rows.forEach((row, index) => {
            const on = $("take-rows").querySelector(`[data-take="${index}"]`).checked;
            const field = $("take-rows").querySelector(`[data-take-days="${index}"]`);
            const days = Number(field.value);
            const does = $("take-rows").querySelector(`[data-take-does="${index}"]`);

            if (row.why) {
                does.textContent = `cannot: ${row.why}`;
                does.className = "take-does t-1";
                return;
            }

            if (field.value === "" || !Number.isInteger(days) || days < 0 || days > 3650) {
                does.textContent = "days from 0 to 3650";
                does.className = "take-does t-2";
                return;
            }

            const [taken, words] = takeDoes(on, row.at, days, take.clock, row.item === "medium" || row.item === "system" || row.item.startsWith("/"));
            does.textContent = words;
            does.className = "take-does " + (taken ? "t-good" : "dim");
        });
    }

    async function takeStart(event) {
        event.preventDefault();
        const take = state.take;
        const parts = [];

        for (let index = 0; index < take.rows.length; index++) {
            const field = $("take-rows").querySelector(`[data-take-days="${index}"]`);
            const days = Number(field.value);

            if (field.value === "" || !Number.isInteger(days) || days < 0 || days > 3650) {
                field.focus();
                return;
            }

            const part = {
                host: take.rows[index].host, item: take.rows[index].item, days,
                on: $("take-rows").querySelector(`[data-take="${index}"]`).checked,
            };
            const keep = $("take-rows").querySelector(`[data-take-keep="${index}"]`);

            if (keep) {
                part.keep = Number(keep.value);

                if (!Number.isInteger(part.keep) || part.keep < 1 || part.keep > 1000) {
                    keep.focus();
                    return;
                }
            }

            parts.push(part);
        }

        $("take-ok").disabled = true;
        const answer = await api("/api/backup/take", { hosts: take.keys, parts, remember: $("take-remember").checked });
        $("take-ok").disabled = false;

        if (!answer.ok) {
            $("take-error").textContent = answer.data.error || "the backup was not started";
            $("take-error").hidden = false;
            return;
        }

        $("take").close();
        const id = answer.data.run;
        toast("Back up started", false, "Show it", () => openPanel({ type: "run", id }));
    }

    function start(action, keys) {
        if (action === "backup") {
            takeAsk(keys);
            return;
        }

        if (!QUESTIONS[action]) {
            send(action, keys, "");
            return;
        }

        const version = (state.data.meta.version || "").split(" ")[0];
        let note = "";

        if (action === "reboot" || action === "reboot_force") {
            const under = hosts().filter((r) => r.path.includes(keys[0])).map((r) => r.name);
            note = under.length ? `It takes down what runs on it: ${under.join(", ")}.` : "";

            if (action === "reboot_force") {
                note = "Forced: what would stop this reboot only warns (a boot target that failed its verification, a kernel that did not "
                    + "come up before, changes that are not saved on a diskless host, a pre-reboot hook that fails). "
                    + `The host may not come back by itself. Guests are stopped first all the same.${note ? " " + note : ""}`;
            }
        } else if (action === "run_reboot") {
            note = "A host that needs a reboot after its run goes down right away, with what runs on it.";
        } else if (state.data.meta.access === "gate" && !["cancel_reboot", "start_waiting", "guest_start"].includes(action)) {
            note = "Through the gate a deploy needs a build that was signed and published to this control center.";
        }

        // A release upgrade: whether a snapshot is taken first, host by
        // host, green for yes and yellow for no or not known
        let items = names(keys);

        if (action === "release" || action === "release_reboot") {
            const oldBuild = state.data.meta.access === "gate" && newerVersion("0.9.28", state.data.meta.version || "");
            items = keys.map((key) => {
                const row = rowOf(key) || {};
                const item = el("li", "", row.name || key);
                let text = "snapshot first";
                let good = true;

                if (row.snap === "on" && oldBuild) {
                    text = "no snapshot: the signed build here is from before 0.9.28";
                    good = false;
                } else if (row.snap === "on" && row.ssev === 1) {
                    text = "snapshot on, but no host is known that holds its disks: they are asked again first";
                    good = false;
                } else if (row.snap === "off") {
                    text = "no snapshot: it is off there";
                    good = false;
                } else if (row.snap !== "on") {
                    text = "snapshot not known: the host has not said, refresh it";
                    good = false;
                }

                item.appendChild(el("span", "confirm-plan " + (good ? "t-good" : "t-1"), text));

                // What is in it and what is not, as the details say it (a
                // line without a label goes with the one before)
                let label = "";

                (good ? row.snaps || [] : []).forEach(([first, what]) => {
                    label = first || label;

                    if (["In it", "Left out", "Problem"].includes(label)) {
                        item.appendChild(el("span", "confirm-plan " + (label === "Problem" ? "t-1" : "dim"), `${label}: ${what}`));
                    }
                });
                return item;
            });
        }

        ask({
            title: LABELS[action],
            text: QUESTIONS[action](version) + (keys.length === 1 ? " this host?" : ` these ${keys.length} hosts?`),
            items,
            note,
            ok: LABELS[action],
            run: (password) => send(action, keys, password),
        });
    }

    // A question before something is done: items are named, the
    // password is asked for when the daemon wants it again; run gets
    // it and answers as api() does, done gets that answer
    function ask(opts) {
        state.pending = opts;
        $("confirm-title").textContent = opts.title;
        $("confirm-text").textContent = opts.text;
        $("confirm-hosts").replaceChildren(...(opts.items || []).map((item) => (typeof item === "string" ? el("li", "", item) : item)));
        $("confirm-hosts").hidden = !(opts.items || []).length;
        $("confirm-note").hidden = !opts.note;
        $("confirm-note").textContent = opts.note || "";
        $("confirm-pass-row").hidden = true;
        $("confirm-pass").value = "";
        $("confirm-error").hidden = true;
        $("confirm-ok").textContent = opts.ok;
        $("confirm-ok").disabled = false;
        $("confirm").showModal();
    }

    async function send(action, keys, password) {
        const body = { action, hosts: keys };

        if (password) {
            body.password = password;
        }

        const answer = await api("/api/action", body);

        if (answer.ok) {
            const id = answer.data.run;

            if (QUESTIONS[action]) {
                openPanel({ type: "run", id });
            } else {
                toast(`${LABELS[action]} started`, false, "Show it", () => openPanel({ type: "run", id }));
            }
        }

        return answer;
    }

    async function confirmed(event) {
        event.preventDefault();
        const pending = state.pending;

        if (!pending) {
            return;
        }

        $("confirm-ok").disabled = true;
        const answer = await pending.run($("confirm-pass").value);
        $("confirm-ok").disabled = false;

        if (answer.ok) {
            $("confirm").close();
            state.pending = null;

            if (pending.done) {
                pending.done(answer);
            }

            return;
        }

        if (answer.status === 401) {
            $("confirm").close();
            return;
        }

        // The password is asked for again before what changes a host
        if (answer.data.stepup) {
            const first = $("confirm-pass-row").hidden;
            $("confirm-pass-row").hidden = false;
            $("confirm-pass").value = "";
            $("confirm-pass").focus();
            $("confirm-error").hidden = first;
            $("confirm-error").textContent = first ? "" : answer.data.error;
            return;
        }

        $("confirm-error").hidden = false;
        $("confirm-error").textContent = answer.data.error || "that did not start";
    }

    // --- what is pressed --------------------------------------------------------------------

    function saveClosed() {
        try {
            localStorage.setItem("au-closed", JSON.stringify([...state.closed]));
        } catch (error) {
            // Kept for this visit only then
        }
    }

    function wire() {
        try {
            state.closed = new Set(JSON.parse(localStorage.getItem("au-closed") || "[]"));
        } catch (error) {
            state.closed = new Set();
        }

        try {
            state.showIgnored = localStorage.getItem("au-show-ignored") === "1";
        } catch (error) {
            state.showIgnored = false;
        }

        // The guests not in the hosts file start folded
        try {
            state.guestsOpen = new Set(JSON.parse(localStorage.getItem("au-guests-open") || "[]"));
        } catch (error) {
            state.guestsOpen = new Set();
        }

        $("login-form").addEventListener("submit", login);
        $("live").addEventListener("click", () => {
            if (state.outdated) {
                location.reload();
            }
        });
        $("btn-logout").addEventListener("click", async () => {
            await api("/api/logout", {});
            showLogin();
        });
        $("btn-refresh-all").addEventListener("click", async () => {
            const answer = await send("refresh", [], "");

            if (!answer.ok && answer.status !== 401) {
                toast(answer.data.error || "the refresh did not start", true);
            }
        });
        $("btn-runs").addEventListener("click", () => openPanel({ type: "runs" }));
        $("btn-live").addEventListener("click", toggleLive);
        $("btn-dash").addEventListener("click", toggleView);
        $("dash-choose").addEventListener("click", chooseDash);
        $("dash-start").addEventListener("change", async () => {
            const answer = await saveDash(state.dash.hosts, $("dash-start").checked);

            if (!answer.ok && answer.status !== 401) {
                toast(answer.data.error || "that was not saved", true);
                $("dash-start").checked = state.dash.start;
            }
        });
        $("dash-grid").addEventListener("click", (event) => {
            const name = event.target.closest && event.target.closest("[data-tile]");

            if (name) {
                openPanel({ type: "host", key: name.dataset.tile });
            }
        });
        $("dash-pick-all").addEventListener("click", () => $("dash-pick-list").querySelectorAll("input").forEach((box) => {
            box.checked = true;
        }));
        $("dash-pick-none").addEventListener("click", () => $("dash-pick-list").querySelectorAll("input").forEach((box) => {
            box.checked = false;
        }));
        $("dash-pick-cancel").addEventListener("click", () => $("dash-pick").close());
        $("dash-pick-form").addEventListener("submit", async (event) => {
            event.preventDefault();
            const picked = [...$("dash-pick-list").querySelectorAll("input:checked")].map((box) => box.value);
            const answer = await saveDash(picked, state.dash.start);

            if (answer.ok) {
                $("dash-pick").close();
            } else if (answer.status !== 401) {
                $("dash-pick-error").hidden = false;
                $("dash-pick-error").textContent = answer.data.error || "that was not saved";
            }
        });
        $("btn-keys-panel").addEventListener("click", () => openPanel({ type: "keys" }));
        $("btn-build").addEventListener("click", () => openPanel({ type: "build" }));
        $("btn-settings").addEventListener("click", () => openPanel({ type: "settings" }));
        $("take-form").addEventListener("submit", takeStart);
        $("take-cancel").addEventListener("click", () => $("take").close());
        $("take-rows").addEventListener("input", takePaint);
        $("take-all").addEventListener("click", () => {
            $("take-rows").querySelectorAll("[data-take]:not(:disabled)").forEach((one) => { one.checked = true; });
            takePaint();
        });
        $("take-none").addEventListener("click", () => {
            $("take-rows").querySelectorAll("[data-take]").forEach((one) => { one.checked = false; });
            takePaint();
        });
        $("btn-hosts").addEventListener("click", () => openPanel({ type: "hosts" }));
        $("reboots-cancel").addEventListener("click", () => answerReboots("cancel"));
        $("reboots-now").addEventListener("click", () => answerReboots("now"));
        $("reboots-wait").addEventListener("click", () => answerReboots("wait"));
        $("panel-body").addEventListener("input", (event) => {
            if (event.target.closest(".host-edit")) {
                edit.dirty = true;
            }
        });
        $("panel-body").addEventListener("toggle", (event) => {
            if (event.target.classList && event.target.classList.contains("host-edit")) {
                edit.open = event.target.open;
            }
        }, true);
        $("panel-close").addEventListener("click", closePanel);
        $("panel-back").addEventListener("click", () => openPanel({ type: "runs" }));
        $("tray-clear").addEventListener("click", () => {
            state.picked.clear();
            render();
        });
        $("confirm-form").addEventListener("submit", confirmed);
        $("confirm-cancel").addEventListener("click", () => {
            $("confirm").close();
            state.pending = null;
        });
        $("search").addEventListener("input", (event) => {
            state.query = event.target.value;
            renderFleet();
        });
        $("chips").addEventListener("click", (event) => {
            if (event.target.closest("#deploy-older")) {
                deployOlder();
                return;
            }

            const tag = event.target.closest("[data-tag]");

            if (tag) {
                // The picked ones go: one that is not shown would be
                // acted on unseen
                state.tag = state.tag === tag.dataset.tag ? "" : tag.dataset.tag;
                state.picked.clear();
                render();
                return;
            }

            const chip = event.target.closest("[data-filter]");

            if (chip) {
                state.filter = chip.dataset.filter;

                if (state.filter === "all" && state.tag) {
                    state.tag = "";
                    render();
                    return;
                }

                renderChips();
                renderFleet();
            }
        });

        $("pick-shown").addEventListener("click", pickShown);
        $("btn-keys").addEventListener("click", showKeys);
        $("panel-body").addEventListener("change", (event) => {
            // The file of a build: its text into the box
            if (event.target.id === "build-file") {
                // The one text file of a build goes into the box; the
                // .tar and its signature are sent as they are
                const one = [...event.target.files].find((f) => !f.name.endsWith(".tar") && !f.name.endsWith(".sig"));

                if (one) {
                    one.text().then((text) => {
                        $("build-text").value = text;
                    });
                }

                return;
            }

            const host = event.target.dataset.keyPick;

            if (!host) {
                return;
            }

            if (event.target.checked) {
                check.picked.set(host, event.target.dataset.fp);
            } else {
                check.picked.delete(host);
            }

            const go = $("keys-trust");
            go.textContent = `Trust the ${check.picked.size} picked key${check.picked.size === 1 ? "" : "s"}`;
            go.disabled = check.picked.size === 0;
        });
        $("fleet").addEventListener("change", (event) => {
            if (event.target.dataset.pickAll) {
                pickShown();
                return;
            }

            // A group: every host in it, folded or not
            const group = event.target.dataset.pickGroup;

            if (group) {
                for (const one of treeHosts()) {
                    if (one.path.includes(group)) {
                        if (event.target.checked) {
                            state.picked.add(one.key);
                        } else {
                            state.picked.delete(one.key);
                        }
                    }
                }

                render();
                return;
            }

            const key = event.target.dataset.pick;

            if (!key) {
                return;
            }

            if (event.target.checked) {
                state.picked.add(key);
            } else {
                state.picked.delete(key);
            }

            render();
        });
        $("fleet").addEventListener("click", (event) => {
            const ignore = event.target.closest("[data-ignore-guest]");

            if (ignore) {
                const key = ignore.dataset.ignoreGuest;
                const want = ignore.dataset.ignore === "1";
                ignore.disabled = true;
                api("/api/guests/ignore", { key, ignore: want }).then((answer) => {
                    ignore.disabled = false;

                    if (!answer.ok) {
                        toast(answer.data.error || "that did not work", true);
                        return;
                    }

                    // Shown so until the overview has it from deploy.sh
                    const row = (state.data.rows || []).find((one) => one.key === key);

                    if (row) {
                        row.ignored = want;
                    }

                    renderFleet();
                });
                return;
            }

            const shown = event.target.closest("[data-show-ignored]");

            if (shown) {
                state.showIgnored = !state.showIgnored;
                state.guestsOpen.add(shown.dataset.showIgnored);

                try {
                    localStorage.setItem("au-show-ignored", state.showIgnored ? "1" : "");
                    localStorage.setItem("au-guests-open", JSON.stringify([...state.guestsOpen]));
                } catch (error) {
                    // Kept for this visit only then
                }

                renderFleet();
                return;
            }

            const guests = event.target.closest("[data-fold-guests]");

            if (guests) {
                const parent = guests.dataset.foldGuests;

                if (state.guestsOpen.has(parent)) {
                    state.guestsOpen.delete(parent);
                } else {
                    state.guestsOpen.add(parent);
                }

                try {
                    localStorage.setItem("au-guests-open", JSON.stringify([...state.guestsOpen]));
                } catch (error) {
                    // Kept for this visit only then
                }

                renderFleet();
                return;
            }

            const fold = event.target.closest("[data-fold]");

            if (fold) {
                const key = fold.dataset.fold;

                if (state.closed.has(key)) {
                    state.closed.delete(key);
                } else {
                    state.closed.add(key);
                }

                saveClosed();
                renderFleet();
                return;
            }

            const under = event.target.closest("[data-pick-under]");

            if (under) {
                pickUnder(under.dataset.pickUnder);
                return;
            }

            if (event.target.closest(".pick")) {
                return;
            }

            const row = event.target.closest(".row.host");

            if (row) {
                openPanel({ type: "host", key: row.dataset.key });
            }
        });

        // An action for what is picked, or for the host of the panel
        const act = async (event) => {
            const button = event.target.closest("[data-action]");

            if (!button) {
                return;
            }

            const keys = button.dataset.host ? [button.dataset.host] : [...state.picked];
            const action = button.dataset.action;

            if (QUESTIONS[action] || action === "backup") {
                start(action, keys);
                return;
            }

            const answer = await send(action, keys, "");

            if (!answer.ok && answer.status !== 401) {
                toast(answer.data.error || "that did not start", true);
            }
        };

        $("tray-actions").addEventListener("click", act);
        $("panel-body").addEventListener("click", (event) => {
            const look = event.target.closest("[data-hostkey]");

            if (look) {
                lookAtKey(look.dataset.hostkey);
                return;
            }

            const trust = event.target.closest("[data-trust]");

            if (trust) {
                trustKey(trust.dataset.host, trust.dataset.trust);
                return;
            }

            if (event.target.closest("#add-go")) {
                addHosts();
                return;
            }

            const save = event.target.closest("#edit-save");

            if (save) {
                saveHostLine(save.dataset.host);
                return;
            }

            if (event.target.closest("#hosts-save")) {
                saveHostsFile();
                return;
            }

            if (event.target.closest("#settings-save")) {
                saveSettings();
                return;
            }

            const kept = event.target.closest("[data-backups]");

            if (kept) {
                openPanel({ type: "backups", key: kept.dataset.backups });
                return;
            }

            // The logs of a host, or one of them
            const logs = event.target.closest("[data-logs]");

            if (logs) {
                openPanel({ type: "logs", key: logs.dataset.logs, name: logs.dataset.logName || "" });
                return;
            }

            if (event.target.closest("[data-log-copy]")) {
                copyText(state.logText || "").then((done) => toast(done ? "The log is on the clipboard" : "The browser did not allow the copy: select the text, or download it", !done));
                return;
            }

            const toHost = event.target.closest("[data-open-host]");

            if (toHost) {
                openPanel({ type: "host", key: toHost.dataset.openHost });
                return;
            }

            const names = event.target.closest("[data-bk-names]");

            if (names) {
                backupNames(names);
                return;
            }

            const get = event.target.closest("[data-bk-get]");

            if (get) {
                event.preventDefault();
                backupGet(get);
                return;
            }

            if (event.target.closest("#build-go")) {
                takeBuild();
                return;
            }

            const use = event.target.closest("[data-build-use]");

            if (use) {
                changeBuild(use.dataset.buildUse, false, false);
                return;
            }

            const drop = event.target.closest("[data-build-drop]");

            if (drop) {
                changeBuild(drop.dataset.buildDrop, true, drop.dataset.current === "1");
                return;
            }

            if (event.target.closest("#keys-check")) {
                checkAll();
                return;
            }

            if (event.target.closest("#keys-trust")) {
                trustPicked();
                return;
            }

            const run = event.target.closest("[data-run]");

            if (run) {
                openPanel({ type: "run", id: run.dataset.run });
                return;
            }

            act(event);
        });

        document.addEventListener("keydown", onKey);

        // A reboot that waits counts down by the second
        setInterval(renderReboots, 1000);
        setInterval(renderAsked, 10000);
        // Back in the foreground: the server asks the hosts when their
        // answers are old (it takes a look at the session as the sign)
        document.addEventListener("visibilitychange", () => {
            if (!document.hidden && state.data && !$("app").hidden) {
                api("/api/session");
            }

            // Nothing is measured for a page nobody looks at
            if (state.data && !$("app").hidden) {
                liveWish();
            }
        });

        // The live measurements: this page's name for them, the graphs
        // move on by the second, and the hosts on screen are said again
        // when the page was scrolled
        const random = new Uint8Array(12);
        crypto.getRandomValues(random);
        live.tab = Array.from(random, (one) => one.toString(16).padStart(2, "0")).join("");
        let scrolled = null;
        setInterval(() => {
            if (!state.data || $("app").hidden || document.hidden) {
                return;
            }

            paintPanel();

            if (live.rows) {
                (state.data.rows || []).filter((r) => r.kind === "host").forEach((r) => paintRow(r.key));
            }
        }, 1000);
        setInterval(() => {
            if (state.data && !$("app").hidden) {
                liveWish();

                // The lines of the tiles move on, and a silent host says so
                if (state.view === "dash" && !document.hidden) {
                    tiles.forEach((node, key) => paintTile(key));
                }
            }
        }, 5000);
        window.addEventListener("scroll", () => {
            clearTimeout(scrolled);
            scrolled = setTimeout(() => {
                if (live.rows && state.data && !$("app").hidden) {
                    liveWish();
                }
            }, 400);
        }, { passive: true });

        // The ages and countdowns move on without news from the hosts
        setInterval(() => {
            if (state.data && !$("app").hidden) {
                renderFleet();

                if (state.panel && state.panel.type === "runs") {
                    renderRuns();
                }
            }
        }, 20000);
    }

    // --- the keyboard ----------------------------------------------------------------------

    function showKeys() {
        const list = $("keys-list");

        if (!list.childElementCount) {
            for (const [title, keys] of KEYS) {
                const part = el("section");
                part.appendChild(el("h3", "", title));
                const dl = el("dl");

                for (const [names, what] of keys) {
                    const dt = el("dt");

                    for (const name of names) {
                        dt.appendChild(el("kbd", "", name));
                    }

                    dl.appendChild(dt);
                    dl.appendChild(el("dd", "", what));
                }

                part.appendChild(dl);
                list.appendChild(part);
            }
        }

        $("keys").showModal();
    }

    // The rows the keys move between: a host, or a row that opens and
    // closes, each by its button
    function stops() {
        return [...$("fleet").querySelectorAll(".row.host .name, .row:not(.host) .fold:not(.none)")];
    }

    function rowWithFocus() {
        const active = document.activeElement;
        return active && active.closest ? active.closest("#fleet .row") : null;
    }

    // The host of the keys: the one with the focus, else the one of the
    // details
    function cursorHost() {
        const row = rowWithFocus();

        if (row) {
            return row.dataset.key || "";
        }

        return state.panel && state.panel.type === "host" ? state.panel.key : "";
    }

    function moveTo(index) {
        const list = stops();

        if (list.length) {
            const button = list[Math.max(0, Math.min(index, list.length - 1))];
            button.focus();
            button.scrollIntoView({ block: "nearest" });
        }
    }

    function moveBy(step) {
        const list = stops();
        const row = rowWithFocus();
        const at = row ? list.findIndex((button) => row.contains(button)) : -1;
        moveTo(at < 0 ? (step > 0 ? 0 : list.length - 1) : at + step);
    }

    // Opens or closes the row with the focus; closing a host that is
    // closed, or one without anything under it, goes to the row above
    function fold(open) {
        const row = rowWithFocus();
        const button = row ? row.querySelector(".fold:not(.none)") : null;

        if (button) {
            const key = button.dataset.fold;

            if (open === state.closed.has(key)) {
                button.click();
                return;
            }
        }

        if (!open) {
            moveBy(-1);
        }
    }

    function keyAction(action) {
        const one = cursorHost();
        let keys = action === "reboot" || action === "reboot_force" ? [one] : (state.picked.size ? [...state.picked] : [one]);
        keys = keys.filter(Boolean);

        if (!keys.length) {
            toast("Pick a host, or move to one, first", true);
            return;
        }

        // z: off when all of them have it on, else on (as in the terminal)
        if (action === "snapshot") {
            action = keys.every((key) => (rowOf(key) || {}).snap === "on") ? "snapshot_off" : "snapshot_on";
        }

        // W: a guest that does not run is started, else those that wait
        if (action === "start_waiting") {
            const down = keys.filter((key) => (rowOf(key) || {}).off);

            if (down.length) {
                action = "guest_start";
                keys = down;
            }
        }

        // w: off when all of them have it, else on
        if (action === "wg_watch") {
            action = keys.every((key) => (((rowOf(key) || {}).info || {}).wgw || "").startsWith("on")) ? "wg_watch_off" : "wg_watch_on";
        }

        doAction(action, keys);
    }

    // An action for these hosts: asked about first where it changes one
    function doAction(action, keys) {
        if (QUESTIONS[action] || action === "backup") {
            start(action, keys);
            return;
        }

        send(action, keys, "").then((answer) => {
            if (!answer.ok && answer.status !== 401) {
                toast(answer.data.error || "that did not start", true);
            }
        });
    }

    // --- the menu of a host ------------------------------------------------------------------
    //
    // A right click on a host (a long press on a touch screen, x or the
    // menu key with the keys): a few facts of it and what can be done,
    // without opening its details. On a host that is one of several picked
    // ones the actions are for all of them, as in a file manager.
    const menu = {
        key: "",
        keys: [],
        // What had the focus, to give it back
        from: null,
        // A long press: its timer, where it began, and the click that
        // follows it, which is not one
        timer: 0,
        x: 0,
        y: 0,
        swallow: false,
    };

    function menuItem(label, what, value, key, cls) {
        const item = el("button", "menu-item" + (cls ? " " + cls : ""));
        item.type = "button";
        item.setAttribute("role", "menuitem");
        item.dataset[what] = value;
        item.appendChild(el("span", "menu-label", label));

        if (key) {
            item.appendChild(el("kbd", "", key));
        }

        return item;
    }

    function closeMenu(refocus) {
        const node = $("menu");

        if (node.hidden) {
            return;
        }

        node.hidden = true;
        node.replaceChildren();
        menu.key = "";

        if (refocus && menu.from && menu.from.isConnected) {
            menu.from.focus();
        } else if (refocus) {
            // The overview was drawn anew meanwhile: the same host again
            const again = menu.fid ? $("fleet").querySelector(`[data-fid="${CSS.escape(menu.fid)}"]`) : null;

            if (again) {
                again.focus();
            }
        }

        menu.from = null;
    }

    // openMenu KEY X Y FROM - the menu of that host at that place of the
    // window (the place of FROM, what it was opened from, without one)
    function openMenu(key, x, y, from) {
        const row = rowOf(key);
        const node = $("menu");

        if (!row) {
            return;
        }

        const several = state.picked.has(key) && state.picked.size > 1;
        menu.key = key;
        menu.keys = several ? [...state.picked] : [key];
        menu.from = from || null;
        menu.fid = from && from.dataset ? from.dataset.fid || "" : "";
        node.replaceChildren();

        const head = el("div", "menu-head");
        const title = el("div", "menu-title");
        title.appendChild(el("strong", "menu-name", several ? `${menu.keys.length} picked hosts` : row.name));

        // On a phone, where little of the page is left to tap beside it
        const close = el("button", "btn quiet menu-close", "Close");
        close.type = "button";
        close.dataset.menuClose = "1";
        title.appendChild(close);
        head.appendChild(title);

        if (several) {
            head.appendChild(el("span", "menu-sub", names(menu.keys).join(", ")));
        } else {
            const facts = el("dl", "facts menu-facts");
            fact(facts, "System", row.system !== "-" ? row.system : "");
            // A host that was never asked has not said what it has
            fact(facts, row.state === "router" ? "OpenWrt" : "autoupgrade", row.version !== "-" ? row.version : (row.state === "unknown" ? "" : "not installed"));
            fact(facts, "Last run", row.run_at ? `${age(row.run_at)} ago, ${row.run_res}` : (row.run_res !== "-" ? row.run_res : ""));
            const next = nextRun(row);
            fact(facts, "Next run", next ? `in ${span(next - now())}` : "");
            fact(facts, "Up", row.boot ? age(row.boot) : "");
            fact(facts, "Backup", row.bk_at ? `${age(row.bk_at)} old` : (row.bk_txt !== "-" ? row.bk_txt : ""));
            head.appendChild(facts);
            const busy = busyOf(key);
            const notes = el("div", "menu-notes");

            if (busy) {
                notes.appendChild(el("span", "note busy", busy));
            }

            for (const note of row.notes.concat(oldAnswer(row))) {
                notes.appendChild(el("span", "note s" + note.sev, note.text));
            }

            if (notes.childElementCount) {
                head.appendChild(notes);
            }
        }

        node.appendChild(head);
        const list = el("div", "menu-list");
        list.appendChild(menuItem(several ? `Details of ${row.name}` : "Details", "menu", "details", "i"));

        if (!several) {
            list.appendChild(menuItem("Edit its line of the hosts file", "menu", "edit", "e"));
            list.appendChild(menuItem("Backups kept", "menu", "backups", ""));
            list.appendChild(menuItem("Logs", "menu", "logs", "l"));
        }

        list.appendChild(menuItem(state.picked.has(key) ? `Unpick ${several ? row.name : "it"}` : "Pick it", "menu", "pick", "Space"));

        const family = withUnder(treeHosts(), key);

        if (family.length > 1) {
            const word = family.every((one) => state.picked.has(one)) ? "Unpick" : "Pick";
            list.appendChild(menuItem(`${word} ${several ? row.name : "it"} and the ${family.length - 1} under it`, "menu", "under", "m"));
        }

        if (several) {
            list.appendChild(menuItem("Pick no host", "menu", "clear", "c"));
        }

        list.appendChild(el("hr", "menu-rule"));

        // For several hosts: what the bar of the picked ones offers, and
        // the release upgrades
        const offer = several
            ? ["refresh", "deploy", "run", "run_reboot", "cancel_reboot", "backup", "release", "release_reboot"]
            : offersFor(row);

        // Several, all of them guests that do not run
        if (several && [...state.picked].every((one) => (rowOf(one) || {}).off)) {
            offer.unshift("guest_start");
        }

        for (const name of offer) {
            if (name === "reboot") {
                list.appendChild(el("hr", "menu-rule"));
            }

            list.appendChild(menuItem(LABELS[name], "act", name, ACTION_KEYS[name] || "", name === "reboot" || name === "reboot_force" ? "danger" : ""));
        }

        node.appendChild(list);
        node.hidden = false;

        // On a narrow screen it is a sheet at the bottom (the style sheet
        // does that); else at the pointer, inside the window
        const sheet = window.matchMedia("(max-width: 40rem)").matches;
        node.classList.toggle("sheet", sheet);

        if (sheet) {
            node.style.removeProperty("left");
            node.style.removeProperty("top");
        } else {
            if (from && !(x > 0 || y > 0)) {
                const box = from.getBoundingClientRect();
                x = box.left;
                y = box.bottom + 4;
            }

            const box = node.getBoundingClientRect();
            const left = Math.max(8, Math.min(x, window.innerWidth - box.width - 8));
            const topAt = Math.max(8, Math.min(y, window.innerHeight - box.height - 8));
            node.style.setProperty("left", left + "px");
            node.style.setProperty("top", topAt + "px");
        }

        const first = node.querySelector(".menu-item");

        if (first) {
            first.focus({ preventScroll: true });
        }
    }

    // What was chosen in the menu
    function menuChosen(item) {
        const key = menu.key;
        const keys = menu.keys;
        const what = item.dataset.menu;
        const action = item.dataset.act;
        closeMenu(!action && (what === "pick" || what === "under"));

        if (action) {
            doAction(action, action === "reboot" || action === "reboot_force" ? [key] : keys);
        } else if (what === "details") {
            openPanel({ type: "host", key });
        } else if (what === "edit") {
            edit.open = true;
            openPanel({ type: "host", key });
            const first = $("panel-body").querySelector(".host-edit input");

            if (first) {
                first.focus();
            }
        } else if (what === "backups") {
            openPanel({ type: "backups", key });
        } else if (what === "logs") {
            openPanel({ type: "logs", key });
        } else if (what === "pick") {
            if (state.picked.has(key)) {
                state.picked.delete(key);
            } else {
                state.picked.add(key);
            }

            render();
        } else if (what === "under") {
            pickUnder(key);
        } else if (what === "clear") {
            state.picked.clear();
            render();
        }
    }

    // The keys while the menu is open: true when the key was its own
    function menuKey(event) {
        const node = $("menu");

        if (node.hidden) {
            return false;
        }

        const items = [...node.querySelectorAll(".menu-item")];
        const at = items.indexOf(document.activeElement);

        if (event.key === "Escape") {
            closeMenu(true);
        } else if (event.key === "ArrowDown") {
            items[(at + 1) % items.length].focus();
        } else if (event.key === "ArrowUp") {
            items[(at - 1 + items.length) % items.length].focus();
        } else if (event.key === "Home") {
            items[0].focus();
        } else if (event.key === "End") {
            items[items.length - 1].focus();
        } else if (event.key === "Tab") {
            closeMenu(true);
        } else {
            // Enter and Space are for the button with the focus; no other
            // key does anything in the overview meanwhile
            return true;
        }

        event.preventDefault();
        return true;
    }

    // The host a place of the page belongs to: a row of the overview, a
    // tile of the dashboard
    function hostAt(target) {
        if (!target || !target.closest) {
            return null;
        }

        const row = target.closest("#fleet .row.host");

        if (row) {
            return { key: row.dataset.key, from: row.querySelector(".name") };
        }

        const tile = target.closest("#dash-grid .tile");
        const name = tile ? tile.querySelector("[data-tile]") : null;
        return name ? { key: name.dataset.tile, from: name } : null;
    }

    function wireMenu() {
        // A right click, the menu key, and the long press where the
        // browser makes one of it. With Shift it is the browser's own menu
        document.addEventListener("contextmenu", (event) => {
            const host = hostAt(event.target);

            if (!host || event.shiftKey) {
                return;
            }

            event.preventDefault();

            // The long press below was first
            if (!$("menu").hidden && menu.key === host.key) {
                return;
            }

            openMenu(host.key, event.clientX, event.clientY, host.from);
        });

        // A long press where the browser makes nothing of it (Safari on a
        // phone): half a second without moving
        document.addEventListener("pointerdown", (event) => {
            menu.swallow = false;
            clearTimeout(menu.timer);

            if (!$("menu").hidden && !event.target.closest("#menu")) {
                closeMenu(false);
            }

            const host = event.pointerType === "touch" ? hostAt(event.target) : null;

            if (!host || event.target.closest("input, .fold")) {
                return;
            }

            menu.x = event.clientX;
            menu.y = event.clientY;
            menu.timer = setTimeout(() => {
                menu.swallow = true;
                openMenu(host.key, menu.x, menu.y, host.from);
            }, 550);
        }, true);

        const still = (event) => {
            if (event.type === "pointermove" && Math.abs(event.clientX - menu.x) + Math.abs(event.clientY - menu.y) < 12) {
                return;
            }

            clearTimeout(menu.timer);
        };

        for (const name of ["pointermove", "pointerup", "pointercancel"]) {
            document.addEventListener(name, still, true);
        }

        // The click a long press ends with chooses nothing: not the host
        // under the finger, and not the entry of the menu that came up there
        document.addEventListener("click", (event) => {
            if (menu.swallow) {
                menu.swallow = false;
                event.preventDefault();
                event.stopPropagation();
            }
        }, true);

        $("menu").addEventListener("click", (event) => {
            const item = event.target.closest(".menu-item");

            if (item) {
                menuChosen(item);
            } else if (event.target.closest("[data-menu-close]")) {
                closeMenu(true);
            }
        });

        // Elsewhere, the menu would point at nothing
        window.addEventListener("scroll", (event) => {
            // Its own list scrolls when it is longer than the window
            if (!(event.target instanceof Element && event.target.closest("#menu"))) {
                closeMenu(false);
            }
        }, { passive: true, capture: true });
        window.addEventListener("resize", () => closeMenu(false));
        window.addEventListener("blur", () => closeMenu(false));
    }

    // The button each text to paste goes with, for Ctrl+Enter
    const PASTE_BUTTONS = { "build-text": "build-go", "add-text": "add-go", "hosts-text": "hosts-save" };

    function onKey(event) {
        // The menu of a host has the keys while it is open
        if (menuKey(event)) {
            return;
        }

        // Only Esc in a dialog; dialogs close themselves with it
        if ($("app").hidden || $("confirm").open || $("keys").open || $("dash-pick").open) {
            return;
        }

        const target = event.target;
        const typing = target.closest && target.closest("input:not([type=checkbox]), textarea, select, [contenteditable]");

        // Ctrl+Enter (Cmd+Enter on a Mac) in a text to paste: its button
        if (event.key === "Enter" && (event.ctrlKey || event.metaKey) && target.tagName === "TEXTAREA") {
            const button = $(PASTE_BUTTONS[target.id] || "");

            if (button && !button.disabled) {
                event.preventDefault();
                button.click();
            }

            return;
        }

        if (event.key === "Escape") {
            if (typing) {
                target.blur();
            } else if (state.panel) {
                closePanel();
            }

            return;
        }

        if (typing || event.ctrlKey || event.metaKey || event.altKey) {
            return;
        }

        const key = event.key;
        const filters = { 1: "all", 2: "look", 3: "bad", 4: "reboot", 5: "old" };
        let done = true;

        if (key === "?") {
            showKeys();
        } else if (key === "/") {
            $("search").focus();
            $("search").select();
        } else if (key === "ArrowDown") {
            moveBy(1);
        } else if (key === "ArrowUp") {
            moveBy(-1);
        } else if (key === "Home") {
            moveTo(0);
        } else if (key === "End") {
            moveTo(Infinity);
        } else if (key === "ArrowRight" || key === "+") {
            fold(true);
        } else if (key === "ArrowLeft" || key === "-") {
            fold(false);
        } else if (key === "*") {
            state.closed.clear();
            saveClosed();
            renderFleet();
        } else if (key === "Enter" && rowWithFocus() && !rowWithFocus().dataset.key) {
            const row = rowWithFocus();
            const button = row.querySelector(".fold:not(.none)");

            if (button) {
                button.click();
            }
        } else if (key === "i" || (key === "Enter" && rowWithFocus())) {
            const host = cursorHost();

            if (host) {
                openPanel({ type: "host", key: host });
            }
        } else if (key === "l") {
            const host = cursorHost();

            if (host) {
                openPanel({ type: "logs", key: host });
            }
        } else if (key === " " && rowWithFocus()) {
            const host = cursorHost();

            if (host) {
                if (state.picked.has(host)) {
                    state.picked.delete(host);
                } else {
                    state.picked.add(host);
                }

                render();
            }

            moveBy(1);
        } else if (filters[key]) {
            state.filter = filters[key];
            renderChips();
            renderFleet();
        } else if (key === "a") {
            pickShown();
        } else if (key === "c") {
            state.picked.clear();
            render();
        } else if (key === "L") {
            if (state.view === "fleet") {
                toggleLive();
            }
        } else if (key === "M") {
            toggleView();
        } else if (key === "m") {
            // A host, or a group by the key of its box
            const group = rowWithFocus() ? rowWithFocus().querySelector("[data-pick-group]") : null;
            const host = group ? group.dataset.pickGroup : cursorHost();

            if (host) {
                pickUnder(host);
            } else {
                toast("Move to a host first", true);
            }
        } else if (key === "S") {
            openPanel({ type: "settings" });
        } else if (key === "v") {
            openPanel({ type: "runs" });
        } else if (key === "k") {
            openPanel({ type: "keys" });
        } else if (key === "g") {
            openPanel({ type: "build" });
        } else if (key === "E") {
            openPanel({ type: "hosts" });
        } else if (key === "e") {
            const host = cursorHost();

            if (host) {
                edit.open = true;
                openPanel({ type: "host", key: host });
                const first = $("panel-body").querySelector(".host-edit input");

                if (first) {
                    first.focus();
                }
            }
        } else if (key === "x") {
            const host = cursorHost();
            const from = rowWithFocus() ? rowWithFocus().querySelector(".name") : $("panel-title");

            if (host) {
                openMenu(host, 0, 0, from);
            }
        } else if (key === "D") {
            deployOlder();
        } else if (key === "R") {
            $("btn-refresh-all").click();
        } else if (KEY_ACTIONS[key]) {
            keyAction(KEY_ACTIONS[key]);
        } else {
            done = false;
        }

        if (done) {
            event.preventDefault();
        }
    }

    async function boot() {
        wire();
        wireMenu();
        const answer = await api("/api/session");

        if (answer.ok) {
            enter(answer.data);
        }
    }

    boot();
}());
