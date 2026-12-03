local windowProfiles = require("window_profiles")

---@param title string
---@param command string
---@return WindowProfile
local function ghosttyProfile(title, command)
  return {
    bundleId = "com.mitchellh.ghostty",
    match = title,
    args = {
      "--title=" .. title,
      "--window-save-state=never",
      "--quit-after-last-window-closed-delay=1s",
      "--command=" .. command,
    },
  }
end

hs.hotkey.bind({ "alt" }, "e", function()
  windowProfiles.open(
    ghosttyProfile("t470", [[ssh -t t470 "zsh -lc 'exec tmux new-session -A -s T470'"]])
  )
end)
hs.hotkey.bind({ "alt" }, "r", function()
  windowProfiles.open(ghosttyProfile("dev", "ssh -t dev tmux new-session -A -s Dev"))
end)
hs.hotkey.bind({ "alt" }, "t", function()
  windowProfiles.open(
    ghosttyProfile("local", [[/bin/zsh -lc 'exec mise exec -- tmux new-session -A -s Pandoks']])
  )
end)
