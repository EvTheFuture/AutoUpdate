#!/usr/bin/env node
// Tests of the page's own logic (web/static/app.js) that needs no browser:
// the lines a terminal would show of a run log.
"use strict";

const assert = require("assert");
const fs = require("fs");
const path = require("path");

const source = fs.readFileSync(path.join(__dirname, "..", "web", "static", "app.js"), "utf8");
const begin = source.indexOf("    function termLines(most) {");
const end = source.indexOf("    // A log with the colours of a terminal", begin);
assert.ok(begin > 0 && end > begin, "termLines is where it was");
const termLines = new Function(`${source.slice(begin, end)}; return termLines;`)();

// shown TEXT... - the lines after these chunks, without the empty one the
// cursor waits on
function shown(...chunks) {
    const push = termLines(5000);
    let now = null;

    for (const chunk of chunks) {
        now = push(chunk);
    }

    const lines = now.lines.slice();

    if (lines[lines.length - 1] === "") {
        lines.pop();
    }

    return lines;
}

const up = (n) => `\x1b[${n}A`;
const line = (text) => `\r${text}\x1b[K\n`;

// A plain log
assert.deepStrictEqual(shown("one\ntwo\n"), ["one", "two"]);
assert.deepStrictEqual(shown("on", "e\ntw", "o"), ["one", "two"]);

// The board of a deploy: drawn, then drawn again in place every second
const first = line("  files     connecting   0:00") + line("  jellyfin  connecting   0:00");
const second = up(2) + line("  files     installing   0:01") + line("  jellyfin  connecting   0:01");
assert.deepStrictEqual(shown("Deploying to 2 hosts ...\n", first, second),
    ["Deploying to 2 hosts ...", "  files     installing   0:01", "  jellyfin  connecting   0:01"]);

// A row that did not change is stepped over
const third = up(2) + "\x1b[1B" + line("  jellyfin  checking     0:02");
assert.deepStrictEqual(shown(first, third), ["  files     connecting   0:00", "  jellyfin  checking     0:02"]);

// A host is done: its line goes above the board, the board is one shorter
// and what is left of it below is erased
const done = up(2) + line("  jellyfin  done, check ok") + line("  files     checking     0:03") + "\x1b[J";
assert.deepStrictEqual(shown(first, done, "\nHost(s): 2 done\n"),
    ["  jellyfin  done, check ok", "  files     checking     0:03", "", "Host(s): 2 done"]);

// Colours stay in the line; a sequence cut in two by the chunks waits
assert.deepStrictEqual(shown("\x1b[32mdone\x1b[0m\n"), ["\x1b[32mdone\x1b[0m"]);
assert.deepStrictEqual(shown("a\nb\n\x1b[", "2A\rc\x1b[K\n"), ["c", "b"]);

// Only what changed is said to have changed
const push = termLines(5000);
push(first);
assert.deepStrictEqual([...push(third).dirty], [1]);

// Not without end: the oldest lines go
const few = termLines(3);
const last = few("1\n2\n3\n4\n5\n");
assert.strictEqual(last.dropped, 3);
assert.deepStrictEqual(last.lines, ["4", "5", ""]);

// The live measurements: a rate in words
const from = source.indexOf('    // "840 bit/s", "15 kbit/s"');
const to = source.indexOf("    // How full something is", from);
assert.ok(from > 0 && to > from, "rate is where it was");
const rate = new Function(`${source.slice(from, to)}; return rate;`)();
assert.strictEqual(rate(0), "0 bit/s");
assert.strictEqual(rate(105), "840 bit/s");
assert.strictEqual(rate(1920), "15 kbit/s");
assert.strictEqual(rate(262500), "2.1 Mbit/s");
assert.strictEqual(rate(125000000), "1.0 Gbit/s");

// The size of a disk in words, and what is used and free of it
const sizeFrom = source.indexOf('    // "412 MB", "1.3 GB", "2.4 TB"');
const sizeTo = source.indexOf("    // The network interfaces of a host", sizeFrom);
assert.ok(sizeFrom > 0 && sizeTo > sizeFrom, "diskSize is where it was");
const [diskSize, diskRoom, disksOf, guestsOf, backendsOf, guestsFolded, takeDoes] = new Function(
    `${source.slice(sizeFrom, sizeTo)}; return [diskSize, diskRoom, disksOf, guestsOf, backendsOf, guestsFolded, takeDoes];`)();
