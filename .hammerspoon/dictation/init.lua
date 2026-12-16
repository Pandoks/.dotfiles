local Engine = require("dictation.engine")
local Overlay = require("dictation.overlay")
local history = require("dictation.history")
local learning = require("dictation.learning")
local logger = require("lib.logger")
local recorder = require("dictation.recorder")
local spaced = require("dictation.spacing")
local toast = require("lib.toast")

---@param message string
local function fail(message)
  logger.error("Dictation: " .. message)
end

local config = require("dictation.defaults")
for key, value in pairs(require("dictation.config")) do
  if config[key] == nil then
    fail("unknown setting " .. tostring(key) .. " in config.lua")
  end
  config[key] = value
end
-- JSON can't mix list and map keys.
local function spelled(words)
  local spellings = {}
  for key, value in pairs(words or {}) do
    if type(key) == "number" then
      spellings[value] = {}
    else
      spellings[key] = type(value) == "string" and { value } or value
    end
  end
  return spellings
end
config.words = spelled(config.words)
for _, app in pairs(config.apps) do
  app.words = spelled(app.words)
end

local dictation = {}

---@param problem string
local function disabled(problem)
  fail(problem)
  dictation.hotkey = hs.hotkey.bind(config.hotkey.mods, config.hotkey.key, function()
    fail(problem)
  end)
  return dictation
end

local unprepared = history.prepare(config.history)
if unprepared then
  return disabled(unprepared)
elseif not recorder.ffmpeg then
  return disabled("no ffmpeg found; run mise install")
elseif config.theme ~= "flat" and config.theme ~= "glass" then
  return disabled("no theme " .. tostring(config.theme) .. "; use flat or glass")
end
-- Built at load, not on the first take.
---@type GlassNative?
local glass
local tint
if config.theme == "glass" then
  local loaded, result = pcall(require, "lib.glass")
  if not loaded then
    return disabled(tostring(result))
  end
  glass, tint = result, config.tint or result.tint
  local problem = result.problem(tint)
  if problem then
    return disabled(problem)
  end
end

---@type "idle"|"recording"|"thinking"
local state = "idle"
local overlay, recording, animation, deadline, started, app
-- The request to type, and the field focused at its stop.
local inflight, target, targetError
---@type { element: hs.axuielement, value: string, current: string, caret: integer, replace: boolean, format: string, before: string, after: string, shown: string, written?: boolean, broken?: boolean }?
local preview
local wavs = {}
local restore
-- nil while unloaded.
local engine, unload
local learner = learning.new(config.history.directory)

-- Unloads the models after `unloadMinutes` without a take; a crashed backend stays down.
local function arm()
  if unload then
    unload:stop()
  end
  unload = config.unloadMinutes
    and hs.timer.doAfter(config.unloadMinutes * 60, function()
      if state == "idle" and not next(wavs) and engine and engine.ready then
        engine:stop()
        engine = nil
      end
    end)
end

-- Gecko applies AX writes after the read-back, which would paste again.
local gecko = {
  ["org.mozilla.firefox"] = true,
  ["org.mozilla.firefoxdeveloperedition"] = true,
  ["org.mozilla.nightly"] = true,
  ["org.mozilla.thunderbird"] = true,
  ["app.zen-browser.zen"] = true,
  ["io.gitlab.librewolf-community"] = true,
  ["one.ablaze.floorp"] = true,
  ["net.waterfox.waterfox"] = true,
}
local textRoles = { AXTextField = true, AXTextArea = true, AXComboBox = true }
local transient = "org.nspasteboard.TransientType" -- clipboard managers skip it

local function focused(strict)
  local element, problem = (hs.axuielement.systemWideElement() --[[@as hs.axuielement]]):attributeValue(
    "AXFocusedUIElement"
  )
  if strict and problem then
    error("could not read the focused field: " .. problem, 0)
  end
  return element, problem
end

