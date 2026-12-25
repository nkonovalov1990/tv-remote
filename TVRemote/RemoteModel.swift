import Foundation
import Observation

enum Tab: String { case media, nav }

@Observable @MainActor
final class RemoteModel {
    var host: String {
        didSet {
            let t = host.trimmingCharacters(in: .whitespacesAndNewlines) // R25
            if t != host { host = t; return }
            if host == defaults.string(forKey: "host") ?? "" { return }
            defaults.set(host, forKey: "host")
            disconnect("Не подключено") // R28
        }
    }
    var tab: Tab { didSet { defaults.set(tab.rawValue, forKey: "tab") } }
    var status = "Не подключено"
    var isConnected = false
    var tv: TVState?
    @ObservationIgnored private let adb: ADB
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var last: Task<Bool, Never>?
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var lastPoll = 0
    @ObservationIgnored private var appliedPoll = 0
    @ObservationIgnored private var failedPolls = 0
    var isBusy: Bool { inFlight > 0 } // R21: ContentView drops key auto-repeat while true
    var isBacklogged: Bool { inFlight > 1 } // R35: ContentView drops held volume presses while true

    init(adb: ADB = .live, defaults: UserDefaults = .standard) {
        self.adb = adb
        self.defaults = defaults
        host = defaults.string(forKey: "host") ?? ""
        tab = defaults.string(forKey: "tab").flatMap(Tab.init) ?? .media
    }

    func connectIfSaved() async {
        if ADB.isValidHost(host) { await connect() }
    }

    func connect() async {
        guard ADB.isValidHost(host) else { disconnect("Неверный IP"); return }
        disconnect("Подключение…")
        attempt += 1
        let (target, mine) = (host, attempt)
        let result = await adb.connect(target)
        guard target == host, mine == attempt else { return } // R28: only the latest attempt counts
        switch result {
        case .connected: connected()
        case .unauthorized: disconnect(Self.authHint)
        case .failed(let m): disconnect(Self.error(m))
        }
    }

    private func connected() {
        status = "Подключено"
        isConnected = true
        attempt += 1 // a press that got through outranks a connect still pending
        failedPolls = 0
    }

    private func disconnect(_ why: String) {
        status = why
        isConnected = false
        tv = nil
        appliedPoll = lastPoll // polls in flight belong to the old connection
    }

    // R17, R29: one failed poll only blanks the extras, two in a row mean the TV is gone.
    func refresh() async {
        guard isConnected else { return }
        let target = host
        lastPoll += 1
        let poll = lastPoll
        let result: Result<TVState, any Error>
        do { result = .success(try await adb.state(host: target)) } catch { result = .failure(error) }
        guard isConnected, target == host, poll > appliedPoll else { return } // R28, R34
        appliedPoll = poll
        switch result {
        case .success(let state):
            tv = state
            failedPolls = 0
        case .failure(let error):
            tv = nil
            appliedPoll = lastPoll // overlapping polls fail together: count one glitch once
            failedPolls += 1
            if failedPolls >= 2 { disconnect(Self.error(error.localizedDescription)) }
        }
    }

    // Each press awaits the previous one so rapid taps reach the TV in order.
    func press(_ key: Key) async {
        let prev = last
        inFlight += 1
        let t = Task {
            defer { inFlight -= 1 }
            _ = await prev?.value
            let target = host
            do {
                try await adb.press(key, host: target)
                if target == host, !isConnected { connected() } // R30
                return true
            } catch {
                if target == host { disconnect(Self.error(error.localizedDescription)) }
                return false
            }
        }
        last = t
        // Refresh outside the chain so a ~0.4 s poll never delays the next keyevent.
        if await t.value { await refresh() }
    }
}

extension RemoteModel {
    nonisolated static let localNetworkHint = "macOS блокирует локальную сеть: Настройки → Конфиденциальность и безопасность → Локальная сеть → включите TV Remote"
    // R19: deep link to System Settings › Privacy & Security › Local Network.
    nonisolated static let localNetworkSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    nonisolated static let authHint = "Разрешите отладку на экране ТВ (лучше «Всегда разрешать»), затем откройте пульт снова"

    // R11: EHOSTUNREACH while the TV answers ping = macOS Local Network privacy blocking adb.
    static func error(_ m: String) -> String {
        if m.contains("unauthorized") { return authHint } // R40
        return m.contains("No route to host") ? localNetworkHint : "Ошибка: \(m)"
    }
}
