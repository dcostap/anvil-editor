"use strict";
const { test } = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");

async function until(check) {
  const deadline = Date.now() + 10000;
  while (!(await check())) {
    if (Date.now() > deadline) throw new Error("Control exchange did not finish");
    await new Promise(resolve => setTimeout(resolve, 20));
  }
}

test("interactive Pi connects, receives each task once, and reports completion only after settlement", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-control-"));
  const report = path.join(dir, "terminal-sessions", "terminal.agent");
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = report;
  const handlers = new Map(), sent = [], deliveries = [], entries = [], servers = [], tools = new Map();
  const wakeups = [], userMessages = [];
  let commands = [], latest, exchanges = 0, idle = true, aborted = false, footerLabel, sessionId = "original";
  const ctx = {
    mode: "tui", isIdle: () => idle, abort: () => { aborted = true; },
    model: { provider: "local", id: "scripted" },
    sessionManager: { getSessionId: () => sessionId, getSessionFile: () => "test.jsonl", getBranch: () => entries,
      getEntries: () => entries },
    ui: { notify() {}, setFooterLabel(text) { footerLabel = text; } },
  };
  const pi = {
    events: { emit(name) { if (name === "anvil:agent-steer") wakeups.push(sent.at(-1)?.details.requestId); } },
    registerTool(tool) { tools.set(tool.name, tool); },
    on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    },
    registerMcpServer(name, config) { servers.push({ name, config }); },
    unregisterMcpServer() {},
    getThinkingLevel: () => "off",
    appendEntry(customType, data) { entries.push({ type: "custom", customType, data }); },
    sendMessage(message, options) { sent.push(message); deliveries.push(options); idle = false; },
    sendUserMessage(text) { userMessages.push(text); idle = false; },
  };
  const server = http.createServer(async (req, res) => {
    assert.equal(req.headers.authorization, "Bearer test-secret");
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    exchanges++;
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ name: "brave-otter", commands, chat_ack: latest.chat?.at(-1)?.id }));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  try {
    // Pi registers Anvil's MCP server from the Machine server's record of this Terminal.
    await fs.mkdir(path.join(dir, "machine", "agents"), { recursive: true });
    await fs.writeFile(path.join(dir, "machine", "agents", "terminal.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret",
    }));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({ reason: "startup" }, ctx);
    await until(() => latest && servers.length);
    assert.equal(servers[0].name, "anvil");
    assert.equal(servers[0].config.url, `http://127.0.0.1:${server.address().port}/mcp`);
    let prompt;
    for (const deadline = Date.now() + 10000; !prompt?.systemPromptOptions.sections.anvil.includes("brave-otter");) {
      if (Date.now() > deadline) throw new Error("Pi did not learn its Agent Name");
      prompt = {systemPromptOptions: {sections: {}}};
      await handlers.get("before_agent_start")(prompt, ctx);
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    assert.ok(prompt.systemPromptOptions.sections.anvil.includes("An Anvil Agent is an agent running inside Anvil."));
    assert.ok(prompt.systemPromptOptions.sections.anvil.includes("Your Agent Name is brave-otter."));
    assert.equal(footerLabel, undefined, "Learning the name does not count as tool use");
    const finishTool = (toolName, isError) => handlers.get("tool_execution_end")?.({toolName, isError}, ctx);
    await finishTool("mcp__other__workspace_state", false);
    await finishTool("mcp__anvil__workspace_state", true);
    assert.equal(footerLabel, undefined, "Other servers and failed calls do not count");
    await finishTool("mcp__anvil__workspace_state", false);
    assert.equal(footerLabel, "brave-otter");
    await finishTool("mcp__anvil__agent_send", true);
    assert.ok(!latest.messaged, "Learning a name, inspecting Panes and failed sends are not messages");
    commands = [{ id: "task-a", action: "send", text: "Review this change", from: "other-terminal",
      sender: {terminal: "other-terminal", name: "calm-heron", project: "C:\\Projects\\Alpha"} }];
    await until(() => latest.receipts?.some(r => r.id === "task-a"));
    assert.equal(latest.messaged, true, "The recipient participated in agent messaging");
    assert.equal(latest.receipts.find(r => r.id === "task-a").status, "accepted");
    assert.equal(sent.length, 1);
    assert.match(sent[0].content, /^Anvil agent task from calm-heron\n/);
    assert.ok(sent[0].content.endsWith("Review this change"));
    assert.equal(sent[0].details.from, "other-terminal");
    commands = [{id: "steer-task", action: "send", text: "Check the tests too", from: "other-terminal",
      sender: {terminal: "other-terminal", name: "calm-heron", project: "C:\\Projects\\Alpha", other_project: true, machine: "Workstation"}}];
    await until(() => latest.receipts?.some(r => r.id === "steer-task"));
    assert.equal(latest.receipts.find(r => r.id === "steer-task").task, "task-a");
    assert.equal(sent[1].customType, "anvil-steering");
    assert.deepEqual(wakeups, ["steer-task"], "Only a busy recipient releases its waits after delivery");
    assert.equal(deliveries[1].deliverAs, "steer");
    assert.match(sent[1].content, /from calm-heron in Alpha @ Workstation/);
    assert.ok(sent[1].content.includes("steer-task"));
    await tools.get("anvil_reply").execute("call", {request: "steer-task", text: "Tests passed"});
    await until(() => latest.receipts?.some(r => r.id === "steer-task" && r.result === "Tests passed"));
    await handlers.get("message_end")({ message: { role: "assistant", content: [{ type: "text", text: "Looks good" }], stopReason: "stop" } }, ctx);
    if (handlers.has("agent_end")) await handlers.get("agent_end")({}, ctx);
    assert.ok(!latest.tasks?.some(t => t.status === "completed"));
    idle = true;
    await handlers.get("agent_settled")({ aborted: false }, ctx);
    await until(() => latest.tasks?.some(t => t.id === "task-a" && t.status === "completed"));
    assert.equal(latest.tasks.find(t => t.id === "task-a").result, "Looks good");
    assert.equal(latest.outcome, "done");
    assert.equal(sent.length, 2, "A repeated command must not send the message twice");
    idle = false; // The user has started a separate turn.
    commands = [{id: "steer-a", action: "send", text: "Use this constraint", from: "other-terminal",
      sender: {terminal: "123456789abc", name: "calm-heron", ambiguous: true, other_project: true, project: "C:\\Projects\\Alpha"}}];
    await until(() => latest.receipts?.some(r => r.id === "steer-a"));
    assert.equal(latest.receipts.find(r => r.id === "steer-a").status, "awaiting_reply");
    assert.equal(latest.receipts.find(r => r.id === "steer-a").task, undefined);
    assert.equal(sent[2].customType, "anvil-steering");
    assert.match(sent[2].content, /^Anvil agent steering from calm-heron \(12345678\) in Alpha\n/);
    assert.equal(sent[2].details.from, "other-terminal");
    assert.equal(deliveries[2].deliverAs, "steer");
    idle = true;
    await handlers.get("agent_settled")({aborted: false}, ctx);
    commands = [{id: "task-b", action: "send", text: "Start another task"},
      {id: "steer-b", action: "send", text: "With this constraint"}];
    await until(() => latest.receipts?.some(r => r.id === "steer-b"));
    assert.equal(latest.receipts.find(r => r.id === "steer-b").task, "task-b");
    assert.equal(sent[3].customType, "anvil-task");
    assert.equal(sent[4].customType, "anvil-steering");
    commands = [{ id: "stop-a", action: "interrupt" }];
    await until(() => aborted && latest.receipts?.some(r => r.id === "stop-a" && r.status === "accepted"));
    idle = true;
    await handlers.get("agent_settled")({aborted: true}, ctx);
    await until(() => latest.tasks?.some(t => t.id === "task-b" && t.status === "interrupted"));
    assert.equal(latest.outcome, undefined);
    await handlers.get("session_shutdown")({ reason: "reload" }, ctx);
    assert.equal(footerLabel, undefined);
    commands = [{ id: "task-a", action: "send", text: "Review this change" },
      {id: "steer-a", action: "send", text: "Use this constraint"}];
    handlers.clear();
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    latest = null;
    await handlers.get("session_start")({ reason: "reload" }, ctx);
    await until(() => latest?.tasks?.some(t => t.id === "task-a" && t.status === "completed"));
    await until(() => footerLabel === "brave-otter");
    assert.equal(latest.tasks.find(t => t.id === "task-b").status, "interrupted");
    assert.equal(sent.length, 5, "Reload must retain task and steering receipts");
    const answer = {id: "reply-original", action: "reply", reply_to: "original", text: "Tests passed",
      from: "other-terminal", sender: {terminal: "other-terminal", name: "calm-heron"}};
    commands = [answer];
    await until(() => latest.receipts?.some(r => r.id === answer.id));
    assert.equal(sent[5].customType, "anvil-reply");
    assert.equal(sent[5].details.replyTo, "original");
    assert.match(sent[5].content, /^Anvil agent reply from calm-heron\nIn reply to request: original\.\n\nTests passed$/);
    assert.deepEqual(deliveries[5], {triggerTurn: true, deliverAs: "steer"});
    assert.ok(!latest.tasks?.some(t => t.id === answer.id));
    await assert.rejects(tools.get("anvil_reply").execute("call", {request: answer.id, text: "Thanks"}), /No such Anvil request/);
    commands = [answer, {...answer, id: "reply-other", reply_to: "other"}];
    await until(() => latest.receipts?.some(r => r.id === "reply-other"));
    assert.equal(sent.length, 7, "A repeated reply command must not send the message twice");
    assert.deepEqual(wakeups, ["steer-task", "steer-a", "steer-b", "reply-other"]);
    commands = [{id: "human-question", action: "human", text: "Check reconnect too", instance: latest.instance}];
    await until(() => latest.receipts?.some(r => r.id === "human-question"));
    assert.equal(latest.receipts.find(r => r.id === "human-question").status, "accepted");
    assert.deepEqual(userMessages, ["Check reconnect too"]);
    assert.equal(wakeups.length, 5, "A phone message to a busy Pi releases its waits, as a typed steer does");
    await handlers.get("message_end")({message: {role: "assistant", stopReason: "stop", content: [{type: "text", text: "Reconnect works"}]}}, ctx);
    await handlers.get("agent_settled")({aborted:false}, ctx);
    await until(() => latest.chat?.some(m => m.text === "Reconnect works"));
    assert.equal(latest.chat.find(m => m.text === "Reconnect works").reply_to, "human-question");
    assert.equal(deliveries[6].deliverAs, "steer");
    // Show the sender and request ID without telling Pi whether to reply.
    commands = [{id: "notice-a", action: "send", text: "Build finished",
      sender: {name: "agy", external: "agy", project: "C:\\Projects\\Alpha"}}];
    await until(() => latest.receipts?.some(r => r.id === "notice-a"));
    assert.match(sent[7].content, /^Anvil agent (task|steering) from External Agent agy\nRequest: notice-a\n\nBuild finished$/);
    // A session move continues the conversation. A phone message that arrives after the copy waits for the moved Pi.
    const oldInstance = latest.instance;
    process[Symbol.for("pi.sessionMove")] = {source: "test.jsonl", destination: "moved.jsonl", state: new Map()};
    commands = [{id: "human-moving", action: "human", text: "Keep going", instance: oldInstance}];
    const seen = exchanges;
    await until(() => exchanges >= seen + 3);
    assert.ok(!latest.receipts?.some(r => r.id === "human-moving"));
    await handlers.get("session_shutdown")({reason: "resume"}, ctx);
    ctx.sessionManager.getSessionFile = () => "moved.jsonl";
    handlers.clear();
    latest = null;
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "resume"}, ctx);
    await until(() => latest?.receipts?.some(r => r.id === "human-moving"));
    assert.equal(latest.instance, oldInstance);
    assert.equal(latest.receipts.find(r => r.id === "human-moving").status, "accepted");
    assert.deepEqual(userMessages, ["Check reconnect too", "Keep going"]);
    delete process[Symbol.for("pi.sessionMove")];

    // Pi emits session_compact before it releases the manual compaction lock. No live run can take a steer yet.
    ctx.signal = undefined;
    await handlers.get("session_before_compact")({reason: "manual"}, ctx);
    commands = [{id: "after-task", action: "send", text: "Review the changes"}, {...answer, id: "after-reply"}];
    await until(() => latest.receipts?.some(r => r.id === "after-reply" && r.status === "pending"));
    await handlers.get("session_compact")({reason: "manual"}, ctx);
    commands = [{id: "after-human", action: "human", text: "Include tests", answer_time: 1, instance: oldInstance}];
    await until(() => latest.receipts?.some(r => r.id === "after-human"));
    assert.equal(sent.length, 8);
    idle = true;
    await until(() => sent.length >= 9);
    assert.equal(sent[8].customType, "anvil-task");
    ctx.signal = new AbortController().signal;
    await until(() => userMessages.length >= 3);
    assert.equal(sent[9].customType, "anvil-reply");
    assert.deepEqual(userMessages.slice(2), ["In reply to your answer at 1970-01-01T00:00:01.000Z:\n\nInclude tests"]);
    assert.equal(wakeups.at(-1), "after-reply");
    await handlers.get("session_before_compact")({reason: "threshold"}, ctx);
    commands = [{id: "old-session", action: "human", text: "Do not forward", instance: oldInstance}];
    await until(() => latest.receipts?.some(r => r.id === "old-session"));
    await handlers.get("session_shutdown")({reason: "fork"}, ctx);
    sessionId = "fork"; // The fork can inherit the original conversation's entries.
    commands = [];
    await handlers.get("session_start")({reason: "fork"}, ctx);
    await until(async () => {
      const prompt = {systemPromptOptions: {sections: {}}};
      await handlers.get("before_agent_start")(prompt, ctx);
      return prompt.systemPromptOptions.sections.anvil.includes("brave-otter");
    });
    assert.equal(footerLabel, undefined, "A fork must use Anvil before it shows the name");
    await until(() => !latest.messaged);
    await finishTool("mcp__anvil__agent_send", false);
    await until(() => latest.messaged);
    assert.notEqual(latest.instance, oldInstance);
    assert.equal(userMessages.length, 3, "A queued message cannot go to a different conversation");

    // A long conversation keeps its retry history, but a new delivery must not wait behind that history.
    await handlers.get("session_shutdown")({reason: "reload"}, ctx);
    for (let i = 0; i < 5000; i++) {
      pi.appendEntry("anvil-control", {kind: "receipt", value: {id: `past-${i}`, status: "accepted"}});
    }
    const before = sent.length;
    idle = true;
    latest = null;
    commands = [{id: "past-0", action: "send", text: "Already delivered"},
      {id: "next", action: "send", text: "Continue the same conversation"}];
    await handlers.get("session_start")({reason: "reload"}, ctx);
    await until(() => latest?.receipts.some(r => r.id === "next"));
    assert.equal(latest.messaged, true, "Reload keeps participation in the same conversation");
    assert.deepEqual(sent.slice(before).map(m => m.details.requestId), ["next"]);
    assert.equal(latest.receipts.find(r => r.id === "past-0")?.status, "accepted");
    assert.equal(latest.tasks.find(t => t.id === "next")?.status, "running");
    await tools.get("anvil_reply").execute("late", {request: "task-a", text: "Earlier result"});
    await until(() => latest.receipts.some(r => r.id === "task-a" && r.result === "Earlier result"));
  } finally {
    delete process[Symbol.for("pi.sessionMove")];
    if (handlers.has("session_shutdown")) await handlers.get("session_shutdown")({ reason: "quit" }, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, { recursive: true, force: true });
  }
});

