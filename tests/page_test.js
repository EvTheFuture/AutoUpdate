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
const [diskSize, diskRoom, disksOf] = new Function(`${source.slice(sizeFrom, sizeTo)}; return [diskSize, diskRoom, disksOf];`)();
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

console.log("page: all passed");
