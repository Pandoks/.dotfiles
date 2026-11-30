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

private func openInRunningGhostty(command: String, workingDirectory: String) async -> String? {
  await withCheckedContinuation { continuation in
    let process = Process()
    let errorPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", openWindowAppleScript, "--", command, workingDirectory]
    process.standardError = errorPipe
    process.terminationHandler = { finishedProcess in
      let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
      if finishedProcess.terminationStatus == 0 {
        continuation.resume(returning: nil)
        return
      }
      let message = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      continuation.resume(
        returning: message.isEmpty
          ? "Ghostty AppleScript failed (exit \(finishedProcess.terminationStatus))."
          : message
      )
    }

    do {
      try process.run()
      try? errorPipe.fileHandleForWriting.close()
    } catch {
      try? errorPipe.fileHandleForWriting.close()
      continuation.resume(returning: error.localizedDescription)
    }
  }
}

@MainActor
private func reportError(_ message: String) {
  NSLog("Ghostty Neovim: %@", message)
  NSApp.activate()
  let alert = NSAlert()
  alert.messageText = "Ghostty Neovim"
  alert.informativeText = message
  alert.alertStyle = .warning
  alert.runModal()
}

private func openInGhostty(command: String, workingDirectory: String) async {
  if isGhosttyRunning() {
    guard
      let errorMessage = await openInRunningGhostty(
        command: command,
        workingDirectory: workingDirectory
      )
    else {
      return
    }
    if isGhosttyRunning() {
      await reportError(errorMessage)
      return
    }
  }

  guard
    let ghosttyURL = NSWorkspace.shared.urlForApplication(
      withBundleIdentifier: ghosttyBundleIdentifier
    )
  else {
    await reportError("Ghostty is not installed.")
    return
  }

  let configuration = NSWorkspace.OpenConfiguration()
  configuration.arguments = [
    "--initial-command=\(command)",
    "--working-directory=\"\(workingDirectory)\"",
  ]
  do {
    _ = try await NSWorkspace.shared.openApplication(at: ghosttyURL, configuration: configuration)
  } catch {
    await reportError(error.localizedDescription)
  }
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
