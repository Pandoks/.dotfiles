local logger = require("lib.logger")
local toast = require("lib.toast")

local learning = {}
learning.__index = learning

local terminals = {
  ["com.apple.Terminal"] = true,
  ["com.googlecode.iterm2"] = true,
  ["com.mitchellh.ghostty"] = true,
  ["dev.warp.Warp-Stable"] = true,
  ["net.kovidgoyal.kitty"] = true,
  ["org.alacritty"] = true,
  ["com.github.wez.wezterm"] = true,
}

local function valid(words)
  if type(words) ~= "table" then
    return false
  end
  for bundle, entries in pairs(words) do
    if type(bundle) ~= "string" or type(entries) ~= "table" then
      return false
    end
    for key, value in pairs(entries) do
      if
        type(key) ~= "string"
        or key == ""
        or type(value) ~= "string"
        or not value:match("^%S+$")
      then
        return false
      end
    end
  end
  return true
end

function learning.new(directory)
  local path = directory:gsub("^~", os.getenv("HOME")) .. "/learned.json"
  local self = setmetatable({ path = path, words = {}, revisions = {} }, learning)
  if hs.fs.attributes(path) then
    local words = hs.json.read(path)
    if valid(words) then
      self.words = words
    else
      self.path = nil
      logger.error("Dictation: ignoring invalid learned spellings in " .. path)
    end
  end
  return self
end

function learning:save(bundle, key, value)
  local words = self.words[bundle] or {}
  local previous = words[key]
  words[key] = value
  self.words[bundle] = next(words) and words or nil
  local temp = self.path .. ".tmp"
  if hs.json.write(self.words, temp, false, true) and os.rename(temp, self.path) then
    return true
  end
  words[key] = previous
  self.words[bundle] = next(words) and words or nil
  os.remove(temp)
  logger.error("Dictation: could not save learned spellings in " .. self.path)
end

function learning:stop()
  local watch = self.active
  if not watch then
    return
  end
  self.active = nil
  watch.observer:stop()
  watch.observer:callback(nil)
  watch.timeout:stop()
  if watch.debounce then
    watch.debounce:stop()
  end
end

