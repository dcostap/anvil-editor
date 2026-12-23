local core = require "core"
local command = require "core.command"

-- The window's first focus can come before this Project is ready.
if system.is_hosted_surface() then
  core.add_thread(function()
    while not (core.workspace_restored and core.root_project()) do coroutine.yield(0.2) end
    require("core.machine_invite").offer()
  end)
end

command.add(nil, {
  ["machine:manage"] = command.palette(function()
    require("core.machine_dialog").open()
  end),
  ["machine:pair"] = command.palette(function()
    require("core.machine_dialog").open({ pair = true })
  end),
  ["machine:control_another_pc"] = command.palette(function()
    require("core.machine_dialog").open({ invite = true })
  end, { keywords = { "invite", "remote", "help", "support" } }),
  ["machine:invites"] = command.palette(function()
    require("core.machine_dialog").open({ invites = true })
  end, { keywords = { "remote", "help", "support" } }),
  ["machine:paste_invite"] = command.palette(function()
    require("core.machine_dialog").open({ accept = true })
  end, { keywords = { "accept", "remote", "help", "support" } }),
  ["machine:open_project"] = command.palette(function(machine)
    if not system.is_hosted_surface() then return core.error("A Project on a Machine opens only in the Anvil shell") end
    require("core.machine_dialog").open({ browse = true, machine = machine })
  end),
})