assert.strictEqual(diskSize(512), "512 KB");
assert.strictEqual(diskSize(2048), "2.0 MB");
assert.strictEqual(diskSize(52428800), "50.0 GB");
assert.strictEqual(diskSize(209715200), "200 GB");
assert.strictEqual(diskSize(2684354560), "2.5 TB");
assert.strictEqual(diskRoom({ dsize: { "/": 52428800 }, dused: { "/": 35651584 }, dfree: { "/": 16777216 } }, "/"),
    "34.0 GB used, 16.0 GB free of 50.0 GB");
assert.strictEqual(diskRoom({ disk: { "/": 68 } }, "/"), "");
// A file system mounted read-only is never the fullest one
assert.deepStrictEqual(disksOf({ disk: { "/": 12, "/media/usb": 99, "/var": 40 }, dro: { "/media/usb": 1 } }),
    [["/var", 40, false], ["/", 12, false], ["/media/usb", 99, true]]);
assert.deepStrictEqual(disksOf({ disk: { "/": 68 } }), [["/", 68, false]]);
assert.deepStrictEqual(disksOf({}), []);

// The guests of a dom0: its own numbers, and what the driver domains see
// of a guest under its id
const dom0 = {
    xid: { "Domain-0": 0, web: 5, db: 12, idle: 7, held: 9 },
    xst: { "Domain-0": 1, web: 2, db: 1, idle: 2, held: 3 },
    xvc: { "Domain-0": 4, web: 2, db: 4, idle: 1, held: 1 },
    xmem: { "Domain-0": 4096, web: 2048, db: 8192, idle: 512, held: 512 },
    xcpu: { "Domain-0": 20, web: 150, db: 40, idle: 1 },
    vrx: { 5: 100 },
    vtx: { 5: 10 },
};
const guests = guestsOf(dom0, [{ vrx: { 5: 400, 12: 7 }, vtx: { 5: 40, 12: 9 } }, { vrd: { 12: 2048 }, vwr: { 12: 4096 } }]);
assert.deepStrictEqual(guests.map((one) => one.name), ["Domain-0", "db", "held", "idle", "web"]);
assert.deepStrictEqual(guests[4], { name: "web", id: 5, state: 2, vcpus: 2, mem: 2048, cpu: 150, busy: 75, rx: 500, tx: 50, rd: undefined, wr: undefined });
assert.deepStrictEqual([guests[1].rx, guests[1].tx, guests[1].rd, guests[1].wr, guests[1].busy], [7, 9, 2048, 4096, 10]);
assert.deepStrictEqual([guests[2].cpu, guests[2].busy, guests[2].rx], [undefined, undefined, undefined]);
assert.deepStrictEqual(guestsOf({}, []), []);
// Folded: the three that use the most, and the one that is paused
assert.deepStrictEqual(guestsFolded(guests).map((one) => one.name), ["Domain-0", "db", "held", "web"]);
assert.deepStrictEqual(backendsOf("ha:zfshost+~netdriver,mail:zfshost,zfshost:nvmehost"), ["zfshost", "netdriver", "nvmehost"]);
assert.deepStrictEqual(backendsOf("-"), []);
assert.deepStrictEqual(backendsOf(undefined), []);

// What a backup does with a part: ticked or not, how old its backup is,
// how old it may get
assert.deepStrictEqual(takeDoes(false, 0, 7, 1000000, false), [false, "left out"]);
assert.deepStrictEqual(takeDoes(true, 0, 7, 1000000, false), [true, "taken: no backup yet"]);
assert.deepStrictEqual(takeDoes(true, 1000000 - 3 * 86400, 7, 1000000, false), [false, "skipped: backup 3 days old"]);
assert.deepStrictEqual(takeDoes(true, 1000000 - 9 * 86400, 7, 1000000, false), [true, "taken: backup 9 days old"]);
assert.deepStrictEqual(takeDoes(true, 1000000 - 3 * 86400, 0, 1000000, false), [true, "taken: backup 3 days old"]);
assert.deepStrictEqual(takeDoes(true, 1000000 - 7300, 0, 1000000, true), [true, "taken: backup 2 h old, sent if changed"]);
assert.deepStrictEqual(takeDoes(true, 1000000 - 600, 1, 1000000, true), [false, "skipped: backup 10 min old"]);