function learning:accept(event)
  local watch, pair = self.active, event.correction
  if not watch or watch.pending ~= event.id or not pair or watch.current() ~= watch.value then
    return
  end
  watch.pending = nil
  local bundle, key = watch.bundle, nil
  local words = self.words[bundle] or {}
  for source, spelling in pairs(words) do
    if spelling == pair.wrong then
      if key then
        return
      end
      key = source
    end
  end
  key = key or pair.key
  local previous = words[key]
  if previous == pair.right or not self:save(bundle, key, pair.right) then
    return
  end
  local revision = bundle .. "\0" .. key
  self.revisions[revision] = pair
  local function undo()
    if self.revisions[revision] == pair and self:save(bundle, key, previous) then
      self.revisions[revision] = nil
      return true
    end
  end
  watch.undo = undo
  watch.left = watch.value:sub(1, watch.start + pair.offset)
  watch.right = watch.value:sub(#watch.left + #pair.right + 1)
  watch.toast =
    toast.show(("Dictation: learned %s → %s (click to undo)"):format(pair.wrong, pair.right), {
      seconds = 6,
      onClick = function()
        if undo() and self.active and self.active.undo == undo then
          self:stop()
        end
      end,
    })
end

local function between(value, prefix, suffix)
  if
    type(value) == "string"
    and #value > #prefix + #suffix
    and value:sub(1, #prefix) == prefix
    and value:sub(#value - #suffix + 1) == suffix
  then
    return value:sub(#prefix + 1, #value - #suffix)
  end
end

function learning.normalize(field, value)
  if not field.replace or type(value) ~= "string" then
    return value
  end
  -- Empty web editors can lose their placeholder newline and normalize spaces inside the edit.
  if field.value == "\n" and field.before == "" and value:sub(-1) ~= "\n" then
    value = value .. "\n"
  end
  local inserted = between(value, field.before, field.after)
  if inserted and inserted:find("\u{a0}") then
    return field.before .. inserted:gsub("\u{a0}", " ") .. field.after
  end
  return value
end

function learning:watch(engine, application, field, previous)
  local bundle, pid = application:bundleID(), application:pid()
  local element, prefix, suffix, original = field.element, field.before, field.after, field.shown
  if
    not self.path
    or not pid
    or terminals[bundle]
    or element:attributeValue("AXSubrole") == "AXSecureTextField"
    or hs.eventtap.isSecureInputEnabled()
  then
    return
  end
  if
    (
      #prefix > 0
      and not original:find("^ ")
      and not prefix:find("[%s(%[]$")
      and not prefix:find("\u{a0}$")
    )
    or (
      #suffix > 0
      and not original:find(" $")
      and not suffix:find("^[%s,!?;%)%]]")
      and not suffix:find("^\u{a0}")
      and not suffix:find("^%.%s")
      and suffix ~= "."
    )
  then
    return
  end
  local expected = prefix .. original .. suffix
  if expected == field.value then
    return
  end
  local observer = hs.axuielement.observer.new(pid) --[[@as hs.axuielement.observer]]
  local system = hs.axuielement.systemWideElement() --[[@as hs.axuielement]]
  local app = hs.axuielement.applicationElement(application)
  observer:addWatcher(element, "AXValueChanged")
  observer:addWatcher(app, "AXFocusedUIElementChanged")
  observer:addWatcher(app, "AXApplicationDeactivated")
  local watch = { bundle = bundle, observer = observer, start = #prefix }
  self.active = watch

  local function stop()
    if self.active == watch then
      self:stop()
    end
  end

  function watch.current()
    local front = hs.application.frontmostApplication()
    if
      front
      and front:pid() == pid
      and system:attributeValue("AXFocusedUIElement") == element
      and not hs.eventtap.isSecureInputEnabled()
      and element:attributeValue("AXSubrole") ~= "AXSecureTextField"
    then
      return learning.normalize(field, element:attributeValue("AXValue"))
    end
  end

  local function changed(_, _, notification)
    if self.active ~= watch then
      return
    end
    if notification and notification ~= "AXValueChanged" then
      return stop()
    end
    local value = watch.current()
    if not watch.value then
      if value == expected then
        watch.value = expected
        watch.timeout:stop()
        watch.timeout = hs.timer.doAfter(20, stop)
      elseif value ~= previous and value ~= prefix .. suffix then
        stop()
      end
      return
    end

    if value == watch.value then
      return
    end
    local edited = between(value, prefix, suffix)
    local deleted = watch.undo and value == watch.left .. watch.right and value:find("%S")
    if not deleted and (not edited or value == field.value or not edited:find("%S")) then
      return stop()
    end
    if watch.debounce then
      watch.debounce:stop()
    end
    watch.pending, watch.value = nil, value

    if watch.undo then
      local word = between(value, watch.left, watch.right)
      if not deleted and value ~= expected and (not word or word:find("[%s,!?;.]")) then
        return stop()
      end
      if not watch.undo() then
        return stop()
      end
      watch.undo = nil
      toast.close(watch.toast, 0)
    end
    if deleted or value == expected then
      return
    end

    local index = 1
    while original:byte(index) == edited:byte(index) do
      index = index + 1
    end
    local tail = edited:match("%s.*$", index) or ""
    if
      #edited - #tail - index + 1 > 128
      or #original - #tail < index - 1
      or original:sub(#original - #tail + 1) ~= tail
    then
      return stop()
    end
    watch.debounce = hs.timer.doAfter(1, function()
      if self.active == watch and watch.value == value and watch.current() == value then
        watch.pending = engine:edit(bundle, original, edited)
      end
    end)
  end

  watch.timeout = hs.timer.doAfter(1.5, stop)
  observer:callback(changed)
  observer:start()
  changed()
end

return learning
