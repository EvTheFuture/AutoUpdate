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
        filter: "all",
        query: "",
        // What the side panel shows: {type: "host", key}, {type: "runs"} or {type: "run", id}
        panel: null,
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
        cancel_reboot: "Cancel reboot",
        start_waiting: "Start waiting guests",
        backup: "Back up settings",
    };

    // What is asked before an action starts; an action without an entry
    // changes nothing on a host and starts at once
    const QUESTIONS = {
        deploy: (v) => `Deploy autoupgrade ${v} to`,
        run: () => "Deploy and run autoupgrade now on",
        run_reboot: () => "Deploy, run autoupgrade now and reboot when needed on",
        reboot: () => "Reboot now",
        cancel_reboot: () => "Cancel the reboot autoupgrade waits to do on",
        start_waiting: () => "Start the guests that wait on",
    };

    const FILTERS = [
        ["all", "All hosts", () => true, ""],
        ["look", "Need attention", (r) => r.sev >= 1, "warn"],
        ["bad", "Problems", (r) => r.sev === 2, "bad"],
        ["reboot", "Reboot waiting", (r) => r.info.rsched === "1" || r.info.pending === "1", "warn"],
        ["old", "Older version", (r) => r.vsev === 1, "warn"],
    ];

    const COLUMNS = [
        ["os", "OS", false],
        ["ver", "Version", false],
        ["next", "Next run", false],
        ["last", "Last run", false],
        ["up", "Up", true],
        ["pkgs", "Pkgs", true],
        ["bkp", "Backup", true],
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

    function enter(session) {
        state.csrf = session.csrf;
        state.user = session.user;
        $("login").hidden = true;
        $("app").hidden = false;
        $("btn-logout").replaceChildren("Log out", el("span", "who-name", " " + session.user));
        listen();
    }

    function listen() {
        if (state.events) {
            state.events.close();
        }

        const events = new EventSource("/api/events");
        state.events = events;
        events.addEventListener("state", (event) => {
            take(JSON.parse(event.data));
            $("live").classList.remove("off");
            $("live").textContent = "live";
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
        state.skew = (Number(data.meta.now) || Date.now() / 1000) - Date.now() / 1000;

        // What is gone from the hosts file is not picked any more
        const known = new Set(data.rows.filter((r) => r.kind === "host").map((r) => r.key));

        for (const key of [...state.picked]) {
            if (!known.has(key)) {
                state.picked.delete(key);
            }
        }

        render();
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
        $("bar-way").textContent = meta.machine ? `${meta.machine}, hosts reached ${way}, ${meta.version || ""}` : "";
        $("notice").hidden = !state.data.error;
        $("notice").textContent = state.data.error ? "deploy.sh says: " + state.data.error : "";
        const active = state.data.runs.filter((run) => run.alive).length;
        $("runs-count").hidden = active === 0;
        $("runs-count").textContent = active;
        renderChips();
        renderFleet();
        renderTray();
        renderPanel(false);
    }

    function renderChips() {
        const chips = $("chips");
        chips.replaceChildren();

        for (const [id, label, test, tone] of FILTERS) {
            const count = hosts().filter(test).length;

            if (id !== "all" && count === 0 && state.filter !== id) {
                continue;
            }

            const chip = el("button", "chip " + tone, label);
            chip.type = "button";
            chip.dataset.filter = id;
            chip.setAttribute("aria-pressed", String(state.filter === id));
            chip.appendChild(el("b", "", String(count)));
            chips.appendChild(chip);
        }
    }

    // --- the hosts ------------------------------------------------------------------

    function shownRows() {
        const rows = state.data.rows;
        const query = state.query.trim().toLowerCase();
        const test = FILTERS.find((f) => f[0] === state.filter)[2];

        // A filter or a search: the hosts that fit, without the tree
        if (state.filter !== "all" || query) {
            return rows
                .filter((r) => r.kind === "host" && test(r))
                .filter((r) => !query || [r.name, r.key, r.os, r.system, ...r.notes.map((n) => n.text)].join(" ").toLowerCase().includes(query))
                .map((r) => ({ row: r, flat: true }));
        }

        return rows.filter((r) => r.path.every((key) => !state.closed.has(key))).map((r) => ({ row: r, flat: false }));
    }

    // What is under a row: how many hosts need you, how many want a look
    function inside(key) {
        let bad = 0;
        let warn = 0;

        for (const row of hosts()) {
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

    function tone(sev) {
        return sev === 2 ? "t-2" : (sev === 1 ? "t-1" : "");
    }

    function fillCells(row, cells) {
        const os = cells.os;
        // The release as the overview has it, or the system without
        // what is in brackets
        const system = row.system && row.system !== "-" ? row.system.replace(/ *[(,].*$/, "") : "-";
        os.appendChild(el("span", tone(row.ossev), row.os && row.os !== "-" ? row.os : system));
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

        if (row.kind !== "host") {
            const node = el("div", `row ${row.kind === "group" ? "group" : "is-guest"} ${depth}`);
            node.setAttribute("role", "row");
            node.appendChild(el("div", "pick"));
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
                node.appendChild(el("div", "inside", "a guest that is not in the hosts file"));
            }

            return node;
        }

        const node = el("div", `row host sev-${row.sev} ${depth}`);
        node.setAttribute("role", "row");
        node.dataset.key = row.key;
        node.classList.toggle("asked-never", row.state === "unknown");
        node.classList.toggle("is-running", row.info.running === "1");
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

        for (const note of row.notes) {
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
        head.appendChild(el("div", "pick"));
        head.appendChild(el("div", "who", "Host"));
        const labels = el("div", "cells");

        for (const column of COLUMNS) {
            labels.appendChild(el("div", "c", column[1]));
        }

        head.appendChild(labels);
        head.appendChild(el("div", "notes", "Notes"));
        fleet.replaceChildren(head, ...list.map((item) => buildRow(item.row, item.flat)));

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

    function fact(list, label, value, mono) {
        if (!value) {
            return;
        }

        list.appendChild(el("dt", "", label));
        list.appendChild(el("dd", mono ? "mono" : "", value));
    }

    function openPanel(panel) {
        stopFollow();
        state.panel = panel;
        renderPanel(true);
        renderFleet();
    }

    function closePanel() {
        stopFollow();
        state.panel = null;
        $("panel").hidden = true;
        $("app").classList.remove("with-panel");
        renderFleet();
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
            renderHost(panel.key);
        } else if (panel.type === "runs") {
            renderRuns();
        } else if (changed) {
            renderRun(panel.id);
        } else {
            runHeading(panel.id);
        }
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
        const offer = ["refresh", "deploy", "run", "run_reboot"];

        if (row.info.rsched === "1" || row.info.pending === "1") {
            offer.push("cancel_reboot");
        }

        if (row.info.waiting && row.info.waiting !== "-") {
            offer.push("start_waiting");
        }

        offer.push("backup", "reboot");

        for (const name of offer) {
            const button = el("button", "btn" + (name === "reboot" ? " danger" : ""), LABELS[name]);
            button.type = "button";
            button.dataset.action = name;
            button.dataset.host = row.key;
            actions.appendChild(button);
        }

        body.appendChild(actions);

        const facts = el("dl", "facts");
        const opts = row.opts || {};
        let where = row.dest || "";

        if (where && meta.access === "gate") {
            where = meta.gate_user + "@" + where.replace(/^.*@/, "");
        }

        fact(facts, "Address", where + (opts.port ? " port " + opts.port : "") + (opts.via ? " via " + opts.via : ""), true);
        fact(facts, "System", row.system !== "-" ? row.system : "");
        fact(facts, "autoupgrade", row.version !== "-" ? row.version + (row.vsev === 1 ? `, older than ${meta.version} here` : "") : "not installed");
        const next = nextRun(row);
        fact(facts, "Daily run", row.sched && row.sched !== "-" ? row.sched + (next ? `, which is ${clock(next)} here, in ${span(next - now())}` : "") : "");
        fact(facts, "Last run", row.run_at ? `${stamp(row.run_at)}, ${row.run_res}` : row.run_res);
        fact(facts, "Up since", row.boot ? `${stamp(row.boot)} (${age(row.boot)})` : "");
        fact(facts, "Packages changed", row.pkgs ? `${stamp(row.pkgs)} (${age(row.pkgs)} ago)` : "");
        fact(facts, "Backup here", row.bk_at ? `${stamp(row.bk_at)} (${age(row.bk_at)} old)` : row.bk_txt);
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
        fact(facts, "Runs on", opts.on || "");
        fact(facts, "Asked", row.asof !== "-" ? row.asof : "never");
        body.appendChild(facts);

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
            button.appendChild(el("span", "node"));
            button.appendChild(el("span", "cmd", run.cmd));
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
            line.textContent = `${run.cmd}: ${runWord(run)}`;
            line.className = "run-state" + (!run.alive && run.rc !== "0" ? " t-2" : "");
        }
    }

    // A log with the colours of a terminal: what is painted, line by line
    function logPainter(pre) {
        let tail = "";
        let live = null;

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
            tail += text;
            const lines = tail.split("\n");
            tail = lines.pop();

            for (const line of lines) {
                const node = live || el("div");
                live = null;
                paint(node, line);

                if (!node.parentNode) {
                    pre.appendChild(node);
                }
            }

            if (tail) {
                if (!live) {
                    live = el("div");
                    pre.appendChild(live);
                }

                paint(live, tail);
            }

            // Not without end
            while (pre.childNodes.length > 5000) {
                pre.removeChild(pre.firstChild);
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

    function start(action, keys) {
        if (!QUESTIONS[action]) {
            send(action, keys, "");
            return;
        }

        const version = (state.data.meta.version || "").split(" ")[0];
        state.pending = { action, keys };
        $("confirm-title").textContent = LABELS[action];
        $("confirm-text").textContent = QUESTIONS[action](version) + (keys.length === 1 ? " this host?" : ` these ${keys.length} hosts?`);
        const list = $("confirm-hosts");
        list.replaceChildren(...names(keys).map((name) => el("li", "", name)));
        let note = "";

        if (action === "reboot") {
            const under = hosts().filter((r) => r.path.includes(keys[0])).map((r) => r.name);
            note = under.length ? `It takes down what runs on it: ${under.join(", ")}.` : "";
        } else if (action === "run_reboot") {
            note = "A host that needs a reboot after its run goes down right away, with what runs on it.";
        } else if (state.data.meta.access === "gate" && action !== "cancel_reboot" && action !== "start_waiting") {
            note = "Through the gate a deploy needs a build that was signed and published to this control center.";
        }

        $("confirm-note").hidden = !note;
        $("confirm-note").textContent = note;
        $("confirm-pass-row").hidden = true;
        $("confirm-pass").value = "";
        $("confirm-error").hidden = true;
        $("confirm-ok").textContent = LABELS[action];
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
        const answer = await send(pending.action, pending.keys, $("confirm-pass").value);
        $("confirm-ok").disabled = false;

        if (answer.ok) {
            $("confirm").close();
            state.pending = null;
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

        $("login-form").addEventListener("submit", login);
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
            const chip = event.target.closest("[data-filter]");

            if (chip) {
                state.filter = chip.dataset.filter;
                renderChips();
                renderFleet();
            }
        });

        $("fleet").addEventListener("change", (event) => {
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

            if (QUESTIONS[action]) {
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
            const run = event.target.closest("[data-run]");

            if (run) {
                openPanel({ type: "run", id: run.dataset.run });
                return;
            }

            act(event);
        });

        document.addEventListener("keydown", (event) => {
            if (event.key === "Escape" && state.panel && !$("confirm").open) {
                closePanel();
            }
        });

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

    async function boot() {
        wire();
        const answer = await api("/api/session");

        if (answer.ok) {
            enter(answer.data);
        }
    }

    boot();
}());
