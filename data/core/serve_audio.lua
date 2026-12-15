-- Optional Companion audio support. The Client sends bytes, never a path or a command.
local core = require "core"
local worker_pool = require "core.worker_pool"
local audio = {}
local LIMIT = 15 * 1024 * 1024

local function executable(name)
  local windows = PLATFORM == "Windows"
  for folder in (os.getenv("PATH") or ""):gmatch(windows and "[^;]+" or "[^:]+") do
    local path = folder .. PATHSEP .. name .. (windows and ".exe" or "")
    if system.get_file_info(path) then return path end
  end
end

function audio.new(server)
  local home = os.getenv("USERPROFILE") or os.getenv("HOME")
  local agent = os.getenv("PI_CODING_AGENT_DIR") or home and home .. PATHSEP .. ".pi" .. PATHSEP .. "agent"
  if not agent then return {} end
  local folder = table.concat({agent, "extensions", "audio-input"}, PATHSEP)
  if not system.get_file_info(folder .. PATHSEP .. "index.ts") then return {} end
  -- Quoted attachments need Pi's input hook, not the converter or Whisper.
  server.features[#server.features + 1] = "audio.input"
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

  -- Limit each Client to one outstanding recording. Run inference in series, even across Clients.
  local function run(client, id, bytes, command, limit, done, token)
    if not bytes or #bytes == 0 or #bytes > LIMIT then
      return server.fail(client, id, "invalid_request", "Select audio up to 15 MiB")
    end
    if active[client] then return server.fail(client, id, "busy", "This device is processing another recording") end
    local pool = worker_pool.named("audio", {worker_count = 1})
    local job = {id = id, token = token}
    active[client] = job
    local function failed()
      if active[client] ~= job then return end
      active[client] = nil
      server.fail(client, id, "audio_failed", "The Machine could not process the recording")
    end
    job.handle = pool:submit {
      kind = "process_capture",
      payload = {command = command, stdin_data = bytes, low_priority = true, max_output = limit, max_stderr = 65536},
      on_result = function(message)
        if active[client] ~= job then return end
        local result = message.payload
        if not result or result.code ~= 0 or not result.stdout or result.stdout == "" then return failed() end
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
  -- Android records AAC in M4A. Pi providers that accept audio agree on MP3.
  methods["audio.attach"] = function(client, id, params, bytes)
    run(client, id, bytes, {ffmpeg, "-v", "error", "-nostdin", "-protocol_whitelist", "cache,pipe", "-read_ahead_limit", "-1",
      "-f", "mov", "-i", "cache:pipe:0", "-map", "0:a:0", "-ac", "1", "-ar", "16000", "-c:a", "libmp3lame",
      "-b:a", "64k", "-f", "mp3", "pipe:1"}, LIMIT, function(mp3)
      local name = type(params.name) == "string" and params.name:match("^(.+)%.[mM]4[aA]$") or "recording"
      server.put_temp(client, id, {name = name .. ".mp3"}, mp3)
    end)
  end
  local model = table.concat({agent, "audio-input", "whisper-large-v3-Q4_K_M.gguf"}, PATHSEP)
  local worker = folder .. PATHSEP .. "whisper.mjs"
  local node = executable("node")
  local info = system.get_file_info(model)
  if node and info and info.size == 997303008 and system.get_file_info(worker)
      and system.get_file_info(folder .. PATHSEP .. "node_modules" .. PATHSEP .. "transcribe-cpp") then
    methods["audio.transcribe"] = function(client, id, params, bytes)
      run(client, id, bytes, {node, worker, model, tostring(#(bytes or ""))}, 1024 * 1024, function(text)
        server.reply(client, id, {result = {}}, text)
      end, params.token)
    end
    methods["audio.cancel"] = function(client, id, params)
      if type(params.token) == "string" and active[client] and active[client].token == params.token then cancel(client) end
      server.reply(client, id, {result = {}})
    end
  end
  return methods
end

return audio