// Seam: the Machine's exchange with a live Pi extension. Pi posts each readable message of its conversation once.
test("Pi posts typed messages, output, answers and agent messages to Project Chat", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-chat-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "chat.agent");
  const handlers = new Map(), tools = new Map(), posted = [];
  let commands = [], latest, idle = true, acknowledge = true;
  const ctx = {mode: "tui", isIdle: () => idle, abort() {}, model: {provider: "local", id: "scripted"},
    sessionManager: {getSessionFile: () => "chat.jsonl", getBranch: () => []}};
  const pi = {on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    }, registerTool(tool) { tools.set(tool.name, tool); }, registerMcpServer() {}, unregisterMcpServer() {},
    events: {emit() {}}, getThinkingLevel: () => "off", appendEntry() {}, sendMessage() { idle = false; }, sendUserMessage() { idle = false; }};
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    // A lost acknowledgement sends the same messages again. The Machine finds them by ID.
    for (const message of latest.chat || []) if (!posted.some(m => m.id === message.id)) posted.push(message);
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands, chat_ack: acknowledge ? latest.chat?.at(-1)?.id : undefined}));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const assistant = (text, stopReason) => handlers.get("message_end")({message: {role: "assistant", stopReason,
    content: [{type: "thinking", thinking: "HIDDEN"}, {type: "text", text}, ...(stopReason === "toolUse" ? [{type: "toolCall", id: "t", name: "bash", arguments: {}}] : [])]}}, ctx);
  try {
    // Project Chat lives on the Machine, so only the host endpoint gets it.
    await fs.mkdir(path.join(dir, "machine", "agents"), {recursive: true});
    await fs.writeFile(path.join(dir, "machine", "agents", "chat.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret"}));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "startup"}, ctx);
    await until(() => latest);

    acknowledge = false;
    await handlers.get("input")({text: "Fix the build", source: "interactive"}, ctx);
    await handlers.get("input")({text: "From an extension", source: "extension"}, ctx);
    idle = false;
    await assistant("Checking the log first.", "toolUse");
    await handlers.get("input")({text: "Also run the tests", source: "interactive", streamingBehavior: "steer"}, ctx);
    await assistant("Fixed, and the tests pass.", "stop");
    await until(() => posted.length === 4);
    await new Promise(resolve => setTimeout(resolve, 600));
    assert.equal(posted.length, 4, "An unacknowledged message must keep its ID");
    acknowledge = true;
    await until(() => latest.chat?.length === 0);
    const [typed, output, steer, answer] = posted;
    assert.deepEqual([typed.kind, typed.text], ["user", "Fix the build"]);
    assert.deepEqual([output.kind, output.text, output.reply_to], ["output", "Checking the log first.", typed.request]);
    assert.deepEqual([steer.kind, steer.text], ["user", "Also run the tests"]);
    assert.deepEqual([answer.kind, answer.reply_to], ["answer", steer.request], "An answer must name the last request of its run");
    assert.ok(!JSON.stringify(posted).includes("HIDDEN"));
    idle = true;
    await handlers.get("agent_settled")({aborted: false}, ctx);

    // Project Chat posts its own messages, so Pi does not post them again.
    commands = [{id: "human-a", action: "human", text: "Which commit?", instance: latest.instance}];
    await until(() => latest.receipts?.some(r => r.id === "human-a"));
    await assistant("abc123", "stop");
    await until(() => posted.length === 5);
    assert.deepEqual([posted[4].kind, posted[4].reply_to], ["answer", "human-a"]);

    // A task from another agent shows once, from its sender. The reply to it shows once, from the agent that replies.
    idle = true;
    commands = [{id: "task-a", action: "send", text: "Review the fix", from: "other",
      sender: {terminal: "other", instance: "other-pi", name: "calm-heron", project: "C:\\Alpha"}},
      {id: "reply-x", action: "reply", reply_to: "x", text: "Done", sender: {terminal: "other", name: "calm-heron"}}];
    await until(() => latest.receipts?.some(r => r.id === "reply-x"));
    await until(() => posted.length === 6);
    assert.deepEqual([posted[5].kind, posted[5].text, posted[5].request], ["agent", "Review the fix", "task-a"]);
    assert.equal(posted[5].from.name, "calm-heron");
    assert.equal(posted[5].from.terminal, "other");
    await tools.get("anvil_reply").execute("call", {request: "task-a", text: "Looks right"});
    await until(() => posted.length === 7);
    assert.deepEqual([posted[6].kind, posted[6].text, posted[6].reply_to], ["agent", "Looks right", "task-a"]);
    assert.equal(posted[6].to.name, "calm-heron");
    assert.ok(!latest.receipts.some(r => r.sender), "Receipts must not carry the chat address");
    // An External Agent's thread already shows the reply to it.
    commands = [{id: "notice-a", action: "send", text: "Status?", sender: {name: "agy", external: "agy"}}];
    await until(() => posted.length === 8);
    assert.equal(posted[7].from.external, "agy");
    await tools.get("anvil_reply").execute("call", {request: "notice-a", text: "Green"});
    await new Promise(resolve => setTimeout(resolve, 600));
    assert.equal(posted.length, 8);
  } finally {
    await handlers.get("session_shutdown")?.({reason: "quit"}, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
  }
});

