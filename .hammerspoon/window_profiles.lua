local dock = require("lib.dock")
local filter = require("lib.window_filter")
local logger = require("lib.logger")
local windowManager = require("lib.window_manager")

---@class KnownWindow
---@field pid integer
---@field id integer
---@field title string
---@field minimized boolean
---@field recent integer
---@field observed boolean
---@field identity? string

---@type table<string, { windows: WindowFilter, deadline: hs.timer }>
local launching = {}
---@type table<integer, KnownWindow>
local known = {}
---@type table<string, table<string, fun(title: string): boolean>>
local tracked = {}
local recent = 0
local serial = 0

---@alias WindowMatcher string|(fun(title: string): boolean)

---@class WindowProfile
---@field bundleId string
---@field identity? string sticky identity locked to a window once matched
---@field match? WindowMatcher omit = any window
---@field args? string[]|fun(): string[]? launch args; nil cancels the launch
---@field space? integer Mission Control index a launched window is moved to

---@param match? WindowMatcher
local function matcherFor(match)
  if type(match) == "function" then
    return match
  end
  return function(windowTitle)
    return match == nil or windowTitle == match
  end
end

---@param pid integer
---@param id integer
---@param title string
---@param minimized boolean
---@param observed? boolean
---@return KnownWindow
local function cache(pid, id, title, minimized, observed)
  local entry = known[id]
  if entry and entry.pid == pid then
    if title ~= "" then
      entry.title = title
    end
    entry.minimized = minimized
    if observed then
      entry.observed = true
    end
    return entry
  end
  entry = {
    pid = pid,
    id = id,
    title = title,
    minimized = minimized,
    recent = 0,
    observed = observed == true,
  }
  known[id] = entry
  return entry
end

---@param id integer
---@param title string
---@param bundleId? string
---@return string?
local function matchedIdentity(id, title, bundleId)
  if title == "" or not next(tracked) then
    return nil
  end
  if bundleId == nil then
    local app = filter.applicationOf(id)
    bundleId = app and app:bundleID()
  end
  local profiles = bundleId and tracked[bundleId]
  if not profiles then
    return nil
  end
  for identity, matcher in pairs(profiles) do
    if matcher(title) then
      return identity
    end
  end
  return nil
end

---@param id integer
---@param entry KnownWindow
---@param bundleId? string
local function identify(id, entry, bundleId)
  if entry.identity ~= nil then
    return
  end
  entry.identity = matchedIdentity(id, entry.title, bundleId)
end

---@param profile WindowProfile
---@param matcher fun(title: string): boolean
---@param entry KnownWindow
---@param requireObserved boolean
local function matchesProfile(profile, matcher, entry, requireObserved)
  if profile.identity and entry.identity ~= nil then
    return entry.identity == profile.identity
  end
  if requireObserved and profile.match ~= nil and not entry.observed then
    return false
  end
  if not matcher(entry.title) then
    return false
  end
  if profile.identity then
    entry.identity = profile.identity
  end
  return true
end

---@param profile WindowProfile
local function track(profile)
  local identity = assert(profile.identity, "window_profiles.track requires profile.identity")
  local matcher = matcherFor(profile.match)

  local profiles = tracked[profile.bundleId]
  if not profiles then
    profiles = {}
    tracked[profile.bundleId] = profiles
  end
  profiles[identity] = matcher

  for _, app in ipairs(hs.application.applicationsForBundleID(profile.bundleId)) do
    for id, state in pairs(filter.statesOf(app:pid())) do
      if state.standard then
        local entry = cache(state.pid, id, state.title, state.minimized, true)
        if not entry.identity and entry.title ~= "" and matcher(entry.title) then
          entry.identity = identity
        end
      end
    end
  end
end

