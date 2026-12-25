import Foundation
import Observation

struct ThermostatState: Equatable {
    /// Temperatures are in tenths of a degree, as the device counts them.
    var on: Bool, target: Int, current: Int, mode: String, locked: Bool
    var schedule: Bool { mode == Self.program }
    static let program = "program"
}

extension ThermostatState {
    init?(_ dps: [String: DP]) {
        guard case .bool(let on)? = dps["1"], case .int(let target)? = dps["2"], case .int(let current)? = dps["3"] else { return nil }
        let mode = if case .string(let m)? = dps["4"] { m } else { "" }
        self.init(on: on, target: target, current: current, mode: mode, locked: dps["8"] == .bool(true))
    }
}

@Observable @MainActor
final class Thermostat {
    private(set) var problem: String?
    private var dps: [String: DP]?
    var state: ThermostatState? { dps.flatMap(ThermostatState.init) }
    @ObservationIgnored private let tuya: Tuya
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var pending: [String: DP] = [:]
    @ObservationIgnored private var busy = false

    init(tuya: Tuya = .live, defaults: UserDefaults = .standard) {
        self.tuya = tuya
        self.defaults = defaults
    }

    /// R51: readings from the last time the remote was open are not a base for new presses.
    func reset() {
        dps = nil
        problem = nil
    }

    /// Sends what was pressed, if anything, and reads the thermostat. Presses made meanwhile go out in the next round (R48).
    func sync() async {
        guard !busy else { return }
        busy = true
        // Own task: closing the popover cancels the caller, not a write under way.
        await Task {
            defer { busy = false }
            repeat {
                let sent = pending
                pending = [:]
                do {
                    let reply = try await tuya.run(sent)
                    guard let real = ThermostatState(reply) else { throw TuyaError.offline }
                    if !real.schedule, !real.mode.isEmpty { defaults.set(real.mode, forKey: "thermostatMode") } // R50
                    // The device may answer before it has applied the change; the next poll shows the truth (R49).
                    dps = reply.merging(sent) { $1 }.merging(pending) { $1 }
                    problem = nil
                } catch {
                    pending = [:]
                    dps = nil
                    problem = if case TuyaError.noKey = error { "Нет ключа: ~/thermostat/device.json" } else { "Термостат не отвечает" }
                }
            } while !pending.isEmpty
        }.value
    }

    private func set(_ dp: String, _ value: DP) async {
        guard dps != nil else { return }
        dps?[dp] = value
        pending[dp] = value
        await sync()
    }

    /// R43: half a degree, 5–35°; a target set outside that range on the device moves back without a jump.
    private func next(up: Bool) -> Int? {
        guard let s = state, s.on else { return nil }
        let t = up ? min(s.target + 5, max(350, s.target)) : max(s.target - 5, min(50, s.target))
        return t == s.target ? nil : t
    }

    func canStep(up: Bool) -> Bool { next(up: up) != nil }

    func step(up: Bool) async {
        if let t = next(up: up) { await set("2", .int(t)) }
    }

    func setSchedule(_ on: Bool) async {
        guard let s = state, s.on, s.schedule != on else { return }
        await set("4", .string(on ? ThermostatState.program : defaults.string(forKey: "thermostatMode") ?? "hot"))
    }

    func togglePower() async {
        if let s = state { await set("1", .bool(!s.on)) }
    }

    func toggleLock() async {
        if let s = state { await set("8", .bool(!s.locked)) }
    }

    static func degrees(_ tenths: Int) -> String { (tenths < 0 ? "-" : "") + "\(abs(tenths) / 10),\(abs(tenths) % 10)°" }
}
