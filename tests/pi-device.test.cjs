"use strict";
// Remote Tools against a fake Machine server that speaks the Machine frame protocol, as the Reverse Dial file names it.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const fs = require("node:fs/promises");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");

const LAPTOP = "1aa0000000000000000000000000000b", OWN = "2bb0000000000000000000000000000c";
const FOLDER = "C:\\notes";

function frame(type, id, value, bytes = Buffer.alloc(0)) {
  const body = Buffer.from(JSON.stringify(value));
  const header = Buffer.alloc(13);
  header.writeUInt8(type, 0);
  header.writeUInt32BE(id, 1);
  header.writeUInt32BE(body.length, 5);
  header.writeUInt32BE(bytes.length, 9);
  return Buffer.concat([header, body, bytes]);
}

const content = value => Buffer.isBuffer(value) ? value : Buffer.from(value);
const version = value => crypto.createHash("sha1").update(content(value)).digest("hex");

// A fake laptop behind the main PC's server. `files` maps paths to text or bytes. `handle` can answer a method first.
function fakeMachine(files, handle = () => undefined) {
  const requests = [], sockets = new Set();
  const server = net.createServer(socket => {
    sockets.add(socket);
    let buffer = Buffer.alloc(0);
    const reply = (id, value, bytes) => socket.write(frame(2, id, value, bytes));
    socket.on("error", () => {});
    socket.on("data", chunk => {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 13) {
        const id = buffer.readUInt32BE(1), json = buffer.readUInt32BE(5), size = buffer.readUInt32BE(9);
        if (buffer.length < 13 + json + size) break;
        const request = JSON.parse(buffer.subarray(13, 13 + json).toString("utf8"));
        const bytes = buffer.subarray(13 + json, 13 + json + size);
        buffer = buffer.subarray(13 + json + size);
        requests.push(request);
        const { method, params } = request;
        if (handle(method, params, bytes, (value, out) => reply(id, value, out), socket) !== undefined) continue;
        if (method === "hello") {
          reply(id, { result: { protocol: 1, machine: LAPTOP, os: "Windows", level: "full", features: ["exec.start", "files.transfer"] } });
        } else if (method === "files.read") {
          if (!(params.path in files)) reply(id, { error: { code: "not_found", message: "The file does not exist" } });
          else reply(id, { result: { version: version(files[params.path]) } }, content(files[params.path]));
        } else if (method === "files.write") {
          const current = files[params.path];
          if ((current === undefined ? undefined : version(current)) !== params.base) {
            reply(id, { error: { code: "conflict", message: "The file changed on the Machine" } });
          } else {
            files[params.path] = bytes.toString("utf8");
            reply(id, { result: { version: version(files[params.path]) } });
          }
        } else {
          reply(id, { result: {} });
        }
      }
    });
  });
  return { server, requests, sockets };
}

async function setup(files, handle, options = {}) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-device-"));
  const machine = fakeMachine(files, handle);
  await new Promise(resolve => machine.server.listen(0, "127.0.0.1", resolve));
  await fs.mkdir(path.join(dir, "machine", "reverse"), { recursive: true });
  await fs.writeFile(path.join(dir, "machine", "id"), OWN);
  await fs.writeFile(path.join(dir, "machine", "reverse", `${LAPTOP}.json`), JSON.stringify(Object.assign({
    version: 1, machine: LAPTOP, name: "Laptop", port: machine.server.address().port, token: "owner-token",
  }, options.record)));
  const old = { report: process.env.ANVIL_TERMINAL_AGENT_REPORT, project: process.env.ANVIL_TERMINAL_PROJECT };
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "t.agent");
  process.env.ANVIL_TERMINAL_PROJECT = options.project || `anvil-machine://${LAPTOP}/${FOLDER}`;
  const tools = new Map(), handlers = new Map();
  delete require.cache[require.resolve("../data/tools/agent-sessions/pi-device.cjs")];
  require("../data/tools/agent-sessions/pi-device.cjs")({
    registerTool(tool) { tools.set(tool.name, tool); },
    on(name, fn) { handlers.set(name, fn); },
  });
  return {
    tools, handlers, machine, dir,
    run: (name, params, signal) => tools.get(name).execute("call", params, signal, () => {}),
    sent: method => machine.requests.filter(r => r.method === method),
    async close() {
      await handlers.get("session_shutdown")?.();
      for (const socket of machine.sockets) socket.destroy();
      await new Promise(resolve => machine.server.close(resolve));
      process.env.ANVIL_TERMINAL_AGENT_REPORT = old.report;
      process.env.ANVIL_TERMINAL_PROJECT = old.project;
      if (old.report === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
      if (old.project === undefined) delete process.env.ANVIL_TERMINAL_PROJECT;
      await fs.rm(dir, { recursive: true, force: true });
    },
  };
}

