"""Exercise native URL dispatch and the real Swift Mach port bridge without opening apps."""

import hashlib
import json
import os
import select
import subprocess
import tempfile
import time
from pathlib import Path

root = Path(__file__).resolve().parent.parent
main = (root / "url_router/main.swift").read_text()
native = (root / "url_router/native.swift").read_text()
compiler = ["swiftc", "-swift-version", "6", "-warnings-as-errors"]


def replace(text, old, new, count=1):
    assert text.count(old) == count, (old, text.count(old))
    return text.replace(old, new)


subprocess.run(compiler + ["-typecheck", str(root / "url_router/main.swift"), str(root / "url_router/native.swift")], check=True)

mock = r'''
struct MockBundle {
    var bundleIdentifier: String?
    static let main = MockBundle(bundleIdentifier: "test.router")
    init(bundleIdentifier: String?) { self.bundleIdentifier = bundleIdentifier }
    init?(url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        guard name != "invalid" else { return nil }
        bundleIdentifier = name
    }
}
@MainActor
struct MockWorkspace {
    static let shared = MockWorkspace()
    func urlForApplication(withBundleIdentifier identifier: String) -> URL? {
        print("BROWSER")
        guard ProcessInfo.processInfo.environment["URL_TEST_HANDLERS", default: ""]
            .split(separator: ",").contains(Substring(identifier)) else { return nil }
        return URL(fileURLWithPath: "/mock/\(identifier).app")
    }
    func urlsForApplications(toOpen url: URL) -> [URL] {
        print("RESOLVE")
        return ProcessInfo.processInfo.environment["URL_TEST_HANDLERS", default: ""]
            .split(separator: ",").map { URL(fileURLWithPath: "/mock/\($0).app") }
    }
    func open(_ url: URL, configuration: NSWorkspace.OpenConfiguration) async throws {
        precondition(configuration.requiresUniversalLinks && !configuration.promptsUserIfNeeded)
        if ProcessInfo.processInfo.environment["URL_TEST_WARM"] == "1" {
            precondition(url.absoluteString == "https://127.0.0.1/" && !configuration.activates)
        }
        print("UNIVERSAL")
        let mode = ProcessInfo.processInfo.environment["URL_TEST_NATIVE", default: "missing"]
        if mode == "success" { return }
        if mode == "denied" { throw NSError(domain: NSOSStatusErrorDomain, code: -1743) }
        let absent = NSError(domain: NSOSStatusErrorDomain, code: Int(kLSApplicationNotFoundErr))
        if mode == "direct" { throw absent }
        throw NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSUnderlyingErrorKey: absent])
    }
    func open(_ urls: [URL], withApplicationAt app: URL, configuration: NSWorkspace.OpenConfiguration) async throws {
        precondition(!configuration.requiresUniversalLinks && urls.count == 1)
        precondition(!configuration.promptsUserIfNeeded)
        print("OPEN " + app.deletingPathExtension().lastPathComponent)
        print("URL " + urls[0].absoluteString)
        if ProcessInfo.processInfo.environment["URL_TEST_OPEN_FAIL"] == "1" {
            throw NSError(domain: NSOSStatusErrorDomain, code: -600)
        }
    }
}
'''

