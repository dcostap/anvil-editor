"use strict";
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");

// Run compiled programs with the real Bun preload, without starting an editor.
test("the Pi preload leaves other compiled programs unchanged below a Pi package", (t) => {
  const bun = spawnSync("bun", ["--version"], { encoding: "utf8" });
  if (bun.error && bun.error.code === "ENOENT") return t.skip("Bun is not installed");
  assert.equal(bun.status, 0, bun.stderr);
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "anvil-agent-preload-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 }));
  const bin = path.join(root, ".local", "bin");
  fs.mkdirSync(bin, { recursive: true });
  fs.writeFileSync(path.join(root, "package.json"), JSON.stringify({ name: "@earendil-works/pi-coding-agent" }));
  const source = path.join(root, "probe.cjs");
  fs.writeFileSync(source, `console.log(JSON.stringify({
    args: process.argv.slice(2),
    owner: process.env.ANVIL_TERMINAL_AGENT_OWNER || null
  }));\n`);
  const suffix = process.platform === "win32" ? ".exe" : "";
  const claude = path.join(bin, "claude" + suffix);
  const env = { ...process.env, ANVIL_TERMINAL_AGENT_REPORT: path.join(root, "probe.agent") };
  delete env.ANVIL_TERMINAL_AGENT_OWNER;
  delete env.ANVIL_PI_STATUS;
  delete env.NODE_OPTIONS;
  delete env.BUN_OPTIONS;
  const build = spawnSync("bun", ["build", "--compile", source, "--outfile", claude], {
    env, cwd: root, encoding: "utf8", timeout: 60000
  });
  assert.equal(build.status, 0, build.stderr);

  const preload = path.resolve(__dirname, "../data/tools/agent-sessions/pi.cjs");
  // Relative preload paths also work when the temp or source folder has spaces.
  for (const name of ["pi.cjs", "pi-status.cjs"]) {
    fs.copyFileSync(path.join(path.dirname(preload), name), path.join(root, name));
  }
  env.BUN_OPTIONS = "--preload=./pi.cjs";
  const run = (exe) => {
    const result = spawnSync(exe, [], { env, cwd: root, encoding: "utf8", timeout: 30000 });
    assert.equal(result.status, 0, result.stderr);
    return JSON.parse(result.stdout.trim());
  };
  const other = run(claude);
  assert.deepEqual(other.args, [], "Claude received Pi arguments");
  assert.equal(other.owner, null, "Claude claimed the terminal's Pi session");

  const pi = path.join(bin, "pi" + suffix);
  fs.renameSync(claude, pi);
  const agent = run(pi);
  assert.deepEqual(agent.args, ["--extension", path.join(root, "pi-status.cjs")]);
  assert.match(agent.owner, /^\d+$/);
});

// Pi can open an old conversation, such as through /resume, and write nothing to it.
test("the Pi report names a conversation that Pi opens without writing", (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "anvil-agent-open-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 }));
  fs.writeFileSync(path.join(root, "package.json"), JSON.stringify({ name: "@earendil-works/pi-coding-agent" }));
  const old = path.join(root, "2026-12-04T13-50-03-214Z_01a24151-b3cd-7211-9569-ed59b2be226d.jsonl");
  fs.writeFileSync(old, "{}\n");
  const fresh = path.join(root, "2026-12-08T10-00-00-000Z_01a25000-0000-7000-8000-000000000000.jsonl");
  const report = path.join(root, "probe.agent");
  // A fake interactive Pi loads its --extension and starts sessions as Pi does.
  const script = path.join(root, "pi.js");
  fs.writeFileSync(script, `
    if (process.env.STOP_BEFORE_SESSION_START) process.exit(1);
    const handlers = {};
    const extension = process.argv.find((arg) => arg.endsWith("pi-status.cjs"));
    require(extension)({ on: (event, handler) => { handlers[event] = handler; } });
    const start = (reason, file) => handlers.session_start({ type: "session_start", reason },
      { model: null, sessionManager: { getSessionFile: () => file } });
    const read = () => require("fs").readFileSync(process.env.ANVIL_TERMINAL_AGENT_REPORT, "utf8");
    start("startup", ${JSON.stringify(old)});
    const opened = read();
    handlers.session_shutdown();
    start("new", ${JSON.stringify(fresh)});
    const switched = read();
    // A scanner can prevent a report replacement even if Pi never writes the new conversation.
    const fs = require("node:fs"), temp = process.env.ANVIL_TERMINAL_AGENT_REPORT + ".tmp";
    fs.mkdirSync(temp);
    start("resume", ${JSON.stringify(old)});
    fs.rmdirSync(temp);
    const deadline = Date.now() + 5000;
    const check = () => {
      const retried = read();
      if (retried === switched && Date.now() < deadline) return setTimeout(check, 25);
      console.log(JSON.stringify({ opened, switched, retried }));
    };
    check();
  `);
  const env = { ...process.env, ANVIL_TERMINAL_AGENT_REPORT: report,
    NODE_OPTIONS: `--require ${JSON.stringify(path.resolve(__dirname, "../data/tools/agent-sessions/pi.cjs"))}` };
  delete env.ANVIL_TERMINAL_AGENT_OWNER;
  delete env.ANVIL_PI_STATUS;
  const failed = { ...env, STOP_BEFORE_SESSION_START: "1" };
  assert.equal(spawnSync(process.execPath, [script, "--session", old], { env: failed }).status, 1);
  assert.ok(!fs.existsSync(report), "Pi claimed the conversation before opening it");
  assert.equal(spawnSync(process.execPath, [script, "--no-extensions", "--session", old], { env: failed }).status, 1);
  assert.ok(fs.readFileSync(report, "utf8").includes(`session=${old}\n`), "no explicit-session fallback without extensions");
  const result = spawnSync(process.execPath, [script], { env, cwd: root, encoding: "utf8", timeout: 30000 });
  assert.equal(result.status, 0, result.stderr);
  const { opened, switched, retried } = JSON.parse(result.stdout.trim().split(/\r?\n/).pop());
  assert.match(opened, new RegExp(`^pid=${"\\d+"}$`, "m"));
  assert.ok(opened.includes(`session=${old}\n`), opened);
  // A new conversation replaces the old one, so a revival does not resume the wrong conversation.
  assert.ok(switched.includes(`session=${fresh}\n`), switched);
  assert.ok(retried.includes(`session=${old}\n`), "a transient report failure kept the previous conversation");
  const source = opened.match(/^source=(.+)$/m)?.[1];
  assert.ok(source && retried.includes(`source=${source}\n`));
  const revision = text => Number(text.match(/^revision=(\d+)$/m)?.[1]);
  assert.ok(revision(opened) < revision(switched) && revision(switched) < revision(retried));
});