// Seam: Anvil's read-only exchange with a live Pi extension. No model or clipboard is involved.
test("Pi exposes paged conversation text and live parallel tools without starting a turn", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-inspect-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "inspect.agent");
  const handlers = new Map();
  let requests = [], acks = [], latest, idle = false, sent = 0, sessionName = "Inspection";
  const timestamp = "2026-01-01T00:00:00.000Z";
  const entries = [
    {id: "system", type: "message", timestamp, message: {role: "system", content: "PRIVATE SYSTEM"}},
    {id: "user", type: "message", timestamp, message: {role: "user", content: "Check this"}},
    {id: "model", type: "model_change", timestamp, provider: "local", modelId: "scripted"},
    {id: "summary", type: "compaction", timestamp, summary: "Earlier work", tokensBefore: 362898},
    {id: "assistant", type: "message", timestamp, message: {role: "assistant", content: [
      {type: "thinking", thinking: "HIDDEN THINKING"}, {type: "text", text: "Checking"},
      {type: "toolCall", id: "call-a", name: "bash", arguments: {command: "npm test"}},
    ], usage: {input: 10, output: 5, cacheRead: 100, cacheWrite: 0, cost: {total: 0.5}}}},
    {id: "tool", type: "message", timestamp, message: {role: "toolResult", toolName: "bash", toolCallId: "call-a",
      content: [{type: "text", text: "Passed\n" + "ok\n".repeat(1000) + "FAILURE at the end"}], isError: false}},
    {id: "agent", type: "custom_message", timestamp, customType: "anvil-task", content: "Review this",
      details: {from: "other-terminal"}},
    {id: "long", type: "message", timestamp, message: {role: "assistant", content: [{type: "text", text: "😀".repeat(2000)}]}},
  ];
  const ctx = {mode: "tui", isIdle: () => idle, model: {provider: "local", id: "scripted"},
    sessionManager: {getSessionFile: () => "inspect.jsonl", getBranch: () => entries,
      getLeafId: () => entries.at(-1)?.id, getSessionName: () => sessionName}};
  const pi = {on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    }, registerTool() {}, registerMcpServer() {}, unregisterMcpServer() {},
    getThinkingLevel: () => "off", appendEntry() {throw new Error("Inspection must not write session entries");},
    sendMessage() {sent++;}};
  const replies = new Map();
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    // Anvil bounds each transcript reply, including metadata outside the text budget.
    if (latest.transcripts?.some(reply => Buffer.byteLength(JSON.stringify(reply)) > 256 * 1024)) {
      res.writeHead(400);
      res.end();
      return;
    }
    for (const reply of latest.transcripts || []) {
      replies.set(reply.id, reply);
      requests = requests.filter(request => request.id !== reply.id);
      acks.push(reply.id);
    }
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands: [], transcript_requests: requests, transcript_acks: acks}));
    acks = [];
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  let sequence = 0;
  const read = async options => {
    const id = "read-" + ++sequence;
    requests.push({id, options: {format: "json", ...options}});
    await until(() => replies.has(id));
    const reply = replies.get(id);
    if (reply.error) throw new Error(reply.error);
    return reply.result;
  };
  try {
    await fs.mkdir(path.join(dir, "control", "terminals"), {recursive: true});
    await fs.writeFile(path.join(dir, "control", "terminals", "inspect.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret",
    }));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "startup"}, ctx);
    await until(() => latest);
    assert.equal(latest.capabilities?.transcript, true);
    let page = await read({limit: 2, max_chars: 1000});
    assert.deepEqual(page.messages.map(m => m.id), ["agent", "long"]);
    assert.equal(page.messages[0].role, "custom");
    assert.equal(page.messages[0].from, "other-terminal");
    assert.equal(page.messages[1].truncated, true);
    assert.equal(page.next_before, "agent");
    assert.equal(page.active_turn, true);
    let text = page.messages[1].text, offset = page.messages[1].next_offset;
    while (offset !== undefined) {
      const more = await read({entry_id: "long", offset, max_chars: 999});
      text += more.messages[0].text;
      offset = more.messages[0].next_offset;
    }
    assert.equal(text, "😀".repeat(2000), "Text chunks must not lose or split Unicode characters");
    page = await read({before: page.next_before, limit: 10});
    assert.deepEqual(page.messages.map(m => m.id), ["user", "model", "summary", "assistant"]);
    assert.equal(page.messages[1].text, "local/scripted");
    assert.equal(page.messages[2].tokens_before, 362898);
    assert.equal(page.messages[3].text, "Checking");
    assert.equal(page.next_before, undefined);
    const detailed = await read({before: "agent", include_tools: true, include_summaries: false});
    assert.deepEqual(detailed.messages.map(m => m.id), ["user", "model", "assistant", "tool"]);
    assert.match(detailed.messages[2].text, /npm test/);
    assert.deepEqual(detailed.messages[2].tool_call_ids, ["call-a"], "Each call line has its ID, so a reader can pair results");
    assert.equal(detailed.messages[3].tool_call_id, "call-a");
    assert.equal(detailed.messages[3].text.length, 400, "Each tool result has its own cap");
    const tool = entries[5].message;
    assert.equal(detailed.messages[3].interrupted, undefined);
    tool.details = {background: {reason: "steer", id: "bg-3"}};
    assert.equal((await read({entry_id: "tool", include_tools: true})).messages[0].interrupted, "steer");
    tool.toolName = "bash_bg_wait";
    tool.details = {timedOut: true, runningIds: ["bg-3"]};
    assert.equal((await read({entry_id: "tool", include_tools: true})).messages[0].interrupted, "timeout");
    tool.details = {interruptedBySteer: true};
    assert.equal((await read({entry_id: "tool", include_tools: true})).messages[0].interrupted, "steer");
    tool.details = {processes: [{status: "failed"}]};
    assert.equal((await read({entry_id: "tool", include_tools: true})).messages[0].process_failed, true);
    tool.details = {processes: [{status: "killed"}]};
    assert.equal((await read({entry_id: "tool", include_tools: true})).messages[0].interrupted, "stopped");
    tool.toolName = "bash_bg_start";
    tool.details = {process: {status: "failed"}};
    assert.equal((await read({entry_id: "tool", include_tools: true})).messages[0].process_failed, true);
    tool.toolName = "bash";
    delete tool.details;
    assert.ok(!JSON.stringify(detailed).includes("PRIVATE") && !JSON.stringify(detailed).includes("HIDDEN"));
    // The default text names each entry once and does not escape tool JSON a second time.
    const rendered = (await read({format: "text", before: "agent", include_tools: true, tool_chars: 100})).text;
    assert.match(rendered, /\[user 2026-01-01 00:00:00 user\]\nCheck this/);
    assert.match(rendered, /\[assistant 00:00:00 assistant\]\nChecking\n→ bash \{"command":"npm test"\}/);
    assert.match(rendered, /\[tool 00:00:00 tool bash\]\nPassed/);
    assert.match(rendered, /more chars: entry_id=tool offset=100/);
    assert.ok(!rendered.includes("HIDDEN"));
    assert.match((await read({format: "text", entry_id: "assistant", include_thinking: true})).text, /\(thinking\) HIDDEN THINKING/);
    const found = await read({query: "failure", include_tools: true});
    assert.deepEqual(found.messages.map(m => m.id), ["tool"]);
    assert.ok(found.messages[0].offset > 0 && found.messages[0].text.includes("FAILURE"), "A match shows its own text");
    page = await read({from_start: true, limit: 2});
    assert.deepEqual(page.messages.map(m => m.id), ["user", "model"]);
    assert.equal(page.next_after, "model");
    assert.deepEqual((await read({after: page.next_after, limit: 1})).messages.map(m => m.id), ["summary"]);
    const summary = (await read({overview: true})).overview;
    assert.equal(summary.first_request.text, "Check this");
    assert.equal(summary.last_answer.id, "long");
    assert.deepEqual(summary.tools, {bash: 1});
    assert.deepEqual(summary.models, ["local/scripted"]);
    assert.equal(summary.counts.tool_results, 1);
    assert.equal(summary.usage.cost, 0.5);
    assert.equal(summary.context_tokens, 115);
    assert.match((await read({format: "text", overview: true})).text, /first request \[user\]: Check this/);
    await assert.rejects(read({from_start: true, before: "agent"}), /one of/);
    // A query is literal text. This pattern would backtrack for minutes as a regular expression.
    entries[5].message.content.push({type: "text", text: "a".repeat(40) + "b"});
    assert.deepEqual((await read({query: "(a+)+$", include_tools: true})).messages, []);
    assert.deepEqual((await read({query: "Checking\n→ BASH", include_tools: true})).messages.map(m => m.id), ["assistant"]);
    await assert.rejects(read({before: "missing"}), /branch/);
    await assert.rejects(read({entry_id: "long", offset: 1}), /offset/);
    // Navigation changes the active branch. Reads must not return abandoned messages.
    entries.splice(4);
    await assert.rejects(read({entry_id: "long"}), /branch/);
    assert.deepEqual((await read({limit: 1})).messages.map(m => m.id), ["summary"]);
    await handlers.get("tool_execution_start")({toolCallId: "a", toolName: "bash", args: {command: "npm test"}}, ctx);
    await handlers.get("tool_execution_start")({toolCallId: "b", parentToolCallId: "a", toolName: "read", args: {path: "src/main.c"}}, ctx);
    await handlers.get("message_update")({message: {role: "assistant", content: []}, assistantMessageEvent: {type: "text_delta"}}, ctx);
    await until(() => latest.activity?.tool_count === 2);
    assert.equal(latest.activity.phase, "running_tools");
    assert.equal(latest.activity.tools[0].detail, "npm test");
    assert.equal(latest.activity.tools[1].parent_id, "a");
    assert.ok(latest.activity.tools.every(tool => tool.started_at > 0));
    await handlers.get("ui_prompt_start")({kind: "confirm", title: "Allow command?"}, ctx);
    await until(() => latest.activity?.phase === "waiting_user");
    await handlers.get("ui_prompt_end")({}, ctx);
    await handlers.get("tool_execution_end")({toolCallId: "a"}, ctx);
    await until(() => latest.activity?.tool_count === 1);
    assert.equal(latest.activity.tools[0].id, "b");
    await handlers.get("tool_execution_end")({toolCallId: "b"}, ctx);
    await handlers.get("session_before_compact")({}, ctx);
    await until(() => latest.activity?.phase === "compacting");
    await handlers.get("ui_prompt_start")({kind: "confirm", title: "Use this summary?"}, ctx);
    await until(() => latest.activity?.phase === "waiting_user");
    await handlers.get("ui_prompt_end")({}, ctx);
    await until(() => latest.activity?.phase === "compacting");
    await handlers.get("session_compact")({}, ctx);
    await until(() => latest.activity?.phase === "waiting_model");
    await handlers.get("message_update")({message: {role: "assistant", content: [{type: "text", text: "Still writing"}]},
      assistantMessageEvent: {type: "text_delta"}}, ctx);
    await until(() => latest.activity?.phase === "writing");
    assert.equal((await read({include_partial: true})).partial_message.text, "Still writing");
    assert.equal((await read({})).partial_message, undefined);
    idle = true;
    await handlers.get("agent_settled")({aborted: false}, ctx);
    await until(() => latest.activity?.phase === "idle");
    assert.equal(latest.activity.tool_count, 0);
    entries.splice(0);
    assert.deepEqual((await read({})).messages, []);
    sessionName = "界".repeat(100000);
    await assert.rejects(read({max_chars: 256}), /too large/);
    sessionName = "Inspection";
    assert.deepEqual((await read({})).messages, [], "A failed read must not block later control exchanges");
    assert.equal(sent, 0);
  } finally {
    await handlers.get("session_shutdown")?.({reason: "quit"}, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
  }
});