---@param text string
local function paste(text)
  -- Back-to-back pastes restore the clipboard from before the first.
  local chained = restore and hs.pasteboard.changeCount() == restore.changeCount
  local previous = chained and restore.previous or hs.pasteboard.readAllData() or {}
  local itemCount = chained and restore.itemCount or #hs.pasteboard.allContentTypes()
  if not hs.pasteboard.writeAllData({ ["public.utf8-plain-text"] = text, [transient] = "" }) then
    error("could not write clipboard", 0)
  end
  if restore then
    restore.timer:stop()
  end
  local changeCount = hs.pasteboard.changeCount()
  -- 1 s lets a busy app (Slack, VS Code) read it.
  restore = {
    changeCount = changeCount,
    previous = previous,
    itemCount = itemCount,
    timer = hs.timer.doAfter(1, function()
      restore = nil
      if hs.pasteboard.changeCount() ~= changeCount then
        return
      elseif next(previous) == nil then
        hs.pasteboard.clearContents()
        return
      end
      previous[transient] = ""
      if not hs.pasteboard.writeAllData(previous) then
        fail("could not restore the clipboard")
      elseif itemCount > 1 then
        fail(("restored only the first of %d clipboard items"):format(itemCount))
      end
    end),
  }
  -- Last: a layout without "v" raises.
  hs.eventtap.keyStroke({ "cmd" }, "v", 0)
end

---@param element hs.axuielement
---@param name string
---@param settable? boolean
local function read(element, name, settable)
  local value, problem
  if settable then
    value, problem = element:isAttributeSettable(name)
  else
    value, problem = element:attributeValue(name)
  end
  if problem and problem ~= "Attribute is not supported by target" then
    error(("could not read the focused field's %s: %s"):format(name, problem), 0)
  end
  return value
end

---@param text string
local function utf16Length(text)
  return assert(utf8.len(text)) + select(2, text:gsub("[\240-\244]", ""))
end

local function byteIndex(value, location)
  local remaining, start = location, 1
  for position in value:gmatch("()[\240-\244]") do
    local ahead = assert(utf8.len(value, start, position - 1))
    if ahead >= remaining then
      break
    end
    remaining, start = remaining - ahead - 2, position + 4
  end
  return remaining >= 0 and utf8.offset(value, remaining + 1, start)
end

