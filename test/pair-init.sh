#!/usr/bin/env bash
# Headless smoke test for codefish: a real `pi --mode rpc` pair process with a
# fake nvim socket, exercising /pair-init, a prompt, and /pair-refresh.
#
# Usage: test/pair-init.sh [planner-session.jsonl]
#   planner-session.jsonl defaults to the most recent session for this repo.
#
# Requires: pi on PATH, node, and a working provider/model config in ~/.pi/agent.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

PLANNER="${1:-}"
if [ -z "$PLANNER" ]; then
  # most recent session for the current repo
  SAFE="--$(echo "$ROOT" | sed 's#^/##; s#[/:]#-#g')--"
  PLANNER="$(ls -t "$HOME/.pi/agent/sessions/$SAFE"/*.jsonl 2>/dev/null | head -1 || true)"
fi
if [ -z "$PLANNER" ] || [ ! -f "$PLANNER" ]; then
  echo "no planner session found; pass one explicitly" >&2
  exit 1
fi
echo "planner: $PLANNER"

SOCK="/tmp/codefish-test-$$.sock"
DIR="/tmp/codefish-test-$$"
rm -rf "$DIR"
mkdir -p "$DIR"

# Fake nvim socket: answers editor_* with a static state.
node -e '
const { createServer } = require("node:net");
const fs = require("node:fs");
const sockPath = process.argv[1];
try { fs.rmSync(sockPath); } catch {}
const server = createServer((conn) => {
  conn.setEncoding("utf8");
  let buf = "";
  conn.on("data", (c) => {
    buf += c;
    let nl;
    while ((nl = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, nl); buf = buf.slice(nl + 1);
      const msg = JSON.parse(line);
      let result = [];
      if (msg.method === "editor_state") result = { file: "src/main.zig", line: 42, col: 7, filetype: "zig", dirty: true, diagnostics: 1 };
      if (msg.method === "editor_diagnostics") result = [{ line: 42, col: 3, severity: 2, message: "unused local" }];
      conn.write(JSON.stringify({ id: msg.id, result }) + "\n");
    }
  });
});
server.listen(sockPath);
setTimeout(() => { server.close(); fs.rmSync(sockPath, { force: true }); }, 90000);
' "$SOCK" &
FAKE_PID=$!
trap 'kill $FAKE_PID 2>/dev/null || true; rm -f "$SOCK"; rm -rf "$DIR"' EXIT
sleep 0.3

{
  sleep 2
  printf '{"id":"1","type":"prompt","message":"/pair-init %s"}\n' "$PLANNER"
  sleep 12
  printf '{"id":"2","type":"prompt","message":"say hello"}\n'
  sleep 25
  printf '{"id":"3","type":"prompt","message":"/pair-refresh"}\n'
  sleep 30
  printf '{"id":"4","type":"get_messages"}\n'
  sleep 2
} | CODE_EDITOR_SOCKET="$SOCK" pi --mode rpc -e "$ROOT/pi/pair.ts" --pair --session-dir "$DIR" \
  >"$DIR/out.jsonl" 2>"$DIR/err.log" || true

echo "--- responses ---"
node -e '
const fs = require("node:fs");
for (const line of fs.readFileSync(process.argv[1], "utf8").split("\n")) {
  if (!line.trim()) continue;
  let r; try { r = JSON.parse(line); } catch { continue; }
  if (r.type === "response") console.log("RESP", r.command, r.success, JSON.stringify(r.data ?? r.error ?? null).slice(0, 140));
  else if (r.type === "extension_error") console.log("EXT_ERR", r.error);
  else if (r.type === "extension_ui_request" && r.method === "notify") console.log("NOTIFY", (r.message || "").replace(/\n/g, " ").slice(0, 140));
}
' "$DIR/out.jsonl"

echo "--- session files ---"
node -e '
const fs = require("node:fs");
const path = require("node:path");
const dir = process.argv[1];
const files = fs.readdirSync(dir).filter((f) => f.endsWith(".jsonl")).sort();
console.log("count:", files.length);
for (const f of files) {
  const lines = fs.readFileSync(path.join(dir, f), "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const hdr = lines[0];
  const custom = lines.filter((l) => l.type === "custom" || l.type === "custom_message").map((l) => `${l.type}:${l.customType}`);
  const roles = lines.filter((l) => l.type === "message").map((l) => l.message.role);
  console.log(f.slice(0, 36), "parent=", (hdr.parentSession || "").split("/").pop() || "-", "custom=", custom.join(","));
  console.log("   roles:", roles.slice(0, 4).join(","), "...", roles.slice(-3).join(","));
  for (const l of lines) {
    if (l.type === "custom_message" && l.customType === "codefish-handoff") {
      console.log("   handoff:", String(l.content).replace(/\n/g, " ").slice(0, 140));
    }
  }
}
' "$DIR"

node -e '
const fs = require("node:fs");
let failed = false;
for (const line of fs.readFileSync(process.argv[1], "utf8").split("\n")) {
  if (!line.trim()) continue;
  let r; try { r = JSON.parse(line); } catch { continue; }
  if (r.type === "extension_error") { console.log("EXT_ERR", r.error); failed = true; }
  if (r.type === "response" && r.success === false) { console.log("RESP_FAIL", r.command, r.error); failed = true; }
}
process.exit(failed ? 1 : 0);
' "$DIR/out.jsonl" || { echo "FAILED: errors in output" >&2; exit 1; }
echo "OK"
