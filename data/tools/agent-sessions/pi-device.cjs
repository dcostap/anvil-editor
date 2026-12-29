// Remote Tools for a Pi from another Machine. See docs/pi-from-another-machine.md.
// A Terminal whose Project is on another Machine, `anvil-machine://<id>/<folder>`, gives Pi these tools. They read,
// write, edit, search and run commands through a Reverse Dial or this PC's Linux pairing. Pi's other
// tools keep acting on this PC. In other Terminals the extension adds nothing.
"use strict";
const fs = require("fs");
const net = require("net");
const crypto = require("crypto");
const path = require("path");
const { StringDecoder } = require("string_decoder");

const PROTOCOL = 1;
const MAX_LINES = 2000, MAX_BYTES = 50 * 1024, MAX_FILE = 16 * 1024 * 1024, MAX_INSTRUCTIONS = 32 * 1024;
// The Machine server closes a connection whose request JSON is larger than this.
const MAX_REQUEST_JSON = 64 * 1024;
const MAX_REPLY_JSON = 16 * 1024 * 1024, MAX_REPLY_BYTES = MAX_FILE + 1024 * 1024;
const HANDSHAKE_MS = 15000, INSTRUCTIONS_MS = 5000;

function failure(code, message, extra) {
  return Object.assign(new Error(message), { code }, extra);
}

function frame(id, value, bytes = Buffer.alloc(0)) {
  const body = Buffer.from(JSON.stringify(value));
  if (body.length > MAX_REQUEST_JSON) throw failure("too_large", "The request is larger than 64 KiB");
  const header = Buffer.alloc(13);
  header.writeUInt8(1, 0);
  header.writeUInt32BE(id, 1);
  header.writeUInt32BE(body.length, 5);
  header.writeUInt32BE(bytes.length, 9);
  return Buffer.concat([header, body, bytes]);
}

// Reply frames from a byte stream. `push` returns the complete replies, or throws for a frame that is not valid.
function decoder() {
  const chunks = [];
  let size = 0, header;
  function take(count) {
    const out = Buffer.allocUnsafe(count);
    let at = 0;
    while (at < count) {
      const chunk = chunks[0], used = Math.min(chunk.length, count - at);
      chunk.copy(out, at, 0, used);
      at += used;
      if (used === chunk.length) chunks.shift(); else chunks[0] = chunk.subarray(used);
    }
    size -= count;
    return out;
  }
  return function push(chunk) {
    chunks.push(chunk);
    size += chunk.length;
    const replies = [];
    for (;;) {
      if (!header) {
        if (size < 13) return replies;
        const bytes = take(13);
        header = { type: bytes.readUInt8(0), id: bytes.readUInt32BE(1), json: bytes.readUInt32BE(5), size: bytes.readUInt32BE(9) };
        if (header.type !== 2 || header.json > MAX_REPLY_JSON || header.size > MAX_REPLY_BYTES) throw new Error("invalid reply frame");
      }
      if (size < header.json + header.size) return replies;
      // A reply has a result object or an error with a code and a message, never both.
      const value = JSON.parse(take(header.json).toString("utf8"));
      const object = item => item !== null && typeof item === "object" && !Array.isArray(item);
      const valid = object(value) && (value.error === undefined
        ? object(value.result)
        : value.result === undefined && object(value.error) && typeof value.error.code === "string"
          && typeof value.error.message === "string");
      if (!valid) throw new Error("invalid reply");
      replies.push({ id: header.id, value, bytes: take(header.size) });
      header = undefined;
    }
  };
}