// Seam: the Machine's exchange with a live Pi, for the phone. No model call is made.
test("Pi lists its models, switches model and thinking for Anvil, and shares images with the phone", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-phone-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "phone.agent");
  const handlers = new Map(), bodies = [], delivered = [], switched = [];
  let commands = [], requests = [], latest;
  const replies = new Map();
  const fast = {provider: "local", id: "fast", name: "Fast", reasoning: false, input: ["text"]};
  const deep = {provider: "local", id: "deep", name: "Deep", reasoning: true, input: ["text", "image"],
    thinkingLevelMap: {minimal: null, xhigh: "x"}};
  const png = Buffer.from("89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c63f8cfc0f01f00050001ff89993d1d0000000049454e44ae426082", "hex");
  const entries = [
    {id: "shot", type: "message", timestamp: "2026-01-01T00:00:00.000Z", message: {role: "toolResult", toolName: "read",
      toolCallId: "call-a", content: [{type: "text", text: "Read image file"}, {type: "image", data: png.toString("base64"), mimeType: "image/png"}]}},
    {id: "quiet", type: "message", timestamp: "2026-01-01T00:00:01.000Z", message: {role: "toolResult", toolName: "bash",
      toolCallId: "call-b", content: [{type: "text", text: ""}]}},
  ];
  const ctx = {mode: "tui", isIdle: () => true, abort() {}, model: deep, scopedModels: [],
    modelRegistry: {getAvailable: () => [fast, deep]},
    sessionManager: {getSessionId: () => "session-1", getSessionFile: () => "phone.jsonl", getBranch: () => entries}};
  const pi = {on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    }, registerTool() {}, registerMcpServer() {}, unregisterMcpServer() {}, events: {emit() {}},
    getThinkingLevel: () => "high", appendEntry() {}, sendMessage() {},
    sendUserMessage(content) {
      delivered.push(content);
      setImmediate(() => handlers.get("before_agent_start")({systemPromptOptions: {sections: {}}}, ctx));
    },
    async setModel(model) { switched.push(model.id); ctx.model = model; return true; },
    setThinkingLevel(level) { switched.push(level); }};
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    bodies.push(latest);
    for (const reply of latest.transcripts || []) {
      replies.set(reply.id, reply);
      requests = requests.filter(request => request.id !== reply.id);
    }
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands, transcript_requests: requests,
      transcript_acks: (latest.transcripts || []).map(reply => reply.id)}));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  // The phone uploads a photo to the Machine's paste folder and names it on its own line.
  const pasteRoot = process.platform === "linux" ? path.join(dir, "machine") : process.env.TEMP || process.env.TMP || process.env.TMPDIR || "/tmp";
  const pastes = path.join(pasteRoot, "anvil-pastes", "pi-control-test");
  const photo = path.join(pastes, "photo.png"), elsewhere = path.join(dir, "other.png"), cut = path.join(pastes, "cut.png");
  try {
    await fs.mkdir(pastes, {recursive: true});
    await fs.writeFile(photo, png);
    await fs.writeFile(cut, png.subarray(0, png.length - 12));
    await fs.writeFile(elsewhere, png);
    await fs.mkdir(path.join(dir, "machine", "agents"), {recursive: true});
    await fs.writeFile(path.join(dir, "machine", "agents", "phone.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret"}));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "startup"}, ctx);
    await until(() => bodies.length >= 3);
    // The model list goes once. A model without reasoning only thinks "off"; a map can add or remove levels.
    assert.deepEqual(bodies[0].models, [{provider: "local", id: "fast", name: "Fast", levels: ["off"], level: "off"},
      {provider: "local", id: "deep", name: "Deep", levels: ["off", "low", "medium", "high", "xhigh"], level: "medium"}]);
    assert.equal(bodies[2].models, undefined, "An unchanged model list is not sent again");

    commands = [{id: "set-a", action: "configure", instance: latest.instance, provider: "local", model: "fast", thinking: "off"},
      {id: "set-b", action: "configure", instance: latest.instance, provider: "other", model: "secret"}];
    await until(() => latest.receipts?.some(r => r.id === "set-b"));
    await until(() => switched.length === 2);
    assert.deepEqual(switched, ["fast", "off"], "The thinking level follows the new model");
    assert.equal(latest.receipts.find(r => r.id === "set-a").status, "accepted");
    assert.match(latest.receipts.find(r => r.id === "set-b").error, /not available/);

    // A model without image input gets the paths as text.
    commands = [{id: "human-a", action: "human", instance: latest.instance, text: `Look\n\n${photo}`}];
    await until(() => delivered.length === 1);
    assert.equal(delivered[0], `Look\n\n${photo}`);
    ctx.model = deep;
    commands = [{id: "human-b", action: "human", instance: latest.instance, text: `What is this?\n\n${photo}\n\n${elsewhere}`}];
    await until(() => delivered.length === 2);
    assert.deepEqual(delivered[1], [{type: "text", text: `What is this?\n\n${elsewhere}`},
      {type: "image", data: png.toString("base64"), mimeType: "image/png"}], "Only pasted images go inline");
    // Pi drops an image that it cannot decode. A cut file stays a path, so the model can say that it cannot read it.
    commands = [{id: "human-c", action: "human", instance: latest.instance, text: `And this?\n\n${cut}`}];
    await until(() => delivered.length === 3);
    assert.equal(delivered[2], `And this?\n\n${cut}`);

    // A transcript read for the phone names each image. The Machine serves it from a private folder.
    requests = [{id: "read-a", options: {format: "json", include_tools: true, images: true}},
      {id: "read-b", options: {format: "json", include_tools: true}}];
    await until(() => replies.has("read-a") && replies.has("read-b"));
    const [image] = replies.get("read-a").result.messages[0].images;
    assert.match(image, /^[\w.-]+\.png$/);
    assert.deepEqual(await fs.readFile(path.join(dir, "machine", "images", image)), png);
    assert.equal(replies.get("read-b").result.messages[0].images, undefined, "Other readers get no image files");
    assert.deepEqual(replies.get("read-b").result.messages.map(m => [m.id, m.tool_call_id, m.text]), [["shot", "call-a", "Read image file\n[image]"],
      ["quiet", "call-b", ""]], "A result without text still ends its call");
  } finally {
    await handlers.get("session_shutdown")?.({reason: "quit"}, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
    await fs.rm(pastes, {recursive: true, force: true});
  }
});

