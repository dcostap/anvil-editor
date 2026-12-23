local invites = require "core.machine_invite"
local test = require "core.test"

test.describe("Invite text", function()
  local made = {host = "pc-035.tail1.ts.net", port = 443, pin = ("0123456789abcdef"):rep(4), secret = "fedcba98765432100f1e2d3c"}

  test.it("is one short line that keeps all of its parts", function()
    local text = invites.format(made)
    test.ok(#text <= 6 + #made.host + 1 + 32, text)
    test.same(invites.parse(text), {host = made.host, port = 443, pin = made.pin:sub(1, 24), secret = made.secret})
    made.port = 8443
    test.equal(invites.parse(invites.format(made)).port, 8443)
    made.port = 443
    -- Each value of each byte survives.
    for byte = 0, 255 do
      local secret = string.format("%02x", byte):rep(12)
      local other = {host = "a.b", port = 443, pin = secret, secret = secret}
      test.equal(invites.parse(invites.format(other)).secret, secret)
    end
  end)

  test.it("survives a chat message, and other text is not an invite", function()
    local text = invites.format(made)
    for _, message in ipairs({"  " .. text .. "\r\n", text:sub(1, 40) .. "\n" .. text:sub(41), "Paste this: " .. text .. " ok?",
      "<" .. text .. ">"}) do
      local found = test.not_nil(invites.parse(message), message)
      test.equal(found.secret, made.secret)
    end
    for _, other in ipairs({"", "hello", "anvil:", "anvil:pc/short", text:sub(1, -2), "https://pc.ts.net/" .. ("a"):rep(32),
      "anvil:pc:99999/" .. ("a"):rep(32), "\255\254" }) do
      test.is_nil(invites.parse(other), other)
    end
  end)

  test.it("names the helper's PC", function()
    test.equal(invites.helper_name("pc-035.tail1.ts.net"), "PC-035")
    test.equal(invites.helper_name("100.64.1.2"), "100.64.1.2")
  end)
end)
