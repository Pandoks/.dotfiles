import AppKit

private let ghosttyBundleIdentifier = "com.mitchellh.ghostty"

// Use new window because Ghostty crashes on AppleScript new tab when window-decoration is false.
private let openWindowAppleScript = """
  on run argv
    set commandText to item 1 of argv
    set workingDirectory to item 2 of argv
    if application id "\(ghosttyBundleIdentifier)" is not running then
      error number -600
    end if
    tell application id "\(ghosttyBundleIdentifier)"
      set configuration to new surface configuration
      set command of configuration to commandText
      set initial working directory of configuration to workingDirectory
      new window with configuration configuration
      activate
    end tell
  end run
  """

private func shellQuote(_ value: String) -> String {
  "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func buildNeovimCommand(for urls: [URL]) -> (command: String, workingDirectory: String) {
  guard let firstURL = urls.first else {
    return ("/bin/zsh -lc 'exec nvim'", NSHomeDirectory())
  }

  var isDirectory: ObjCBool = false
  let workingDirectory =
    if FileManager.default.fileExists(atPath: firstURL.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    {
      firstURL.path
    } else {
      firstURL.deletingLastPathComponent().path
    }

  let quotedPaths = urls.map { shellQuote($0.path) }.joined(separator: " ")
  return ("/bin/zsh -lc 'exec nvim -- \"$@\"' _ \(quotedPaths)", workingDirectory)
}

private func isGhosttyRunning() -> Bool {
  NSRunningApplication.runningApplications(withBundleIdentifier: ghosttyBundleIdentifier)
    .contains { !$0.isTerminated }
}

private func openInRunningGhostty(command: String, workingDirectory: String) async -> Bool {
  await withCheckedContinuation { continuation in
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", openWindowAppleScript, "--", command, workingDirectory]
    process.terminationHandler = { finishedProcess in
      continuation.resume(returning: finishedProcess.terminationStatus == 0)
    }

    do {
      try process.run()
    } catch {
      continuation.resume(returning: false)
    }
  }
}

private func openInGhostty(command: String, workingDirectory: String) async {
  if isGhosttyRunning(),
    await openInRunningGhostty(command: command, workingDirectory: workingDirectory)
  {
    return
  }

  guard !isGhosttyRunning(),
    let ghosttyURL = NSWorkspace.shared.urlForApplication(
      withBundleIdentifier: ghosttyBundleIdentifier
    )
  else {
    return
  }

  let configuration = NSWorkspace.OpenConfiguration()
  configuration.arguments = [
    "--initial-command=\(command)",
    "--working-directory=\"\(workingDirectory)\"",
  ]
  _ = try? await NSWorkspace.shared.openApplication(at: ghosttyURL, configuration: configuration)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var handledOpen = false
  private var activeDispatches = 0
  private var pendingDispatch: Task<Void, Never>?

  func application(_ application: NSApplication, open urls: [URL]) {
    handledOpen = true
    dispatch(urls: urls)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    DispatchQueue.main.async {
      if !self.handledOpen {
        self.dispatch(urls: [])
      }
    }
  }

  private func dispatch(urls: [URL]) {
    activeDispatches += 1
    let (command, workingDirectory) = buildNeovimCommand(for: urls)
    let previous = pendingDispatch
    pendingDispatch = Task {
      await previous?.value
      await openInGhostty(command: command, workingDirectory: workingDirectory)
      activeDispatches -= 1
      if activeDispatches == 0 {
        NSApp.terminate(nil)
      }
    }
  }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()
