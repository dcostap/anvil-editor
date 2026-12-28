local json = require "core.json"

-- Copies the Agent Address of a Terminal, or the Terminal Address of one with a `title` instead of Pi. `project` is a Machine key, or a path on this PC. A Terminal with a `host`
-- runs on that Machine for a Project of another Machine. Its address names the host and the Project's key there,
-- such as `anvil-machine://<host>/anvil-machine://<laptop>/C:\notes`, so a request goes to the host.
return function(project, pane, terminal, host, title)
  local machines = require "core.machine_project"
  local own = not machines.is_key(project) and machines.own_id()
  if own then project = machines.key(own, project) end
  if host then project = machines.key(host, project) end
  system.set_clipboard(json.encode({
    type = title and "anvil-terminal-address" or "anvil-agent-address",
    project = project, pane = pane, terminal = terminal, title = title,
    name = not title and require("core.agent_name").for_terminal(terminal) or nil,
  }))
end