with tempfile.TemporaryDirectory(prefix="url-dispatch-test.", dir="/var/tmp") as directory:
    directory = Path(directory)
    home = directory / "home"
    snapshot = home / "Library/Application Support/HammerspoonURLRouter/selectors/rules.json"
    snapshot.parent.mkdir(parents=True)
    snapshot.write_text(json.dumps({"version": 1, "generation": "72929621-22a6-48c9-97ea-df69e0c45918", "rules": []}))
    acknowledgement = home / "HammerspoonURLRouter/status.json"
    acknowledgement.parent.mkdir()
    ready = {"version": 1, "kind": "ready", "generation": "72929621-22a6-48c9-97ea-df69e0c45918", "sha256": hashlib.sha256(snapshot.read_bytes()).hexdigest()}
    acknowledgement.write_text(json.dumps(ready))
    path = directory / "main.swift"
    binary = directory / "native"
    mocked = replace(native, "NSWorkspace.shared", "MockWorkspace.shared", 2)
    mocked = replace(replace(mocked, "Bundle.", "MockBundle."), "Bundle(url:", "MockBundle(url:")
    assert "NSWorkspace.shared" not in mocked
    path.write_text(mocked + mock + r'''
do {
    if ProcessInfo.processInfo.environment["URL_TEST_WARM"] == "1" {
        try await warmNativeLinks()
    } else {
        try await openNative(URL(string: ProcessInfo.processInfo.environment["URL_TEST_URL"]!)!)
    }
    print("SUCCESS")
} catch {
    print("FAILURE " + error.localizedDescription)
}
''')
    subprocess.run(compiler + [str(path), "-o", str(binary)], check=True)
    routers = "local.pandoks.HammerspoonURLRouter,org.hammerspoon.Hammerspoon,test.router"
    for mode in ("missing", "direct", "success", "denied"):
        result = subprocess.run([str(binary)], env=dict(os.environ, URL_TEST_WARM="1", URL_TEST_NATIVE=mode),
            capture_output=True, text=True, check=True)
        lines = result.stdout.splitlines()
        assert lines.count("UNIVERSAL") == 1 and lines[-1].startswith("SUCCESS" if mode in ("missing", "direct") else "FAILURE")
        assert not any(line.startswith(("OPEN ", "BROWSER", "RESOLVE")) for line in lines)
    print("PASS native client warm-up never opens a browser and accepts only the expected absent loopback handler")
    for name, url, mode, handlers, fail, universal, resolve, browser, opened, success in [
        ("native app takes precedence without Ardia installed", "https://example.com/", "success", routers + ",com.apple.Safari", False, 1, 0, 0, None, True),
        ("wrapped absence opens Ardia despite Safari ranking first", "https://example.com/", "missing", routers + ",com.apple.Safari,com.ardia.browser", False, 1, 0, 1, "com.ardia.browser", True),
        ("HTTP direct absence opens Ardia", "http://localhost:3000/", "direct", routers + ",com.ardia.browser,com.apple.Safari", False, 1, 0, 1, "com.ardia.browser", True),
        ("uppercase HTTPS opens Ardia", "HTTPS://example.com/", "missing", "com.ardia.browser", False, 1, 0, 1, "com.ardia.browser", True),
        ("custom schemes use their registered app", "slack://example", "missing", "org.hammerspoon.Hammerspoon,com.tinyspeck.slackmacgap", False, 0, 1, 0, "com.tinyspeck.slackmacgap", True),
        ("file URLs use their registered app", "file:///var/tmp/example.html", "missing", routers + ",com.apple.Safari", False, 0, 1, 0, "com.apple.Safari", True),
        ("actual native launch errors do not fall back", "https://example.com/", "denied", "com.apple.Safari,com.ardia.browser", False, 1, 0, 0, None, False),
        ("Ardia launch errors never try another app", "https://example.com/", "missing", "com.apple.Safari,com.ardia.browser", True, 1, 0, 1, "com.ardia.browser", False),
        ("missing Ardia does not select Safari", "https://example.com/", "missing", routers + ",com.apple.Safari", False, 1, 0, 1, None, False),
        ("no custom scheme handlers fails explicitly", "slack://example", "missing", "", False, 0, 1, 0, None, False),
        ("only routers cannot recurse", "slack://example", "missing", routers, False, 0, 1, 0, None, False),
        ("invalid bundles are skipped", "slack://example", "missing", "invalid,com.tinyspeck.slackmacgap", False, 0, 1, 0, "com.tinyspeck.slackmacgap", True),
        ("URL query and fragment survive handoff", "https://example.com/path?quote=%22&value=%5C#test", "missing", "com.ardia.browser", False, 1, 0, 1, "com.ardia.browser", True),
    ]:
        environment = dict(os.environ, URL_TEST_URL=url, URL_TEST_NATIVE=mode, URL_TEST_HANDLERS=handlers, URL_TEST_OPEN_FAIL=str(int(fail)))
        result = subprocess.run([str(binary)], env=environment, capture_output=True, text=True, check=True, timeout=10)
        lines = result.stdout.splitlines()
        assert lines.count("UNIVERSAL") == universal, (name, lines)
        assert lines.count("RESOLVE") == resolve, (name, lines)
        assert lines.count("BROWSER") == browser, (name, lines)
        assert [line for line in lines if line.startswith("OPEN ")] == (["OPEN " + opened] if opened else []), (name, lines)
        assert ("SUCCESS" in lines) == success, (name, lines)
        if opened:
            assert "URL " + url in lines, (name, lines)
        print("PASS native " + name)

    bridge = replace(main, '"local.pandoks.HammerspoonURLRouter.route" as CFString', 'ProcessInfo.processInfo.environment["URL_TEST_PORT"]! as CFString')
    bridge = replace(bridge, "FileManager.default.homeDirectoryForCurrentUser", 'URL(fileURLWithPath: ProcessInfo.processInfo.environment["URL_TEST_HOME"]!)')
    bridge = replace(bridge, "confstr(", "mockConfstr(")
    bridge = replace(bridge, 'NSRunningApplication.runningApplications(withBundleIdentifier: "org.hammerspoon.Hammerspoon")', "mockRunningApplications()")
    bridge = replace(bridge, "private func route", "func route")
    bridge = bridge[:bridge.index("let application = NSApplication.shared")]
    bridge = replace(bridge, "let alert = NSAlert()", "let alert = MockAlert()")
    bridge = replace(bridge, "NSApplication.shared.setActivationPolicy(.accessory)", "")
    bridge = replace(bridge, "NSApplication.shared.setActivationPolicy(.prohibited)", "")
    bridge = replace(bridge, "NSApplication.shared.activate(ignoringOtherApps: true)", "")
    bridge = replace(bridge, 'NSLog("%@", message)', 'print("LOG " + message)')
    bridge = replace(bridge, 'case .success("true"):\n                    return',
        'case .success("true"):\n                    print("ACCEPTED"); mockAccepted()')
    bridge = replace(bridge, 'NSLog("URL routing failed for %@", url.host ?? "unknown host")',
        'print("REJECTED"); if ProcessInfo.processInfo.environment["URL_TEST_KEEP_ALIVE"] != "1" { exit(0) }')
    bridge = replace(bridge, "CFMessagePortCreateRemote(", "mockCreateRemote(")
    bridge = replace(bridge, "Darwin.open(", "mockOpen(")
    assert not any(name in bridge for name in ("NSAlert()", "NSWorkspace.shared", "NSRunningApplication", "FileManager.default", "NSApplication.shared"))
    bridge += r"""
@MainActor final class MockAlert {
    static var blocked = false
    var messageText = ""
    var informativeText = ""
    var alertStyle = NSAlert.Style.warning
    func runModal() {
        print("POPUP " + informativeText)
        if ProcessInfo.processInfo.environment["URL_TEST_MODAL"] == "1" && !Self.blocked {
            Self.blocked = true
            print("MODAL_BEGIN"); fflush(nil)
            Thread.sleep(forTimeInterval: 18)
            print("MODAL_END")
        }
        if ProcessInfo.processInfo.environment["URL_TEST_KEEP_ALIVE"] != "1" { exit(0) }
    }
}
// Only the cache directory resolves to the fixture; any other name fails like a missing directory.
func mockConfstr(_ name: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ size: Int) -> Int {
    guard name == _CS_DARWIN_USER_CACHE_DIR else { return 0 }
    return ProcessInfo.processInfo.environment["URL_TEST_HOME"]!.withCString { strlcpy(buffer, $0, size) + 1 }
}
func mockCreateRemote(_ allocator: CFAllocator?, _ name: CFString!) -> CFMessagePort? {
    if ProcessInfo.processInfo.environment["URL_TEST_TRACE"] == "1" {
        print("CONNECT")
    }
    return CFMessagePortCreateRemote(allocator, name)
}
func mockOpen(_ path: UnsafePointer<CChar>, _ oflag: Int32) -> Int32 {
    if ProcessInfo.processInfo.environment["URL_TEST_TRACE"] == "1" {
        print("READ")
    }
    return Darwin.open(path, oflag)
}
nonisolated(unsafe) var accepted = 0
func mockAccepted() {
    accepted += 1
    let batch = Int(ProcessInfo.processInfo.environment["URL_TEST_BATCH", default: ""])
    if ProcessInfo.processInfo.environment["URL_TEST_KEEP_ALIVE"] != "1" || accepted == batch { exit(0) }
}
func mockRunningApplications() -> [Int] {
    ProcessInfo.processInfo.environment["URL_TEST_RUNNING"] == "0" ? [] : [1]
}
@MainActor func openNative(_ url: URL) async throws {
    print("NATIVE")
    if ProcessInfo.processInfo.environment["URL_TEST_NATIVE_FAIL"] == "1" {
        throw NSError(domain: "native-test", code: 1)
    }
    if ProcessInfo.processInfo.environment["URL_TEST_KEEP_ALIVE"] != "1" { exit(0) }
}
setvbuf(stdout, nil, _IOLBF, 0)
let delegate = AppDelegate()
if let type = ProcessInfo.processInfo.environment["URL_TEST_ACTIVITY"] {
    let activity = NSUserActivity(activityType: type)
    let url = ProcessInfo.processInfo.environment["URL_TEST_ACTIVITY_URL", default: "https://app.ramp.com/"]
    if url != "none" { activity.webpageURL = URL(string: url) }
    let accepted = delegate.application(NSApplication.shared, continue: activity, restorationHandler: { _ in })
    print("ACTIVITY " + String(accepted))
    if !accepted { exit(0) }
} else if let count = Int(ProcessInfo.processInfo.environment["URL_TEST_BATCH", default: ""]) {
    delegate.application(NSApplication.shared, open: (0..<count).map { URL(string: "https://app.ramp.com/\($0)")! })
} else if ProcessInfo.processInfo.environment["URL_TEST_STDIN"] == "1" {
    DispatchQueue.global().async {
        while let line = readLine() {
            if line == "quit" { exit(0) }
            if let url = URL(string: line) {
                DispatchQueue.main.async { delegate.route(url) }
            }
        }
        exit(0)
    }
} else {
    if ProcessInfo.processInfo.environment["URL_TEST_MODAL"] == "1" {
        delegate.application(NSApplication.shared, open: [URL(string: "fixture://another-link")!])
    }
    delegate.route(URL(string: "https://app.ramp.com/")!)
}
if let seconds = Double(ProcessInfo.processInfo.environment["URL_TEST_FINAL", default: ""]) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { print("FINAL"); exit(0) }
}
dispatchMain()
"""
    path.write_text(bridge)
    binary = directory / "bridge"
    subprocess.run(compiler + [str(path), "-o", str(binary)], check=True)

    # A real CFMessagePort server standing in for Hammerspoon's router port.
    (directory / "server.c").write_text(r"""
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static const char *logPath, *reply;
static unsigned delay;
static CFDataRef respond(CFMessagePortRef port, SInt32 id, CFDataRef data, void *info) {
  (void)port; (void)info;
  FILE *log = fopen(logPath, "a");
  fprintf(log, "%d:", (int)id);
  fwrite(CFDataGetBytePtr(data), 1, (size_t)CFDataGetLength(data), log);
  fputc(0, log); fclose(log);
  puts("REQUEST"); fflush(stdout);
  usleep(delay * 1000);
  return strcmp(reply, "none") ? CFDataCreate(NULL, (const UInt8 *)reply, (CFIndex)strlen(reply)) : NULL;
}
int main(int argc, char **argv) {
  if (argc != 5) return 2;
  logPath = argv[2]; reply = argv[3]; delay = (unsigned)atoi(argv[4]);
  CFStringRef name = CFStringCreateWithCString(NULL, argv[1], kCFStringEncodingUTF8);
  CFMessagePortRef port = CFMessagePortCreateLocal(NULL, name, respond, NULL, NULL);
  if (!port) return 1;
  CFRunLoopAddSource(CFRunLoopGetMain(), CFMessagePortCreateRunLoopSource(NULL, port, 0), kCFRunLoopCommonModes);
  puts("READY"); fflush(stdout);
  CFRunLoopRun();
}
""")
    server = directory / "server"
    subprocess.run(["clang", "-Wall", "-Wextra", "-Werror", "-framework", "CoreFoundation", str(server) + ".c", "-o", str(server)], check=True)
    servers = []

    def serve(label, reply="true", delay=0):
        name = f"local.pandoks.HammerspoonURLRouter.test.{os.getpid()}.{label}"
        log = directory / (label + ".requests")
        log.write_bytes(b"")
        process = subprocess.Popen([str(server), name, str(log), reply, str(delay)], stdout=subprocess.PIPE, text=True)
        servers.append(process)
        assert process.stdout and process.stdout.readline() == "READY\n", label
        return name, log

    def requests(log):
        return [entry for entry in log.read_bytes().split(b"\0") if entry]

    expected = b"1:72929621-22a6-48c9-97ea-df69e0c45918\nhttps://app.ramp.com/"
    base = dict(os.environ, URL_TEST_HOME=str(home))
    try:
        # Deadline checks run alongside the other cases; they take about 10 and 20 seconds.
        name, slow = serve("timeout", delay=60000)
        started = time.monotonic()
        waiting = [servers[-1]]
        timeout = subprocess.Popen([str(binary)], env=dict(base, URL_TEST_PORT=name), stdout=subprocess.PIPE, text=True)
        servers.append(timeout)
        name, blocked = serve("modal", delay=60000)
        waiting.append(servers[-1])
        modal = subprocess.Popen([str(binary)], env=dict(base, URL_TEST_PORT=name, URL_TEST_KEEP_ALIVE="1", URL_TEST_MODAL="1",
            URL_TEST_NATIVE_FAIL="1", URL_TEST_FINAL="19.5"), stdout=subprocess.PIPE, text=True)
        servers.append(modal)
        # Both deadline helpers must read the router files before the FIFO cases replace them.
        for listener, helper in zip(waiting, (timeout, modal)):
            assert select.select([listener.stdout], [], [], 5)[0] and listener.stdout.readline() == "REQUEST\n", \
                helper.kill() or helper.communicate()[0]

        for label, target in [("selector FIFO", snapshot), ("status FIFO", acknowledgement)]:
            contents = target.read_bytes()
            target.unlink()
            os.mkfifo(target, 0o600)
            name, log = serve(label.replace(" ", "-"))
            result = subprocess.run([str(binary)], env=dict(base, URL_TEST_PORT=name), capture_output=True, text=True, check=True, timeout=2)
            assert result.stdout.count("POPUP ") == 1 and "regular" in result.stdout and not requests(log), (label, result.stdout)
            target.unlink()
            target.write_bytes(contents)
            print("PASS URL bridge " + label + " fails promptly before sending")

        for name, reply, native_fail, popups, accepted, rejected, native_count, message in [
            ("matched success", "true", False, 0, 1, 0, 0, None),
            ("matched failure does not fall back", "false", False, 0, 0, 1, 0, None),
            ("unmatched dispatches natively", "native", False, 0, 0, 0, 1, None),
            ("native failure reports once", "native", True, 1, 0, 0, 1, None),
            ("unexpected reply", "error", False, 1, 0, 0, 0, "Hammerspoon routing failed: error"),
            ("empty reply", "none", False, 1, 0, 0, 0, "Hammerspoon routing failed: "),
            ("missing port", None, False, 1, 0, 0, 0, "Hammerspoon URL router is not listening"),
        ]:
            if reply:
                port, log = serve(name.replace(" ", "-"), reply)
            else:
                port, log = f"local.pandoks.HammerspoonURLRouter.test.{os.getpid()}.absent", None
            environment = dict(base, URL_TEST_PORT=port, URL_TEST_NATIVE_FAIL=str(int(native_fail)))
            result = subprocess.run([str(binary)], env=environment, capture_output=True, text=True, check=True, timeout=10)
            assert result.stdout.count("POPUP ") == popups, (name, result.stdout)
            assert result.stdout.count("ACCEPTED") == accepted, (name, result.stdout)
            assert result.stdout.count("REJECTED") == rejected, (name, result.stdout)
            assert result.stdout.splitlines().count("NATIVE") == native_count, (name, result.stdout)
            assert not message or message in result.stdout, (name, result.stdout)
            assert not log or requests(log) == [expected], (name, requests(log))
            print("PASS URL bridge " + name)

        name, log = serve("stopped")
        result = subprocess.run([str(binary)], env=dict(base, URL_TEST_PORT=name, URL_TEST_RUNNING="0"),
            capture_output=True, text=True, check=True, timeout=10)
        assert result.stdout.count("POPUP ") == 1 and "Hammerspoon is not running" in result.stdout and not requests(log), result.stdout
        print("PASS URL bridge missing Hammerspoon fails before sending")

        for label, status_value in [
            ("unacknowledged selectors", dict(ready, kind="error")),
            ("stale selector generation", dict(ready, generation="0bb7b5f5-413a-4bc4-96b5-f6d1a0dddb6d")),
            ("same generation edited bytes", dict(ready, sha256="0" * 64)),
        ]:
            acknowledgement.write_text(json.dumps(status_value))
            result = subprocess.run([str(binary)], env=dict(base, URL_TEST_PORT=name), capture_output=True, text=True, check=True, timeout=10)
            assert result.stdout.count("POPUP ") == 1 and not requests(log), (label, result.stdout)
            print("PASS URL bridge " + label + " fails before sending")
        acknowledgement.write_text(json.dumps(ready))

        for label, activity_type, activity_url, accepted in [
            ("browsing-web activity", "NSUserActivityTypeBrowsingWeb", "https://app.ramp.com/", True),
            ("unrelated activity", "fixture.activity", "https://app.ramp.com/", False),
            ("browsing activity without URL", "NSUserActivityTypeBrowsingWeb", "none", False),
        ]:
            name, log = serve(label.replace(" ", "-"))
            result = subprocess.run([str(binary)], env=dict(base, URL_TEST_PORT=name, URL_TEST_ACTIVITY=activity_type,
                URL_TEST_ACTIVITY_URL=activity_url), capture_output=True, text=True, check=True, timeout=10)
            assert "ACTIVITY " + str(accepted).lower() in result.stdout, (label, result.stdout)
            assert requests(log) == ([expected] if accepted else []), (label, requests(log))
            assert result.stdout.count("ACCEPTED") == int(accepted), (label, result.stdout)
            print("PASS URL delivery " + label)

        # CFMessagePort shares one remote per name, so concurrent waiters for 20 ms replies steal each other's.
        name, log = serve("batch", delay=20)
        result = subprocess.run([str(binary)], env=dict(base, URL_TEST_PORT=name, URL_TEST_BATCH="10", URL_TEST_KEEP_ALIVE="1",
            URL_TEST_FINAL="2"), capture_output=True, text=True, check=True, timeout=10)
        assert result.stdout.count("ACCEPTED") == 10 and "POPUP " not in result.stdout and "FINAL" not in result.stdout, result.stdout
        assert sorted(requests(log)) == sorted(expected + b"%d" % index for index in range(10)), requests(log)
        print("PASS URL delivery replies to every link in one open event within 2 seconds")

        live_home = directory / "live-home"
        live_rules = live_home / "Library/Application Support/HammerspoonURLRouter/selectors/rules.json"
        live_rules.parent.mkdir(parents=True)
        live_status = live_home / "HammerspoonURLRouter/status.json"
        live_status.parent.mkdir(parents=True)
        gen1 = "11111111-1111-4111-8111-111111111111"
        gen2 = "22222222-2222-4222-8222-222222222222"

        def write_atomic(target, payload):
            tmp = target.with_name(target.name + ".tmp")
            tmp.write_bytes(payload)
            os.chmod(tmp, 0o600)
            os.replace(tmp, target)

        def write_pair(generation):
            rules_bytes = json.dumps({"version": 1, "generation": generation, "rules": []}).encode()
            write_atomic(live_rules, rules_bytes)
            status_bytes = json.dumps({
                "version": 1,
                "kind": "ready",
                "generation": generation,
                "sha256": hashlib.sha256(rules_bytes).hexdigest(),
            }).encode()
            write_atomic(live_status, status_bytes)
            return rules_bytes, status_bytes

        rules1, status1 = write_pair(gen1)
        live_port, live_log1 = serve("live")
        live_bridge = subprocess.Popen(
            [str(binary)],
            env=dict(os.environ, URL_TEST_HOME=str(live_home), URL_TEST_PORT=live_port,
                     URL_TEST_KEEP_ALIVE="1", URL_TEST_STDIN="1", URL_TEST_TRACE="1"),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            bufsize=0,
        )
        servers.append(live_bridge)
        live_buffer = bytearray()

        def send(url):
            assert live_bridge.stdin and live_bridge.stdout
            live_bridge.stdin.write((url + "\n").encode())
            live_bridge.stdin.flush()
            lines = []
            deadline = time.monotonic() + 5
            fd = live_bridge.stdout.fileno()
            while True:
                while b"\n" not in live_buffer:
                    remaining = max(0.01, deadline - time.monotonic())
                    ready_io, _, _ = select.select([fd], [], [], remaining)
                    assert ready_io, (url, lines, bytes(live_buffer))
                    chunk = os.read(fd, 4096)
                    assert chunk, (url, lines, bytes(live_buffer))
                    live_buffer.extend(chunk)
                line_bytes, _, rest = live_buffer.partition(b"\n")
                live_buffer[:] = rest
                line = line_bytes.decode()
                lines.append(line)
                if line == "ACCEPTED" or line.startswith("POPUP "):
                    return lines

        lines = send("https://app.ramp.com/1")
        assert lines.count("READ") == 2 and lines.count("CONNECT") == 1 and lines[-1] == "ACCEPTED", lines
        lines = send("https://app.ramp.com/2")
        assert lines.count("READ") == 0 and lines.count("CONNECT") == 0 and lines[-1] == "ACCEPTED", lines
        assert requests(live_log1) == [
            f"1:{gen1}\nhttps://app.ramp.com/1".encode(),
            f"1:{gen1}\nhttps://app.ramp.com/2".encode(),
        ], requests(live_log1)

        write_atomic(live_status, json.dumps({
            "version": 1, "kind": "error", "generation": gen1,
            "sha256": hashlib.sha256(rules1).hexdigest(),
        }).encode())
        lines = send("https://app.ramp.com/bad-status")
        assert lines[-1].startswith("POPUP ") and "not acknowledged" in lines[-1], lines
        assert len(requests(live_log1)) == 2

        write_atomic(live_status, status1)
        lines = send("https://app.ramp.com/restored-gen1")
        assert lines.count("READ") == 2 and lines.count("CONNECT") == 0 and lines[-1] == "ACCEPTED", lines

        rules2 = json.dumps({"version": 1, "generation": gen2, "rules": []}).encode()
        write_atomic(live_rules, rules2)
        lines = send("https://app.ramp.com/mismatch-rules")
        assert lines[-1].startswith("POPUP ") and "not acknowledged" in lines[-1], lines
        assert len(requests(live_log1)) == 3

        write_pair(gen2)
        lines = send("https://app.ramp.com/gen2-1")
        assert lines.count("READ") == 2 and lines.count("CONNECT") == 0 and lines[-1] == "ACCEPTED", lines
        lines = send("https://app.ramp.com/gen2-2")
        assert lines.count("READ") == 0 and lines.count("CONNECT") == 0 and lines[-1] == "ACCEPTED", lines
        assert requests(live_log1)[-2:] == [
            f"1:{gen2}\nhttps://app.ramp.com/gen2-1".encode(),
            f"1:{gen2}\nhttps://app.ramp.com/gen2-2".encode(),
        ]

        live_rules.unlink()
        lines = send("https://app.ramp.com/deleted-rules")
        assert lines[-1].startswith("POPUP "), lines
        write_pair(gen2)
        live_status.unlink()
        lines = send("https://app.ramp.com/deleted-status")
        assert lines[-1].startswith("POPUP "), lines
        write_pair(gen2)
        lines = send("https://app.ramp.com/restored-gen2")
        assert lines.count("READ") == 2 and lines[-1] == "ACCEPTED", lines

        os.chmod(live_rules, 0o620)
        lines = send("https://app.ramp.com/writable")
        assert lines[-1].startswith("POPUP ") and "regular" in lines[-1], lines
        os.chmod(live_rules, 0o600)
        lines = send("https://app.ramp.com/mode-ok")
        assert lines.count("READ") == 2 and lines[-1] == "ACCEPTED", lines
        assert len(requests(live_log1)) == 7

        srv1 = servers[-2]
        srv1.kill()
        srv1.wait()
        if srv1.stdout:
            srv1.stdout.close()
        live_log2 = directory / "live2.requests"
        live_log2.write_bytes(b"")
        srv2 = subprocess.Popen([str(server), live_port, str(live_log2), "true", "0"], stdout=subprocess.PIPE, text=True)
        servers.append(srv2)
        assert srv2.stdout and srv2.stdout.readline() == "READY\n"

        lines = send("https://app.ramp.com/reconnected-1")
        assert lines.count("READ") == 0 and lines.count("CONNECT") == 1 and lines[-1] == "ACCEPTED", lines
        lines = send("https://app.ramp.com/reconnected-2")
        assert lines.count("READ") == 0 and lines.count("CONNECT") == 0 and lines[-1] == "ACCEPTED", lines
        assert requests(live_log2) == [
            f"1:{gen2}\nhttps://app.ramp.com/reconnected-1".encode(),
            f"1:{gen2}\nhttps://app.ramp.com/reconnected-2".encode(),
        ], requests(live_log2)

        srv2.kill()
        srv2.wait()
        if srv2.stdout:
            srv2.stdout.close()
        lines = send("https://app.ramp.com/down")
        assert lines[-1].startswith("POPUP ") and "not listening" in lines[-1], lines

        assert live_bridge.stdin
        live_bridge.stdin.write(b"quit\n")
        live_bridge.stdin.flush()
        live_bridge.stdin.close()
        assert live_bridge.wait(timeout=5) == 0
        print("PASS URL bridge caches verified selectors and Mach port, invalidates immediately, and reconnects")

        output, _ = timeout.communicate(timeout=20)
        elapsed = time.monotonic() - started
        assert 9.5 < elapsed < 12 and output.count("POPUP ") == 1, (elapsed, output)
        assert "did not reply within 10 seconds" in output and requests(slow) == [expected], output
        print("PASS URL bridge unanswered request reports once at the 10-second reply deadline")
        output, _ = modal.communicate(timeout=25)
        lines = output.splitlines()
        popups = [index for index, line in enumerate(lines) if "did not reply within 10 seconds" in line and line.startswith("POPUP ")]
        assert len(popups) == 1 and lines.index("MODAL_BEGIN") < lines.index("MODAL_END") < popups[0] < lines.index("FINAL"), lines
        assert requests(blocked) == [expected], lines
        print("PASS URL bridge deadline runs while a popup blocks the main actor")
    finally:
        for process in servers:
            process.kill()
            process.wait()
            if process.stdout:
                process.stdout.close()

    path.write_text(main + r'''
@MainActor func openNative(_ url: URL) async throws {
    print("NATIVE " + url.absoluteString)
    if ProcessInfo.processInfo.environment["URL_TEST_NATIVE_FAIL"] == "1" {
        throw NSError(domain: "native-test", code: 1)
    }
}
@MainActor func warmNativeLinks() async throws {
    print("WARM")
    if ProcessInfo.processInfo.environment["URL_TEST_NATIVE_FAIL"] == "1" {
        throw NSError(domain: "native-test", code: 1)
    }
}
''')
    binary = directory / "command"
    subprocess.run(compiler + [str(path), "-o", str(binary)], check=True)
    for name, arguments, failed, status in [
        ("native command", ["--native", "http://localhost:3000/"], False, 0),
        ("native command failure", ["--native", "http://localhost:3000/"], True, 1),
        ("warm command", ["--warm-links"], False, 0),
        ("warm command failure", ["--warm-links"], True, 1),
        ("warm command rejects a URL argument", ["--warm-links", "https://example.com/"], False, 1),
        ("missing URL", ["--native"], False, 1),
        ("URL without scheme", ["--native", "plain-text"], False, 1),
        ("unknown command", ["--unknown", "https://example.com/"], False, 1),
    ]:
        environment = dict(os.environ, URL_TEST_NATIVE_FAIL=str(int(failed)))
        result = subprocess.run([str(binary), *arguments], env=environment, capture_output=True, text=True, check=False, timeout=10)
        assert result.returncode == status, (name, result.stdout, result.stderr)
        assert result.stdout.count("NATIVE ") == int(name.startswith("native command")), (name, result.stdout)
        assert result.stdout.count("WARM") == int(name in ("warm command", "warm command failure")), (name, result.stdout)
        print("PASS URL " + name)
