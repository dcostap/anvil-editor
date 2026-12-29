const assert = require('node:assert/strict');
const tools = {}, handlers = {};
require(process.argv[2])({
  registerTool(tool) { tools[tool.name] = tool; },
  on(event, handler) { handlers[event] = handler; },
});
(async () => {
  const read = await tools.remote_read.execute('read', { path: 'A.txt' });
  assert.match(read.content[0].text, /Hello Linux/);
  const command = await tools.remote_bash.execute('command', { command: 'uname -s; cat A.txt' });
  assert.match(command.content[0].text, /Linux\nHello Linux/);
})().finally(() => handlers.session_shutdown());
