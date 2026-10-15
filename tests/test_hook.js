// Tests for windows/claude-tab-hook.js: run it as Claude would (JSON on
// stdin) and check what it writes. Run: node tests/test_hook.js
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const assert = require("assert");

const HOOK = path.join(__dirname, "..", "windows", "claude-tab-hook.js");
const ID = "f0194a88-cd95-452d-ba25-99f57e0c1fca";
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "ct-hook-"));

// Run the hook with the given stdin and CT_TAB_FILE (undefined = not set).
function run(stdin, tabFile) {
  const env = { ...process.env };
  delete env.CT_TAB_FILE;
  if (tabFile !== undefined) env.CT_TAB_FILE = tabFile;
  return spawnSync(process.execPath, [HOOK], { input: stdin, env, encoding: "utf8" });
}

const cases = {
  "writes session_id to CT_TAB_FILE"() {
    const f = path.join(tmp, "a.claude");
    const r = run(JSON.stringify({ session_id: ID, source: "startup" }), f);
    assert.strictEqual(r.status, 0);
    assert.strictEqual(fs.readFileSync(f, "utf8"), ID + "\n");
  },
  "overwrites on /clear (new id replaces old)"() {
    const f = path.join(tmp, "b.claude");
    fs.writeFileSync(f, ID + "\n");
    const id2 = "11111111-2222-3333-4444-555555555555";
    run(JSON.stringify({ session_id: id2, source: "clear" }), f);
    assert.strictEqual(fs.readFileSync(f, "utf8"), id2 + "\n");
  },
  "prints nothing (stdout would be injected into Claude's context)"() {
    const r = run(JSON.stringify({ session_id: ID }), path.join(tmp, "c.claude"));
    assert.strictEqual(r.stdout, "");
    assert.strictEqual(r.stderr, "");
  },
  "no-op outside a ct tab"() {
    const r = run(JSON.stringify({ session_id: ID }), undefined);
    assert.strictEqual(r.status, 0);
    assert.strictEqual(r.stdout, "");
  },
  "malformed stdin: exit 0, no file"() {
    const f = path.join(tmp, "d.claude");
    const r = run("{not json", f);
    assert.strictEqual(r.status, 0);
    assert.ok(!fs.existsSync(f));
  },
  "non-uuid session_id rejected"() {
    const f = path.join(tmp, "e.claude");
    for (const bad of ["../../etc", "", 42, null, "x".repeat(36)]) {
      run(JSON.stringify({ session_id: bad }), f);
      assert.ok(!fs.existsSync(f), `wrote file for ${JSON.stringify(bad)}`);
    }
  },
  "unwritable target: exit 0 silently"() {
    const r = run(JSON.stringify({ session_id: ID }), path.join(tmp, "missing-dir", "f.claude"));
    assert.strictEqual(r.status, 0);
    assert.strictEqual(r.stderr, "");
  },
  "leaves no temp files behind"() {
    const d = fs.mkdtempSync(path.join(tmp, "clean-"));
    run(JSON.stringify({ session_id: ID }), path.join(d, "g.claude"));
    assert.deepStrictEqual(fs.readdirSync(d), ["g.claude"]);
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
