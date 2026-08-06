#!/usr/bin/env node
// ACP smoke test for the pi-acp bridge used by codecompanion.nvim.
//
//   node acp-smoke.mjs [bridge-command]
//
// bridge-command defaults to $CC_PI_ACP_CMD, then `pi-acp` on PATH.
// Exits non-zero on any failure. Covers:
//   1. initialize handshake (protocolVersion 1)
//   2. session/new (absolute cwd; models advertised)
//   3. session/prompt with streamed agent_message_chunk -> stopReason end_turn
//   4. tool-use turn that writes a real file; file contents asserted
//   5. settle guard: pi >= 0.80.4 requires `agent_settled` handling in the
//      bridge's dist (regression lock for svkozak/pi-acp#79)
import { spawn, spawnSync } from "node:child_process";
import { readFileSync, rmSync } from "node:fs";
import { execSync } from "node:child_process";

const target = "/tmp/acp-smoke-target.txt";
rmSync(target, { force: true });

// --- locate the bridge -----------------------------------------------------
const cmd = process.argv[2] || process.env.CC_PI_ACP_CMD || "pi-acp";
const resolved = spawnSync("sh", ["-c", `command -v ${cmd}`], { encoding: "utf8" })
  .stdout.trim();
if (!resolved) {
  console.error(`FAIL: bridge command not found on PATH: ${cmd}`);
  process.exit(1);
}

// --- settle guard (static) ---------------------------------------------------
const piVersionOut = spawnSync("pi", ["--version"], { encoding: "utf8" }).stdout || "";
const m = piVersionOut.match(/(\d+)\.(\d+)\.(\d+)/);
const piNeedsSettled =
  m && (+m[1] > 0 || +m[2] > 80 || (+m[2] === 80 && +m[3] >= 4));
// The shim's real dist lives under the pnpm global root.
let distPath = null;
try {
  distPath = execSync("pnpm root -g", { encoding: "utf8" }).trim() + "/pi-acp/dist/index.js";
} catch {}
if (piNeedsSettled && distPath) {
  const dist = readFileSync(distPath, "utf8");
  if (!dist.includes('case "agent_settled"')) {
    console.error(
      `FAIL: pi ${m[0]} emits agent_settled but the installed bridge (${distPath}) ` +
        "does not handle it — ACP turns would complete early. Install pi-acp >= 0.0.33."
    );
    process.exit(1);
  }
}

// --- ACP client --------------------------------------------------------------
const child = spawn(resolved, [], { stdio: ["pipe", "pipe", "inherit"] });
let buf = "";
const pending = new Map();
let nextId = 1;
let streamed = "";

function send(method, params, timeoutMs = 120_000) {
  const id = nextId++;
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    setTimeout(() => {
      if (pending.has(id)) {
        pending.delete(id);
        reject(new Error(`timeout waiting for ${method}`));
      }
    }, timeoutMs);
  });
}

child.stdout.on("data", (chunk) => {
  buf += chunk.toString("utf8");
  let idx;
  while ((idx = buf.indexOf("\n")) !== -1) {
    let line = buf.slice(0, idx);
    buf = buf.slice(idx + 1);
    if (line.endsWith("\r")) line = line.slice(0, -1);
    if (!line.trim()) continue;
    const msg = JSON.parse(line);
    if (msg.id !== undefined && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      msg.error ? reject(new Error(JSON.stringify(msg.error))) : resolve(msg.result);
    } else if (msg.method === "session/update") {
      const u = msg.params?.update;
      if (u?.sessionUpdate === "agent_message_chunk" && u.content?.type === "text") {
        streamed += u.content.text;
      }
    } else if (msg.method === "session/request_permission") {
      // Auto-approve: smoke runs in /tmp with a scratch target only.
      child.stdin.write(JSON.stringify({
        jsonrpc: "2.0", id: msg.id,
        result: { outcome: { outcome: "selected", optionId: msg.params.options[0].optionId } },
      }) + "\n");
    }
  }
});

function fail(msg) {
  console.error("FAIL:", msg);
  child.kill();
  process.exit(1);
}

const init = await send("initialize", {
  protocolVersion: 1,
  clientCapabilities: { fs: { readTextFile: true, writeTextFile: true } },
  clientInfo: { name: "acp-smoke", version: "1.0.0" },
});
if (init.protocolVersion !== 1) fail(`unexpected protocolVersion ${init.protocolVersion}`);
console.log("ok 1 initialize");

const sess = await send("session/new", { cwd: "/tmp", mcpServers: [] });
if (!sess.sessionId) fail("no sessionId");
console.log("ok 2 session/new", sess.sessionId);

const r1 = await send("session/prompt", {
  sessionId: sess.sessionId,
  prompt: [{ type: "text", text: "Reply with exactly the text: ACP SMOKE OK. Do not use any tools." }],
});
if (r1.stopReason !== "end_turn") fail(`prompt 1 stopReason ${r1.stopReason}`);
if (!streamed.includes("ACP SMOKE OK")) fail("streamed reply missing marker");
console.log("ok 3 prompt + streaming");

const r2 = await send("session/prompt", {
  sessionId: sess.sessionId,
  prompt: [{
    type: "text",
    text: `Use your write tool to create the file ${target} containing exactly: written via acp\nThen stop.`,
  }],
});
if (r2.stopReason !== "end_turn") fail(`prompt 2 stopReason ${r2.stopReason}`);
const written = readFileSync(target, "utf8").trim();
if (written !== "written via acp") fail(`file contents: ${JSON.stringify(written)}`);
console.log("ok 4 tool use (real file write)");

console.log("ok 5 agent_settled guard");
console.log("ACP SMOKE PASSED");
child.kill();
process.exit(0);
