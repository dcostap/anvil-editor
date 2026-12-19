-- Optional Companion audio support. The Client sends bytes, never a path or a command.
local core = require "core"
local worker_pool = require "core.worker_pool"
local audio = {}
local LIMIT = 15 * 1024 * 1024
local SPEECH_ERRORS = {
  [2] = "Gemini speech quota reached. Try again later.",
  [3] = "Gemini could not read this reply. It may be too long.",
  [4] = "Check the Machine's Gemini API key",
}

local function executable(name)
  local windows = PLATFORM == "Windows"
  for folder in (os.getenv("PATH") or ""):gmatch(windows and "[^;]+" or "[^:]+") do
    local path = folder .. PATHSEP .. name .. (windows and ".exe" or "")
    if system.get_file_info(path) then return path end
  end
end

-- ConvertFrom-SecureString with Windows CurrentUser DPAPI writes hex and protects UTF-16LE.
local function speech_key()
  if PLATFORM ~= "Windows" then return end
  local file = io.open(USERDIR .. "/machine/gemini-tts.key", "rb")
  if not file then return end
  local hex = file:read(16384)
  file:close()
  hex = hex and hex:match("^(%x+)%s*$")
  if not hex or #hex % 2 ~= 0 then return end
  local bytes = hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)
  local value = require("machine").unprotect(bytes)
  if not value then return end
  local key, n = value:gsub("([!-~])%z", "%1")
  if n > 0 and n * 2 == #value then return key end
end

function audio.new(server)
  local home = os.getenv("USERPROFILE") or os.getenv("HOME")
  local agent = os.getenv("PI_CODING_AGENT_DIR") or home and home .. PATHSEP .. ".pi" .. PATHSEP .. "agent"
  local folder = agent and table.concat({agent, "extensions", "audio-input"}, PATHSEP)
  local input = folder and system.get_file_info(folder .. PATHSEP .. "index.ts")
  -- Quoted attachments need Pi's input hook, not the converter or Whisper.
  if input then server.features[#server.features + 1] = "audio.input" end
  local key = speech_key()
  if not input and not key then return {} end
  local ffmpeg = executable("ffmpeg")
  if not ffmpeg then return {} end
  local methods, active = {}, {}
  local function cancel(client)
    local job = active[client]
    if not job then return end
    active[client] = nil
    worker_pool.named("audio"):cancel(job.handle)
    server.fail(client, job.id, "cancelled", "Audio processing stopped")
  end
  server.on_close(cancel)

  -- Limit each Client to one outstanding job. Run inference in series, even across Clients.
  local function run(client, id, bytes, command, limit, done, token, errors)
    if not bytes or #bytes == 0 or #bytes > LIMIT then
      return server.fail(client, id, "invalid_request", "Select audio up to 15 MiB")
    end
    if active[client] then return server.fail(client, id, "busy", "This device is processing other audio") end
    local pool = worker_pool.named("audio", {worker_count = 1})
    local job = {id = id, token = token}
    active[client] = job
    local function failed(code)
      if active[client] ~= job then return end
      active[client] = nil
      local reason = errors and (errors[code] or "Cannot generate speech") or "The Machine could not process the recording"
      server.fail(client, id, "audio_failed", reason)
    end
    job.handle = pool:submit {
      kind = "process_capture",
      payload = {command = command, stdin_data = bytes, low_priority = true, max_output = limit, max_stderr = 65536},
      on_result = function(message)
        if active[client] ~= job then return end
        local result = message.payload
        if not result or result.code ~= 0 or not result.stdout or result.stdout == "" then return failed(result and result.code) end
        active[client] = nil
        if not client.dead then done(result.stdout) end
      end,
      on_error = failed,
    }
    if not job.handle then return failed() end
    local deadline = system.get_time() + 3600
    core.add_thread(function()
      while active[client] == job do
        if system.get_time() >= deadline then return cancel(client) end
        coroutine.yield(1)
      end
    end)
  end
  local node = executable("node")
  if input then
    -- Pi providers that accept audio agree on MP3. At 32 kbps an hour of speech still fits in 15 MiB.
    methods["audio.attach"] = function(client, id, params, bytes)
      local name = type(params.name) == "string" and params.name or ""
      local ogg = name:match("^(.+)%.[oO][gG][gG]$")
      local base = ogg or name:match("^(.+)%.[mM]4[aA]$") or "recording"
      run(client, id, bytes, {ffmpeg, "-v", "error", "-nostdin", "-protocol_whitelist", "cache,pipe", "-read_ahead_limit", "-1",
        "-f", ogg and "ogg" or "mov", "-i", "cache:pipe:0", "-map", "0:a:0", "-ac", "1", "-ar", "16000", "-c:a", "libmp3lame",
        "-b:a", ogg and "32k" or "64k", "-f", "mp3", "pipe:1"}, LIMIT, function(mp3)
        server.put_temp(client, id, {name = base .. ".mp3"}, mp3)
      end)
    end
    local model = table.concat({agent, "audio-input", "whisper-large-v3-Q4_K_M.gguf"}, PATHSEP)
    local worker = folder .. PATHSEP .. "whisper.mjs"
    local info = system.get_file_info(model)
    if node and info and info.size == 997303008 and system.get_file_info(worker)
        and system.get_file_info(folder .. PATHSEP .. "node_modules" .. PATHSEP .. "transcribe-cpp") then
      methods["audio.transcribe"] = function(client, id, params, bytes)
        run(client, id, bytes, {node, worker, model, tostring(#(bytes or ""))}, 1024 * 1024, function(text)
          server.reply(client, id, {result = {}}, text)
        end, params.token)
      end
    end
  end
  local speech = DATADIR .. PATHSEP .. "core" .. PATHSEP .. "gemini-tts.cjs"
  if key and node and system.get_file_info(speech) then
    methods["audio.speak"] = function(client, id, params, bytes)
      if not bytes or #bytes > 65536 or not bytes:find("%S") then
        return server.fail(client, id, "invalid_request", "Select a reply up to 64 KiB")
      end
      -- Neither the key nor the reply belongs on a command line.
      run(client, id, key .. "\n" .. bytes, {node, speech, ffmpeg}, LIMIT, function(mp3)
        server.reply(client, id, {result = {}}, mp3)
      end, params.token, SPEECH_ERRORS)
    end
  end
  if methods["audio.transcribe"] or methods["audio.speak"] then
    methods["audio.cancel"] = function(client, id, params)
      if type(params.token) == "string" and active[client] and active[client].token == params.token then cancel(client) end
      server.reply(client, id, {result = {}})
    end
  end
  return methods
end

return audio