// Subagents whose results wake Pi, or a session move, continue after Pi's turn. While Pi waits for such work, its step
// names it, so Anvil shows Pi as working and gives no result. A new session clears a step that the last one kept.
test("the Pi step names work that starts the next turn", (t) => {
  const extension = process.env.ANVIL_TEST_PI_STATUS || path.resolve(__dirname, "../data/tools/agent-sessions/pi-status.cjs");
  const steps = [];
  const write = process.stdout.write, tty = process.stdout.isTTY, report = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(os.tmpdir(), "anvil-pi-status-test.agent");
  process.stdout.isTTY = true;
  process.stdout.write = (text) => {
    const found = /\x1b\]7501;state=(\w+):id=step(?::kind=waiting)?(?::msg=([^\x1b]*))?\x1b\\/.exec(String(text));
    if (found) steps.push(found[1] === "clear" ? null : Buffer.from(found[2], "base64").toString("utf8"));
    return true;
  };
  t.after(() => {
    process.stdout.write = write; process.stdout.isTTY = tty;
    if (report === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT; else process.env.ANVIL_TERMINAL_AGENT_REPORT = report;
  });
  const listeners = [];
  const events = { on: (name, handler) => listeners.push([name, handler]),
    emit: (name, data) => listeners.forEach(([event, handler]) => event === name && handler(data)) };
  const start = (reason) => {
    const handlers = {};
    require(extension)({ events, on: (event, handler) => { handlers[event] = handler; } });
    handlers.session_start({ type: "session_start", reason }, { model: null, sessionManager: { getSessionFile: () => null } });
    return (event, data = {}) => handlers[event](data, {});
  };
  let fire = start();
  steps.length = 0;
  fire("agent_start");
  fire("tool_execution_start", { toolCallId: "1", toolName: "subagent_start", args: {} });
  events.emit("anvil:agent-waiting", { source: "subagents", waiting: "2 subagents" });
  fire("tool_execution_end", { toolCallId: "1" });
  fire("agent_end");
  assert.deepEqual(steps, ["subagent_start", "Waiting for the model", "Waiting for 2 subagents"]);
  events.emit("anvil:agent-waiting", { source: "subagents", waiting: null });
  assert.equal(steps.at(-1), null, "Pi still waits after its subagents ended");

  steps.length = 0;
  events.emit("anvil:agent-waiting", { source: "move-session", waiting: "the session move" });
  fire("session_shutdown");
  assert.deepEqual(steps, ["Waiting for the session move"], "The session move lost its step at the shutdown");
  fire = start();
  assert.deepEqual(steps, ["Waiting for the session move", null], "The next session kept the old step");
  events.emit("anvil:agent-waiting", { source: "move-session", waiting: null });
  assert.equal(steps.length, 2, "The ended session still reports");

  // The moved session opens a moment before its first turn. Pi must not look idle in between.
  steps.length = 0;
  events.emit("anvil:agent-waiting", { source: "move-session", waiting: "the session move" });
  fire("session_shutdown");
  events.emit("anvil:agent-waiting", { source: "move-session", waiting: null });
  fire = start("resume");
  fire("agent_start");
  fire("tool_execution_start", { toolCallId: "2", toolName: "read", args: {} });
  assert.deepEqual(steps, ["Waiting for the session move", "read"], "The moved session looked idle");
  fire("agent_end");

  // A compaction is work: /compact while Pi is idle, and an automatic compaction inside a run.
  steps.length = 0;
  fire("session_before_compact", { reason: "manual" });
  fire("session_compact", { reason: "manual" });
  assert.deepEqual(steps, ["Compacting", null], "/compact did not show as work");
  steps.length = 0;
  fire("agent_start");
  fire("session_before_compact", { reason: "threshold" });
  fire("session_compact_failed", { reason: "threshold", errorMessage: "failed" });
  assert.deepEqual(steps, ["Compacting", "Waiting for the model"], "The run lost its step after the compaction");
  fire("agent_end");
});
