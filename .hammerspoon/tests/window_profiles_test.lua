-- Run with Lua 5.4: lua window_profiles_test.lua /path/to/lib
local root = assert(arg[1], "pass a lib directory")
local tasks, errors, calls, reportRaises = {}, {}, {}, false
local apps, rows, failure, filters, timers = {}, {}, nil, {}, {}
local filterStates, filterApps = {}, {}
local scans, scanArgs, pendingScans, focusLive, focusSpaces, deferScans = {}, {}, {}, {}, {}, false
local mainWindowCalls, allWindowsCalls = 0, 0
local moves = {}
local environment = setmetatable({
  hs = {
    application = {
      applicationsForBundleID = function()
        return apps
      end,
    },
    spaces = {
      focusedSpace = function()
        return 1
      end,
      windowSpaces = function()
        return { 1 }
      end,
    },
    timer = {
      doAfter = function(_, fn)
        local timer = { fn = fn }
        function timer:stop()
          self.stopped = true
        end
        timers[#timers + 1] = timer
        return timer
      end,
    },
    task = {
      new = function(_, callback, arguments)
        local task = { callback = callback, arguments = arguments }
        function task:start()
          self.started = true
          return self
        end
        tasks[#tasks + 1] = task
        return task
      end,
    },
    json = {
      decode = function()
        return {
          profile = {
            info_cache = { Default = { name = "Personal" }, ["Profile 1"] = { name = "Work" } },
          },
        }
      end,
    },
  },
  io = {
    open = function()
      return {
        read = function() end,
        close = function() end,
      }
    end,
  },
  os = {
    getenv = function()
      return "/Users/test"
    end,
  },
  print = function() end,
}, { __index = _G })
local modules = {
  ["lib.logger"] = {
    -- Its print raises while a dead CLI is registered.
    error = function(message)
      errors[#errors + 1] = message
      if reportRaises then
        error("ipc port is no longer valid")
      end
    end,
  },
  ["lib.dock"] = {
    move = function(id, space, done)
      calls[#calls + 1] = "move " .. id .. " " .. space
      moves[#moves + 1] = done
    end,
  },
  ["lib.window_filter"] = {
    windowCreated = "windowCreated",
    windowDestroyed = "windowDestroyed",
    windowTitleChanged = "windowTitleChanged",
    windowMinimized = "windowMinimized",
    windowUnminimized = "windowUnminimized",
    windowFocused = "windowFocused",
    statesOf = function(pid)
      return filterStates[pid] or {}
    end,
    applicationOf = function(id, pid)
      return filterStates[pid] and filterStates[pid][id] and filterApps[pid] or nil
    end,
    new = function(predicate)
      local filter = { predicate = predicate, callbacks = {} }
      function filter:subscribe(events, callback)
        for _, event in ipairs(events) do
          self.callbacks[event] = callback
        end
      end
      function filter:delete()
        self.deleted = true
      end
      filters[#filters + 1] = filter
      return filter
    end,
  },
  ["lib.window_manager"] = {
    windows = function(done, ...)
      local pids = ...
      scans[#scans + 1] = pids
      scanArgs[#scanArgs + 1] = select("#", ...) + 1
      if deferScans then
        pendingScans[#pendingScans + 1] = done
        return
      end
      done(true, nil, rows)
    end,
    spaceOf = function(id)
      for _, row in ipairs(rows) do
        if row.id == id then
          return row.space
        end
      end
    end,
    focus = function(pid, id, done, minimized, live, space)
      calls[#calls + 1] = "focus " .. pid .. " " .. id .. (minimized and " minimized" or "")
      focusLive[#focusLive + 1] = live
      focusSpaces[#focusSpaces + 1] = space
      done(not failure, failure)
    end,
  },
}
function environment.require(name)
  if not modules[name] then
    assert(name == "lib.window_adapters.chromium", name)
    modules[name] = assert(loadfile(root .. "/window_adapters/chromium.lua", "t", environment))()
  end
  return modules[name]
end
local windowProfiles, openOrFocusWindow
local chromium = environment.require("lib.window_adapters.chromium")
local work = chromium.window({ bundleID = "net.imput.helium", profile = "Work" })
local personal = chromium.window({ bundleID = "net.imput.helium", profile = "Personal" })
local localTerminal = { bundleId = "com.mitchellh.ghostty", match = "local" }
local remoteTerminal = { bundleId = "com.mitchellh.ghostty", match = "remote" }

local passed = 0
local function reset(trackDefaults)
  tasks, errors, calls, apps, rows, failure, filters, timers = {}, {}, {}, {}, {}, nil, {}, {}
  filterStates, filterApps = {}, {}
  scans, scanArgs, pendingScans, focusLive, focusSpaces, deferScans = {}, {}, {}, {}, {}, false
  mainWindowCalls, allWindowsCalls = 0, 0
  moves = {}
  modules["lib.window_manager"].native = nil
  windowProfiles = assert(loadfile(root .. "/../window_profiles.lua", "t", environment))()
  openOrFocusWindow = windowProfiles.open
  if trackDefaults ~= false then
    windowProfiles.track(personal)
    windowProfiles.track(work)
  end
end
---@param main? table
---@param windows? table[] this Space, front to back
---@param pid? integer
local function helium(main, windows, pid)
  pid = pid or 7
  return {
    {
      pid = function()
        return pid
      end,
      mainWindow = function()
        mainWindowCalls = mainWindowCalls + 1
        return main
      end,
      allWindows = function()
        allWindowsCalls = allWindowsCalls + 1
        return windows or {}
      end,
    },
  }
end
local function window(id, title)
  return {
    id = function()
      return id
    end,
    title = function()
      return title
    end,
    isStandard = function()
      return true
    end,
    isMinimized = function()
      return false
    end,
  }
end
local forbiddenWindow = setmetatable({}, {
  __index = function(_, method)
    error("synchronous Accessibility read: " .. tostring(method))
  end,
})
---@param event? string
---@param pid? integer
---@param options? { standard?: boolean, minimized?: boolean, reverse?: boolean }
local function appear(bundleId, title, id, event, pid, options)
  event = event or "windowCreated"
  options = options or {}
  local app = {
    bundleID = function()
      return bundleId
    end,
  }
  local state = {
    id = id,
    pid = pid or 7,
    standard = options.standard ~= false,
    title = title,
    minimized = options.minimized or event == "windowMinimized",
  }
  filterApps[state.pid] = app
  filterStates[state.pid] = filterStates[state.pid] or {}
  filterStates[state.pid][id] = state
  local first, last, step = 1, #filters, 1
  if options.reverse then
    first, last, step = #filters, 1, -1
  end
  for index = first, last, step do
    local filter = filters[index]
    local callback = filter.callbacks[event]
    if
      not filter.deleted
      and callback
      and (not filter.predicate or filter.predicate(forbiddenWindow, app, state))
    then
      callback(forbiddenWindow, "App", event, id, state)
    end
  end
end
---@param id integer
local function destroy(id)
  for _, states in pairs(filterStates) do
    states[id] = nil
  end
  for _, filter in ipairs(filters) do
    local callback = filter.callbacks.windowDestroyed
    if not filter.deleted and callback then
      callback(nil, "App", "windowDestroyed", id)
    end
  end
end
local function row(id, title, fields)
  fields = fields or {}
  fields.id, fields.title = id, title
  fields.pid = fields.pid or 7
  fields.space = fields.space or 2
  fields.subrole = fields.subrole or "AXStandardWindow"
  fields.root = fields.root ~= false
  fields.minimized = fields.minimized or false
  return fields
end
local function test(name, body)
  for _, profile in ipairs({
    { bundleId = "com.example.app" },
    { bundleId = "com.example.windowed", match = "Main" },
  }) do
    reset()
    openOrFocusWindow(profile)
    local task = assert(tasks[1], "no launch task")
    assert(task.started, "launch not started")
    body(task, profile.bundleId, profile)
  end
  passed = passed + 1
  print("PASS " .. name)
end
test("failed launches report the bundle id, exit code, and reason", function(task, bundleId)
  task.callback(1, "", "Unable to find application\n")
  assert(#errors == 1, bundleId)
  assert(errors[1]:find(bundleId, 1, true) and errors[1]:find("exit 1", 1, true), errors[1])
  assert(errors[1]:find("Unable to find application", 1, true), errors[1])
end)
test("a failed launch can be retried even when reporting raises", function(task, bundleId, profile)
  reportRaises = true
  pcall(task.callback, 1, "", "")
  reportRaises = false
  openOrFocusWindow(profile)
  assert(tasks[2], bundleId).callback(0, "", "")
end)

local function check(name, body)
  reset()
  body()
  passed = passed + 1
  print("PASS " .. name)
end
check("launches focus their window once it appears, else report", function()
  local ghostty =
    { bundleId = "com.mitchellh.ghostty", match = "local", args = { "--title=local" } }
  local slack = { bundleId = "com.tinyspeck.slackmacgap" }
  openOrFocusWindow(work)
  tasks[1].callback(0, "", "")
  openOrFocusWindow(work)
  openOrFocusWindow(ghostty)
  openOrFocusWindow(slack)
  appear("net.imput.helium", "New Tab - Helium - Personal", 1)
  appear("com.example.other", "New Tab - Helium - Work", 2)
  openOrFocusWindow(work)
  openOrFocusWindow(slack)
  assert(#tasks == 3 and #calls == 0)
  assert(
    table.concat(tasks[1].arguments, " ")
      == "-n -b net.imput.helium --args --profile-directory=Profile 1"
  )
  assert(
    table.concat(tasks[2].arguments, " ") == "-n -b com.mitchellh.ghostty --args --title=local"
  )
  assert(table.concat(tasks[3].arguments, " ") == "-b com.tinyspeck.slackmacgap")
  appear("net.imput.helium", "New Tab - Helium - Work", 3)
  appear("com.tinyspeck.slackmacgap", "Slack", 4)
  appear("com.mitchellh.ghostty", "", 5)
  openOrFocusWindow(work)
  openOrFocusWindow(ghostty)
  assert(#tasks == 4 and #errors == 0)
  appear("com.mitchellh.ghostty", "local", 5, "windowTitleChanged")
  openOrFocusWindow(ghostty)
  assert(#tasks == 5 and #errors == 0)
  assert(table.concat(calls, ", ") == "focus 7 3, focus 7 4, focus 7 5", table.concat(calls, ", "))
  for _, timer in ipairs(timers) do
    if not timer.stopped then
      timer.fn()
    end
  end
  assert(#errors == 2 and errors[1]:find("No window appeared", 1, true))
  openOrFocusWindow(work)
  assert(#tasks == 6)
end)
check("this Space's windows are focused front to back before any scan", function()
  apps = helium(window(1, "Home - Helium - Personal"), {
    window(1, "Home - Helium - Personal"),
    window(2, "Plan - Helium - Work"),
    window(3, "Mail - Helium - Work"),
  })
  openOrFocusWindow(work)
  openOrFocusWindow(personal)
  assert(table.concat(calls, ", ") == "focus 7 2, focus 7 1", table.concat(calls, ", "))
end)
check("a profile's window on another Space or minimized is restored, never relaunched", function()
  apps = helium()
  rows = {
    row(1, "Docs - Work - Helium - Personal"),
    row(2, "Mail - Helium - Work", { minimized = true }),
    row(3, "Song - Helium - Work 🔊"),
    row(4, "Other app - Helium - Work", { pid = 9, space = 1 }),
    row(5, "Save - Helium - Work", { subrole = "AXDialog", space = 1 }),
  }
  openOrFocusWindow(work)
  table.remove(rows, 3)
  openOrFocusWindow(work)
  openOrFocusWindow(personal)
  assert(#tasks == 0 and #errors == 0)
  assert(
    table.concat(calls, ", ") == "focus 7 3, focus 7 2 minimized, focus 7 1",
    table.concat(calls, ", ")
  )
end)
check("a focus superseded by a newer Space jump stays quiet; other failures report", function()
  apps, rows = helium(), { row(1, "Plan - Helium - Work") }
  failure = "superseded"
  openOrFocusWindow(work)
  assert(#errors == 0)
  failure = "window unavailable"
  openOrFocusWindow(work)
  assert(#errors == 1 and errors[1]:find("window unavailable", 1, true))
end)
check("a missing browser profile reports and launches nothing", function()
  local missing = chromium.window({ bundleID = "net.imput.helium", profile = "Missing" })
  windowProfiles.track(missing)
  openOrFocusWindow(missing)
  assert(#tasks == 0 and #errors == 1 and errors[1]:find("missing profile Missing", 1, true))
end)
check("rapid switches drop stale window scans and cancel superseded focuses", function()
  apps, rows, deferScans = helium(), { row(1, "Plan - Helium - Work") }, true
  openOrFocusWindow(work)
  openOrFocusWindow(personal)
  assert(#pendingScans == 2 and #calls == 0)
  rows = { row(2, "Home - Helium - Personal") }
  pendingScans[1](true, nil, { row(1, "Plan - Helium - Work") })
  assert(#calls == 0, "stale scan must not steal focus")
  pendingScans[2](true, nil, rows)
  assert(#calls == 1 and calls[1] == "focus 7 2")
  assert(focusLive[1]() == true)
  openOrFocusWindow(work)
  assert(focusLive[1]() == false, "superseded focus live() must return false")
  deferScans, failure = false, "cancelled"
  rows = { row(1, "Plan - Helium - Work") }
  openOrFocusWindow(work)
  assert(#errors == 0)
  appear("net.imput.helium", "Plan - Helium - Work", 1, "windowFocused")
  failure = nil
  local before = #scans
  openOrFocusWindow(work)
  assert(#scans == before and calls[#calls] == "focus 7 1")
end)
check(
  "repeat switches hit the cache for observed windows and revalidate scan-only titles",
  function()
    apps = helium()
    rows = { row(1, "local"), row(2, "remote") }
    openOrFocusWindow(remoteTerminal)
    assert(
      #scans == 1 and mainWindowCalls == 1 and allWindowsCalls == 1 and calls[1] == "focus 7 2"
    )
    appear("com.mitchellh.ghostty", "remote", 2, "windowFocused")
    mainWindowCalls, allWindowsCalls = 0, 0
    -- Window 1 was only seen via scan (not observed by tracker), so a title change is caught.
    rows[1] = row(1, "remote")
    openOrFocusWindow(localTerminal)
    assert(
      #scans == 2 and #tasks == 1,
      "unobserved scan-only title is revalidated instead of trusted"
    )

    reset()
    apps = helium()
    rows = { row(10, "Draft - Helium - Work", { space = 2 }) }
    appear("net.imput.helium", "Draft - Helium - Work", 10, "windowCreated")
    appear("net.imput.helium", "Draft - Helium - Work", 10, "windowMinimized")
    openOrFocusWindow(work)
    assert(#scans == 0 and mainWindowCalls == 0 and allWindowsCalls == 0)
    assert(calls[1] == "focus 7 10 minimized")

    -- Stale minimized=true on windowTitleChanged must not overwrite focus()'s minimized=false.
    appear("net.imput.helium", "Renamed - Helium - Work", 10, "windowTitleChanged", 7, {
      minimized = true,
    })
    openOrFocusWindow(work)
    assert(#scans == 0 and calls[2] == "focus 7 10")

    appear("net.imput.helium", "Renamed - Helium - Work", 10, "windowMinimized")
    appear("net.imput.helium", "Draft - Helium - Work", 10, "windowUnminimized")
    appear("net.imput.helium", "Inbox - Helium - Work", 10, "windowTitleChanged")
    openOrFocusWindow(work)
    assert(#scans == 0 and mainWindowCalls == 0 and allWindowsCalls == 0)
    assert(calls[3] == "focus 7 10")

    appear("net.imput.helium", "Inbox - Helium - Work", 10, "windowMinimized")
    appear("net.imput.helium", "Inbox - Helium - Work", 10, "windowFocused")
    openOrFocusWindow(work)
    assert(#scans == 0 and calls[4] == "focus 7 10")
  end
)
check("non-standard events keep cached entries and focus order updates recency", function()
  apps = helium()
  rows = {
    row(11, "Plan - Helium - Work"),
    row(12, "Save - Helium - Work", { subrole = "AXDialog" }),
    row(13, "Notes - Helium - Work"),
  }

  local nonStandard = { standard = false }
  appear("net.imput.helium", "Plan - Helium - Work", 11, "windowFocused")
  appear("net.imput.helium", "Save - Helium - Work", 12, "windowFocused", 7, nonStandard)
  openOrFocusWindow(work)
  assert(#scans == 0 and mainWindowCalls == 0 and allWindowsCalls == 0 and calls[1] == "focus 7 11")

  appear("net.imput.helium", "Tab - Helium - Work", 11, "windowFocused", 7, nonStandard)
  rows[1].subrole = "AXUnknown"
  openOrFocusWindow(work)
  assert(#scans == 0 and #tasks == 0 and mainWindowCalls == 0 and allWindowsCalls == 0)
  assert(calls[2] == "focus 7 11")

  appear("net.imput.helium", "Notes - Helium - Work", 13, "windowFocused")
  openOrFocusWindow(work)
  assert(#scans == 0 and calls[3] == "focus 7 13")

  appear("net.imput.helium", "Save - Helium - Work", 13, "windowCreated", 7, nonStandard)
  openOrFocusWindow(work)
  assert(#scans == 0 and calls[4] == "focus 7 11")

  reset()
  apps = helium()
  rows = { row(11, "remote") }
  appear("com.mitchellh.ghostty", "local", 11, "windowCreated")
  openOrFocusWindow(remoteTerminal)
  assert(#scans == 1 and calls[1] == "focus 7 11")
  appear("com.mitchellh.ghostty", "local", 11, "windowFocused")
  appear("com.mitchellh.ghostty", "local", 11, "windowMinimized")
  appear("com.mitchellh.ghostty", "local", 11, "windowUnminimized")
  openOrFocusWindow(localTerminal)
  assert(#scans == 2 and #tasks == 1 and #calls == 1)
  openOrFocusWindow(remoteTerminal)
  assert(#scans == 2 and calls[2] == "focus 7 11")
  appear("com.mitchellh.ghostty", "local", 11, "windowCreated")
  openOrFocusWindow(localTerminal)
  assert(#scans == 2 and calls[3] == "focus 7 11")
end)
check("cache invalidates on windowDestroyed or missing Space", function()
  apps = helium()
  rows = { row(1, "Plan - Helium - Work"), row(2, "Mail - Helium - Work") }
  appear("net.imput.helium", "Plan - Helium - Work", 1, "windowCreated")
  appear("net.imput.helium", "Mail - Helium - Work", 2, "windowCreated")
  openOrFocusWindow(work)
  assert(#scans == 0 and calls[1] == "focus 7 1")
  destroy(1)
  openOrFocusWindow(work)
  assert(#scans == 0 and calls[2] == "focus 7 2")
  rows = {}
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 1)
end)
check("windowManager.windows receives deduplicated targeted pids for matching apps", function()
  apps = { helium(nil, nil, 7)[1], helium(nil, nil, 11)[1], helium(nil, nil, 7)[1] }
  rows = { row(5, "Mail - Helium - Work", { pid = 11 }) }
  openOrFocusWindow(work)
  assert(#scans == 1 and type(scans[1]) == "table")
  assert(#scans[1] == 2 and scans[1][1] == 7 and scans[1][2] == 11)
  assert(calls[1] == "focus 11 5")
end)
check("forwards resolved space and keeps cache on transient focus failures", function()
  apps, rows = helium(), { row(1, "Plan - Helium - Work", { space = 4 }) }
  appear("net.imput.helium", "Plan - Helium - Work", 1, "windowCreated")
  openOrFocusWindow(work)
  assert(#scans == 0 and focusSpaces[1] == 4)

  failure = "Space switch already in progress"
  openOrFocusWindow(work)
  assert(#errors == 1 and #scans == 0 and focusSpaces[2] == 4)

  failure = "window accessibility unavailable"
  openOrFocusWindow(work)
  assert(#errors == 2 and #scans == 0)
  appear("net.imput.helium", "Find in page\n    Plan", 1, "windowTitleChanged")
  failure = nil
  openOrFocusWindow(work)
  assert(
    #scans == 0 and calls[4] == "focus 7 1",
    "transient accessibility failure keeps sticky entry"
  )

  rows = { row(1, "Reused by another app", { pid = 99, space = 4 }) }
  failure = "window unavailable"
  openOrFocusWindow(work)
  failure = nil
  openOrFocusWindow(work)
  assert(
    #errors == 3 and #scans == 1 and #tasks == 1,
    "window unavailable evicts cached window even when another process reuses its id"
  )

  rows = { row(1, "Plan - Helium - Work", { space = 4 }) }
  appear("net.imput.helium", "Plan - Helium - Work", 1, "windowFocused")
  failure = "process unavailable"
  openOrFocusWindow(work)
  failure = nil
  openOrFocusWindow(work)
  assert(#errors == 4 and #scans == 2, "process unavailable evicts cached window")
end)
check("a launched window moves to its profile's Space before focus, else reports", function()
  local slack = { bundleId = "com.tinyspeck.slackmacgap", space = 2 }
  modules["lib.window_manager"].native = {
    displaySpaces = function()
      return { spaces = { { id = 4 }, { id = 9 } } }
    end,
  }
  openOrFocusWindow(slack)
  appear("com.tinyspeck.slackmacgap", "Slack", 4)
  assert(table.concat(calls, ", ") == "move 4 9", table.concat(calls, ", "))
  moves[1](true)
  assert(table.concat(calls, ", ") == "move 4 9, focus 7 4", table.concat(calls, ", "))
  assert(focusSpaces[1] == 9 and #errors == 0)

  openOrFocusWindow(slack)
  appear("com.tinyspeck.slackmacgap", "Slack", 5)
  moves[2](false, "no reply")
  assert(#calls == 3 and calls[3] == "move 5 9", table.concat(calls, ", "))
  assert(#errors == 1 and errors[1]:find("no reply", 1, true), errors[1])

  slack.space = 3
  openOrFocusWindow(slack)
  appear("com.tinyspeck.slackmacgap", "Slack", 6)
  assert(#calls == 3, table.concat(calls, ", "))
  assert(#errors == 2 and errors[2]:find("Space 3 does not exist", 1, true), errors[2])
end)
check("sticky identity survives corrupted titles, rejects theft, and clears on close", function()
  apps, rows = helium(), { row(1, "Beszel - Helium - Personal") }
  appear("net.imput.helium", "Beszel - Helium - Personal", 1, "windowCreated")
  openOrFocusWindow(personal)
  assert(#scans == 0 and #tasks == 0 and calls[1] == "focus 7 1")

  appear("net.imput.helium", "Find in page\n    All Systems / Beszel", 1, "windowTitleChanged")
  openOrFocusWindow(personal)
  appear("net.imput.helium", "", 1, "windowTitleChanged")
  openOrFocusWindow(personal)
  assert(#scans == 0 and #tasks == 0 and calls[2] == "focus 7 1" and calls[3] == "focus 7 1")

  rows = { row(1, "Hijack - Helium - Work") }
  appear("net.imput.helium", "Hijack - Helium - Work", 1, "windowTitleChanged")
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 1 and #calls == 3)
  openOrFocusWindow(personal)
  assert(#scans == 1 and calls[4] == "focus 7 1")

  destroy(1)
  rows = { row(1, "Reused - Helium - Work") }
  openOrFocusWindow(personal)
  assert(#scans == 2 and #tasks == 2 and #calls == 4)
  openOrFocusWindow(work)
  assert(#scans == 2 and calls[5] == "focus 7 1")
end)
check("eager tracking requires identity and seeds from statesOf before first switch", function()
  reset(false)
  assert(not pcall(windowProfiles.track, { bundleId = "net.imput.helium" }))
  openOrFocusWindow(work)
  assert(#errors == 1 and errors[1]:find("Work", 1, true) and #scans == 0 and #tasks == 0)

  reset(false)
  apps = helium()
  filterStates[7] = {
    [10] = {
      id = 10,
      pid = 7,
      standard = true,
      title = "Mail - Helium - Personal",
      minimized = false,
    },
  }
  rows = { row(10, "Find in page\n    Mail"), row(20, "Find in page\n    Docs") }
  windowProfiles.track(personal)
  windowProfiles.track(work)
  assert(mainWindowCalls == 0 and allWindowsCalls == 0)

  appear("net.imput.helium", "Find in page\n    Mail", 10, "windowTitleChanged")
  appear("net.imput.helium", "Docs - Helium - Work", 20, "windowCreated")
  appear("net.imput.helium", "Find in page\n    Docs", 20, "windowTitleChanged")
  openOrFocusWindow(personal)
  openOrFocusWindow(work)
  assert(#scans == 0 and #tasks == 0 and mainWindowCalls == 0 and allWindowsCalls == 0)
  assert(table.concat(calls, ", ") == "focus 7 10, focus 7 20")

  reset(false)
  apps = helium()
  rows = { row(10, "Find in page\n    Docs"), row(11, "Home - Helium - Personal") }
  windowProfiles.track(personal)
  openOrFocusWindow(personal)
  filterStates[7] = {
    [10] = { id = 10, pid = 7, standard = true, title = "Docs - Helium - Work", minimized = false },
  }
  windowProfiles.track(work)
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 0 and calls[2] == "focus 7 10")

  reset(false)
  local anyTitle = { bundleId = "com.example.app", identity = "main" }
  apps, rows = helium(), { row(70, "") }
  windowProfiles.track(anyTitle)
  appear("com.example.app", "", 70, "windowCreated")
  openOrFocusWindow(anyTitle)
  assert(#scans == 0 and #tasks == 0 and calls[1] == "focus 7 70")
end)
check("chromium rejects multiline FindBar titles from matching a profile", function()
  apps, rows = helium(), { row(25, "Find in page\n    Roadmap - Work") }

  appear("net.imput.helium", "Find in page\n    Roadmap - Work", 25, "windowCreated")
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 1 and #calls == 0)

  rows[1] = row(25, "Roadmap - Helium - Personal")
  appear("net.imput.helium", "Roadmap - Helium - Personal", 25, "windowTitleChanged")
  openOrFocusWindow(personal)
  assert(#scans == 1 and #tasks == 1 and calls[1] == "focus 7 25")
end)
check("off-Space scan locks sibling profiles across FindBar events and resets on reuse", function()
  apps = helium()
  rows = { row(1, "Home - Helium - Personal"), row(2, "Docs - Helium - Work") }
  openOrFocusWindow(work)
  assert(#scans == 1 and calls[1] == "focus 7 2")

  rows[1] = row(1, "Find in page\n    Home")
  appear("net.imput.helium", "Find in page\n    Home", 1, "windowTitleChanged")
  openOrFocusWindow(personal)
  rows[2] = row(2, "Find in page\n    Docs")
  appear("net.imput.helium", "Find in page\n    Docs", 2, "windowCreated")
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 0 and calls[2] == "focus 7 1" and calls[3] == "focus 7 2")

  reset()
  apps = helium()
  rows = { row(1, "Home - Helium - Personal"), row(2, "Docs - Helium - Work") }
  openOrFocusWindow(work)

  rows = { row(1, "Mail - Helium - Work") }
  appear("net.imput.helium", "Mail - Helium - Work", 1, "windowCreated")
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 0 and calls[2] == "focus 7 1")
  openOrFocusWindow(personal)
  assert(#scans == 2 and #tasks == 1 and #calls == 2)
end)
check("launch rejects hijacks and handles reused IDs in either callback order", function()
  apps, rows = helium(), { row(1, "Home - Helium - Personal") }
  appear("net.imput.helium", "Home - Helium - Personal", 1, "windowCreated")
  openOrFocusWindow(personal)
  openOrFocusWindow(work)
  assert(#scans == 1 and #tasks == 1 and calls[1] == "focus 7 1")

  appear("net.imput.helium", "Hijack - Helium - Work", 1, "windowTitleChanged")
  appear("net.imput.helium", "Dialog - Helium - Work", 39, "windowCreated", 7, { standard = false })
  assert(#calls == 1)

  rows[2] = row(40, "New Tab - Helium - Work")
  appear("net.imput.helium", "New Tab - Helium - Work", 40, "windowCreated", 7, { reverse = true })
  rows[2] = row(40, "Find in page\n    New Tab")
  appear("net.imput.helium", "Find in page\n    New Tab", 40, "windowTitleChanged")
  openOrFocusWindow(work)
  openOrFocusWindow(personal)
  assert(#scans == 1 and #tasks == 1)
  assert(table.concat(calls, ", ") == "focus 7 1, focus 7 40, focus 7 40, focus 7 1")

  for _, reverse in ipairs({ false, true }) do
    reset()
    apps, rows = helium(), { row(1, "Home - Helium - Personal") }
    openOrFocusWindow(personal)
    rows = {}
    openOrFocusWindow(work)
    rows = { row(1, "New Tab - Helium - Work") }
    appear("net.imput.helium", "New Tab - Helium - Work", 1, "windowCreated", 7, {
      reverse = reverse,
    })
    openOrFocusWindow(work)
    assert(#scans == 2 and #tasks == 1 and calls[2] == "focus 7 1" and calls[3] == "focus 7 1")
    openOrFocusWindow(personal)
    assert(#scans == 3 and #tasks == 2 and #calls == 3)
  end

  for _, reverse in ipairs({ false, true }) do
    reset()
    apps, rows = helium(), {}
    appear("com.mitchellh.ghostty", "Ghostty", 40, "windowCreated", 10)
    openOrFocusWindow(work)
    rows = { row(40, "New Tab - Helium - Work") }
    appear("net.imput.helium", "New Tab - Helium - Work", 40, "windowCreated", 7, {
      reverse = reverse,
    })
    rows = { row(40, "Find in page\n    New Tab") }
    appear("net.imput.helium", "Find in page\n    New Tab", 40, "windowTitleChanged", 7)
    openOrFocusWindow(work)
    assert(#scans == 1 and #tasks == 1 and calls[1] == "focus 7 40" and calls[2] == "focus 7 40")
  end
end)
check("non-identity profiles preserve titles across empty updates and heal on focus", function()
  apps, rows = helium(), { row(60, ""), row(61, "remote"), row(62, "") }

  appear("com.mitchellh.ghostty", "local", 60, "windowCreated")
  appear("com.mitchellh.ghostty", "", 60, "windowTitleChanged")
  openOrFocusWindow(localTerminal)
  openOrFocusWindow({ bundleId = "com.mitchellh.ghostty", match = "other" })
  openOrFocusWindow(localTerminal)
  assert(#scans == 1 and calls[1] == "focus 7 60" and calls[2] == "focus 7 60")

  openOrFocusWindow(remoteTerminal)
  rows[2] = row(61, "")
  appear("com.mitchellh.ghostty", "", 61, "windowCreated")
  openOrFocusWindow(remoteTerminal)
  assert(#scans == 2 and #tasks == 1 and calls[3] == "focus 7 61" and calls[4] == "focus 7 61")

  appear("com.mitchellh.ghostty", "local", 62, "windowFocused")
  appear("com.mitchellh.ghostty", "stale", 62, "windowFocused")
  destroy(60)
  openOrFocusWindow(localTerminal)
  assert(#scans == 2 and calls[5] == "focus 7 62")

  reset()
  apps, rows = helium(), { row(63, "") }
  openOrFocusWindow(localTerminal)
  appear("com.mitchellh.ghostty", "local", 63, "windowMinimized")
  openOrFocusWindow(localTerminal)
  assert(#scans == 1 and calls[1] == "focus 7 63 minimized")
end)
check("a minimize event identifies a window the cache had dropped", function()
  apps, rows = helium(), { row(5, "Find in page\n    Mail") }
  appear("net.imput.helium", "Mail - Helium - Personal", 5, "windowMinimized")
  appear("net.imput.helium", "Find in page\n    Mail", 5, "windowTitleChanged")
  openOrFocusWindow(personal)
  assert(#scans == 0 and #tasks == 0 and calls[1] == "focus 7 5 minimized")
end)
print("RESULT " .. passed .. " passed, 0 failed")