test("Pi runs commands and compactions for the phone, and reports its context and cache misses", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-commands-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "phone.agent");
  const handlers = new Map(), bodies = [], delivered = [], compactions = [], listeners = new Map(), sent = [];
  let commands = [], requests = [], latest, idle = true, slowStart = false;
  const replies = new Map();
  const cost = (input, cacheWrite, cacheRead) => ({input, cacheWrite, cacheRead, output: 0, total: input + cacheWrite + cacheRead});
  const assistant = (id, minute, usage, model = "opus") => ({id, type: "message",
    timestamp: new Date(Date.UTC(2026, 0, 1, 0, minute)).toISOString(), message: {role: "assistant", provider: "claude",
      model, content: [{type: "text", text: id}], stopReason: "stop", timestamp: Date.UTC(2026, 0, 1, 0, minute), usage}});
  const entries = [
    assistant("warm", 0, {input: 10, output: 5, cacheRead: 0, cacheWrite: 40000, cost: cost(0, 0.25, 0)}),
    assistant("hit", 1, {input: 10, output: 5, cacheRead: 40000, cacheWrite: 500, cost: cost(0, 0.003, 0.02)}),
    // Twelve minutes later the cache is cold: Pi pays for the whole prompt again.
    assistant("cold", 13, {input: 10, output: 5, cacheRead: 0, cacheWrite: 41000, cost: cost(0, 0.25, 0)}),
    assistant("small", 14, {input: 2000, output: 5, cacheRead: 39500, cacheWrite: 0, cost: cost(0.01, 0, 0.02)}),
  ];
  const ctx = {mode: "tui", isIdle: () => idle, abort() {}, model: {provider: "claude", id: "opus"}, scopedModels: [],
    modelRegistry: {getAvailable: () => [], find: () => undefined},
    getContextUsage: () => ({tokens: 56400, contextWindow: 400000, percent: 14.1}),
    compact(options) { compactions.push(options); },
    sessionManager: {getSessionId: () => "session-1", getSessionFile: () => "phone.jsonl", getBranch: () => entries}};
  const pi = {on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    }, registerTool() {}, registerMcpServer() {}, unregisterMcpServer() {},
    events: {emit(name, data) { listeners.get(name)?.(data); }, on(name, fn) { listeners.set(name, fn); }},
    getThinkingLevel: () => "high", appendEntry() {}, sendMessage(message, options) { sent.push([message.customType, options]); },
    getSettings: () => ({compaction: {enabled: true}}),
    getCommands: () => [{name: "hello", description: "Say hello", source: "extension"}, {name: "legacy", description: "No source"},
      {name: "plan", description: "Plan the work", source: "prompt"}, {name: "skill:review", description: "Review code", source: "skill"}],
    sendUserMessage(content, options) {
      delivered.push([content, options]);
      // Pi starts the turn after its input handlers and auth check.
      if (!slowStart) setImmediate(() => handlers.get("before_agent_start")({systemPromptOptions: {sections: {}}}, ctx));
    }};
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    bodies.push(latest);
    for (const reply of latest.transcripts || []) {
      if (reply.id.startsWith("read-fast")) readAnswered = Date.now();
      replies.set(reply.id, reply);
      requests = requests.filter(request => request.id !== reply.id);
    }
    if (requests.some(request => request.id.startsWith("read-fast"))) readAsked ??= Date.now();
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands, transcript_requests: requests,
      transcript_acks: (latest.transcripts || []).map(reply => reply.id)}));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  let readAsked, readAnswered;
  const receipt = async id => {
    await until(() => latest.receipts?.some(r => r.id === id));
    return latest.receipts.find(r => r.id === id);
  };
  const human = (id, text) => { commands = [{id, action: "human", instance: latest.instance, text}]; return receipt(id); };
  try {
    await fs.mkdir(path.join(dir, "machine", "agents"), {recursive: true});
    await fs.writeFile(path.join(dir, "machine", "agents", "phone.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret"}));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "startup"}, ctx);
    await until(() => bodies.length >= 2);
    // The phone completes commands from this list: Pi's own /compact, prompt templates and skills. An extension command
    // can open a picker in Pi's Terminal, so the phone does not offer it.
    assert.deepEqual(bodies[0].commands, [{name: "compact", description: "Compact the session context"},
      {name: "plan", description: "Plan the work"}, {name: "skill:review", description: "Review code"}]);
    assert.equal(latest.compact_with_model, false, "Without an extension, Pi cannot compact with another model");
    // Pi asks the Machine to hold its report until work arrives. A server that answers at once still gets a report
    // only every half second.
    assert.equal(bodies[0].wait, true);
    const counted = bodies.length;
    await new Promise(resolve => setTimeout(resolve, 1200));
    assert.ok(bodies.length - counted <= 4, `${bodies.length - counted} reports in 1.2 seconds`);
    // Work goes back at once: a read gets its answer in the next report, without the half-second wait.
    // Two reads at once: Pi sends one answer in each report, and the second one does not wait for a held report.
    requests = [{id: "read-fast-1", options: {format: "json"}}, {id: "read-fast-2", options: {format: "json"}}];
    await until(() => replies.has("read-fast-1") && replies.has("read-fast-2"));
    assert.ok(readAnswered - readAsked < 300, `The answers took ${readAnswered - readAsked} ms after Pi got the reads`);

    // A known command runs as a command. Text that only looks like one goes to the model.
    assert.equal((await human("cmd-a", "/plan world")).status, "accepted");
    assert.deepEqual(delivered.at(-1), ["/plan world", {expandPromptTemplates: true}]);
    assert.match((await human("cmd-x", "/hello")).error, /Terminal/, "An extension command stays in Pi's Terminal");
    assert.match((await human("cmd-y", "/legacy")).error, /Terminal/, "A command of an unknown kind stays there too");
    assert.equal((await human("cmd-b", "/etc/hosts is wrong")).status, "accepted");
    assert.deepEqual(delivered.at(-1), ["/etc/hosts is wrong", {deliverAs: "steer"}]);
    assert.match((await human("cmd-c", "/tree")).error, /Terminal/, "Pi's screens stay in its Terminal");
    idle = false;
    assert.match((await human("cmd-d", "/plan")).error, /idle/, "A command waits until Pi is idle");
    assert.match((await human("cmd-e", "/compact")).error, /idle/, "A compaction never stops Pi's work");
    idle = true;
    assert.equal((await human("cmd-f", "/compact keep the test names")).status, "accepted");
    assert.equal(compactions.at(-1).customInstructions, "keep the test names");
    assert.equal(delivered.length, 2, "Commands that Pi refused or ran itself reach no model");
    compactions.at(-1).onComplete();

    // An extension that compacts with a chosen model answers on Pi's event bus. Its errors reach the phone.
    let asked;
    pi.events.on("compaction:with-model", request => {
      request.accepted = true;
      if (request.probe) return;
      asked = request;
      if (request.model === "fast") request.done(new Error("The model is too small"));
    });
    await until(() => latest.compact_with_model === true);
    commands = [{id: "compact-a", action: "compact", instance: latest.instance, provider: "local", model: "fast"}];
    assert.equal((await receipt("compact-a")).status, "accepted");
    assert.deepEqual([asked.provider, asked.model, asked.instructions], ["local", "fast", undefined]);
    commands = [{id: "compact-b", action: "compact", instance: latest.instance}];
    assert.equal((await receipt("compact-b")).status, "accepted");
    compactions.at(-1).onError(new Error("Nothing to compact (session too small)"));

    // The phone's transcript reads show the context like Pi's footer, and each cache miss that Pi's notices show.
    requests = [{id: "read-a", options: {format: "json", include_tools: true}}];
    await until(() => replies.has("read-a"));
    const page = replies.get("read-a").result;
    assert.deepEqual(page.context, {tokens: 56400, window: 400000, percent: 14.1, auto: true, compacting: false,
      error: {text: "Nothing to compact (session too small)", time: page.context.error.time}});
    const misses = Object.fromEntries(page.messages.filter(m => m.cache_miss).map(m => [m.id, m.cache_miss]));
    assert.deepEqual(Object.keys(misses), ["cold"], "A first request and a small miss show nothing");
    assert.equal(misses.cold.tokens, 40510);
    assert.equal(misses.cold.idle_ms, 12 * 60000);
    assert.equal(misses.cold.model_changed, false);
    assert.ok(misses.cold.cost > 0.2);

    // An extension that tracks the account's usage limits reports them on Pi's event bus; the context carries the last
    // report, and an empty report removes it.
    const limits = {name: "Claude", session: 84, weekly: 41, sessionResetAt: 1767232800000, weeklyResetAt: 1767700000000,
      checkedAt: 1767225600000};
    pi.events.emit("subscription:usage", limits);
    requests = [{id: "read-b", options: {format: "json"}}];
    await until(() => replies.has("read-b"));
    assert.deepEqual(replies.get("read-b").result.context.limits, limits);
    pi.events.emit("subscription:usage", undefined);
    requests = [{id: "read-c", options: {format: "json"}}];
    await until(() => replies.has("read-c"));
    assert.equal("limits" in replies.get("read-c").result.context, false);

    // Anvil does not unload an idle Pi that holds work. Extensions name it on the event bus.
    assert.deepEqual(latest.hold, []);
    pi.events.emit("managed-work:state", {source: "background-processes", pending: true});
    pi.events.emit("anvil:agent-hold", {source: "ssh-session", hold: "1 SSH connection"});
    pi.events.emit("anvil:agent-waiting", {source: "subagents", waiting: "2 subagents"});
    await until(() => latest.hold.length === 3);
    assert.deepEqual(latest.hold, ["background processes", "1 SSH connection", "2 subagents"]);
    pi.events.emit("managed-work:state", {source: "background-processes", pending: false});
    pi.events.emit("anvil:agent-hold", {source: "ssh-session", hold: null});
    pi.events.emit("anvil:agent-waiting", {source: "subagents", waiting: null});
    await until(() => latest.hold.length === 0);

    const background = async (id, selected) => {
      requests = [{id, options: {format: "json", include_partial: true, background: selected}}];
      await until(() => replies.has(id));
      return replies.get(id).result.background;
    };
    assert.equal(await background("vanilla", ""), undefined);
    const job = {id: "bg-4", title: "Run tests", command: "npm test", cwd: "Garden", elapsedMs: 12000,
      status: "running", preview: "tests passed", fullOutputPath: "private"};
    pi.events.on("background-processes:read", request => { request.processes = [job]; });
    assert.equal(await background("ordinary", undefined), undefined);
    const summary = {id: job.id, title: job.title, elapsed_ms: job.elapsedMs};
    assert.deepEqual(await background("list", ""), [summary]);
    assert.deepEqual(await background("inspect", job.id), [{...summary, command: job.command, cwd: job.cwd, preview: job.preview}]);
    job.status = "done";
    assert.equal(await background("finished", job.id), undefined);

    // The phone offers the next prompt that an optional extension predicts, while Pi is idle.
    const suggestion = async (id, options) => {
      requests = [{id, options: {format: "json", ...options}}];
      await until(() => replies.has(id));
      return replies.get(id).result.prompt_suggestion;
    };
    assert.equal(await suggestion("suggest-vanilla", {include_partial: true}), undefined);
    let predicted = "run the tests\u001b";
    pi.events.on("prompt-suggestion:read", request => { request.text = predicted; });
    assert.equal(await suggestion("suggest-live", {include_partial: true}), "run the tests");
    assert.equal(await suggestion("suggest-history", {}), undefined);
    idle = false;
    assert.equal(await suggestion("suggest-busy", {include_partial: true}), undefined);
    idle = true;
    predicted = undefined;
    assert.equal(await suggestion("suggest-gone", {include_partial: true}), undefined);

    // The chosen model can do all the work in an earlier extension's session_before_compact handler.
    commands = [{id: "compact-slow", action: "compact", instance: latest.instance, provider: "local", model: "slow"}];
    assert.equal((await receipt("compact-slow")).status, "accepted");
    idle = false;
    assert.equal((await human("during-a", "continue the work")).status, "accepted");
    assert.equal((await human("during-b", "check the tests")).status, "accepted");
    assert.equal(delivered.length, 2, "Pi refuses extension prompts during compaction");
    requests = [{id: "read-during", options: {format: "json"}}];
    await until(() => replies.has("read-during"));
    assert.equal(replies.get("read-during").result.context.compacting, true);
    await handlers.get("session_before_compact")({reason: "manual"}, ctx);
    await handlers.get("session_compact")({reason: "manual"}, ctx);
    assert.equal(delivered.length, 2, "Pi still blocks prompts inside session_compact");
    idle = true;
    asked.done();
    await until(() => delivered.length >= 4);
    assert.deepEqual(delivered.slice(2), [["continue the work", {deliverAs: "steer"}], ["check the tests", {deliverAs: "steer"}]]);

    // No phone command or model extension is needed for automatic compaction. A failure also releases the queue.
    idle = false;
    await handlers.get("session_before_compact")({reason: "threshold"}, ctx);
    assert.equal((await human("during-auto", "review it")).status, "accepted");
    assert.equal(delivered.length, 4);
    await handlers.get("session_compact_failed")({reason: "threshold", errorMessage: "Failed"}, ctx);
    await until(() => delivered.length >= 5);
    assert.deepEqual(delivered.slice(4), [["review it", {deliverAs: "steer"}]]);

    idle = true;
    assert.equal((await human("plain", "/compact")).status, "accepted");
    assert.equal((await human("during-plain", "resume")).status, "accepted");
    assert.equal(delivered.length, 5);
    assert.equal(latest.busy, true, "Pi is busy as soon as the phone starts compaction");
    compactions.at(-1).onError(new Error("Cancelled"));
    await until(() => delivered.length >= 6);
    assert.deepEqual(delivered.slice(5), [["resume", {deliverAs: "steer"}]]);

    // After compaction, the phone's message starts the turn and an agent message steers it. Pi looks idle while it
    // prepares the phone's turn, and the agent message must not start a turn of its own meanwhile.
    slowStart = true;
    assert.equal((await human("plain-2", "/compact")).status, "accepted");
    assert.equal((await human("first", "fix the build")).status, "accepted");
    commands = [{id: "agent-after", action: "send", text: "Tests are red", sender: {name: "calm-heron", terminal: "t2"}}];
    assert.equal((await receipt("agent-after")).status, "pending");
    compactions.at(-1).onComplete();
    await until(() => delivered.length >= 7);
    assert.deepEqual(delivered.at(-1), ["fix the build", {deliverAs: "steer"}]);
    await new Promise(resolve => setTimeout(resolve, 1200));
    assert.equal(sent.length, 0, "The agent message waits until the phone's turn starts");
    idle = false;
    await handlers.get("before_agent_start")({systemPromptOptions: {sections: {}}}, ctx);
    await until(() => sent.length >= 1);
    assert.deepEqual(sent[0], ["anvil-steering", {triggerTurn: true, deliverAs: "steer"}]);
  } finally {
    await handlers.get("session_shutdown")?.({reason: "quit"}, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
  }
});

