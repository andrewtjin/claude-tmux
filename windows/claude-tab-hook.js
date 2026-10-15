// Claude Code SessionStart hook for ct.
//
// ct gives every tmux tab a file path in CT_TAB_FILE (forwarded from WSL to
// Windows via WSLENV, which also translates it to a Windows path). This hook
// records the conversation's session_id in that file so `ct` can later run
// `claude --resume <id>` in the same tab. SessionStart fires on startup,
// /clear, /resume and compaction, so the file always tracks the tab's
// *current* conversation.
//
// Contract: never block or break Claude. Outside a ct tab (no CT_TAB_FILE)
// it does nothing; on any error it exits 0 silently. It must print nothing:
// SessionStart stdout is injected into Claude's context.

const fs = require("fs");

const target = process.env.CT_TAB_FILE;

// Not launched from a ct tab: nothing to record.
if (!target) process.exit(0);

let input = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => (input += chunk));
process.stdin.on("end", () => {
  try {
    const id = JSON.parse(input).session_id;
    // Session ids are UUIDs; reject anything else rather than write junk
    // that ct would later pass to `claude --resume`.
    if (typeof id !== "string" || !/^[0-9a-f-]{36}$/i.test(id)) return;
    // Write-then-rename so ct never reads a half-written file.
    const tmp = `${target}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, id + "\n");
    fs.renameSync(tmp, target);
  } catch {
    // Malformed stdin or an unwritable path: stay silent, Claude carries on.
  }
});