// One logged-in connection to the Project's Machine, or a rejection. A lost connection fails each open request with
// `disconnected`: the Machine can have done it, so the tools never send a write or a command again.
function open(record, machine, onEnd) {
  let connection;
  const promise = new Promise((resolve, reject) => {
    const socket = net.connect(record.port, "127.0.0.1");
    const pending = new Map(), push = decoder();
    let nextId = 1, ended = false;
    connection = {
      hello: undefined,
      send(method, params, bytes) {
        if (ended) return Promise.reject(failure("offline", `${record.name} is not connected`));
        let data;
        try { data = frame(nextId, { method, params: params || {} }, bytes); } catch (error) { return Promise.reject(error); }
        const id = nextId++;
        return new Promise((done, fail) => {
          pending.set(id, { done, fail });
          socket.write(data);
        });
      },
      end(error) {
        if (ended) return;
        ended = true;
        clearTimeout(timer);
        socket.destroy();
        for (const waiter of pending.values()) waiter.fail(error);
        pending.clear();
        reject(failure("offline", `${record.name} is not connected: ${error.message}`));
        onEnd(connection);
      },
    };
    const timer = setTimeout(() => connection.end(new Error("no answer")), HANDSHAKE_MS);
    socket.on("data", chunk => {
      let replies;
      try { replies = push(chunk); } catch (error) { return connection.end(failure("disconnected", `${record.name} sent a reply that is not valid`)); }
      for (const { id, value, bytes } of replies) {
        const waiter = pending.get(id);
        pending.delete(id);
        if (!waiter) continue;
        if (value.error) waiter.fail(failure(value.error.code, value.error.message, { bytes, details: value.error }));
        else waiter.done({ result: value.result, bytes });
      }
    });
    socket.on("error", () => {});
    socket.on("close", () => connection.end(failure("disconnected",
      `The connection to ${record.name} ended before its answer. ${record.name} can have done the request.`)));
    socket.on("connect", () => {
      const route = record.paired ? { paired: machine } : { relay: machine };
      connection.send("hello", { protocol: PROTOCOL, token: record.token, ...route }).then(({ result }) => {
        // The relay must reach the Project's Machine. Any other answer can be this PC.
        if (result.machine !== machine) return connection.end(new Error("another Machine answered"));
        clearTimeout(timer);
        connection.hello = result;
        resolve(connection);
      }, error => connection.end(error));
    });
  });
  // Ends the connection, also while it logs in.
  promise.end = error => connection.end(error);
  return promise;
}

// The connection to the Project's Machine. It connects again after a drop, but `close` is permanent.
function link(userdir, machine, folder) {
  let current, closed = false;
  const file = path.join(userdir, "machine", "reverse", `${machine}.json`);
  function record() {
    let value;
    if (folder.startsWith("/") && !folder.startsWith("//")) {
      try {
        const paired = JSON.parse(fs.readFileSync(path.join(userdir, "machines", `${machine}.json`), "utf8"));
        if (paired.machine === machine && paired.level === "full" && paired.pin) {
          const owner = JSON.parse(fs.readFileSync(path.join(userdir, "machine", "server.json"), "utf8"));
          value = { machine, paired: true, name: paired.host, token: owner.token, port: owner.port };
        }
      } catch {}
    }
    if (!value) try { value = JSON.parse(fs.readFileSync(file, "utf8")); } catch {}
    if (!value || value.machine !== machine || !Number.isInteger(value.port) || value.port < 1 || value.port > 65535
        || typeof value.token !== "string") return undefined;
    value.name = typeof value.name === "string" && value.name ? value.name : "The Project's Machine";
    return value;
  }
  const name = () => record()?.name || "The Project's Machine";
  return {
    name,
    connect() {
      if (closed) return Promise.reject(failure("closed", "Pi ended"));
      if (current) return current;
      const found = record();
      if (!found) return Promise.reject(failure("offline", `${name()} has not dialed this PC. Remote Tools work again when it does.`));
      // A connection that ends lets the next request connect again.
      const attempt = open(found, machine, () => { if (current === attempt) current = undefined; });
      attempt.catch(() => {});
      current = attempt;
      return attempt;
    },
    close() {
      closed = true;
      current?.end(failure("closed", "Pi ended"));
    },
  };
}

function text(content, details = {}) {
  return { content: [{ type: "text", text: content }], details };
}

// Rejects when `signal` aborts. The work behind `promise` continues.
function until(promise, signal) {
  if (!signal) return promise;
  if (signal.aborted) {
    promise.catch(() => {});
    return Promise.reject(failure("aborted", "Stopped"));
  }
  return new Promise((resolve, reject) => {
    const stop = () => reject(failure("aborted", "Stopped"));
    signal.addEventListener("abort", stop, { once: true });
    promise.then(resolve, reject).finally(() => signal.removeEventListener("abort", stop));
  });
}

// The last lines and bytes of command output, as Pi's bash tool keeps them.
function tail(output) {
  let lines = output.split("\n"), cut = false;
  if (lines.length > MAX_LINES) { lines = lines.slice(-MAX_LINES); cut = true; }
  let result = lines.join("\n");
  if (Buffer.byteLength(result) > MAX_BYTES) { result = Buffer.from(result).subarray(-MAX_BYTES).toString("utf8"); cut = true; }
  return cut ? `[Earlier output cut]\n${result}` : result;
}

