local core = require "core"
local config = require "core.config"
local test = require "core.test"
require "plugins.autorestart"

-- Seam: saving the User Module with Reload selected.
test.describe("Module reload", function()
  test.it("runs the User Module again when it is saved", function()
    local path = USERDIR .. PATHSEP .. "init.lua"
    local file = assert(io.open(path, "wb"))
    file:write('require("core").module_reload_test = "reloaded"\n')
    file:close()
    local reload_type = config.plugins.autorestart.reload_type
    config.plugins.autorestart.reload_type = "reload"
    local buffer = core.open_buffer(path)
    local ok, err = pcall(buffer.save, buffer)
    local result = core.module_reload_test
    config.plugins.autorestart.reload_type = reload_type
    core.module_reload_test = nil
    os.remove(path)
    test.ok(ok, err)
    test.equal(result, "reloaded")
  end)
end)
