// Covers R3 (connect + auth check), R4/R4p (key codes / press), R6 (host validation), R7 (error surfacing), R13-R16 (state call), R18 (self-heal), R22 (timeout), R26 (any press output is an error), R29 (unreadable state), R39 (ask the TV again).
import Testing
import Foundation
import Synchronization
@testable import TVRemote

/// Records args and returns canned outputs in order (last one repeats).
final class Fake: Sendable {
    let calls = Mutex<[[String]]>([])
    let outputs: [String]
    let error: (any Error)?
    init(_ outputs: [String] = [""], error: (any Error)? = nil) { self.outputs = outputs; self.error = error }
    var adb: ADB {
        ADB { args in
            let n = self.calls.withLock { $0.append(args); return $0.count }
            if let e = self.error { throw e }
            return self.outputs[min(n, self.outputs.count) - 1]
        }
    }
    var recorded: [[String]] { calls.withLock { $0 } }
}

struct Boom: LocalizedError { var errorDescription: String? { "boom" } }

@Test("R4p: key codes match Android KEYCODE values; removed keys are gone")
func keyCodes() {
    #expect(Key.power.rawValue == 26)
    #expect(Key.ok.rawValue == 23)
    #expect(Key.playPause.rawValue == 85)
    #expect(Key.allCases.count == 11)
}