// Seam: Pi's tool renderer. Anvil's agent tools show names and summaries, not IDs and JSON.
test("Pi draws Anvil agent tools for the user", () => {
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(os.tmpdir(), "terminal-sessions", "render.agent");
  let resolve;
  try {
    require("../data/tools/agent-sessions/pi-control.cjs")({on() {}, registerTool() {}, registerToolRenderer(fn) { resolve = fn; }});
  } finally {
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
  }
  const theme = {fg: (_color, s) => s, bold: s => s};
  const fallback = {};
  assert.equal(resolve("mcp__anvil__workspace_state", () => fallback), fallback, "Other Anvil tools keep Pi's renderer");
  const renderer = name => resolve("mcp__anvil__" + name, () => fallback);
  const draw = component => component.render(80).join("\n");
  let invalidated = 0;
  const context = (extra = {}) => ({expanded: false, keyText: () => "ctrl+o", invalidate() { invalidated++; }, ...extra});
  const terminal = "07e636e6fe929c248d05df5db818a65e";
  const project = "anvil-machine://155a7a527cdb37af934c49df8d6f0000/D:/Projects/anvil-editor";
  const call = (name, args, extra) => draw(renderer(name).renderCall({terminal, project, ...args}, theme, context(extra)));
  const result = (name, value, extra) => draw(renderer(name).renderResult(
    {content: [{type: "text", text: typeof value === "string" ? value : JSON.stringify(value)}]}, {}, theme, context(extra)));

  assert.equal(call("agent_read", {}), "anvil agent_read 07e636e6 · anvil-editor @ 155a7a52");
  const status = result("agent_read", {terminal, name: "mighty-dove", status: "working", connected: true,
    session_file: "C:\private\session.jsonl", model: {provider: "openai-codex", id: "gpt-6.2-astra"}, thinking: "high",
    activity: {phase: "running_tools", tool_count: 1, tools: [{id: "a", name: "bash", detail: "npm test", started_at: 1}]}});
  assert.equal(status, "working · running tools · gpt-6.2-astra high\n→ bash npm test");
  assert.equal(invalidated, 1, "The call row redraws with the learned name");
  assert.match(call("agent_transcript", {overview: true}), /^anvil agent_transcript mighty-dove · anvil-editor @ 155a7a52 · overview$/);

  const page = "instance bc1440dc-65bd-445a-8102-486720023b09\n"
    + "session \"Anvil Android app\" · turn active · 2 entries · older: before=9f824e1c · times UTC\n\n"
    + "[9f824e1c 2026-12-01 14:44:09 assistant]\nWe have a remote Markdown editor.\n\n[1a2b3c4d 14:45:00 user]\n[keep] this";
  assert.equal(result("agent_transcript", page),
    "session \"Anvil Android app\" · turn active · 2 entries\n2026-12-01 14:44:09 assistant\nWe have a remote Markdown editor.\n14:45:00 user\n[keep] this");
  const overview = "session \"Anvil Android app\" · turn active · file C:\private\session.jsonl\n" + "line\n".repeat(20).trim();
  const folded = result("agent_transcript", overview).split("\n");
  assert.equal(folded[0], "session \"Anvil Android app\" · turn active");
  assert.equal(folded.at(-1), "… 11 more lines (ctrl+o to expand)");
  assert.equal(result("agent_transcript", overview, {expanded: true}).split("\n").length, 21);

  assert.equal(call("agent_send", {text: "Run the tests"}), "anvil agent_send mighty-dove · anvil-editor @ 155a7a52\nRun the tests");
  assert.equal(result("agent_send", {terminal, instance: "i", task: "abcdef0123456789", status: "pending"}), "queued · task abcdef01");
  assert.equal(result("agent_send", "Pi is not connected", {isError: true}), "Pi is not connected");
  assert.ok(renderer("agent_read").renderCall({terminal, project}, theme, context()).render(20).every(line => line.length <= 20),
    "A long call line is cut at the screen edge");
});

// A Tab Group's prompt must reach the conversation exactly once. Pi drops a queued custom message when the user presses
// Escape, so only the message in the conversation file proves the delivery.
test("a wakeup prompt counts as delivered only from the conversation, and comes back after Pi drops it", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-wakeup-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "terminal.agent");
  const file = path.join(dir, "session.jsonl");
  let entries = [], commands = [], latest, idle = true, sent = [], steers = 0, receipts = [], broken = false;
  const ctx = {mode: "tui", isIdle: () => idle, abort() {}, model: {provider: "local", id: "scripted"}, ui: {notify() {}},
    sessionManager: {getSessionId: () => "s", getSessionFile: () => file, getBranch: () => entries, getEntries: () => entries}};
  // One Pi process: its own handlers on the shared conversation.
  function start() {
    const handlers = new Map();
    require("../data/tools/agent-sessions/pi-control.cjs")({
      events: {emit(name) { if (name === "anvil:agent-steer") steers++; }}, registerTool() {}, registerMcpServer() {},
      unregisterMcpServer() {}, getThinkingLevel: () => "off", sendUserMessage() {},
      on(name, fn) { const previous = handlers.get(name); handlers.set(name, async (...a) => { await previous?.(...a); return fn(...a); }); },
      appendEntry(customType, data) { entries.push({type: "custom", customType, data}); },
      sendMessage(message, options) { if (broken) return; sent.push({message, options}); idle = false; }});
    return handlers;
  }
  const land = message => entries.push({type: "custom_message", customType: message.customType, content: message.content,
    details: message.details});
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    receipts.push(...latest.receipts);
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands}));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const status = id => receipts.filter(r => r.id === id).at(-1)?.status;
  const settle = () => new Promise(resolve => setTimeout(resolve, 1200));
  let pi;
  try {
    await fs.mkdir(path.join(dir, "machine", "agents"), {recursive: true});
    await fs.writeFile(path.join(dir, "machine", "agents", "terminal.json"), JSON.stringify({version: 1,
      url: `http://127.0.0.1:${server.address().port}`, token: "t"}));
    pi = start();
    await pi.get("session_start")({}, ctx);
    // Busy: the prompt steers, and nothing proves it yet.
    idle = false;
    commands = [{id: "wake-1", action: "wakeup", text: "Check the build", group: "Daily", attempt: 0}];
    await until(() => sent.length === 1);
    assert.equal(sent[0].message.content, "Check the build");
    assert.equal(sent[0].options.deliverAs, "steer");
    assert.equal(steers, 1, "A waiting tool must let go of Pi");
    await settle();
    assert.equal(status("wake-1"), "pending");
    assert.equal(sent.length, 1, "Pi still has it in its queue");
    // The user presses Escape: Pi settles without the message, so it goes again.
    idle = true;
    await until(() => sent.length === 2);
    // It is in the conversation, but Pi writes a new conversation's file only after the first answer.
    land(sent[1].message);
    await settle();
    assert.equal(status("wake-1"), "pending");
    await fs.writeFile(file, "{}\n");
    await until(() => status("wake-1") === "accepted");
    assert.equal(sent.length, 2);
    // Pi died and came back. Anvil does not know the outcome and asks again.
    await pi.get("session_shutdown")({}, ctx);
    receipts = []; idle = true;
    pi = start();
    await pi.get("session_start")({}, ctx);
    await until(() => status("wake-1") === "accepted");
    assert.equal(sent.length, 2, "The conversation already has it");
    // Pi that never takes the prompt fails visibly, and only a new attempt tries again.
    broken = true;
    commands = [{id: "wake-2", action: "wakeup", text: "Again", group: "Daily", attempt: 0}];
    const deadline = Date.now() + 25000;
    while (status("wake-2") !== "failed") {
      if (Date.now() > deadline) throw new Error("The lost prompt did not fail");
      await new Promise(resolve => setTimeout(resolve, 50));
    }
    broken = false;
    await settle();
    assert.equal(sent.length, 2);
    commands = [{...commands[0], attempt: 1}];
    await until(() => sent.length === 3);
    land(sent[2].message);
    await until(() => status("wake-2") === "accepted");
  } finally {
    await pi?.get("session_shutdown")({}, ctx);
    server.closeAllConnections?.();
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT; else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
  }
});

