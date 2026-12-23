-- The invite as text, and the question that Anvil asks about an invite on the clipboard. See `core.serve_guest`.
local core = require "core"

local invite = {}

local PREFIX, DEFAULT_PORT = "anvil:", 443
-- The secret, and the start of the certificate's fingerprint, in bytes. Both are 96 bits: nobody can guess the secret
-- in the hour that it works, or make another certificate with the same start.
local PART_BYTES = 12
invite.PART_DIGITS = 2 * PART_BYTES

local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local CODE_LENGTH = 2 * PART_BYTES * 4 / 3

-- Hex text whose bytes are a multiple of three, as base64 for URLs.
local function encode(hex)
  return (hex:gsub("%x%x%x%x%x%x", function(digits)
    local value, out = tonumber(digits, 16), ""
    for _ = 1, 4 do
      local index = value % 64
      out, value = ALPHABET:sub(index + 1, index + 1) .. out, (value - index) / 64
    end
    return out
  end))
end

local function decode(code)
  return (code:gsub("....", function(group)
    local value = 0
    for char in group:gmatch(".") do value = value * 64 + ALPHABET:find(char, 1, true) - 1 end
    return string.format("%06x", value)
  end))
end

-- `made` has the host, the port, the certificate's fingerprint `pin` and the `secret` from `guest.invite`.
function invite.format(made)
  return PREFIX .. made.host .. (made.port ~= DEFAULT_PORT and ":" .. made.port or "") .. "/"
    .. encode(made.pin:sub(1, invite.PART_DIGITS) .. made.secret)
end

local function find(text)
  local host, port, code = text:match("anvil:([%w%.%-]+):?(%d*)/([%w_%-]+)")
  port = port == "" and DEFAULT_PORT or tonumber(port)
  if not host or #code ~= CODE_LENGTH or not port or port < 1 or port > 65535 then return end
  local hex = decode(code)
  return {host = host, port = port, pin = hex:sub(1, invite.PART_DIGITS), secret = hex:sub(invite.PART_DIGITS + 1)}
end

-- The parts of the invite in `text`, or nil. A chat app can break its line.
function invite.parse(text)
  return find(text) or find((text:gsub("%s", "")))
end

-- The PC name in a tailnet host name. An address stays whole.
function invite.helper_name(host)
  if host:match("^[%d%.]+$") then return host end
  return host:match("^[^%.]+"):upper()
end

-- What a person must know before they accept the invite `found`.
function invite.question(found)
  return string.format("Let %s control this PC? It can run commands and change any file that you can. "
    .. "What it reads can go to its AI provider.", invite.helper_name(found.host))
end

local function read_file(path)
  local file = io.open(path, "rb")
  local bytes = file and file:read("*a")
  if file then file:close() end
  return bytes
end

-- The name of the PC that controls this one now, or nil. The server keeps the record only while the access lasts.
function invite.active_helper()
  local directory = USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "guest"
  for _, name in ipairs(system.list_dir(directory) or {}) do
    local ok, record = pcall(require("core.json").decode, name:match("^%x+%.json$") and read_file(directory .. PATHSEP .. name) or "")
    if ok and type(record) == "table" and type(record.host) == "string" and record.host ~= "" then
      return invite.helper_name(record.host)
    end
  end
end

-- Reads a short clipboard text in a worker, because another program can take long to give it. Tests replace it.
function invite.read_clipboard(on_text)
  if not system.read_clipboard_text then return end
  require("core.worker_pool").named("file_io", {worker_count = 1}):submit {
    kind = "clipboard_text", payload = {max = 1024},
    on_result = function(message)
      if message.payload.text then core.try(on_text, message.payload.text) end
    end,
  }
end

-- Asks about an invite on the clipboard, one time for each invite. A new Anvil shows the Scratch Project, so the person
-- who needs help only copies the invite and goes to Anvil. Other Projects do not read the clipboard.
function invite.offer()
  local project = core.root_project()
  if not (project and system.is_hosted_surface() and core.is_scratch_project(project.path)) then return end
  invite.read_clipboard(function(text)
    local found = invite.parse(text)
    if not found or require("core.ui.dialog").current() then return end
    local machine, storage = require "machine", require "core.storage"
    -- The helper has the invite on the clipboard too.
    local cert = read_file(USERDIR .. PATHSEP .. "machine" .. PATHSEP .. "tls-cert.der")
    if cert and machine.content_version(cert):sub(1, #found.pin) == found.pin then return end
    local seen = machine.content_version(found.secret)
    if storage.load("machines", "seen_invite") == seen then return end
    storage.save("machines", "seen_invite", seen)
    core.log_quiet("Asking about an invite on the clipboard")
    require("core.machine_dialog").open({accept = true, text = text})
  end)
end

return invite
