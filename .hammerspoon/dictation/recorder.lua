local utils = require("lib.utils")

---@class DictationRecording
---@field wav string
---@field close fun(): string, string? ends the PCM stream: its undelivered bytes, and any error
---@field fresh string PCM streamed since the last analysis
---@field offset integer bytes of PCM analyzed so far
---@field tail string the latest analysis window
---@field peak number loudest window so far (0..1)
---@field peaks number[] per-band slow-decaying maximum, for auto-gain
---@field frames integer audible windows used to learn the background
---@field recent number[] short-term band levels
---@field averages number[] longer-term band levels
---@field floor? number room loudness (0..1): falls instantly, rises slowly
---@field bins integer[] band edges in FFT bins, 0..bands
---@field task? hs.task nil once ffmpeg exits
---@field pid integer ffmpeg's, which the backend pairs its stream with
---@field discarded? boolean cancelled or failed
---@field done? fun(wav: string, peak: number, duration: number)

local recorder = {}

---@class StreamNative
---@field listen fun(path: string, callback: fun(chunk?: string, problem?: string)): (fun(): string, string?)?, string?
---@field analyze fun(pcm: string, bins: integer[]): number, number, number, number[]

-- A socket, not hs.task's stream: it drops output that is not UTF-8.
local stream = utils.native("stream") --[[@as StreamNative]]

local rate = 16000
local size = 1024 -- FFT window, in samples

-- mise's own binary, through its ffmpeg shim (a symlink): resolved once, as the shim adds ~15 ms.
local mise = hs.fs.pathToAbsolute(os.getenv("HOME") .. "/.local/share/mise/shims/ffmpeg")
local which = mise and hs.execute("cd / && " .. utils.quote(mise) .. " which ffmpeg")
recorder.ffmpeg = which and which:match("^(/.*/ffmpeg)%s*$")

