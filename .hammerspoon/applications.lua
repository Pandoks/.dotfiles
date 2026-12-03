local chromium = require("lib.window_adapters.chromium")
local windowProfiles = require("window_profiles")

local personal = chromium.window({ bundleID = "net.imput.helium", profile = "Personal" })
local work = chromium.window({ bundleID = "net.imput.helium", profile = "Work" })
windowProfiles.track(personal)
windowProfiles.track(work)

NeedsToBeHiddenPids = {}
ApplicationWatcher = hs.application.watcher.new(function(_, event, application)
  if not application then
    return
  end
  local pid = application:pid()
  local bundleId = application:bundleID()

  if event == hs.application.watcher.deactivated and NeedsToBeHiddenPids[pid] then
    application:hide()
    NeedsToBeHiddenPids[pid] = nil
    print("Hid", bundleId)
  elseif event == hs.application.watcher.unhidden then
    NeedsToBeHiddenPids[pid] = true
    print("Set hidden toggle", bundleId)
  end
end)
ApplicationWatcher:start()

hs.hotkey.bind({ "cmd", "shift" }, "h", function()
  local app = hs.application.frontmostApplication()
  if app then
    NeedsToBeHiddenPids[app:pid()] = nil
    print("Clear hidden toggle", app:bundleID())
  end
end)

hs.hotkey.bind({ "alt" }, "s", function()
  windowProfiles.open(personal)
end)
hs.hotkey.bind({ "alt" }, "a", function()
  windowProfiles.open(work)
end)
hs.hotkey.bind({ "alt" }, "n", function()
  windowProfiles.open({ bundleId = "com.apple.MobileSMS", space = 6 })
end)
hs.hotkey.bind({ "alt" }, "b", function()
  windowProfiles.open({ bundleId = "com.bambulab.bambu-studio" })
end)
hs.hotkey.bind({ "alt" }, "p", function()
  windowProfiles.open({ bundleId = "me.proton.pass.electron" })
end)
hs.hotkey.bind({ "alt" }, "w", function()
  windowProfiles.open({ bundleId = "com.tinyspeck.slackmacgap", space = 5 })
end)
hs.hotkey.bind({ "alt" }, "c", function()
  windowProfiles.open({ bundleId = "com.cron.electron", space = 6 }) -- Notion Calendar
end)
hs.hotkey.bind({ "alt" }, "i", function()
  windowProfiles.open({ bundleId = "com.t3tools.t3code", space = 1 })
end)
hs.hotkey.bind({ "alt" }, "v", function()
  windowProfiles.open({ bundleId = "com.blackmagic-design.DaVinciResolve" })
end)
hs.hotkey.bind({ "alt" }, "o", function()
  windowProfiles.open({ bundleId = "com.anysphere.sand", space = 2 }) -- Grok Bot
end)
