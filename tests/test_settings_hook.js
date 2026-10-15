// Tests for windows/settings-hook.js. Run: node tests/test_settings_hook.js
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const assert = require("assert");
const { apply, hookCommand } = require("../windows/settings-hook.js");

const SCRIPT = path.join(__dirname, "..", "windows", "settings-hook.js");
const SCRIPT_PATH = "C:\\Users\\My Name\\.claude\\hooks\\ct-tab-hook.js";
const CMD = 'node "C:/Users/My Name/.claude/hooks/ct-tab-hook.js"';
const OTHER = { type: "command", command: "python other.py" };
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "ct-settings-"));

const run = (...args) => spawnSync(process.execPath, [SCRIPT, ...args], { encoding: "utf8" });
const ours = (s) => (s.hooks?.SessionStart ?? []).flatMap((g) => g.hooks).filter((h) => h.command.includes("ct-tab-hook.js"));

const cases = {
  "hookCommand quotes the path and uses forward slashes (spaces survive)"() {
    assert.strictEqual(hookCommand(SCRIPT_PATH), CMD);
  },
  "add to settings with no hooks"() {
    const s = apply({ model: "opus" }, "add", CMD);
    assert.deepStrictEqual(s, { model: "opus", hooks: { SessionStart: [{ hooks: [{ type: "command", command: CMD }] }] } });
  },
  "add keeps other hook events and other SessionStart hooks"() {
    const before = { hooks: { Stop: [{ hooks: [OTHER] }], SessionStart: [{ hooks: [OTHER] }] } };
    const s = apply(before, "add", CMD);
    assert.deepStrictEqual(s.hooks.Stop, before.hooks.Stop);
    assert.deepStrictEqual(s.hooks.SessionStart[0], { hooks: [OTHER] });
    assert.strictEqual(ours(s).length, 1);
  },
  "add is idempotent and updates the command"() {
    let s = apply({}, "add", CMD);
    s = apply(s, "add", CMD);
    s = apply(s, "add", 'node "D:/new/ct-tab-hook.js"');
    assert.strictEqual(ours(s).length, 1);
    assert.strictEqual(ours(s)[0].command, 'node "D:/new/ct-tab-hook.js"');
  },
  "remove restores the original shape"() {
    const before = { model: "opus", hooks: { Stop: [{ hooks: [OTHER] }] } };
    assert.deepStrictEqual(apply(apply(before, "add", CMD), "remove"), before);
    assert.deepStrictEqual(apply(apply({ a: 1 }, "add", CMD), "remove"), { a: 1 });
  },
  "remove only drops ct's hook from a shared group"() {
    const before = { hooks: { SessionStart: [{ matcher: "startup", hooks: [OTHER, { type: "command", command: CMD }] }] } };
    assert.deepStrictEqual(apply(before, "remove").hooks.SessionStart, [{ matcher: "startup", hooks: [OTHER] }]);
  },
  "input object is not mutated"() {
    const before = { hooks: { SessionStart: [{ hooks: [OTHER] }] } };
    const copy = structuredClone(before);
    apply(before, "add", CMD);
    assert.deepStrictEqual(before, copy);
  },
  "CLI: backs up, writes, and round-trips the file"() {
    const f = path.join(tmp, "settings.json");
    const original = JSON.stringify({ model: "opus", hooks: { Stop: [{ hooks: [OTHER] }] } }, null, 2) + "\n";
    fs.writeFileSync(f, original);
    assert.strictEqual(run("add", f, SCRIPT_PATH).status, 0);
    assert.strictEqual(fs.readFileSync(`${f}.ct-backup`, "utf8"), original);
    assert.strictEqual(ours(JSON.parse(fs.readFileSync(f, "utf8"))).length, 1);
    assert.strictEqual(run("remove", f).status, 0);
    assert.strictEqual(fs.readFileSync(f, "utf8"), original);
    assert.deepStrictEqual(fs.readdirSync(tmp).sort(), ["settings.json", "settings.json.ct-backup"]);
  },
  "CLI: refuses to touch invalid JSON"() {
    const f = path.join(tmp, "broken.json");
    fs.writeFileSync(f, "{ oops");
    const r = run("add", f, SCRIPT_PATH);
    assert.strictEqual(r.status, 1);
    assert.match(r.stderr, /not valid JSON/);
    assert.strictEqual(fs.readFileSync(f, "utf8"), "{ oops");
  },
  "CLI: creates a missing file on add, ignores it on remove"() {
    const f = path.join(tmp, "new.json");
    assert.strictEqual(run("remove", f).status, 0);
    assert.ok(!fs.existsSync(f));
    assert.strictEqual(run("add", f, SCRIPT_PATH).status, 0);
    assert.strictEqual(ours(JSON.parse(fs.readFileSync(f, "utf8"))).length, 1);
  },
  "CLI: bad usage exits 2"() {
    assert.strictEqual(run().status, 2);
    assert.strictEqual(run("add", path.join(tmp, "x.json")).status, 2);
    assert.strictEqual(run("nuke", path.join(tmp, "x.json")).status, 2);
  },
};

let failed = 0;
for (const [name, fn] of Object.entries(cases)) {
  try { fn(); console.log(`ok   ${name}`); }
  catch (e) { failed++; console.log(`FAIL ${name}\n     ${e.message}`); }
}
fs.rmSync(tmp, { recursive: true, force: true });
console.log(failed ? `\n${failed} failed` : `\nall ${Object.keys(cases).length} passed`);
process.exit(failed ? 1 : 0);