// Seam: the Machine's exchange with a live Pi, for the desktop's Conversation. No model call is made.
test("Pi gives Anvil's Conversation its commands, usage and live text, and goes back to a message", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-conversation-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "talk.agent");
  const handlers = new Map(), registered = new Map(), replies = new Map(), steps = [];
  let commands = [], requests = [], latest, idle = true, editor = "half a draft", refuse;
  const usage = (input, output, cacheRead, cacheWrite, cost) => ({input, output, cacheRead, cacheWrite, cost: {total: cost}});
  const message = (id, message, parentId = null) => ({id, parentId, type: "message", timestamp: "2026-01-01T00:00:00.000Z", message});
  const branch = [message("ask", {role: "user", content: [{type: "text", text: "Fix it"}, {type: "image", data: "aW1n", mimeType: "image/png"}]}),
    message("answer", {role: "assistant", content: [{type: "text", text: "Done"}], usage: usage(10, 5, 900, 90, 0.25)}, "ask")];
  // Pi's footer counts every branch, and the work of tools and cache warmings.
  const entries = [message("left", {role: "assistant", content: [], usage: usage(1, 1, 0, 0, 0.5)}),
    message("tool", {role: "toolResult", content: [], usage: usage(2, 2, 0, 0, 0)}),
    {id: "warm", type: "usage", kind: "cache_warm", usage: usage(3, 0, 0, 0, 0)}, ...branch];
  const oneLine = path.join(dir, "mean.md"), long = path.join(dir, "long.md");
  // Pi's editor on its screen, with the action that takes the queue back.
  const queue = [], sentAs = [];
  const field = {getText: () => editor, setText(text) { editor = text; }, actionHandlers: new Map([["app.message.dequeue",
    () => { if (queue.length) editor = [...queue.splice(0), editor].filter(Boolean).join("\n\n"); }]])};
  const ctx = {mode: "tui", isIdle: () => idle, abort() { steps.push("abort"); idle = true; }, model: {provider: "local", id: "deep"},
    signal: new AbortController().signal, hasPendingMessages: () => queue.length > 0,
    ui: {getEditorText: () => editor, setEditorText(text) { editor = text; },
      setWidget(_key, content) { content?.({children: [{}, {children: [field]}]}); }},
    sessionManager: {getSessionFile: () => "talk.jsonl", getBranch: () => branch, getEntries: () => entries, getLeafId: () => "answer",
      getEntry: id => entries.find(entry => entry.id === id),
      branch(id) { steps.push("branch " + id); },
      appendMessage(added) { entries.push({id: "changed", message: added}); return "changed"; }}};
  const pi = {on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    }, registerTool() {}, registerMcpServer() {}, unregisterMcpServer() {}, events: {emit() {}},
    registerCommand(name, command) { registered.set(name, command); },
    getCommands: () => [{name: "mean", description: "Mean?", source: "prompt", sourceInfo: {path: oneLine}},
      {name: "long", source: "prompt", sourceInfo: {path: long}}, {name: "usage", description: "Show usage", source: "extension"}],
    getThinkingLevel: () => "high", appendEntry() {}, sendMessage() {},
    async sendUserMessage(text, options) {
      if (!options.expandPromptTemplates) { queue.push(text); sentAs.push(options.deliverAs); return; }
      const [, name, args] = /^\/(\S+) (.*)$/.exec(text);
      assert.equal(options.expandPromptTemplates, true);
      await registered.get(name).handler(args, {...ctx, async waitForIdle() { steps.push("wait"); },
        async navigateTree(id) {
          steps.push(id);
          if (refuse) throw new Error(refuse);
          if (id === "ask" && !editor.trim()) editor = "Fix it"; // Pi fills only an empty editor.
          return {cancelled: false};
        }});
    }};
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    // Like core.control, stop sending commands once the peer acknowledges them. Draft receipts are transient.
    commands = commands.filter(command => !latest.receipts?.some(receipt => receipt.id === command.id));
    for (const reply of latest.transcripts || []) {
      replies.set(reply.id, reply);
      requests = requests.filter(request => request.id !== reply.id);
    }
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands, transcript_requests: requests,
      transcript_acks: (latest.transcripts || []).map(reply => reply.id)}));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  let count = 0;
  const read = async options => {
    const id = "read-" + ++count;
    requests = [{id, options}];
    await until(() => replies.has(id));
    return replies.get(id).result;
  };
  const receipt = async id => {
    await until(() => latest.receipts?.some(r => r.id === id));
    return latest.receipts.find(r => r.id === id);
  };
  try {
    await fs.writeFile(oneLine, "---\ndescription: Mean?\n---\nGet what I mean?\n");
    await fs.writeFile(long, "First line\nSecond line\n");
    await fs.mkdir(path.join(dir, "machine", "agents"), {recursive: true});
    await fs.writeFile(path.join(dir, "machine", "agents", "talk.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret"}));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "startup"}, ctx);
    await until(() => latest);

    const overview = await read({format: "json", overview: true});
    const command = name => overview.commands.find(item => item.name === name);
    assert.deepEqual(command("mean"), {name: "mean", description: "Mean?", source: "prompt", text: "Get what I mean?"});
    assert.deepEqual(command("long"), {name: "long", source: "prompt"}, "Only a prompt of one line completes inline");
    assert.equal(command("usage").source, "extension");
    assert.equal(command("resume").source, "builtin");

    const live = "word ".repeat(1000);
    await handlers.get("message_update")({message: {role: "assistant", content: [{type: "text", text: live}]},
      assistantMessageEvent: {type: "text_delta"}}, ctx);
    const page = await read({format: "json", include_partial: true, max_chars: 32000});
    assert.deepEqual(page.context.usage, {input: 16, output: 8, cache_read: 900, cache_write: 90, cost: 0.75, cache_hit: 90});
    assert.equal(page.partial_message.text, live, "A device gets the live text up to its budget");
    assert.ok((await read({include_partial: true, max_chars: 32000})).text.length < 2000, "A model gets a short excerpt");

    // Anvil and Pi's editor share the draft.
    assert.equal((await read({format: "json", draft: true})).draft, "half a draft");
    assert.equal((await read({format: "json"})).draft, undefined);
    const drafted = async (id, base, text) => {
      commands = [{id, action: "draft", instance: latest.instance, base, text}];
      return (await receipt(id)).status;
    };
    assert.equal(await drafted("draft-1", "half a draft", "a whole draft"), "accepted");
    assert.equal(editor, "a whole draft");
    editor = "a whole draft, and more";
    assert.equal(await drafted("draft-2", "a whole draft", "A draft"), "accepted");
    assert.equal(editor, "A draft, and more", "What the user typed in Pi stays");
    editor = "From the queue\n\nA draft, and more";
    assert.equal(await drafted("draft-4", "A draft, and more", "B"), "accepted");
    assert.equal(editor, "From the queue\n\nB");
    assert.equal(await drafted("draft-3", "something else", "lost"), "failed");
    // A draft that Pi already took does not double.
    editor = "again";
    assert.equal(await drafted("draft-5", "", "again"), "accepted");
    assert.equal(editor, "again");
    editor = "a    b"; // Pi's editor has no tabs.
    assert.equal(await drafted("draft-6", "a\tb", "a\tb\r\nc"), "accepted");
    assert.equal(editor, "a    b\nc");
    editor = "half a draft";

    // A message steers Pi or waits for its end, and both come back. Pi's own draft stays.
    idle = false;
    commands = [{id: "steer", action: "human", instance: latest.instance, text: "Use tabs"},
      {id: "later", action: "human", instance: latest.instance, text: "Then the docs", queue: true}];
    await receipt("later");
    assert.deepEqual(sentAs, ["steer", "followUp"]);
    commands = [{id: "take", action: "dequeue", instance: latest.instance}];
    assert.equal((await receipt("take")).status, "accepted");
    assert.equal(editor, "Use tabs\n\nThen the docs\n\nhalf a draft");
    commands = [{id: "none", action: "dequeue", instance: latest.instance}];
    assert.equal((await receipt("none")).status, "failed");
    // A message that waits for the end of a compaction comes back too.
    await handlers.get("session_before_compact")({reason: "manual"}, ctx);
    ctx.signal = undefined;
    commands = [{id: "held", action: "human", instance: latest.instance, text: "After it"}];
    await receipt("held");
    commands = [{id: "take-held", action: "dequeue", instance: latest.instance}];
    assert.equal((await receipt("take-held")).status, "accepted");
    assert.equal(editor.split("\n\n")[0], "After it");
    ctx.signal = new AbortController().signal;
    await handlers.get("session_compact")({reason: "manual"}, ctx);
    editor = "half a draft";

    idle = false;
    commands = [{id: "back", action: "rewind", instance: latest.instance, entry: "ask"}];
    assert.equal((await receipt("back")).status, "accepted");
    assert.deepEqual(steps, ["abort", "wait", "ask"]);
    assert.equal(editor, "half a draft");
    editor = "";
    commands = [{id: "back-2", action: "rewind", instance: latest.instance, entry: "ask"}];
    assert.equal((await receipt("back-2")).status, "accepted");
    assert.equal(editor, "", "The message goes to Anvil, not to Pi's editor");
    editor = "half a draft";
    steps.splice(3, 2);
    // When Pi does not go back, the new text does not go to the old branch, and the device keeps it.
    refuse = "Wait for the current response";
    commands = [{id: "refused", action: "rewind", instance: latest.instance, entry: "ask", text: "Fix the tests"}];
    assert.deepEqual(((r) => [r.status, r.error])(await receipt("refused")), ["failed", refuse]);
    assert.equal(queue.length, 0);
    refuse = undefined;
    steps.splice(3, 2);
    commands = [{id: "instead", action: "rewind", instance: latest.instance, entry: "ask", text: "Fix the tests"}];
    assert.equal((await receipt("instead")).status, "accepted");
    await until(() => queue.length === 1);
    assert.deepEqual(queue.pop(), [{type: "text", text: "Fix the tests"}, {type: "image", data: "aW1n", mimeType: "image/png"}]);
    commands = [{id: "answer", action: "rewind", instance: latest.instance, entry: "answer", part: 0, text: "Not done"}];
    assert.equal((await receipt("answer")).status, "accepted");
    await until(() => queue.length === 1);
    assert.equal(queue.pop(), "Continue");
    const changed = entries.pop().message;
    assert.deepEqual(changed.content, [{type: "text", text: "Not done"}]);
    assert.deepEqual([changed.usage.input, changed.usage.cost.total], [0, 0], "The session counts the old answer once");
    assert.deepEqual(steps.splice(5), ["wait", "branch ask", "branch answer", "changed"]);
    commands = [{id: "gone", action: "rewind", instance: latest.instance, entry: "missing"},
      {id: "reply", action: "rewind", instance: latest.instance, entry: "answer"},
      {id: "stale", action: "rewind", instance: "other", entry: "ask"}];
    for (const id of ["gone", "reply", "stale"]) assert.equal((await receipt(id)).status, "failed");
    assert.deepEqual(steps.slice(3), ["wait", "ask"]);
  } finally {
    await handlers.get("session_shutdown")?.({reason: "quit"}, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
  }
});

