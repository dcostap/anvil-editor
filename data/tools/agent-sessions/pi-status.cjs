// A Pi extension that reports what Pi does, such as "Thinking" or "bash: npm test", to the Anvil Terminal Session
// it runs in. The pi.cjs preload loads it into an interactive Pi in an Anvil Terminal Session.
// It sends "step" and "model" child records of the Program Status Protocol (OSC 7501) beside Pi's own status. It also
// gives pi.cjs each conversation file that Pi opens. It only listens: it adds no tools, commands or session entries,
// and it does not change what the model sees.
//
// Some work continues after a turn and starts the next turn by itself, such as subagents whose results wake Pi, or a
// session move. An extension reports it on `pi.events` as `anvil:agent-waiting` with `{source, waiting}`: a short
// text such as "2 subagents", or null when the work ended. While Pi waits for it, the step says "Waiting for 2
// subagents", so Anvil shows Pi as working and gives no result yet. Pi reports its turn as done, or its next session as
// idle, during the wait. `kind=waiting` keeps the step through these. Without such extensions, nothing changes.
"use strict";

// Tool arguments that say best what a tool works on, in order of preference.
const DETAIL_KEYS = ["command", "path", "file_path", "pattern", "query", "url", "title"];
const DETAIL_MAX = 200;

function detail(args) {
  if (!args || typeof args !== "object") return "";
  for (const key of DETAIL_KEYS) {
    const value = args[key];
    if (typeof value !== "string" || !value.trim()) continue;
    const line = value.trim().split(/\r?\n/)[0].replace(/\s+/g, " ");
    return line.length > DETAIL_MAX ? line.slice(0, DETAIL_MAX) + "\u2026" : line;
  }
  return "";
}

module.exports = function (pi) {
  // Pi's interactive TUI writes to a terminal. In print, JSON and RPC modes, standard output carries data.
  if (!process.env.ANVIL_TERMINAL_AGENT_REPORT) return;
  // A new extension instance, as after a session switch, clears the step of the instance before it.
  let current;
  // After session_shutdown, this instance is stale: the next session has its own.
  let stopped = false;
  const report = (step) => {
    if (stopped || step === current || !process.stdout.isTTY) return;
    current = step;
    try {
      process.stdout.write(step === null ? "\x1b]7501;state=clear:id=step\x1b\\"
        : `\x1b]7501;state=working:id=step${step === waitingStep() ? ":kind=waiting" : ""}:msg=${Buffer.from(step, "utf8").toString("base64")}\x1b\\`);
    } catch {}
  };
  // Tools can run at the same time. The step names the newest one that still runs.
  const tools = new Map();
  const newestTool = () => {
    let step = null;
    for (const value of tools.values()) step = value;
    return step;
  };
  const on = (event, handler) => pi.on(event, (...args) => { try { handler(...args); } catch {} });

  let currentModel, messaged;
  const writeParticipation = () => {
    if (!process.stdout.isTTY || stopped) return;
    try { process.stdout.write(`\x1b]7501;state=${messaged ? "idle" : "clear"}:id=messaged\x1b\\`); } catch {}
  };
  pi.events?.on?.("anvil:agent-messaged", value => { messaged = value; writeParticipation(); });
  const writeModel = () => {
    if (currentModel === undefined || !process.stdout.isTTY) return;
    try {
      process.stdout.write(currentModel === null ? "\x1b]7501;state=clear:id=model\x1b\\"
        : `\x1b]7501;state=idle:id=model:msg=${Buffer.from(currentModel, "utf8").toString("base64")}\x1b\\`);
    } catch {}
  };
  const reportModel = (model) => {
    const name = model && (model.name || model.id) || null;
    if (name === currentModel || !process.stdout.isTTY) return;
    currentModel = name;
    writeModel();
  };
  // A session move continues the agent soon after its session opens. The step of the old session stays until then.
  const CARRIED = Symbol.for("anvil.pi-status.carried");
  let carried;
  on("session_start", (event, ctx) => {
    // Name the open conversation for Terminal revival, also when Pi only reads it, as after /resume.
    const reportSession = globalThis[Symbol.for("anvil.agent-session.report")];
    if (typeof reportSession === "function") reportSession(ctx.sessionManager && ctx.sessionManager.getSessionFile());
    // Pi clears all status records when its TUI stops. Report the unchanged model when input resumes.
    process.stdin.on("resume", writeModel);
    process.stdin.on("resume", writeParticipation);
    reportModel(ctx.model);
    // Any other step from the session before this one ends here, unless this session already waits.
    const step = globalThis[CARRIED];
    delete globalThis[CARRIED];
    if (step && event && event.reason === "resume" && !waitingStep()) {
      current = step;
      carried = setTimeout(() => { if (!running) report(waitingStep()); }, 5000);
      carried.unref?.();
    } else report(waitingStep());
  });
  on("model_select", (event) => reportModel(event.model));

  on("turn_start", () => report(newestTool() || "Waiting for the model"));
  on("message_update", (event) => {
    if (tools.size) return;
    const type = event.assistantMessageEvent && event.assistantMessageEvent.type;
    if (type === "thinking_start" || type === "thinking_delta") report("Thinking");
    else if (type === "text_start" || type === "text_delta") report("Writing");
    else if (type === "toolcall_start" || type === "toolcall_delta") report("Preparing a tool call");
  });
  on("tool_execution_start", (event) => {
    const text = detail(event.args);
    tools.set(event.toolCallId, text ? `${event.toolName}: ${text}` : event.toolName);
    report(newestTool());
  });
  on("tool_execution_end", (event) => {
    tools.delete(event.toolCallId);
    report(newestTool() || "Waiting for the model");
  });
  // The work that each source waits for, while no run is active.
  const waiting = new Map();
  let running = false;
  // A compaction runs inside a run, as an automatic one does, or alone, as /compact does.
  let compacting = false;
  const waitingStep = () => compacting ? "Compacting"
    : waiting.size ? `Waiting for ${[...waiting.values()].join(", ")}` : null;
  if (pi.events && typeof pi.events.on === "function") pi.events.on("anvil:agent-waiting", (event) => {
    try {
      if (stopped || !event || typeof event.source !== "string") return;
      if (typeof event.waiting === "string" && event.waiting.trim()) waiting.set(event.source, event.waiting.trim());
      else waiting.delete(event.source);
      if (!running) report(waitingStep());
    } catch {}
  });
  on("agent_start", () => { running = true; clearTimeout(carried); });
  on("turn_start", () => { running = true; });
  on("agent_end", () => { running = false; tools.clear(); report(waitingStep()); });
  on("session_before_compact", () => { compacting = true; report("Compacting"); });
  const compacted = () => {
    compacting = false;
    report(running ? newestTool() || "Waiting for the model" : waitingStep());
  };
  on("session_compact", compacted);
  on("session_compact_failed", compacted);
  // Work that continues after the session ends, such as a session move, keeps its step until the next session.
  on("session_shutdown", () => {
    process.stdin.off("resume", writeModel);
    process.stdin.off("resume", writeParticipation);
    clearTimeout(carried);
    tools.clear(); compacting = false; reportModel(null);
    if (waiting.size) globalThis[CARRIED] = waitingStep(); else report(null);
    stopped = true;
  });
};
