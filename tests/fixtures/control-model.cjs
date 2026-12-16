// A local scripted OpenAI endpoint. It never contacts a provider or runs inference.
"use strict";
const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");
const root = process.argv[2];
function text(content) {
  return typeof content === "string" ? content : (content || []).filter(p => p.type === "text").map(p => p.text).join("\n");
}
const server = http.createServer(async (req, res) => {
  try {
    let body = "";
    for await (const chunk of req) body += chunk;
    const request = JSON.parse(body), messages = request.messages || [];
    const user = messages.filter(m => m.role === "user").map(m => text(m.content)).join("\n");
    const names = (request.tools || []).map(t => t.function.name);
    if (!names.includes("mcp__anvil__workspace_state")) throw new Error("Pi did not receive Anvil MCP tools");
    if (!messages.some(m => m.role === "system" && text(m.content).includes("You run inside an Anvil"))) {
      throw new Error("Pi did not receive Anvil instructions");
    }
    let name, args, answer;
    // The child answers each request with anvil_reply, then ends its turn.
    const replied = messages.at(-1)?.role === "tool" && text(messages.at(-1).content).includes("Reply recorded");
    const reply = (task, answer) => {
      const request = user.match(new RegExp("Request: ([a-f0-9]+)\\s*" + task))?.[1];
      if (!request) throw new Error("No request ID for the explicit reply to " + task);
      name = "anvil_reply"; args = {request, text: answer};
    };
    if (user.includes("ANVIL_EXPLICIT_ANSWER")) {
      answer = "ANVIL_PARENT_RESULT";
    } else if (user.includes("ANVIL_EXPLICIT_TASK")) {
      if (replied) answer = "ANVIL_CHILD_RESULT";
      else reply("ANVIL_EXPLICIT_TASK", "ANVIL_EXPLICIT_ANSWER");
    } else if (!user.includes("ANVIL_PARENT_TASK")) {
      if (!user.includes("ANVIL_CHILD_TASK")) throw new Error("Unknown test task: " + user.slice(-500));
      if (replied) answer = "ANVIL_CHILD_RESULT";
      else reply("ANVIL_CHILD_TASK", "ANVIL_INITIAL_ANSWER");
    } else {
      const last = messages.filter(m => m.role === "tool").at(-1);
      const call = last && messages.flatMap(m => m.tool_calls || []).find(c => c.id === last.tool_call_id);
      // A conversation read returns plain text. Other tools return JSON.
      let data = last && text(last.content);
      if (!call?.function.name.endsWith("agent_transcript")) data = data && JSON.parse(data);
      if (data?.structuredContent) data = data.structuredContent;
      if (!last) { name = "workspace_state"; args = {}; }
      else if (call.function.name.endsWith("workspace_state")) {
        name = "pi_start";
        args = {cwd: root, provider: "anvil-test", model: "scripted", thinking: "off", task: "ANVIL_CHILD_TASK",
          pane: data.caller_pane, placement: "split", direction: "right", request_id: "test-child"};
      } else if (call.function.name.endsWith("pi_start") && !user.includes("ANVIL_INITIAL_ANSWER")) {
        // The parent ends its turn. The child's explicit reply to the initial task starts the next one.
        answer = "ANVIL_PARENT_RESULT";
      } else if (data.operation && data.status === "starting") {
        name = "operation_read"; args = {operation: data.operation};
        await new Promise(resolve => setTimeout(resolve, 250));
      } else if (call.function.name.endsWith("agent_send") && data.task) {
        answer = "ANVIL_PARENT_RESULT";
      } else if (data.terminal && data.instance && data.task && data.status !== "completed") {
        if (data.status === "failed" || data.status === "interrupted") throw new Error(JSON.stringify(data));
        name = "agent_wait"; args = {terminal: data.terminal, instance: data.instance, task: data.task, timeout_ms: 10000};
      } else if (data.status === "completed" && data.result === "ANVIL_INITIAL_ANSWER") {
        // A copied agent address names only the Terminal.
        name = "agent_transcript"; args = {terminal: data.terminal, limit: 10};
      } else if (call.function.name.endsWith("agent_transcript")) {
        if (!/ anvil-task from [^\]]+\]\n[^]*ANVIL_CHILD_TASK/.test(data)) {
          throw new Error("Pi did not receive the child's conversation: " + data);
        }
        name = "agent_send";
        args = {terminal: JSON.parse(call.function.arguments).terminal,
          instance: data.match(/^instance ([^\n]+)/)[1], text: "ANVIL_EXPLICIT_TASK", request_id: "explicit-reply"};
      }
      else throw new Error("Unexpected tool result: " + JSON.stringify(data));
    }
    const delta = answer ? {role: "assistant", content: answer} : {role: "assistant", tool_calls: [{index: 0,
      id: "call_" + messages.length, type: "function", function: {name: name === "anvil_reply" ? name : "mcp__anvil__" + name, arguments: JSON.stringify(args)}}]};
    res.writeHead(200, {"content-type": "text/event-stream"});
    const send = (delta, finish) => res.write("data: " + JSON.stringify({id: "scripted", object: "chat.completion.chunk",
      created: 1, model: "scripted", choices: [{index: 0, delta, finish_reason: finish}]}) + "\n\n");
    send(delta, null); send({}, answer ? "stop" : "tool_calls");
    res.end("data: [DONE]\n\n");
  } catch (error) {
    fs.writeFileSync(path.join(root, "model-error.txt"), error.stack);
    res.writeHead(500, {"content-type": "application/json"});
    res.end(JSON.stringify({error: {message: error.message, type: "test_error"}}));
  }
});
server.listen(0, "127.0.0.1", () => console.log(server.address().port));