async function eventually(check, message) {
  const end = Date.now() + 5000;
  while (!check()) {
    if (Date.now() > end) assert.fail(message);
    await new Promise(resolve => setTimeout(resolve, 10));
  }
}

test("copies a binary larger than one file frame in either direction", async () => {
  const source = crypto.randomBytes(17 * 1024 * 1024 + 19), chunks = [];
  let send;
  const t = await setup({}, (method, p, bytes, reply) => {
    if (method !== "files.transfer") return;
    if (p.op === "send" || p.op === "receive") {
      send = p.op === "send";
      reply({ result: { size: source.length } });
    } else if (p.op === "chunk") {
      if (send) chunks.push(bytes);
      else bytes = source.subarray(p.offset, p.offset + 1024 * 1024);
      reply({ result: { hash: crypto.createHash("sha256").update(bytes).digest("hex") } }, send ? undefined : bytes);
    } else reply({ result: {} });
    return true;
  });
  try {
    const pi_path = path.join(t.dir, "sample.exe"), params = { pi_path, project_path: "sample.exe" };
    await fs.writeFile(pi_path, source);
    const sent = await t.run("remote_copy", { ...params, direction: "send" });
    assert.match(sent.content[0].text, /SHA-256:/);
    assert.ok(Buffer.concat(chunks).equals(source));
    await fs.unlink(pi_path);
    await t.run("remote_copy", { ...params, direction: "receive" });
    assert.ok((await fs.readFile(pi_path)).equals(source));
  } finally { await t.close(); }
});

test("reads, writes and edits the Project's files on the other Machine", async () => {
  const files = { "C:\\notes\\a.md": "one\r\ntwo\r\nthree\r\n" };
  const t = await setup(files);
  try {
    assert.deepEqual([...t.tools.keys()].sort(), ["remote_bash", "remote_copy", "remote_edit", "remote_read", "remote_search", "remote_write"]);
    const read = await t.run("remote_read", { path: "a.md", offset: 2, limit: 1 });
    assert.equal(read.content[0].text, "two\r\n\n[2 more lines. Use offset=3 to continue.]");

    // A relative path starts at the Project's folder, and a file with Windows line ends matches \n text.
    await t.run("remote_edit", { path: "a.md", edits: [{ oldText: "two\nthree", newText: "2\n3" }] });
    assert.equal(files["C:\\notes\\a.md"], "one\r\n2\r\n3\r\n");
    // New lines in the replacement get the file's line ends, also when the old text has none.
    await t.run("remote_edit", { path: "a.md", edits: [{ oldText: "one", newText: "zero\none" }] });
    assert.equal(files["C:\\notes\\a.md"], "zero\r\none\r\n2\r\n3\r\n");
    await assert.rejects(t.run("remote_edit", { path: "a.md", edits: [{ oldText: "missing", newText: "x" }] }), /not in/);

    await t.run("remote_write", { path: "C:/notes/new/b.md", content: "fresh" });
    assert.equal(files["C:\\notes\\new\\b.md"], "fresh");
    await t.run("remote_write", { path: "new/b.md", content: "replaced" });
    assert.equal(files["C:\\notes\\new\\b.md"], "replaced");
    await assert.rejects(t.run("remote_read", { path: "\\notes\\a.md" }), /not clear on Windows/);

    // The tools log in once, with the main PC's owner token and the Machine of the Project key as the relay.
    assert.deepEqual(t.sent("hello").map(r => [r.params.token, r.params.relay]), [["owner-token", LAPTOP]]);
  } finally { await t.close(); }
});

test("keeps reads in the line and byte limits, also for one long line", async () => {
  const t = await setup({ "C:\\notes\\min.js": "a".repeat(60 * 1024) + "\nnext" });
  try {
    const { content: [{ text }] } = await t.run("remote_read", { path: "min.js", limit: 5000 });
    assert.ok(text.startsWith("a".repeat(50 * 1024) + "\n\n[Line 1 is longer than 50 KiB"), text.slice(-200));
    assert.match(text, /offset=2/);
  } finally { await t.close(); }
});

test("refuses to edit a file that is not UTF-8", async () => {
  const files = { "C:\\notes\\latin.txt": Buffer.from([0x63, 0x61, 0x66, 0xe9, 0x0a, 0x78]) };
  const t = await setup(files);
  try {
    await assert.rejects(t.run("remote_edit", { path: "latin.txt", edits: [{ oldText: "x", newText: "y" }] }), /not UTF-8/);
    assert.equal(t.sent("files.write").length, 0);
  } finally { await t.close(); }
});