---@param bands integer
---@param backend string? the socket the backend reads the take from while it records
---@param onError fun(message: string)
function recorder.start(bands, backend, onError)
  -- Per-user 0700 temp dir, not the shared /tmp.
  local base = hs.fs.temporaryDirectory() .. "dictation-" .. hs.host.uuid()
  local wav, socket = base .. ".wav", base .. ".sock"
  -- High-pass only: denoise and silence trimming erase quiet speakers.
  local highpass = "highpass=f=90"
  ---@type DictationRecording
  local recording
  local function failure(message)
    message = (message or ""):gsub("%s+$", "")
    if message == "" or recording.discarded then
      return
    end
    recording.discarded, recording.done = true, nil
    onError(message)
  end
  -- Before ffmpeg, so it can connect.
  local close, reason = stream.listen(socket, function(chunk, problem)
    if chunk then
      recording.fresh = recording.fresh .. chunk
    else
      failure(problem)
    end
  end)
  if not close then
    return nil, reason
  end
  -- If Hammerspoon dies, ffmpeg's socket writes fail and it exits.
  local task = hs.task.new(recorder.ffmpeg, function(code, _, errors)
    recording.task = nil -- frees the task, which holds these callbacks
    failure(errors)
    -- Stopping, SIGINT exits ffmpeg 255, or 2 if it came before ffmpeg set its handler.
    if not recording.done or (code ~= 0 and code ~= 255 and code ~= 2) then
      failure("capture exited (code " .. code .. ")")
    end
    -- The last chunk arrives after the final tick: count it in the duration and peak.
    local rest, problem = recording.close()
    failure(problem)
    if recording.done then
      recording.fresh = recording.fresh .. rest
      recorder.analyze(recording)
      recording.done(wav, recording.peak, recording.offset / (2 * rate))
    end
  end, function(_, _, errors)
    -- Output after the exit fails nothing.
    if recording.task then
      failure(errors)
    end
    return true
  end, {
    "-hide_banner",
    "-loglevel",
    "error",
    "-nostdin",
    "-f",
    "avfoundation",
    "-i",
    ":default",
    "-filter:a",
    highpass,
    "-ac",
    "1",
    "-ar",
    tostring(rate),
    -- Per packet: a killed ffmpeg (a stalled input) leaves on disk all it got.
    "-flush_packets",
    "1",
    wav,
    "-filter:a",
    highpass,
    "-f",
    "s16le",
    "-ac",
    "1",
    "-ar",
    tostring(rate),
    "-flush_packets",
    "1",
    "unix:" .. socket,
    table.unpack(backend and {
      "-filter:a",
      highpass,
      "-f",
      "s16le",
      "-ac",
      "1",
      "-ar",
      tostring(rate),
      "-flush_packets",
      "1",
      "unix:" .. backend,
    } or {}),
  })
  -- Log-spaced bands from 80 Hz to just under Nyquist.
  local bins, nyquist = {}, rate / 2
  for edge = 0, bands do
    local frequency = 80 * (nyquist * 0.98 / 80) ^ (edge / bands)
    bins[edge] = math.max(1, math.min(size // 2, math.floor(frequency / nyquist * (size // 2))))
  end
  recording = {
    wav = wav,
    close = close,
    fresh = "",
    offset = 0,
    tail = "",
    peak = 0,
    peaks = {},
    frames = 0,
    recent = {},
    averages = {},
    bins = bins,
    task = task,
    pid = 0,
  }
  if not task:start() then
    close()
    return nil, "could not start capture task"
  end
  recording.pid = task:pid()
  return recording
end

---@param recording DictationRecording
---@return number[]? bands each 0..1: auto-gained shape above the room or band background
function recorder.analyze(recording)
  local fresh = recording.fresh
  recording.fresh = ""
  recording.offset = recording.offset + #fresh
  local pcm = recording.tail .. fresh
  recording.tail = pcm:sub(-size * 2)
  if #fresh == 0 or #recording.tail < size * 2 then
    return nil
  end
  local level, energy, peak, bands = stream.analyze(pcm, recording.bins)
  -- Every window since the last frame counts toward the peak: a busy main thread can leave several.
  recording.peak = math.max(recording.peak, peak)
  -- Speech may open a take, so the room starts at most ~-38 dBFS.
  if energy > 0 then
    recording.floor = math.min(level, recording.floor and recording.floor + 0.002 or 0.3)
  end
  -- Full at ~11 dB over the room.
  local gain = math.max(0, math.min(1, (level - (recording.floor or level) - 0.08) / 0.2))

  local loudest, peaks = 0, recording.peaks
  local recent, averages = recording.recent, recording.averages
  local current, background = 0, 0
  for band = 1, #bands do
    peaks[band] = math.max((peaks[band] or 1e-4) * 0.999, bands[band])
    loudest = math.max(loudest, peaks[band])
    if level > 0 then
      local previous = recent[band] or bands[band]
      recent[band] = previous + (bands[band] - previous) * 0.25
      averages[band] = averages[band] or bands[band]

      local width = recording.bins[band] - recording.bins[band - 1]
      current = current + recent[band] * width
      background = background + averages[band] * width
    end
  end

  -- Discount a volume increase shared across the spectrum before boosting individual bands.
  local scale = math.max(1, current / (background + 1e-6))
  if level > 0 then
    recording.frames = recording.frames + 1
  end
  for band = 1, #bands do
    local bandGain = gain
    if level > 0 then
      -- Wider bands average more bins, so smaller rises stand out above random noise.
      local width = recording.bins[band] - recording.bins[band - 1]
      local average = averages[band]
      local room = average * scale
      local rise = (recent[band] / (room + 1e-6) - 1) * math.sqrt(width)
      bandGain = math.max(gain, math.min(1, (rise - 0.55) * 4))

      -- Only slow learning for the excess above the room, or a volume step looks like speech.
      local weight = recording.frames <= 15 and 1 / recording.frames or 0.025
      local bandWeight = recording.frames > 15 and rise > 0.25 and 0.002 or weight
      averages[band] = average + (room - average) * weight + (bands[band] - room) * bandWeight
    end

    -- The first word after silence would otherwise fill every band.
    bands[band] = bandGain
      * math.min(1, bands[band] / (math.max(peaks[band], loudest * 0.4) + 1e-6)) ^ 0.5
  end
  return bands
end

-- SIGINT lets ffmpeg finalize the wav; failures go to onError.
---@param recording DictationRecording
---@param done fun(wav: string, peak: number, duration: number)
function recorder.stop(recording, done)
  recording.done = done
  assert(recording.task):interrupt()
end

---@param recording? DictationRecording
---@param kept? boolean its wav, if it caught audio, is left for history
function recorder.cleanup(recording, kept)
  if not recording then
    return
  end
  recording.discarded, recording.done = true, nil
  -- SIGKILL: ffmpeg ignores 3 signals once its input stops delivering (an unplugged mic).
  if recording.task and recording.task:isRunning() then
    os.execute("kill -KILL " .. recording.task:pid())
  end
  -- Now: a reload skips the exit callback (unlinking is safe while ffmpeg writes).
  local rest = recording.close()
  -- Nothing streamed: the wav holds no audio.
  if not kept or recording.offset + #recording.fresh + #rest == 0 then
    os.remove(recording.wav)
  end
end

return recorder