local tracker = filter.new()
tracker:subscribe({
  filter.windowCreated,
  filter.windowTitleChanged,
  filter.windowMinimized,
  filter.windowUnminimized,
  filter.windowFocused,
}, function(_, _, event, id, state)
  local entry = known[id]
  if event == filter.windowCreated then
    if not state.standard then
      known[id] = nil
      return
    end
    if entry and entry.pid == state.pid and not entry.observed then
      local matched = entry.identity ~= nil and matchedIdentity(id, state.title) or nil
      if matched ~= nil and matched ~= entry.identity then
        known[id] = nil
      end
    else
      known[id] = nil
    end
    entry = cache(state.pid, id, state.title, state.minimized, true)
  elseif entry and entry.pid == state.pid then
    entry.observed = true
    if event == filter.windowTitleChanged then
      if state.title ~= "" then
        entry.title = state.title
      end
    else
      entry.minimized = state.minimized
      if event == filter.windowFocused and entry.title == "" and state.title ~= "" then
        entry.title = state.title
      end
    end
  elseif not state.standard then
    known[id] = nil
    return
  else
    entry = cache(state.pid, id, state.title, state.minimized, true)
  end
  if
    event == filter.windowCreated
    or event == filter.windowTitleChanged
    or event == filter.windowFocused
  then
    identify(id, entry)
  end
  if event == filter.windowFocused then
    recent = recent + 1
    entry.recent = recent
  end
end)
tracker:subscribe({ filter.windowDestroyed }, function(_, _, _, id)
  known[id] = nil
end)

---@param bundleId string
---@param pid integer
---@param id integer
---@param minimized? boolean
---@param token? integer
---@param space? integer
local function focus(bundleId, pid, id, minimized, token, space)
  local live = token and function()
    return token == serial
  end or nil
  windowManager.focus(pid, id, function(focused, reason)
    if focused then
      local entry = known[id]
      if entry and entry.pid == pid then
        entry.minimized = false
      end
      print("Focused window", bundleId, id)
    elseif reason ~= "superseded" and reason ~= "stopped" and reason ~= "cancelled" then
      local entry = known[id]
      if
        entry
        and entry.pid == pid
        and (reason == "process unavailable" or reason == "window unavailable")
      then
        known[id] = nil
      end
      logger.error(string.format("Could not focus %s: %s", bundleId, reason))
    end
  end, minimized, live, space)
end

---@param profile WindowProfile
---@param matcher fun(title: string): boolean
local function launch(profile, matcher)
  local args = profile.args
  if type(args) == "function" then
    args = args()
    if not args then
      return
    end
  end
  local launchKey = table.concat({ profile.bundleId, table.unpack(args or {}) }, " ")
  if launching[launchKey] then
    print("Already launching", launchKey)
    return
  end
  -- `open` returns before the window exists, so the key waits for the window
  local windows = filter.new(function(_, app, state)
    return state.standard and app:bundleID() == profile.bundleId and matcher(state.title)
  end)
  local function settle()
    local pending = launching[launchKey]
    if pending then
      launching[launchKey] = nil
      pending.windows:delete()
      pending.deadline:stop()
    end
    return pending
  end
  windows:subscribe(
    { filter.windowCreated, filter.windowTitleChanged },
    function(_, _, event, id, state)
      local existing = known[id]
      local otherProfile = profile.identity
        and existing
        and existing.pid == state.pid
        and existing.identity
        and existing.identity ~= profile.identity
      if otherProfile and event ~= filter.windowCreated then
        return
      end
      if not settle() then
        return
      end
      if profile.identity then
        if otherProfile then
          known[id] = nil
        end
        local entry = cache(state.pid, id, state.title, state.minimized)
        if not entry.identity then
          entry.identity = profile.identity
        end
      end
      if not profile.space then
        focus(profile.bundleId, state.pid, id)
        return
      end
      local layout, err = windowManager.native.displaySpaces()
      local home = layout and layout.spaces[profile.space]
      if not home then
        logger.error(
          string.format(
            "Could not place %s: %s",
            profile.bundleId,
            err or ("Space " .. profile.space .. " does not exist")
          )
        )
        return
      end
      dock.move(id, home.id, function(moved, failure)
        if not moved then
          logger.error(
            string.format(
              "Could not move %s to Space %d: %s",
              profile.bundleId,
              profile.space,
              failure
            )
          )
          return
        end
        focus(profile.bundleId, state.pid, id, nil, nil, home.id)
      end)
    end
  )
  launching[launchKey] = {
    windows = windows,
    deadline = hs.timer.doAfter(10, function()
      settle()
      logger.error("No window appeared after launching " .. launchKey)
    end),
  }

  local arguments = { "-b", profile.bundleId }
  if profile.match ~= nil then
    table.insert(arguments, 1, "-n")
  end
  if args then
    table.insert(arguments, "--args")
    for _, argument in ipairs(args) do
      table.insert(arguments, argument)
    end
  end
  hs.task
    .new("/usr/bin/open", function(exitCode, _, stdErr)
      if exitCode ~= 0 then
        settle()
        logger.error(
          string.format("Could not launch %s (exit %d): %s", profile.bundleId, exitCode, stdErr)
        )
      end
    end, arguments)
    :start()
  print("Launching", launchKey)
