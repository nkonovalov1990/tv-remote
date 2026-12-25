// Covers R1 (host persistence), R3 (connect -> status), R7 (error -> status), R9 (tab persistence), R10 (connectIfSaved, isConnected), R11 (Local Network hint), R17 (refresh), R20 (press failure disconnects), R21 (isBusy), R25 (host trim), R26, R28-R30, R34 (truthful connection state), R35 (isBacklogged), R40 (authorization hint).
import Testing
import Foundation
import Synchronization
@testable import TVRemote

@MainActor
private func make(_ f: Fake, _ d: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!) -> RemoteModel {
    RemoteModel(adb: f.adb, defaults: d)
}

@MainActor @Test("R1: host persists across model instances")
func hostPersists() {
    let d = UserDefaults(suiteName: UUID().uuidString)!
    #expect(make(Fake(), d).host == "")
    make(Fake(), d).host = "192.168.1.5"
    #expect(make(Fake(), d).host == "192.168.1.5")
}

@MainActor @Test("R3: initial status")
func initialStatus() { #expect(make(Fake()).status == "Не подключено") }

@MainActor @Test("R3: connect success => Подключено")
func modelConnectOK() async {
    let m = make(Fake(["connected to 1.1.1.1:5555", "device"]))
    m.host = "192.168.1.5"
    await m.connect()
    #expect(m.status == "Подключено")
}

@MainActor @Test("R3: connect unauthorized => prompt to allow on TV")
func modelUnauthorized() async {
    let m = make(Fake(["failed to authenticate to 192.168.1.5:5555"]))
    m.host = "192.168.1.5"
    await m.connect()
    #expect(m.status == RemoteModel.authHint)
}

@MainActor @Test("R3: invalid IP => Неверный IP")
func modelInvalid() async {
    let f = Fake()
    let m = make(f)
    m.host = "nope"
    await m.connect()
    #expect(m.status == "Неверный IP")
    #expect(f.recorded.isEmpty)
}

@MainActor @Test("R7: connect failure => Ошибка: output")
func modelFailed() async {
    let m = make(Fake(["failed to connect to '192.168.1.5:5555'"]))
    m.host = "192.168.1.5"
    await m.connect()
    #expect(m.status == "Ошибка: failed to connect to '192.168.1.5:5555'")
}

@MainActor @Test("R7: press error => Ошибка: message")
func modelPressError() async {
    let m = make(Fake(["error: closed"]))
    m.host = "192.168.1.5"
    await m.press(.home)
    #expect(m.status == "Ошибка: error: closed")
}

@MainActor @Test("R4, R30: press success sends the key and means connected")
func pressOK() async {
    let f = Fake()
    let m = make(f)
    m.host = "192.168.1.5"
    await m.press(.home)
    #expect(m.status == "Подключено" && m.isConnected)
    #expect(f.recorded.first == ["-s", "192.168.1.5:5555", "shell", "input", "keyevent", "3"])
}

@MainActor @Test("R4: rapid presses reach adb in call order")
func pressesAreOrdered() async {
    let seen = Mutex<[String]>([])
    let n = Mutex(0)
    let adb = ADB { args in
        let i = n.withLock { $0 += 1; return $0 }
        if i == 1 { try await Task.sleep(for: .milliseconds(200)) } // first call is slowest
        if args.contains("keyevent") { seen.withLock { $0.append(args.last!) } }
        return ""
    }
    let m = RemoteModel(adb: adb, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    let a = Task { await m.press(.up) }
    let b = Task { await m.press(.down) }
    await a.value; await b.value
    #expect(seen.withLock { $0 } == ["19", "20"])
}

@MainActor @Test("R9: tab defaults to media and persists")
func tabPersists() {
    let d = UserDefaults(suiteName: UUID().uuidString)!
    #expect(make(Fake(), d).tab == .media)
    make(Fake(), d).tab = .nav
    #expect(make(Fake(), d).tab == .nav)
}

@MainActor @Test("R10: connectIfSaved with valid saved host connects")
func connectIfSavedValid() async {
    let f = Fake(["connected to 192.168.1.5:5555", "device"])
    let m = make(f)
    m.host = "192.168.1.5"
    await m.connectIfSaved()
    #expect(m.status == "Подключено")
    #expect(m.isConnected)
    #expect(f.recorded.count == 2)
}

@MainActor @Test("R10: connectIfSaved without valid host does nothing")
func connectIfSavedInvalid() async {
    for h in ["", "nope"] {
        let f = Fake()
        let m = make(f)
        m.host = h
        await m.connectIfSaved()
        #expect(m.status == "Не подключено")
        #expect(!m.isConnected)
        #expect(f.recorded.isEmpty)
    }
}

@MainActor @Test("R10: failed connect leaves isConnected false")
func notConnectedOnFailure() async {
    let m = make(Fake(["failed to connect to '192.168.1.5:5555'"]))
    m.host = "192.168.1.5"
    await m.connect()
    #expect(!m.isConnected)
}

private let localNetworkHint = RemoteModel.localNetworkHint

@MainActor @Test("R11: 'No route to host' on connect => Local Network hint")
func connectNoRouteHint() async {
    let m = make(Fake(["failed to connect to '192.168.1.5:5555': No route to host"]))
    m.host = "192.168.1.5"
    await m.connect()
    #expect(m.status == localNetworkHint)
}

@MainActor @Test("R11: 'No route to host' on press => Local Network hint")
func pressNoRouteHint() async {
    let m = make(Fake(["error: device '192.168.1.5:5555' not found; No route to host"]))
    m.host = "192.168.1.5"
    await m.press(.ok)
    #expect(m.status == localNetworkHint)
}

private let stateOut = "  mWakefulness=Awake\n[V] volume is 9 in range [0..100]"

@MainActor private func connected(_ outputs: [String]) async -> (RemoteModel, Fake) {
    let f = Fake(["connected to 192.168.1.5:5555", "device"] + outputs)
    let m = make(f)
    m.host = "192.168.1.5"
    await m.connect()
    return (m, f)
}

@MainActor @Test("R17: refresh is skipped when not connected")
func refreshSkipped() async {
    let f = Fake()
    let m = make(f)
    m.host = "192.168.1.5"
    await m.refresh()
    #expect(f.recorded.isEmpty && m.tv == nil)
}

@MainActor @Test("R17: refresh sets tv")
func refreshSetsTV() async {
    let (m, _) = await connected([stateOut])
    await m.refresh()
    #expect(m.tv?.volume == 9)
}

@MainActor @Test("R17: refresh error clears tv but leaves status and connection alone")
func refreshErrorKeepsStatus() async {
    let calls = Mutex(0)
    let adb = ADB { args in
        if args.contains("shell") { throw Boom() }
        return calls.withLock { $0 += 1; return $0 } == 1 ? "connected to 192.168.1.5:5555" : "device"
    }
    let m = RemoteModel(adb: adb, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    await m.connect()
    m.tv = TVState(volume: 1)
    await m.refresh()
    #expect(m.tv == nil)
    #expect(m.status == "Подключено" && m.isConnected)
}

@MainActor @Test("R17: successful press triggers a state refresh right after the keyevent")
func pressRefreshes() async {
    let (m, f) = await connected(["", stateOut])
    await m.press(.volumeUp)
    #expect(f.recorded.count == 4)
    #expect(f.recorded[2].last == "24")
    #expect(f.recorded[3].last == ADB.stateCommand)
    #expect(m.tv?.volume == 9)
}

@MainActor @Test("R17: the state refresh after a press does not hold back the next keyevent")
func refreshDoesNotDelayNextPress() async {
    let start = ContinuousClock.now
    let downAt = Mutex<Duration?>(nil)
    let adb = ADB { args in
        if args.last == ADB.stateCommand { try await Task.sleep(for: .milliseconds(400)) }
        if args.last == "20" { downAt.withLock { $0 = ContinuousClock.now - start } }
        return args.first == "connect" ? "connected to 192.168.1.5:5555" : (args.last == "get-state" ? "device" : "")
    }
    let m = RemoteModel(adb: adb, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    await m.connect()
    let a = Task { await m.press(.up) }
    let b = Task { await m.press(.down) }
    await a.value; await b.value
    #expect(downAt.withLock { $0 }! < .milliseconds(300))
}

@MainActor @Test("R20: failed press drops isConnected so the error is shown")
func pressFailureDisconnects() async {
    let (m, _) = await connected(["error: device '192.168.1.5:5555' not found"])
    #expect(m.isConnected)
    await m.press(.home)
    #expect(!m.isConnected)
    #expect(m.status.hasPrefix("Ошибка:"))
}

@MainActor @Test("R21, R35: isBusy with a press in flight, isBacklogged with two, neither after")
func busyWhilePressing() async throws {
    let adb = ADB { _ in try await Task.sleep(for: .milliseconds(200)); return "" }
    let m = RemoteModel(adb: adb, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    #expect(!m.isBusy)
    let t = Task { await m.press(.down) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(m.isBusy && !m.isBacklogged)
    let u = Task { await m.press(.down) }
    try await Task.sleep(for: .milliseconds(20))
    #expect(m.isBacklogged)
    await t.value; await u.value
    #expect(!m.isBusy && !m.isBacklogged)
}

@MainActor @Test("R25: host is trimmed of whitespace and newlines, and saved trimmed")
func hostTrimmed() {
    let d = UserDefaults(suiteName: UUID().uuidString)!
    let m = make(Fake(), d)
    m.host = "192.168.1.5 \n"
    #expect(m.host == "192.168.1.5")
    #expect(d.string(forKey: "host") == "192.168.1.5")
}

private let gone = "adb: device '192.168.1.5:5555' not found"

@MainActor @Test("R26, R28: a lost TV on press shows the error and drops the old TV's data")
func pressLostTV() async {
    let (m, _) = await connected([gone])
    m.tv = TVState(app: "com.netflix.ninja")
    await m.press(.home)
    #expect(!m.isConnected && m.tv == nil)
    #expect(m.status == "Ошибка: \(gone)")
}

@MainActor @Test("R28: changing the host drops the connection; re-entering the same one doesn't")
func hostChangeDisconnects() async {
    let (m, _) = await connected([stateOut])
    await m.refresh()
    m.host = "192.168.1.5 "
    #expect(m.isConnected && m.tv != nil)
    m.host = "192.168.1.6"
    #expect(!m.isConnected && m.tv == nil && m.status == "Не подключено")
}

@MainActor @Test("R28: a connect result for the previous host is ignored")
func staleConnectIgnored() async throws {
    let adb = ADB { args in
        if args.first == "connect" { try await Task.sleep(for: .milliseconds(200)); return "connected to 192.168.1.5:5555" }
        return "device"
    }
    let m = RemoteModel(adb: adb, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    let t = Task { await m.connect() }
    try await Task.sleep(for: .milliseconds(50))
    #expect(m.status == "Подключение…")
    m.host = "192.168.1.6"
    await t.value
    #expect(!m.isConnected && m.status == "Не подключено")
}

@MainActor @Test("R29: one failed poll is forgiven, two in a row disconnect")
func pollDetectsLostTV() async {
    let (m, _) = await connected([gone, stateOut, gone, gone])
    await m.refresh()
    #expect(m.isConnected && m.tv == nil)
    await m.refresh()
    await m.refresh()
    #expect(m.isConnected) // the success in between reset the count
    await m.refresh()
    #expect(!m.isConnected && m.status == "Ошибка: \(gone)")
}

@MainActor @Test("R30: a successful press after a failure restores the connection")
func pressRecovers() async {
    let (m, _) = await connected([gone, "", stateOut])
    await m.press(.home)
    #expect(!m.isConnected)
    await m.press(.home)
    #expect(m.isConnected && m.status == "Подключено" && m.tv?.volume == 9)
}

@MainActor @Test("R34: a slow older poll doesn't overwrite a newer one")
func olderPollIgnored() async throws {
    let n = Mutex(0)
    let adb = ADB { args in
        guard args.last == ADB.stateCommand else { return args.first == "connect" ? "connected to 192.168.1.5:5555" : "device" }
        let i = n.withLock { $0 += 1; return $0 }
        if i == 1 { try await Task.sleep(for: .milliseconds(200)) }
        return "volume is \(i) in range [0..100]"
    }
    let m = RemoteModel(adb: adb, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    await m.connect()
    let old = Task { await m.refresh() }
    try await Task.sleep(for: .milliseconds(50))
    await m.refresh()
    await old.value
    #expect(m.tv?.volume == 2)
}

/// Model whose Nth connect / Nth state poll is answered by the given closures.
@MainActor private func scripted(connect: @escaping @Sendable (Int) async throws -> String = { _ in "connected to 192.168.1.5:5555" },
                                 state: @escaping @Sendable (Int) async throws -> String = { _ in stateOut }) -> RemoteModel {
    let connects = Mutex(0), polls = Mutex(0)
    let m = RemoteModel(adb: ADB { args in
        if args.first == "connect" { return try await connect(connects.withLock { $0 += 1; return $0 }) }
        if args.last == ADB.stateCommand { return try await state(polls.withLock { $0 += 1; return $0 }) }
        return "device"
    }, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    m.host = "192.168.1.5"
    return m
}

@MainActor @Test("R28: an older connect that fails late doesn't undo a newer successful one")
func olderConnectIgnored() async throws {
    let m = scripted(connect: { n in
        if n == 1 { try await Task.sleep(for: .milliseconds(200)); throw Boom() }
        return "connected to 192.168.1.5:5555"
    })
    let old = Task { await m.connect() }
    try await Task.sleep(for: .milliseconds(50))
    await m.connect()
    await old.value
    #expect(m.isConnected && m.status == "Подключено")
}

@MainActor @Test("R28: a poll from before a reconnect or for another host is ignored", arguments: ["192.168.1.5", "192.168.1.6"])
func pollFromOldConnectionIgnored(newHost: String) async throws {
    let m = scripted(state: { _ in try await Task.sleep(for: .milliseconds(200)); return stateOut })
    await m.connect()
    let old = Task { await m.refresh() }
    try await Task.sleep(for: .milliseconds(50))
    m.host = newHost
    await m.connect()
    await old.value
    #expect(m.isConnected && m.tv == nil)
}

@MainActor @Test("R29: two overlapping polls failing in one glitch count once")
func overlappingFailuresCountOnce() async {
    let m = scripted(state: { _ in try await Task.sleep(for: .milliseconds(50)); return gone })
    await m.connect()
    let a = Task { await m.refresh() }
    let b = Task { await m.refresh() }
    await a.value; await b.value
    #expect(m.isConnected)
}

@MainActor @Test("R29: a reconnect starts the failure count from zero")
func reconnectResetsFailures() async {
    let m = scripted(state: { _ in gone })
    await m.connect()
    await m.refresh(); await m.refresh()
    #expect(!m.isConnected)
    await m.connect()
    await m.refresh()
    #expect(m.isConnected)
}

@MainActor @Test("R40: losing authorization on press or poll shows the hint, not adb's text")
func unauthorizedHint() async {
    let out = "adb: device unauthorized.\nThis adb server's $ADB_VENDOR_KEYS is not set"
    let (m, _) = await connected([out])
    await m.press(.home)
    #expect(!m.isConnected && m.status == RemoteModel.authHint)
    let (p, _) = await connected([out])
    await p.refresh(); await p.refresh()
    #expect(!p.isConnected && p.status == RemoteModel.authHint)
}