module.exports = function (pi) {
  const report = process.env.ANVIL_TERMINAL_AGENT_REPORT, key = process.env.ANVIL_TERMINAL_PROJECT;
  if (!report || !key || process.env.ANVIL_PI_DEVICE === "0") return;
  const parsed = /^anvil-machine:\/\/([0-9a-f]{8,64})\/(.+)$/.exec(key);
  if (!parsed) return;
  const userdir = path.resolve(path.dirname(report), "..");
  let own;
  try { own = fs.readFileSync(path.join(userdir, "machine", "id"), "utf8").trim(); } catch {}
  const [, machine, folder] = parsed;
  if (machine === own) return;
  const device = link(userdir, machine, folder);
  const transfers = new Set();

  // Paths keep the form of the Project's Machine. A relative path starts at the Project's folder. The Machine
  // server checks that the result is in one of its Projects.
  function resolve(connection, file) {
    if (typeof file !== "string" || !file) throw new Error("path must be text");
    if (connection.hello.os !== "Windows") return file.startsWith("/") ? file : `${folder.replace(/\/+$/, "")}/${file}`;
    const windows = file.replace(/\//g, "\\");
    if (/^[A-Za-z]:\\/.test(windows) || windows.startsWith("\\\\")) return windows;
    if (/^[A-Za-z]:/.test(windows) || windows.startsWith("\\")) {
      throw new Error(`${file} is not clear on Windows. Give a full path, such as C:\\folder\\file, or a path in the Project.`);
    }
    return `${folder.replace(/[\\/]+$/, "")}\\${windows}`;
  }

  // A stopped tool never connects.
  function connect(signal) {
    if (signal?.aborted) return Promise.reject(failure("aborted", "Stopped"));
    return until(device.connect(), signal);
  }

  async function read(connection, file) {
    const { result, bytes } = await connection.send("files.read", { path: file });
    return { version: result.version, bytes };
  }

  // Sends one write. A lost answer fails the tool; the write is never sent again.
  async function write(connection, file, content, base, signal) {
    const bytes = Buffer.from(content, "utf8");
    if (bytes.length > MAX_FILE) throw new Error("The file is larger than 16 MiB");
    if (signal?.aborted) throw failure("aborted", "Stopped");
    try {
      await until(connection.send("files.write", { path: file, base }, bytes), signal);
    } catch (error) {
      if (error.code === "conflict") throw new Error(`${file} changed on ${device.name()} after the read. Read it again.`);
      if (error.code === "aborted") throw new Error(`Stopped before the answer. ${device.name()} can have written ${file}.`);
      throw error;
    }
  }

  // Runs one streamed request, such as a command or a search, until it ends or `signal` aborts it. An abort cancels
  // the request on its own connection, also when the start answers after the abort.
  async function stream(connection, start, params, names, signal, onChunk) {
    if (signal?.aborted) throw failure("aborted", "Stopped");
    const started = connection.send(start, params);
    const cancel = ({ result }) => { connection.send(names.cancel, { id: result.id }).catch(() => {}); };
    let id;
    try {
      id = (await until(started, signal)).result.id;
    } catch (error) {
      if (error.code === "aborted") started.then(cancel, () => {});
      throw error;
    }
    try {
      for (;;) {
        const { result, bytes } = await until(connection.send(names.read, { id }), signal);
        if (bytes.length) onChunk(bytes);
        if (result.done) return result;
      }
    } catch (error) {
      if (error.code === "aborted") cancel({ result: { id } });
      throw error;
    }
  }

  pi.registerTool({ name: "remote_read", label: "Read on the Project's Machine",
    description: "Read a text file on the Project's Machine. A relative path starts at the Project's folder. Gives up to 2000 lines or 50 KiB; use offset and limit for more.",
    parameters: { type: "object", required: ["path"], properties: { path: { type: "string" },
      offset: { type: "number", description: "First line, from 1" }, limit: { type: "number", description: "Number of lines, up to 2000" } } },
    async execute(_id, { path: file, offset, limit }, signal) {
      const connection = await connect(signal);
      const target = resolve(connection, file);
      const { bytes } = await until(read(connection, target), signal);
      if (bytes.subarray(0, 8000).includes(0)) return text(`${target} is a binary file of ${bytes.length} bytes.`);
      const lines = bytes.toString("utf8").split("\n");
      const first = Math.max(1, Math.floor(offset || 1));
      const count = Math.min(MAX_LINES, Math.max(1, Math.floor(limit || MAX_LINES)));
      if (first > lines.length) return text(`${target} has ${lines.length} lines.`, { path: target });
      const shown = [];
      let used = 0, note = "";
      for (const line of lines.slice(first - 1, first - 1 + count)) {
        const size = Buffer.byteLength(line) + (shown.length ? 1 : 0);
        if (used + size > MAX_BYTES) {
          if (!shown.length) {
            shown.push(Buffer.from(line).subarray(0, MAX_BYTES).toString("utf8"));
            note = `\n\n[Line ${first} is longer than 50 KiB and is cut. Use remote_bash with cut or head -c to see more.]`;
          }
          break;
        }
        shown.push(line);
        used += size;
      }
      const next = first + shown.length;
      if (next <= lines.length && !note) note = `\n\n[${lines.length - next + 1} more lines. Use offset=${next} to continue.]`;
      else if (next <= lines.length) note += ` [More lines follow. Use offset=${next} to continue.]`;
      return text(shown.join("\n") + note, { path: target });
    } });

  pi.registerTool({ name: "remote_write", label: "Write on the Project's Machine",
    description: "Create or replace a whole text file on the Project's Machine. A relative path starts at the Project's folder.",
    parameters: { type: "object", required: ["path", "content"], properties: { path: { type: "string" }, content: { type: "string" } } },
    async execute(_id, { path: file, content }, signal) {
      if (typeof content !== "string") throw new Error("content must be text");
      const connection = await connect(signal);
      const target = resolve(connection, file);
      let base;
      try { base = (await until(read(connection, target), signal)).version; } catch (error) { if (error.code !== "not_found") throw error; }
      await write(connection, target, content, base, signal);
      return text(`Wrote ${Buffer.byteLength(content)} bytes to ${target} on ${device.name()}.`, { path: target });
    } });

  pi.registerTool({ name: "remote_edit", label: "Edit on the Project's Machine",
    description: "Replace exact text in a UTF-8 file on the Project's Machine. Each oldText must match one place in the original file. A relative path starts at the Project's folder.",
    parameters: { type: "object", required: ["path", "edits"], properties: { path: { type: "string" },
      edits: { type: "array", items: { type: "object", required: ["oldText", "newText"],
        properties: { oldText: { type: "string" }, newText: { type: "string" } } } } } },
    async execute(_id, { path: file, edits }, signal) {
      if (!Array.isArray(edits) || !edits.length) throw new Error("edits needs at least one edit");
      const connection = await connect(signal);
      const target = resolve(connection, file);
      const { version, bytes } = await until(read(connection, target), signal);
      let original;
      // The BOM stays in the text, so the write keeps it.
      try { original = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes); } catch {
        throw new Error(`${target} is not UTF-8 text. Use remote_bash to change it.`);
      }
      // Old and new text get the file's line ends, so a \n never matches inside \r\n.
      const crlf = original.includes("\r\n");
      const ends = value => crlf ? value.replace(/\r?\n/g, "\r\n") : value.replace(/\r\n/g, "\n");
      const places = edits.map(({ oldText, newText }, index) => {
        if (typeof oldText !== "string" || !oldText || typeof newText !== "string") throw new Error(`Edit ${index + 1} needs oldText and newText`);
        oldText = ends(oldText);
        const at = original.indexOf(oldText);
        if (at < 0) throw new Error(`Edit ${index + 1}: oldText is not in ${target}`);
        if (original.indexOf(oldText, at + 1) >= 0) throw new Error(`Edit ${index + 1}: oldText matches more than one place`);
        return { at, end: at + oldText.length, newText: ends(newText) };
      }).sort((a, b) => a.at - b.at);
      for (let i = 1; i < places.length; i++) {
        if (places[i].at < places[i - 1].end) throw new Error("Two edits overlap");
      }
      let result = original;
      for (const place of [...places].reverse()) result = result.slice(0, place.at) + place.newText + result.slice(place.end);
      await write(connection, target, result, version, signal);
      return text(`Edited ${target} on ${device.name()}: ${places.length} replacement${places.length === 1 ? "" : "s"}.`, { path: target });
    } });

  pi.registerTool({ name: "remote_bash", label: "Run on the Project's Machine",
    description: "Run a shell command on the Project's Machine, in the Project's folder. Standard error goes into the output. Gives the last 2000 lines.",
    parameters: { type: "object", required: ["command"], properties: { command: { type: "string" },
      timeout: { type: "number", description: "Seconds before the command stops" } } },
    async execute(_id, { command, timeout }, signal, onUpdate) {
      if (typeof command !== "string" || !command.trim()) throw new Error("command must be text");
      const controller = new AbortController();
      const stop = () => controller.abort();
      if (signal?.aborted) throw failure("aborted", "Stopped");
      signal?.addEventListener("abort", stop, { once: true });
      const timer = timeout > 0 ? setTimeout(stop, timeout * 1000) : undefined;
      const utf8 = new StringDecoder("utf8");
      let output = "";
      try {
        const connection = await connect(controller.signal);
        if (!connection.hello.features?.includes("exec.start")) throw new Error(`Update Anvil on ${device.name()} to run commands there.`);
        const result = await stream(connection, "exec.start", { cwd: folder, command }, { read: "exec.read", cancel: "exec.cancel" },
          controller.signal, bytes => {
            output += utf8.write(bytes);
            if (output.length > 4 * MAX_BYTES) output = output.slice(-2 * MAX_BYTES);
            onUpdate?.(text(tail(output)));
          });
        output += utf8.end();
        const shown = tail(output) || "(no output)";
        // Pi expects bash. Its instructions name PowerShell only when the Machine was online before the turn.
        const shell = connection.hello.shell === "powershell" ? " in Windows PowerShell, because that PC has no Git Bash" : "";
        if (result.code !== 0) throw new Error(`${shown}\n\nCommand exited with code ${result.code ?? result.error}${shell}`);
        return text(shown);
      } catch (error) {
        if (controller.signal.aborted && !signal?.aborted) throw new Error(`${tail(output)}\n\nCommand timed out after ${timeout} seconds`);
        throw error;
      } finally {
        clearTimeout(timer);
        signal?.removeEventListener("abort", stop);
      }
    } });

  pi.registerTool({ name: "remote_copy", label: "Copy between Machines",
    description: "Copy one file, including large binaries, between the Pi Machine and the Project's Machine. Never overwrites. Use send for Pi to Project or receive for Project to Pi. Give an absolute path on the Pi Machine.",
    parameters: { type: "object", required: ["direction", "pi_path", "project_path"], properties: {
      direction: { type: "string", enum: ["send", "receive"] }, pi_path: { type: "string" }, project_path: { type: "string" } } },
    async execute(_id, { direction, pi_path, project_path }, signal) {
      if (!["send", "receive"].includes(direction) || !path.isAbsolute(pi_path)) throw new Error("Give a direction and an absolute Pi Machine path");
      const upload = direction === "send", transfer = link(userdir, machine, folder);
      transfers.add(transfer);
      let file, temp, offset = 0;
      const digest = crypto.createHash("sha256");
      try {
        signal?.throwIfAborted();
        const c = await until(transfer.connect(), signal);
        if (!c.hello.features?.includes("files.transfer")) throw new Error("Update Anvil on the Project's Machine to copy files");
        const call = (params, bytes) => { signal?.throwIfAborted(); return until(c.send("files.transfer", params, bytes), signal); };
        const start = await call({ op: direction, path: resolve(c, project_path) });
        if (upload) file = await fs.promises.open(pi_path, "r");
        else {
          await fs.promises.mkdir(path.dirname(pi_path), { recursive: true });
          const candidate = `${pi_path}.anvil-copy-${crypto.randomUUID()}`;
          file = await fs.promises.open(candidate, "wx", 0o600); temp = candidate;
        }
        const stat = await file.stat();
        if (!stat.isFile()) throw new Error("Expected a regular file");
        const size = upload ? stat.size : start.result.size;
        if (!Number.isSafeInteger(size) || size < 0) throw new Error("Invalid file size");
        const buffer = upload && Buffer.allocUnsafe(1024 * 1024);
        while (offset < size) {
          let bytes;
          if (upload) {
            const { bytesRead } = await file.read(buffer, 0, Math.min(buffer.length, size - offset));
            bytes = buffer.subarray(0, bytesRead);
          }
          const reply = await call({ op: "chunk", offset }, bytes);
          if (!upload) bytes = reply.bytes;
          if (!bytes.length || offset + bytes.length > size || crypto.createHash("sha256").update(bytes).digest("hex") !== reply.result.hash) throw new Error("Copy verification failed");
          if (!upload) await file.writeFile(bytes);
          digest.update(bytes); offset += bytes.length;
        }
        if (upload && (await file.stat()).mtimeMs !== stat.mtimeMs) throw new Error("Source changed during copy");
        await file.close(); file = null;
        await call({ op: "finish", offset });
        if (!upload) await fs.promises.link(temp, pi_path);
        return text(`Copied ${offset} bytes. SHA-256: ${digest.digest("hex")}`);
      } finally {
        transfer.close();
        transfers.delete(transfer);
        if (file) await file.close();
        if (temp) await fs.promises.unlink(temp);
      }
    },
  });

  pi.registerTool({ name: "remote_search", label: "Search on the Project's Machine",
    description: "Search file contents on the Project's Machine with ripgrep. Gives file:line:text for each match. path is a folder or file in the Project's folder.",
    parameters: { type: "object", required: ["pattern"], properties: { pattern: { type: "string", description: "A regular expression, or text with literal" },
      path: { type: "string" }, ignore_case: { type: "boolean" }, literal: { type: "boolean" } } },
    async execute(_id, { pattern, path: file, ignore_case, literal }, signal) {
      if (typeof pattern !== "string" || !pattern) throw new Error("pattern must be text");
      const connection = await connect(signal);
      const args = ["rg", "--line-number", "--no-heading", "--with-filename", "--color", "never"];
      if (ignore_case) args.push("-i");
      if (literal) args.push("-F");
      args.push("-e", pattern, "--", file ? resolve(connection, file) : folder);
      const utf8 = new StringDecoder("utf8");
      let output = "", cut = false;
      const result = await stream(connection, "search.start", { args, cwd: folder }, { read: "search.read", cancel: "search.cancel" },
        signal, bytes => { if (output.length < 4 * MAX_BYTES) output += utf8.write(bytes); else cut = true; });
      if (!cut) output += utf8.end();
      if (result.code === 1 && !output) return text("No matches.");
      if (result.code !== 0 && result.code !== 1) throw new Error(`Search failed: ${result.error || result.code}`);
      let lines = output.replace(/\n$/, "").split("\n"), note = cut ? "More matches" : "";
      if (cut) lines.pop();
      if (lines.length > 200) { lines = lines.slice(0, 200); note = "More matches"; }
      let shown = lines.join("\n");
      if (Buffer.byteLength(shown) > MAX_BYTES) { shown = Buffer.from(shown).subarray(0, MAX_BYTES).toString("utf8"); note ||= "Output cut"; }
      return text(shown + (note ? `\n\n[${note}. Narrow the search.]` : ""));
    } });

  // The Project folder's AGENTS.md, read again at most once a minute. A slow Machine does not hold up the turn.
  let instructions = { time: 0, text: "" };
  async function projectInstructions() {
    if (Date.now() - instructions.time < 60000) return instructions.text;
    instructions.time = Date.now();
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), INSTRUCTIONS_MS);
    try {
      const connection = await connect(controller.signal);
      const { bytes } = await until(read(connection, resolve(connection, "AGENTS.md")), controller.signal);
      instructions.text = bytes.subarray(0, MAX_INSTRUCTIONS).toString("utf8");
    } catch { instructions.text = ""; } finally { clearTimeout(timer); }
    return instructions.text;
  }

  // True when the other Machine runs PowerShell. An offline Machine gives false.
  async function powershell() {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), INSTRUCTIONS_MS);
    try { return (await connect(controller.signal)).hello.shell === "powershell"; } catch { return false; } finally { clearTimeout(timer); }
  }

  pi.on("before_agent_start", async event => {
    const agents = await projectInstructions();
    const shell = await powershell() ? `remote_bash runs Windows PowerShell 5.1 commands there, not bash, because ${device.name()} has no Git Bash. ` : "";
    const paragraph = `\n\n# Project on another Machine\nYour Project is ${folder} on ${device.name()}, another computer. ` +
      `Use remote_copy to copy files between Machines. Use remote_read, remote_write, remote_edit, remote_bash and remote_search for its files and commands; relative paths start at ${folder}. ` + shell +
      `Your other tools, such as read, edit, write and bash, act on this PC, where you run. Work on ${device.name()}. Use this PC only when the user asks for something on it, such as its files or its browser. Your working folder on this PC holds no Project files.` +
      (agents ? `\n\nProject instructions from ${device.name()} (${folder}), AGENTS.md:\n${agents}` : "");
    return { systemPrompt: event.systemPrompt + paragraph };
  });

  pi.on("session_shutdown", () => { device.close(); for (const transfer of transfers) transfer.close(); });
};