end

---@param profile WindowProfile
local function openOrFocusWindow(profile)
  serial = serial + 1
  local token = serial
  local matcher = matcherFor(profile.match)

  local apps = hs.application.applicationsForBundleID(profile.bundleId)
  if #apps == 0 then
    launch(profile, matcher)
    return
  end

  local currentSpace = hs.spaces.focusedSpace()
  ---@type table<integer, boolean>, integer[]
  local owners, pids = {}, {}
  for _, app in ipairs(apps) do
    local pid = app:pid()
    if not owners[pid] then
      owners[pid] = true
      pids[#pids + 1] = pid
    end
  end

  -- Cached windows first: zero AX IPC for tracker-observed entries (or untitled profiles)
  ---@type KnownWindow?, integer?, integer?
  local cached, bestCached, bestSpace
  for id, entry in pairs(known) do
    if owners[entry.pid] and matchesProfile(profile, matcher, entry, true) then
      local space = windowManager.spaceOf(id)
      if not space then
        known[id] = nil
      else
        local rank = entry.minimized and 3 or space == currentSpace and 1 or 2
        if
          not cached
          or not bestCached
          or rank < bestCached
          or (
            rank == bestCached
            and (entry.recent > cached.recent or (entry.recent == cached.recent and id < cached.id))
          )
        then
          cached, bestCached, bestSpace = entry, rank, space
        end
      end
    end
  end
  if cached then
    recent = recent + 1
    cached.recent = recent
    focus(profile.bundleId, cached.pid, cached.id, cached.minimized, token, bestSpace)
    return
  end

  ---@param app hs.application
  ---@param window? hs.window
  ---@return KnownWindow?
  local function shown(app, window)
    if not window then
      return
    end
    local id = window:id()
    if not id or not window:isStandard() then
      return
    end
    local title = window:title() or ""
    local minimized = window:isMinimized() == true
    local entry = cache(app:pid(), id, title, minimized)
    identify(entry.id, entry, profile.bundleId)
    if
      not minimized
      and matchesProfile(profile, matcher, entry, false)
      and (hs.spaces.windowSpaces(id) or {})[1] == currentSpace
    then
      return entry
    end
  end

  -- This Space front to back, main windows first: much faster than a window server scan
  for _, app in ipairs(apps) do
    local entry = shown(app, app:mainWindow())
    if entry then
      recent = recent + 1
      entry.recent = recent
      focus(profile.bundleId, entry.pid, entry.id, false, token, currentSpace)
      return
    end
  end
  for _, app in ipairs(apps) do
    for _, window in ipairs(app:allWindows()) do
      local entry = shown(app, window)
      if entry then
        recent = recent + 1
        entry.recent = recent
        focus(profile.bundleId, entry.pid, entry.id, false, token, currentSpace)
        return
      end
    end
  end

  -- Every Space: targeted PID scan, preferring this Space, then others, then minimized
  local list = windowManager.windows --[[@as fun(done: fun(ok: boolean, err?: string, rows: table[]), pids?: integer[])]]
  ---@param ok boolean
  ---@param err? string
  ---@param rows table[]
  local function scanned(ok, err, rows)
    if token ~= serial then
      return
    end
    if not ok then
      logger.error("Could not list windows: " .. tostring(err))
      return
    end
    ---@type KnownWindow?, integer?, integer?
    local target, best, bestSpace
    for _, row in ipairs(rows) do
      if owners[row.pid] and row.root and row.subrole == "AXStandardWindow" then
        local entry = cache(row.pid, row.id, row.title or "", row.minimized == true)
        identify(entry.id, entry, profile.bundleId)
        if matchesProfile(profile, matcher, entry, false) then
          local space = windowManager.spaceOf(row.id)
          local rank = entry.minimized and 3 or space == currentSpace and 1 or 2
          if not target or not best or rank < best then
            target, best, bestSpace = entry, rank, space
          end
        end
      end
    end
    if not target then
      launch(profile, matcher)
      return
    end
    recent = recent + 1
    target.recent = recent
    focus(profile.bundleId, target.pid, target.id, target.minimized, token, bestSpace)
  end
  list(scanned, pids)
end

---@overload fun(profile: WindowProfile)
local windowProfiles = setmetatable({ track = track }, {
  __call = function(_, profile)
    openOrFocusWindow(profile)
  end,
})

return windowProfiles
