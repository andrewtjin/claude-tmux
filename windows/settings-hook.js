// Add or remove ct's SessionStart hook in a Claude Code settings.json,
// leaving every other setting and hook untouched.
//
//   node settings-hook.js add    <settings.json> <path to ct-tab-hook.js>
//   node settings-hook.js remove <settings.json>
//
// `add` takes the hook script's path, not a ready-made command, and quotes it
// itself: PowerShell 5.1 strips embedded quotes from native-command arguments.
//
// ct's entry is recognised by MARKER in its command, so `add` is idempotent
// (re-running updates the command in place) and `remove` never touches hooks
// it didn't create. Before changing an existing file it copies it to
// <settings.json>.ct-backup; the write itself is temp-file + rename, so a
// crash can't leave Claude with a truncated settings file.

const fs = require("fs");

const MARKER = "ct-tab-hook.js";

const isOurs = (h) => typeof h?.command === "string" && h.command.includes(MARKER);

// The settings.json command that runs the hook script at `scriptPath`.
const hookCommand = (scriptPath) => `node "${scriptPath.replace(/\\/g, "/")}"`;

// Pure transform: returns the new settings object (input is not mutated).
function apply(settings, action, command) {
  const out = structuredClone(settings);
  const groups = (out.hooks?.SessionStart ?? [])
    .map((g) => ({ ...g, hooks: (g.hooks ?? []).filter((h) => !isOurs(h)) }))
    .filter((g) => g.hooks.length > 0);
  if (action === "add") groups.push({ hooks: [{ type: "command", command }] });
  if (groups.length > 0) {
    out.hooks = { ...out.hooks, SessionStart: groups };
  } else if (out.hooks) {
    delete out.hooks.SessionStart;
    if (Object.keys(out.hooks).length === 0) delete out.hooks;
  }
  return out;
}

function main([action, path, scriptPath]) {
  if (!["add", "remove"].includes(action) || !path || (action === "add" && !scriptPath)) {
    console.error("usage: settings-hook.js add <settings.json> <hook script> | remove <settings.json>");
    return 2;
  }
  const command = scriptPath && hookCommand(scriptPath);
  const exists = fs.existsSync(path);
  const text = exists ? fs.readFileSync(path, "utf8") : "{}";
  let settings;
  try {
    settings = JSON.parse(text);
  } catch (e) {
    // Never overwrite a file we can't parse: it may hold the user's edits.
    console.error(`settings-hook: ${path} is not valid JSON, leaving it alone (${e.message})`);
    return 1;
  }
  // Match the file's existing trailing-newline style so the diff is only the hook.
  const eol = exists && !text.endsWith("\n") ? "" : "\n";
  const next = JSON.stringify(apply(settings, action, command), null, 2) + eol;
  if (exists && next === text) return 0;
  if (!exists && action === "remove") return 0;
  if (exists) fs.copyFileSync(path, `${path}.ct-backup`);
  const tmp = `${path}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, next);
  fs.renameSync(tmp, path);
  return 0;
}

module.exports = { apply, hookCommand, MARKER };
if (require.main === module) process.exit(main(process.argv.slice(2)));
