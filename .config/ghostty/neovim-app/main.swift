import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var handledOpen = false
  private var activeLaunches = 0

  func application(_ application: NSApplication, open urls: [URL]) {
    handledOpen = true
    launch(urls)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if !handledOpen {
      launch([])
    }
  }

  private func launch(_ urls: [URL]) {
    let workingDirectory =
      urls.first.map { $0.hasDirectoryPath ? $0.path : $0.deletingLastPathComponent().path }
      ?? NSHomeDirectory()

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    // Keep AppKit from forwarding bare argv paths to Ghostty's openFile handler.
    configuration.arguments =
      [
        "--working-directory=\"\(workingDirectory)\"",
        "--window-save-state=never",
        "-e", "/bin/zsh", "-lc", "shift; exec nvim -- \"$@\"",
        "-NSTreatUnknownArgumentsAsOpen", "NO",
      ] + urls.map(\.path)

    activeLaunches += 1
    Task {
      if let ghosttyURL = NSWorkspace.shared.urlForApplication(
        withBundleIdentifier: "com.mitchellh.ghostty"
      ) {
        _ = try? await NSWorkspace.shared.openApplication(
          at: ghosttyURL,
          configuration: configuration
        )
      }
      activeLaunches -= 1
      if activeLaunches == 0 {
        NSApp.terminate(nil)
      }
    }
  }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