test("keeps the BOM and the line ends of the file", async () => {
  const files = { "C:\\notes\\bom.txt": "\ufeffa\r\nb", "C:\\notes\\lf.txt": "a\nb" };
  const t = await setup(files);
  try {
    // A \n never matches the inside of \r\n.
    await t.run("remote_edit", { path: "bom.txt", edits: [{ oldText: "\nb", newText: "\nc" }] });
    assert.equal(files["C:\\notes\\bom.txt"], "\ufeffa\r\nc");
    await t.run("remote_edit", { path: "lf.txt", edits: [{ oldText: "b", newText: "b\r\nc" }] });
    assert.equal(files["C:\\notes\\lf.txt"], "a\nb\nc");
  } finally { await t.close(); }
});

test("searches the Project's folder on the other Machine", async () => {
  const t = await setup({}, (method, params, bytes, reply) => {
    if (method === "search.start") return reply({ result: { id: "s" } });
    if (method === "search.read") return reply({ result: { done: true, code: 0 } }, Buffer.from("C:\\notes\\a.md:3:hit\n"));
  });
  try {
    const { content: [{ text }] } = await t.run("remote_search", { pattern: "hit", literal: true });
    assert.equal(text, "C:\\notes\\a.md:3:hit");
    const { params } = t.sent("search.start")[0];
    assert.equal(params.cwd, FOLDER);
    assert.deepEqual(params.args.slice(-5), ["-F", "-e", "hit", "--", FOLDER]);
  } finally { await t.close(); }
});

test("a reply that is not valid fails the request", async () => {
  const t = await setup({ "C:\\notes\\a.md": "x" }, (method, params, bytes, reply) => {
    if (method === "files.write") return reply({});
  });
  try {
    await assert.rejects(t.run("remote_write", { path: "a.md", content: "y" }), /not valid/);
  } finally { await t.close(); }
});

test("a stop before the start sends nothing, also without a connection", async () => {
  const t = await setup({});
  const unhandled = [];
  const listen = error => unhandled.push(error);
  process.on("unhandledRejection", listen);
  const params = { path: "a.md", content: "", edits: [{ oldText: "a", newText: "b" }], pattern: "a", command: "echo" };
  const tools = ["remote_read", "remote_write", "remote_edit", "remote_search", "remote_bash"];
  const connect = net.connect;
  let connects = 0;
  net.connect = (...args) => { connects++; return connect.apply(net, args); };
  try {
    for (const name of tools) await assert.rejects(t.run(name, params, AbortSignal.abort()), /Stopped/);
    assert.equal(connects, 0, "A stopped tool connected");
    await fs.rm(path.join(t.dir, "machine", "reverse", `${LAPTOP}.json`));
    for (const name of tools) await assert.rejects(t.run(name, params, AbortSignal.abort()), /Stopped/);
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(unhandled, []);
  } finally {
    net.connect = connect;
    process.off("unhandledRejection", listen);
    await t.close();
  }
});

test("refuses an edit when the file changed after the read", async () => {
  const files = { "C:\\notes\\a.md": "start" };
  const t = await setup(files, (method, params) => {
    if (method === "files.write") { files[params.path] = "someone else"; return undefined; }
  });
  try {
    await assert.rejects(t.run("remote_edit", { path: "a.md", edits: [{ oldText: "start", newText: "mine" }] }), /changed on Laptop/);
    assert.equal(files["C:\\notes\\a.md"], "someone else");
  } finally { await t.close(); }
});

test("runs a command in the Project's folder and reports its exit code", async () => {
  const commands = [];
  let reads = 0;
  const t = await setup({}, (method, params, bytes, reply) => {
    if (method === "exec.start") { commands.push(params); return reply({ result: { id: "7" } }); }
    if (method === "exec.read") {
      reads++;
      // A character split over two replies stays whole.
      if (reads === 1) return reply({ result: {} }, Buffer.from("half a li\xe2", "latin1"));
      return reply({ result: { done: true, code: commands.length === 1 ? 0 : 3 } }, Buffer.from("\x82\xacne\n", "latin1"));
    }
  });
  try {
    const ok = await t.run("remote_bash", { command: "pwd" });
    assert.equal(ok.content[0].text, "half a li\u20acne\n");
    assert.deepEqual(commands[0], { cwd: FOLDER, command: "pwd" });
    reads = 0;
    await assert.rejects(t.run("remote_bash", { command: "false" }), /exited with code 3/);
    // The Machine server closes a connection for a request that is too large, so the tool never sends it.
    await assert.rejects(t.run("remote_bash", { command: "x".repeat(70 * 1024) }), /larger than 64 KiB/);
    assert.equal(commands.length, 2);
  } finally { await t.close(); }
});

