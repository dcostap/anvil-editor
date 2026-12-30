// The subagents that an optional Pi extension runs, for Anvil's Conversation. The extension answers `subagents:read`
// and `subagents:act` on Pi's event bus; see docs/agent-control.md. Without it, Anvil shows nothing.
// A subagent is a Pi of its own. Its session file has its conversation, and this module only reads it.
"use strict";
const fs = require("node:fs/promises");

const PAGE = 64; // Rows in one answer.
const OPEN_FILES = 4; // The sessions that stay in memory between two reads.

// Follows a session file. Pi appends one line for each entry, so each read parses only what is new.
function sessionReader(file) {
  let offset = 0, rest = Buffer.alloc(0), entries = new Map(), leaf, branch;
  const reset = () => { offset = 0; rest = Buffer.alloc(0); entries = new Map(); leaf = branch = undefined; };
  return {
    async update() {
      let handle;
      try { handle = await fs.open(file, "r"); } catch (error) {
        if (error.code === "ENOENT") return; // Pi creates the file with the first answer.
        throw error;
      }
      try {
        const {size} = await handle.stat();
        if (size < offset) reset(); // Pi wrote the file anew.
        if (size === offset) return;
        const buffer = Buffer.alloc(size - offset);
        const {bytesRead} = await handle.read(buffer, 0, buffer.length, offset);
        offset += bytesRead;
        const bytes = Buffer.concat([rest, buffer.subarray(0, bytesRead)]);
        // A read can end inside a line, and inside a character.
        const end = bytes.lastIndexOf(10) + 1;
        rest = bytes.subarray(end);
        for (const line of bytes.toString("utf8", 0, end).split("\n")) {
          let entry;
          try { entry = JSON.parse(line); } catch { continue; }
          if (typeof entry?.id !== "string" || entry.type === "session") continue;
          entries.set(entry.id, entry);
          leaf = entry.id;
          branch = undefined;
        }
      } finally { await handle.close(); }
    },
    getLeafId: () => leaf,
    getEntries: () => [...entries.values()],
    getSessionFile: () => file,
    getSessionName: () => undefined,
    getBranch() {
      if (!branch) {
        branch = [];
        const seen = new Set();
        for (let entry = entries.get(leaf); entry && !seen.has(entry.id); entry = entries.get(entry.parentId)) {
          seen.add(entry.id);
          branch.push(entry);
        }
        branch.reverse();
      }
      return branch;
    },
  };
}

module.exports = function subagents(pi, readTranscript) {
  const rows = new Map(), sessions = new Map();
  let revision = 0;

  // The agents as the extension knows them now, or undefined without one. `id` names the one that a View shows.
  function ask(id) {
    const request = {id};
    pi.events?.emit?.("subagents:read", request);
    return Array.isArray(request.agents) ? request.agents.filter(agent => typeof agent?.id === "string") : undefined;
  }

  return {
    reset() { rows.clear(); sessions.clear(); revision = 0; },

    // The rows that changed after `known`, the revision of the reader's last answer. Many agents take several answers.
    changes(known) {
      const agents = ask();
      if (!agents) return undefined;
      for (const {session_file, text, tools, ...agent} of agents) {
        const key = JSON.stringify(agent), row = rows.get(agent.id);
        if (row?.key !== key) rows.set(agent.id, {key, agent, revision: ++revision});
      }
      if (known > revision) known = 0; // The reader knows an earlier start of this Pi.
      const changed = [...rows.values()].filter(row => row.revision > known).sort((a, b) => a.revision - b.revision);
      const page = changed.slice(0, PAGE);
      return {revision: page.at(-1)?.revision ?? revision, agents: page.map(row => row.agent), more: changed.length > page.length};
    },

    // One subagent's conversation, in the form of Pi's own.
    async transcript(id, options, ctx, compaction) {
      const agent = ask(id)?.find(item => item.id === id);
      if (!agent || typeof agent.session_file !== "string") throw new Error("Pi has no such subagent");
      const {session_file: file, text, ...row} = agent;
      const session = sessions.get(file) || sessionReader(file);
      await session.update();
      // The session that was read last goes to the end, so the oldest one leaves first.
      sessions.delete(file);
      sessions.set(file, session);
      if (sessions.size > OPEN_FILES) sessions.delete(sessions.keys().next().value);
      const partial = text ? {role: "assistant", content: [{type: "text", text}]} : undefined;
      const result = readTranscript({sessionManager: session, modelRegistry: ctx.modelRegistry}, {...options, format: "json"},
        partial, undefined, agent.active === true);
      const {context_tokens: tokens = null, context_window: window = 0} = agent;
      return {...result, subagent: row, context: {tokens, window, percent: tokens !== null && window > 0 ? tokens / window * 100 : null,
        auto: compaction, compacting: /^compacting/.test(agent.activity || ""), turn_since: agent.active ? agent.started_at : undefined,
        usage: {...agent.usage, cost: agent.cost}}};
    },

    // Sends `text` to a subagent, or stops it. `done(error)` runs once. Returns false when Pi does not run that one.
    act(id, action, text, done) {
      const request = {id, action, text, accepted: false, done};
      pi.events?.emit?.("subagents:act", request);
      return request.accepted === true;
    },
  };
};

// The subagents that a tool result or a notice of the extension is about.
module.exports.mentioned = function mentioned(details) {
  const ids = new Set();
  const add = value => { if (typeof value?.id === "string") ids.add(value.id); };
  if (Array.isArray(details?.agents)) details.agents.forEach(add);
  add(details?.agent);
  for (const update of Array.isArray(details?.updates) ? details.updates : []) {
    add(update);
    if (Array.isArray(update?.ids)) for (const id of update.ids) add({id});
  }
  return ids.size ? [...ids].slice(0, PAGE) : undefined;
};
