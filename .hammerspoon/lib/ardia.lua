local logger = require("lib.logger")
local bundleId = "com.ardia.browser"
local cli = os.getenv("HOME") .. "/.local/bin/ardia"
local pending = {}
local watcher
local latestShortcut = 0

return function(name)
  return function(url, report)
    if not url then
      latestShortcut = latestShortcut + 1
    end
    local shortcut = latestShortcut
    report = report or logger.error

    local function call(arguments, done)
      local task = hs.task.new(cli, function(code, output, message)
        if not url and shortcut ~= latestShortcut then
          return
        end
        if code ~= 0 then
          report("Ardia " .. arguments[2] .. " failed: " .. message)
        elseif done then
          done(output)
        end
      end, arguments)
      if not task or task:start() == false then
        report("Could not start Ardia CLI")
        return false
      end
      return true
    end

    local function open()
      return call({ "call", "spaces.list", "--json" }, function(output)
        local space
        for _, candidate in ipairs(hs.json.decode(output).items) do
          if candidate.name == name then
            if space then
              report("Duplicate Ardia profile: " .. name)
              return
            end
            space = candidate
          end
        end
        if not space then
          report("Missing Ardia profile: " .. name)
          return
        end

        local window = space.windowIds[1]
        if not window then
          local arguments = { "call", "windows.create", "-p", "profile=" .. space.profileId }
          if url then
            table.insert(arguments, "-p")
            table.insert(arguments, "url=" .. url)
          end
          call(arguments)
          return
        end
        local function focus()
          call({ "call", "windows.focus", "-p", "window=" .. window })
        end
        if url then
          call({ "call", "new_tab", "-p", "window=" .. window, "-p", "url=" .. url }, focus)
        else
          focus()
        end
      end)
    end

    if not watcher and hs.application.get(bundleId) then
      return open()
    end
    if not watcher then
      watcher = hs.application.watcher
        .new(function(_, event, app)
          if not app or app:bundleID() ~= bundleId or event ~= hs.application.watcher.launched then
            return
          end
          watcher:stop()
          watcher = nil
          for _, start in ipairs(pending) do
            start()
          end
          pending = {}
        end)
        :start()
      if not hs.application.launchOrFocusByBundleID(bundleId) then
        watcher:stop()
        watcher = nil
        report("Could not launch Ardia")
        return false
      end
    end
    pending[#pending + 1] = open
    return true
  end
end