// Seam: the Machine's exchange with a live Pi whose optional extension runs subagents. The session file is real.
test("Pi shows its subagents to Anvil, with the conversation of each one, and passes messages and stops on", async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "anvil-pi-subagents-"));
  const old = process.env.ANVIL_TERMINAL_AGENT_REPORT;
  process.env.ANVIL_TERMINAL_AGENT_REPORT = path.join(dir, "terminal-sessions", "lead.agent");
  const handlers = new Map(), listeners = new Map(), replies = new Map();
  let commands = [], requests = [], latest, count = 0;
  const line = (id, parentId, message) => JSON.stringify({type: "message", id, parentId, timestamp: "2026-01-01T00:00:00.000Z", message}) + "\n";
  const file = path.join(dir, "child.jsonl");
  const answer = text => ({role: "assistant", content: [{type: "text", text}]});
  const launch = {role: "toolResult", toolName: "subagent_start", toolCallId: "c1", content: [{type: "text", text: "Started 1 subagent"}],
    details: {agents: [{id: "sa-1", sessionFile: file}], displayAgents: [{id: "sa-1"}]}};
  const update = {type: "custom_message", id: "update", parentId: "launch", customType: "subagent-updates", content: "# Finished",
    details: {updates: [{kind: "completion", id: "sa-1"}, {kind: "completion_group", ids: ["sa-1", "sa-2"]}]}};
  const branch = [{type: "message", id: "launch", parentId: null, timestamp: "2026-01-01T00:00:00.000Z", message: launch}, update];
  const ctx = {mode: "tui", isIdle: () => true, model: {provider: "local", id: "deep"}, ui: {getEditorText: () => ""},
    sessionManager: {getSessionFile: () => "lead.jsonl", getBranch: () => branch, getEntries: () => branch, getLeafId: () => "update"}};
  const pi = {on(name, fn) {
      const previous = handlers.get(name);
      handlers.set(name, async (...args) => { await previous?.(...args); return fn(...args); });
    }, registerTool() {}, registerMcpServer() {}, unregisterMcpServer() {}, registerCommand() {}, getThinkingLevel: () => "high",
    appendEntry() {}, events: {on(name, fn) { listeners.set(name, fn); }, emit(name, value) { listeners.get(name)?.(value); }}};
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    latest = JSON.parse(body);
    commands = commands.filter(command => !latest.receipts?.some(receipt => receipt.id === command.id));
    for (const reply of latest.transcripts || []) {
      replies.set(reply.id, reply);
      requests = requests.filter(request => request.id !== reply.id);
    }
    res.writeHead(200, {"content-type": "application/json"});
    res.end(JSON.stringify({commands, transcript_requests: requests,
      transcript_acks: (latest.transcripts || []).map(reply => reply.id)}));
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const read = async options => {
    const id = "read-" + ++count;
    requests = [{id, options: {format: "json", ...options}}];
    await until(() => replies.has(id));
    return replies.get(id);
  };
  const act = async (id, value) => {
    commands = [{id, action: "subagent", instance: latest.instance, ...value}];
    let receipt;
    await until(() => (receipt = latest.receipts?.find(r => r.id === id)));
    return [receipt.status, receipt.error];
  };
  try {
    await fs.writeFile(file, JSON.stringify({type: "session", version: 3, id: "child"}) + "\n"
      + line("task", null, {role: "user", content: "Size the grid"}) + line("left", "task", answer("A left branch"))
      + line("half", "task", answer("Halfway")));
    await fs.mkdir(path.join(dir, "machine", "agents"), {recursive: true});
    await fs.writeFile(path.join(dir, "machine", "agents", "lead.json"), JSON.stringify({
      version: 1, url: `http://127.0.0.1:${server.address().port}`, token: "test-secret"}));
    require("../data/tools/agent-sessions/pi-control.cjs")(pi);
    await handlers.get("session_start")({reason: "startup"}, ctx);
    await until(() => latest);
    assert.equal((await read({subagents: 0})).result.subagents, undefined, "Without the extension, nothing shows");
    assert.match((await read({subagent: "sa-1"})).error, /no such subagent/i);

    const row = {id: "sa-1", title: "Grid sizing", status: "running", active: true, managed: true, model: {provider: "local", id: "fast"},
      thinking: "low", started_at: 5000, cost: 0.5, context_tokens: 50, context_window: 200, usage: {input: 1}, session_file: file};
    const many = Array.from({length: 70}, (_, i) => ({id: "old-" + i, title: "Old", status: "completed", active: false, session_file: file}));
    let live, seen;
    listeners.set("subagents:read", request => {
      request.agents = [...many, {...row, ...(request.id === "sa-1" ? {text: live, tools: [{id: "c9", name: "bash", since: 7}]} : {})}];
    });
    // Rows come in pages, and then only when they change.
    let page = (await read({subagents: 0})).result;
    assert.equal(page.subagents.agents.length, 64);
    assert.equal(page.subagents.more, true);
    page = (await read({subagents: page.subagents.revision})).result;
    assert.equal(page.subagents.agents.length, 7);
    const {session_file, ...shown} = row;
    assert.deepEqual(page.subagents.agents.at(-1), shown, "The path of the session stays here");
    const {revision} = page.subagents;
    assert.deepEqual((await read({subagents: revision})).result.subagents, {revision, agents: [], more: false});
    row.activity = "bash — make";
    assert.deepEqual((await read({subagents: revision})).result.subagents.agents.map(agent => agent.activity), ["bash — make"]);
    assert.equal((await read({})).result.subagents, undefined, "Other readers get no rows");
    const launched = (await read({include_tools: true})).result.messages;
    assert.deepEqual(launched.map(message => message.subagents), [["sa-1"], ["sa-1", "sa-2"]]);

    // The conversation of one subagent: its own branch, its live text, and what it added since.
    live = "And now";
    seen = (await read({subagent: "sa-1", include_partial: true})).result;
    assert.deepEqual(seen.messages.map(message => message.text), ["Size the grid", "Halfway"]);
    assert.equal(seen.active_turn, true);
    assert.equal(seen.partial_message.text, "And now");
    assert.deepEqual([seen.context.tokens, seen.context.window, seen.context.percent, seen.context.usage.cost], [50, 200, 25, 0.5]);
    assert.deepEqual([seen.subagent.id, seen.subagent.tools[0].id, seen.subagent.session_file], ["sa-1", "c9", undefined]);
    // An entry can arrive in two writes, with a character cut in half.
    live = undefined;
    const bytes = Buffer.from(line("done", "half", answer("Finished ✓"))), cut = bytes.indexOf(0xe2) + 1;
    await fs.appendFile(file, bytes.subarray(0, cut));
    assert.deepEqual((await read({subagent: "sa-1", after: "half"})).result.messages, []);
    await fs.appendFile(file, bytes.subarray(cut));
    seen = (await read({subagent: "sa-1", after: "half"})).result;
    assert.deepEqual(seen.messages.map(message => message.text), ["Finished ✓"]);
    assert.equal((await read({subagent: "sa-1", entry_id: "done"})).result.messages[0].text, "Finished ✓");

    const asked = [];
    listeners.set("subagents:act", request => {
      if (request.id !== "sa-1") return;
      request.accepted = true;
      asked.push([request.action, request.text]);
      setTimeout(() => request.done(request.text === "bad" ? new Error("Not now") : undefined), 50);
    });
    assert.deepEqual(await act("tell", {agent: "sa-1", operation: "send", text: "Use tabs"}), ["accepted", undefined]);
    assert.deepEqual(await act("bad", {agent: "sa-1", operation: "send", text: "bad"}), ["failed", "Not now"]);
    assert.deepEqual(await act("stop", {agent: "sa-1", operation: "stop"}), ["accepted", undefined]);
    assert.equal((await act("nested", {agent: "sa-2", operation: "stop"}))[0], "failed");
    assert.equal((await act("stale", {agent: "sa-1", operation: "stop", instance: "other"}))[0], "failed");
    assert.deepEqual(asked, [["send", "Use tabs"], ["send", "bad"], ["stop", undefined]]);
  } finally {
    await handlers.get("session_shutdown")?.({reason: "quit"}, ctx);
    await new Promise(resolve => server.close(resolve));
    if (old === undefined) delete process.env.ANVIL_TERMINAL_AGENT_REPORT;
    else process.env.ANVIL_TERMINAL_AGENT_REPORT = old;
    await fs.rm(dir, {recursive: true, force: true});
  }
});