local function previewable()
  local element = focused()
  if
    not element
    or read(element, "AXSubrole") == "AXSecureTextField"
    or read(element, "AXEnabled") == false
  then
    return nil
  end
  local role = read(element, "AXRole")
  if not textRoles[role] and role ~= "AXWebArea" and read(element, "AXEditable") ~= true then
    return nil
  end
  local range = read(element, "AXSelectedTextRange")
  local location = type(range) == "table" and range.length == 0 and range.location
  if not location then
    return nil
  end
  local replace = false
  for _, name in ipairs(element:parameterizedAttributeNames() or {}) do
    if name == "AXReplaceRangeWithText" then
      replace = read(element, "AXValue", true) == true
      break
    end
  end
  if
    not replace
    and (
      gecko[app]
      or not textRoles[role]
      or not read(element, "AXSelectedText", true)
      or not read(element, "AXSelectedTextRange", true)
    )
  then
    return nil
  end
  local value = read(element, "AXValue")
  if type(value) ~= "string" then
    return nil
  end

  local split = byteIndex(value, location)
  if not split then
    return nil
  end

  local left = value:sub(utf8.offset(value, -2, split) or 1, split - 1)
  local right = value:sub(split, (utf8.offset(value, 3, split) or #value + 1) - 1)
  return {
    element = element,
    value = value,
    current = value,
    caret = location,
    replace = replace,
    format = spaced("%s", left .. right, { location = utf16Length(left) }),
    before = value:sub(1, split - 1),
    after = value:sub(split),
    shown = "",
  }
end

---@param text string
---@return boolean shown
local function show(text, active)
  assert(preview)
  local element, shown = preview.element, preview.shown
  if preview.broken or (active or focused(true)) ~= element then
    return false
  end
  local caret = preview.caret
  local range = read(element, "AXSelectedTextRange")
  local intact = type(range) == "table" and range.location == caret and range.length == 0
  local value = intact and read(element, "AXValue")
  if value ~= preview.current then
    value = learning.normalize(preview, value)
  end
  if value ~= preview.current then
    preview.broken = true
    return false
  end
  text = text ~= "" and preview.format:format(text) or ""
  if text == shown then
    return true
  end

  local same = text:sub(1, #shown) == shown and #shown or 0
  while same < #shown and shown:byte(same + 1) == text:byte(same + 1) do
    same = same + 1
  end
  local first = assert(utf8.offset(shown, 0, same + 1))
  local added = text:sub(first)
  local length = utf16Length(shown:sub(first))
  caret = caret - length
  local selection = { location = caret, length = length }
  local expected = text == "" and preview.value or preview.before .. text .. preview.after
  if preview.replace then
    local changed, problem = element:parameterizedAttributeValue("AXReplaceRangeWithText", {
      AXReplacementRange = selection,
      AXReplacementText = added,
    })
    if not changed then
      preview.broken = true
      if problem then
        error(problem, 0)
      end
      return false
    end
    preview.written = text ~= ""
  else
    if length > 0 then
      assert(element:setAttributeValue("AXSelectedTextRange", selection))
      local actual = read(element, "AXSelectedTextRange")
      if not actual or actual.location ~= caret or actual.length ~= length then
        preview.broken = true
        return false
      end
    end
    assert(element:setAttributeValue("AXSelectedText", added))
    preview.written = true
    local after = read(element, "AXValue")
    preview.written = after ~= preview.value
    preview.broken = after ~= expected
  end
  preview.shown = text
  preview.caret = caret + utf16Length(added)
  preview.current = expected
  return not preview.broken
end

local function updatePreview(text)
  if not preview or preview.broken or (not text and not preview.written) then
    return
  end
  local ok, problem = pcall(show, text or "")
  if not ok then
    preview.broken = true
    fail("preview: " .. tostring(problem))
  end
end

---@param text string
---@return string? nowhere Why nothing could take the text.
local function insert(text)
  if targetError then
    error("could not read the focused field at stop: " .. targetError, 0)
  end
  local element = focused(true)
  if not element then
    return "no text field is focused"
  elseif element ~= target then
    return "focus moved while transcribing"
  end
  local front = hs.application.frontmostApplication()
  local bundle = front and front:bundleID()
  local function delivered(field, previous)
    if field and bundle and bundle == app then
      local ok = pcall(learner.watch, learner, engine, front, field, previous)
      if not ok then
        learner:stop()
      end
    end
  end

  if preview and preview.written then
    local previous = preview.current
    if not show(text, element) then
      return "focus or the field changed while transcribing"
    end
    return delivered(preview, previous)
  end
  local role = read(element, "AXRole")
  local value = read(element, "AXValue")
  local range = read(element, "AXSelectedTextRange")
  local field
  -- Unspaced where the value is hidden, or is Ghostty's whole screen at {0, 0}.
  if type(value) == "string" and bundle ~= "com.mitchellh.ghostty" then
    text = spaced(text, value, range)
    if type(range) == "table" and range.location and range.length then
      local first = byteIndex(value, range.location)
      local last = range.length == 0 and first or byteIndex(value, range.location + range.length)
      if first and last then
        field = {
          element = element,
          value = value,
          before = value:sub(1, first - 1),
          after = value:sub(last),
          shown = text,
        }
      end
    end
  end
  -- Mail's compose body is an editable page: its value is settable, its selection is not.
  if role == "AXWebArea" and read(element, "AXValue", true) then
    paste(text)
    return delivered(field, value)
  end
  -- Chromium also takes (and drops) text writes on sliders, buttons, toolbars.
  if not textRoles[role] then
    return "no text field is focused"
  end
  -- Terminals and Messages take no writes; read-only views look alike and ignore ⌘V.
  if not read(element, "AXSelectedText", true) or gecko[bundle] then
    paste(text)
    return delivered(field, value)
  end
  if type(value) ~= "string" then
    error("no text field is focused", 0)
  end
  local selected = read(element, "AXSelectedText")
  local written, reason = element:setAttributeValue("AXSelectedText", text)
  if not written then
    error(reason or "could not insert into the focused field", 0)
  end
  -- Chromium and Electron accept the write and ignore it; identical text over itself is a no-op.
  if read(element, "AXValue") == value and selected ~= text then
    paste(text)
  end
  delivered(field, value)
end

---@param text? string
---@param saved? boolean
---@return boolean delivered
local function finish(text, saved)
  local ok, problem, copied = true, nil, nil
  if text and config.insert == "clipboard" then
    ok, problem = hs.pasteboard.setContents(text), "could not write clipboard"
  elseif text then
    ok, problem = pcall(insert, text)
    if ok and problem then
      ok = hs.pasteboard.setContents(text)
      copied, problem = ok and problem, problem .. "; could not write clipboard"
    end
  else
    updatePreview()
  end
  if not ok then
    fail(tostring(problem) .. (saved and " (the text is in history)" or ""))
  end
  if overlay then
    overlay:delete()
  end
  if animation then
    animation:stop()
  end
  if deadline then
    deadline:stop()
  end
  recorder.cleanup(recording)
  overlay, recording, animation, deadline, started = nil, nil, nil, nil, nil
  inflight, target, targetError, preview = nil, nil, nil, nil
  state = "idle"
  arm()
  dictation.cancel:disable()
  -- A raise would stop the backend's later replies.
  if copied then
    pcall(toast.show, ("Dictation: copied to the clipboard (%s)"):format(copied))
  end
  return ok and text ~= nil
end

---@param wav string
local function keep(wav)
  local problem = history.keep(wav, config.history)
  fail(
    problem and ("could not keep %s: %s"):format(wav, problem)
      or "the recording is kept in " .. config.history.directory
  )
end

-- Kills ffmpeg and keeps its wav if it caught audio; finish() then deletes nothing.
local function salvage()
  recorder.cleanup(recording, true)
  if hs.fs.attributes(recording.wav) then
    keep(recording.wav)
  end
  recording = nil
end

---@param id integer
---@param text? string
---@return boolean saved
local function settle(id, text)
  local wav = wavs[id]
  wavs[id] = nil
  arm()
  if text == "" then
    os.remove(wav)
    return false
  elseif text then
    local problem = history.save(text, config.history)
    if not problem then
      os.remove(wav)
      return true
    end
    fail(problem)
  end
  keep(wav)
  return false
end

local handlers = {
  onReady = arm,
  onEdit = function(event)
    learner:accept(event)
  end,
  onPartial = function(result)
    if state == "recording" and started == result.id then
      updatePreview(result.text)
    end
  end,
  onFinal = function(result)
    local text = result.text ~= "" and result.text or nil
    local saved = settle(result.id, result.text)
    if inflight == result.id then
      if not text then
        fail("no speech recognized")
      end
      finish(text, saved)
    end
    -- After delivery: pruning past the cap lists the folder.
    local unpruned = saved and history.prune(config.history)
    if unpruned then
      fail(unpruned)
    end
  end,
  onError = function(message, id, heard)
    -- No id: the backend died with every take.
    local saved = false
    for take in pairs(wavs) do
      if take == id or not id then
        saved = settle(take, heard)
      end
    end
    -- The cleanup failed: what the speech model heard, as heard.
    local raw = id and inflight == id and heard ~= "" and heard or nil
    if not raw then
      fail("backend: " .. message .. (saved and " (what was heard is in history)" or ""))
    end
    -- No id: the backend died, and a take still recording can no longer stream to it.
    if not id or inflight == id then
      if recording then
        salvage()
      end
      if finish(raw, saved) then
        local notice = ("Dictation: used what was heard (backend: %s)"):format(message)
        pcall(print, notice)
        pcall(toast.show, notice)
      elseif raw then
        fail("backend: " .. message)
      end
    end
    local unpruned = saved and history.prune(config.history)
    if unpruned then
      fail(unpruned)
    end
  end,
}
local problem
engine, problem = Engine.new(config, handlers)
if not engine then
  return disabled(tostring(problem))
end

local function toggle()
  if state == "idle" then
    if engine and engine.stopped then
      fail("backend stopped (see the console); reload Hammerspoon")
      return
    elseif hs.microphoneState(false) == false then
      hs.microphoneState(true)
      fail("allow Microphone access in System Settings")
      return
    elseif config.insert ~= "clipboard" and not hs.accessibilityState(true) then
      fail("allow Accessibility access in System Settings")
      return
    end
    learner:stop()
    if not engine then
      engine, problem = Engine.new(config, handlers)
      if not engine then
        fail(tostring(problem))
        return
      end
    end
    -- New each take: a reused one can drop off the spaces it joined.
    local pill = Overlay.new(glass, tint)
    overlay, state = pill, "recording"
    -- None while the backend loads: it gets the take whole at the stop.
    local socket = engine.ready and engine.socket or nil
    local capture, failure = recorder.start(Overlay.bands, socket, function(message)
      fail("recorder: " .. message)
      salvage()
      finish()
    end)
    if not capture then
      fail(tostring(failure))
      return finish()
    end
    recording = capture
    local front = hs.application.frontmostApplication()
    app = front and front:bundleID()
    if socket then
      if config.insert ~= "clipboard" then
        local ok, field = pcall(previewable)
        if ok then
          preview = field
        else
          fail("preview: " .. tostring(field))
        end
      end
      started, failure = engine:start(capture.pid, app, preview and true or nil)
      if not started then
        fail(tostring(failure))
        return finish()
      end
    end
    animation = hs.timer.doEvery(1 / 30, function()
      -- An error would stop the timer silently.
      local ok, trace = xpcall(function()
        pill:update(state == "recording" and recorder.analyze(capture))
      end, debug.traceback)
      if not ok then
        fail("overlay: " .. tostring(trace))
        finish()
      end
    end)
    if not dictation.cancel:enable() then
      fail("could not bind Escape to cancel")
    end
  elseif state == "recording" then
    state = "thinking"
    local pill, id = overlay, started
    local learned
    recorder.stop(recording, function(wav, peak, duration)
      assert(deadline):stop()
      deadline = nil
      -- Too short is an accidental tap; too quiet is a mic problem worth showing.
      if duration < config.minDuration then
        pcall(
          print,
          ("Dictation: discarded (%.2fs < minDuration %.2fs)"):format(duration, config.minDuration)
        )
        return finish()
      elseif peak < config.minLevel then
        -- Named: a Bluetooth headset delivers silence while it switches modes.
        local input = hs.audiodevice.defaultInputDevice()
        fail(
          ("no speech from %s (peak %.2f < minLevel %.2f)"):format(
            input and input:name() or "the default input",
            peak,
            config.minLevel
          )
        )
        return finish()
      end
      local sent, refused = engine:transcribe(id, wav, app, learned)
      if not sent then
        fail(tostring(refused))
        salvage()
        return finish()
      end
      wavs[sent], inflight, recording = wav, sent, nil
      pill.thinking = true
    end)
    -- After SIGINT, so a slow app cannot extend the take.
    target, targetError = focused()
    if target and config.insert ~= "clipboard" and learner.words[app] then
      local front = hs.application.frontmostApplication()
      if front and front:bundleID() == app then
        learned = learner.words[app]
      end
    end
    -- An unplugged mic makes ffmpeg ignore SIGINT; counted from here, as focused() can block.
    deadline = hs.timer.doAfter(2, function()
      fail("the recording did not finish in 2 s")
      salvage()
      finish()
    end)
  end
end

-- A key hs.hotkey doesn't know raises; the backend must not stay running without a hotkey.
local bound, hotkey = pcall(hs.hotkey.bind, config.hotkey.mods, config.hotkey.key, toggle)
dictation.hotkey = bound and hotkey or nil
if not dictation.hotkey then
  fail(bound and "could not register the hotkey; another app or macOS uses it" or tostring(hotkey))
  engine:stop()
end
dictation.cancel = hs.hotkey.new({}, "escape", finish)

local shutdown = hs.shutdownCallback
hs.shutdownCallback = function()
  learner:stop()
  updatePreview()
  if restore then
    restore.timer:fire()
  end
  if recording then
    salvage()
  end
  if engine then
    engine:stop()
  end
  for id in pairs(wavs) do
    settle(id)
  end
  if shutdown then
    shutdown()
  end
end

return dictation