// A host with everything under it, at any depth; a group has no host of
// its own. All of them picked, or none when they all are
const underAt = source.indexOf("    function withUnder(rows, key) {");
const underEnd = source.indexOf("    function pickUnder(key) {", underAt);
assert.ok(underAt > 0 && underEnd > underAt, "withUnder is where it was");
const [withUnder, allOrNone] = new Function(`${source.slice(underAt, underEnd)}; return [withUnder, allOrNone];`)();
const tree = [
    { key: "atlas", path: ["group:lab"] },
    { key: "web", path: ["group:lab", "atlas"] },
    { key: "box", path: ["group:lab", "atlas", "web"] },
    { key: "web2", path: ["group:lab"] },
    { key: "alone", path: [] },
];
assert.deepStrictEqual(withUnder(tree, "atlas"), ["atlas", "web", "box"]);
assert.deepStrictEqual(withUnder(tree, "web"), ["web", "box"]);
assert.deepStrictEqual(withUnder(tree, "alone"), ["alone"]);
assert.deepStrictEqual(withUnder(tree, "group:lab"), ["atlas", "web", "box", "web2"]);
const picked = new Set(["web", "alone"]);
allOrNone(picked, withUnder(tree, "atlas"));
assert.deepStrictEqual([...picked].sort(), ["alone", "atlas", "box", "web"]);
allOrNone(picked, withUnder(tree, "atlas"));
assert.deepStrictEqual([...picked], ["alone"]);
allOrNone(picked, []);
assert.deepStrictEqual([...picked], ["alone"]);

console.log("page: all passed");

// A tag chosen: only the hosts with it, in their groups, which count what
// is left; a host above one without the tag is left out, with its other
// guests
const rowsAt = source.indexOf("    // The tags of a host: tags= on its line");
const rowsEnd = source.indexOf("    function hosts() {", rowsAt);
assert.ok(rowsAt > 0 && rowsEnd > rowsAt, "treeRows is where it was");
const treeRows = new Function("state", `${source.slice(rowsAt, rowsEnd)}; return treeRows;`);
const host = (key, way, tags) => ({ key, kind: "host", depth: way.length, path: way, sub: 0, opts: tags ? { tags } : {} });
const group = (key, way, sub) => ({ key, kind: "group", depth: way.length, path: way, sub });
const all = [
    group("group:eu", [], 2),
    group("group:eu/fra1", ["group:eu"], 2),
    host("kvm1", ["group:eu", "group:eu/fra1"], "kvm,prod"),
    { key: "guest:kvm1:x", kind: "guest", depth: 3, path: ["group:eu", "group:eu/fra1", "kvm1"], sub: 0 },
    host("web", ["group:eu", "group:eu/fra1"], ""),
    group("group:asia", [], 1),
    host("dom0", ["group:asia"], ""),
    host("nested", ["group:asia", "dom0"], "kvm"),
    { key: "guest:dom0:y", kind: "guest", depth: 2, path: ["group:asia", "dom0"], sub: 0 },
    host("alone", [], "prod"),
];
const told = (tag) => treeRows({ tag, data: { rows: all } })().map((row) => `${row.depth} ${row.key} ${row.sub}`);
assert.strictEqual(told("").length, all.length);
assert.deepStrictEqual(told("kvm"),
    ["0 group:eu 1", "1 group:eu/fra1 1", "2 kvm1 1", "3 guest:kvm1:x 0", "0 group:asia 1", "1 nested 0"]);
assert.deepStrictEqual(told("prod"), ["0 group:eu 1", "1 group:eu/fra1 1", "2 kvm1 1", "3 guest:kvm1:x 0", "0 alone 0"]);