test("a stop during the start cancels the command when its ID arrives", async () => {
  const t = await setup({}, (method, params, bytes, reply) => {
    if (method === "exec.start") { setTimeout(() => reply({ result: { id: "9" } }), 100); return true; }
  });
  try {
    const controller = new AbortController();
    const run = t.run("remote_bash", { command: "sleep 100" }, controller.signal);
    await eventually(() => t.sent("exec.start").length === 1, "The command did not start");
    controller.abort();
    await assert.rejects(run, /Stopped/);
    await eventually(() => t.sent("exec.cancel").length === 1, "The late command was not cancelled");
    assert.deepEqual(t.sent("exec.cancel")[0].params, { id: "9" });

    // A stop before the start sends nothing.
    await assert.rejects(t.run("remote_bash", { command: "echo" }, AbortSignal.abort()), /Stopped/);
    assert.equal(t.sent("exec.start").length, 1);
  } finally { await t.close(); }
});

test("a lost answer says that the other Machine can have done the request, and nothing is sent again", async () => {
  const t = await setup({ "C:\\notes\\a.md": "x" }, (method, params, bytes, reply, socket) => {
    if (method === "files.write") { socket.destroy(); return true; }
  });
  try {
    await assert.rejects(t.run("remote_write", { path: "a.md", content: "y" }), /can have done the request/);
    assert.equal(t.sent("files.write").length, 1);
  } finally { await t.close(); }
});

test("an offline Machine fails the tool and never falls back to this PC", async () => {
  const t = await setup({});
  try {
    await fs.rm(path.join(t.dir, "machine", "reverse", `${LAPTOP}.json`));
    await assert.rejects(t.run("remote_read", { path: "a.md" }), /has not dialed this PC/);
  } finally { await t.close(); }

  // A server that is gone fails the tool at once.
  const closed = net.createServer();
  await new Promise(resolve => closed.listen(0, "127.0.0.1", resolve));
  const port = closed.address().port;
  await new Promise(resolve => closed.close(resolve));
  const refused = await setup({}, undefined, { record: { port } });
  try {
    await assert.rejects(refused.run("remote_read", { path: "a.md" }), /not connected/);
    const { systemPrompt } = await refused.handlers.get("before_agent_start")({ systemPrompt: "Base." });
    assert.match(systemPrompt, /^Base\.\n\n# Project on another Machine/);
  } finally { await refused.close(); }
});

test("refuses a connection that another Machine answers", async () => {
  const files = { "C:\\notes\\a.md": "x" };
  const t = await setup(files, (method, params, bytes, reply) => {
    if (method === "hello") return reply({ result: { protocol: 1, machine: OWN, os: "Windows", features: [] } });
  });
  try {
    await assert.rejects(t.run("remote_write", { path: "a.md", content: "y" }), /another Machine answered/);
    assert.equal(t.sent("files.read").length + t.sent("files.write").length, 0);
  } finally { await t.close(); }
});

test("adds the Project and its AGENTS.md to Pi's instructions", async () => {
  const t = await setup({ "C:\\notes\\AGENTS.md": "Use tabs." });
  try {
    const { systemPrompt } = await t.handlers.get("before_agent_start")({ systemPrompt: "Base." });
    assert.match(systemPrompt, /^Base\.\n\n# Project on another Machine\nYour Project is C:\\notes on Laptop/);
    assert.match(systemPrompt, /act on this PC/);
    assert.match(systemPrompt, /Work on Laptop\. Use this PC only when the user asks/);
    assert.match(systemPrompt, /AGENTS\.md:\nUse tabs\.$/);
  } finally { await t.close(); }
});

test("tells Pi when the other Machine runs PowerShell instead of bash", async () => {
  const t = await setup({}, (method, params, bytes, reply) => {
    if (method === "hello") {
      return reply({ result: { protocol: 1, machine: LAPTOP, os: "Windows", level: "full", features: ["exec.start"], shell: "powershell" } });
    }
    if (method === "exec.start") return reply({ result: { id: "7" } });
    if (method === "exec.read") return reply({ result: { done: true, code: 1 } }, Buffer.from("not recognized"));
  });
  try {
    const { systemPrompt } = await t.handlers.get("before_agent_start")({ systemPrompt: "Base." });
    assert.match(systemPrompt, /remote_bash runs Windows PowerShell/);
    // Pi can miss the instructions while the Machine is offline, so a failed command names the shell too.
    await assert.rejects(t.run("remote_bash", { command: "ls -la" }), /Windows PowerShell/);
  } finally { await t.close(); }
});

test("adds nothing in a Terminal of a local Project or of this PC's own Machine key", async () => {
  for (const project of ["C:\\notes", `anvil-machine://${OWN}/C:\\notes`]) {
    const t = await setup({}, undefined, { project });
    try { assert.equal(t.tools.size, 0); } finally { await t.close(); }
  }
});