@Test("R6: valid hosts accepted", arguments: ["192.168.1.5", "10.0.0.1", "fe80::1", "::1"])
func validHosts(h: String) { #expect(ADB.isValidHost(h)) }

@Test("R6: invalid hosts rejected", arguments: ["-H", "1.2.3", "foo;rm", "", "1.2.3.4:5555", "tv.local"])
func invalidHosts(h: String) { #expect(!ADB.isValidHost(h)) }

@Test("R6: connect with invalid host fails without calling adb")
func connectInvalidHost() async {
    let f = Fake()
    let r = await f.adb.connect("-H")
    #expect(r == .failed("invalid host"))
    #expect(f.recorded.isEmpty)
}

@Test("R3: connected + get-state device => .connected")
func connectOK() async {
    let f = Fake(["connected to 192.168.1.5:5555\n", "device\n"])
    #expect(await f.adb.connect("192.168.1.5") == .connected)
    #expect(f.recorded == [["connect", "192.168.1.5:5555"], ["-s", "192.168.1.5:5555", "get-state"]])
}

@Test("R3: already connected counts as connected")
func connectAlready() async {
    let f = Fake(["already connected to 192.168.1.5:5555", "device"])
    #expect(await f.adb.connect("192.168.1.5") == .connected)
}

@Test("R3: get-state unauthorized => .unauthorized")
func connectUnauthorizedState() async {
    let f = Fake(["connected to 192.168.1.5:5555", "error: device unauthorized.\n"])
    #expect(await f.adb.connect("192.168.1.5") == .unauthorized)
}

@Test("R3: failed to authenticate => .unauthorized")
func connectAuthFail() async {
    let f = Fake(["failed to authenticate to 192.168.1.5:5555"])
    #expect(await f.adb.connect("192.168.1.5") == .unauthorized)
}

@Test("R7: connection refused => .failed with trimmed output")
func connectRefused() async {
    let f = Fake(["failed to connect to '192.168.1.5:5555': Connection refused\n"])
    #expect(await f.adb.connect("192.168.1.5") == .failed("failed to connect to '192.168.1.5:5555': Connection refused"))
    #expect(f.recorded.count == 1)
}

@Test("R7: unexpected get-state => .failed")
func connectOddState() async {
    let f = Fake(["connected to 192.168.1.5:5555", "offline\n"])
    #expect(await f.adb.connect("192.168.1.5") == .failed("offline"))
}

@Test("R7: thrown error => .failed(localizedDescription)")
func connectThrows() async {
    #expect(await Fake(error: Boom()).adb.connect("192.168.1.5") == .failed("boom"))
}

@Test("R6: IPv6 serial is bracketed")
func ipv6Serial() async throws {
    let f = Fake()
    try await f.adb.press(.home, host: "fe80::1")
    #expect(f.recorded == [["-s", "[fe80::1]:5555", "shell", "input", "keyevent", "3"]])
}

@Test("R4: press sends keyevent with code")
func pressSends() async throws {
    let f = Fake()
    try await f.adb.press(.volumeUp, host: "192.168.1.5")
    #expect(f.recorded == [["-s", "192.168.1.5:5555", "shell", "input", "keyevent", "24"]])
}

@Test("R6: press with invalid host throws and does not call adb")
func pressInvalid() async {
    let f = Fake()
    await #expect(throws: (any Error).self) { try await f.adb.press(.home, host: "-H") }
    #expect(f.recorded.isEmpty)
}

@Test("R7: press output containing error throws with the output")
func pressError() async {
    let f = Fake(["error: device '192.168.1.5:5555' not found"])
    await #expect(throws: (any Error).self) { try await f.adb.press(.home, host: "192.168.1.5") }
    do { try await f.adb.press(.home, host: "192.168.1.5") } catch {
        #expect(error.localizedDescription.contains("not found"))
    }
}

private let hasAdb = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
    NSString("~/Library/Android/sdk/platform-tools/adb").expandingTildeInPath]
    .contains { FileManager.default.isExecutableFile(atPath: $0) }

@Test("R3: live runner executes adb version", .enabled(if: hasAdb))
func liveVersion() async throws {
    #expect(try await ADB.live.run(["version"]).contains("Android Debug Bridge"))
}

@Test("R13-R16: state runs one shell call and parses the output")
func stateCall() async throws {
    let f = Fake(["  mWakefulness=Awake\n[V] volume is 7 in range [0..100]"])
    let s = try await f.adb.state(host: "192.168.1.5")
    #expect(f.recorded == [["-s", "192.168.1.5:5555", "shell", ADB.stateCommand]])
    #expect(s.awake == true && s.volume == 7)
}

@Test("R6: state with invalid host throws without calling adb")
func stateInvalidHost() async {
    let f = Fake()
    await #expect(throws: ADBError.self) { try await f.adb.state(host: "-H") }
    #expect(f.recorded.isEmpty)
}

@Test("R18: 'No route to host' restarts the adb server and retries connect once")
func connectSelfHeals() async {
    let f = Fake(["failed to connect to '192.168.1.5:5555': No route to host", "", "connected to 192.168.1.5:5555", "device"])
    #expect(await f.adb.connect("192.168.1.5") == .connected)
    #expect(f.recorded.map(\.first) == ["connect", "kill-server", "connect", "-s"])
}

@Test("R18: still unreachable after restart => failed, no endless retries")
func connectSelfHealGivesUp() async {
    let noRoute = "failed to connect to '192.168.1.5:5555': No route to host"
    let f = Fake([noRoute, "", noRoute])
    #expect(await f.adb.connect("192.168.1.5") == .failed(noRoute))
    #expect(f.recorded.count == 3)
}

@Test("R22, R26: a hung process is terminated after the timeout and reported as an error")
func execTimesOut() async {
    let start = ContinuousClock.now
    await #expect(throws: ADBError.self) { try await ADB.exec("/bin/sleep", ["10"], timeout: .milliseconds(300)) }
    #expect(ContinuousClock.now - start < .seconds(2))
}

@Test("R26: real adb 37 failures don't say 'error' but still throw", arguments: ["adb: device '192.168.1.5:5555' not found\n", "adb: device offline"])
func pressErrorWithoutTheWord(out: String) async {
    await #expect(throws: ADBError.self) { try await Fake([out]).adb.press(.home, host: "192.168.1.5") }
}

@Test("R29: state output with nothing recognisable throws")
func stateUnreadable() async {
    await #expect(throws: ADBError.self) { try await Fake(["adb: device '192.168.1.5:5555' not found"]).adb.state(host: "192.168.1.5") }
}

private let unauthorized = "error: device unauthorized.\nThis adb server's $ADB_VENDOR_KEYS is not set"

@Test("R39: a stale unauthorized connection is reopened once so the TV asks again")
func connectAsksAgain() async {
    let f = Fake(["already connected to 192.168.1.5:5555", unauthorized, "disconnected 192.168.1.5:5555", "failed to authenticate to 192.168.1.5:5555"])
    #expect(await f.adb.connect("192.168.1.5") == .unauthorized)
    #expect(f.recorded.map(\.first) == ["connect", "-s", "disconnect", "connect"])
    #expect(f.recorded[2] == ["disconnect", "192.168.1.5:5555"])
}

@Test("R39: the reopened connection can succeed")
func connectAsksAgainOK() async {
    let f = Fake(["already connected to 192.168.1.5:5555", unauthorized, "", "connected to 192.168.1.5:5555", "device"])
    #expect(await f.adb.connect("192.168.1.5") == .connected)
}
