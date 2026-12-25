// Covers R42, R43 (target, step, limits), R45 (offline), R48 (coalescing), R49 (truth from the device), R50 (schedule), R51 (reset).
import Testing
import Foundation
import Synchronization
@testable import TVRemote

/// A thermostat that remembers what it was told, except data points it refuses.
private final class FakeThermostat: Sendable {
    let dps: Mutex<[String: DP]>
    let writes = Mutex<[[String: DP]]>([])
    let down = Mutex(false)
    let delay: Duration, refuses: String?
    init(_ change: [String: DP] = [:], delay: Duration = .zero, refuses: String? = nil) {
        dps = Mutex(["1": .bool(true), "2": .int(225), "3": .int(213), "4": .string("hot"), "8": .bool(false)].merging(change) { $1 })
        self.delay = delay; self.refuses = refuses
    }
    var tuya: Tuya {
        Tuya { sent in
            try await Task.sleep(for: self.delay)
            if self.down.withLock({ $0 }) { throw TuyaError.offline }
            if !sent.isEmpty { self.writes.withLock { $0.append(sent) } }
            return self.dps.withLock { d in
                for (k, v) in sent where k != self.refuses { d[k] = v }
                return d
            }
        }
    }
    var written: [[String: DP]] { writes.withLock { $0 } }
}

@MainActor private func loaded(_ f: FakeThermostat, _ d: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!) async -> Thermostat {
    let t = Thermostat(tuya: f.tuya, defaults: d)
    await t.sync()
    return t
}

@MainActor @Test("R42: shows the target and the current temperature")
func thermostatReads() async {
    let t = await loaded(FakeThermostat())
    #expect(t.state == .init(on: true, target: 225, current: 213, mode: "hot", locked: false))
    #expect(Thermostat.degrees(225) == "22,5°" && Thermostat.degrees(5) == "0,5°" && Thermostat.degrees(-5) == "-0,5°")
}

@MainActor @Test("R43: a step is half a degree and stops at 5 and 35", arguments: [
    (225, 230, 220), (50, 55, 50), (350, 350, 345), (348, 350, 343), (400, 400, 395), (30, 35, 30),
])
func thermostatSteps(from: Int, up: Int, down: Int) async {
    let a = await loaded(FakeThermostat(["2": .int(from)])), b = await loaded(FakeThermostat(["2": .int(from)]))
    #expect(a.canStep(up: true) == (up != from) && a.canStep(up: false) == (down != from))
    await a.step(up: true); await b.step(up: false)
    #expect(a.state?.target == up && b.state?.target == down)
}

@MainActor @Test("R45: switched off means no steps and no mode changes, but it can be switched on")
func thermostatOff() async {
    let f = FakeThermostat(["1": .bool(false)]), t = await loaded(f)
    await t.step(up: true); await t.setSchedule(true)
    #expect(f.written.isEmpty && !t.canStep(up: true))
    await t.togglePower()
    #expect(f.written == [["1": .bool(true)]] && t.state?.on == true)
}

@MainActor @Test("R45: a lost thermostat shows the problem, not old numbers, and recovers")
func thermostatOffline() async {
    let f = FakeThermostat(), t = await loaded(f)
    f.down.withLock { $0 = true }
    await t.step(up: true)
    #expect(t.state == nil && t.problem == "Термостат не отвечает")
    f.down.withLock { $0 = false }
    await t.sync()
    #expect(t.state?.target == 225 && t.problem == nil && f.written.isEmpty) // the lost press isn't replayed later
}

@MainActor @Test("R45: a reply without the main values counts as no answer")
func thermostatNonsense() async {
    let t = Thermostat(tuya: Tuya { _ in ["8": .bool(true)] }, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    await t.sync()
    #expect(t.state == nil && t.problem == "Термостат не отвечает")
}

@MainActor @Test("R48: fast presses show at once and are sent as one last value")
func thermostatCoalesces() async throws {
    let f = FakeThermostat(delay: .milliseconds(100)), t = await loaded(f)
    let tasks = (1...6).map { _ in Task { await t.step(up: true) } }
    try await Task.sleep(for: .milliseconds(50))
    #expect(t.state?.target == 255)
    for x in tasks { await x.value }
    for _ in 0..<50 where f.written.last != ["2": .int(255)] { try await Task.sleep(for: .milliseconds(20)) }
    #expect(f.written.count <= 2)
}

@MainActor @Test("R48: closing the remote during a request doesn't lose the press", .timeLimit(.minutes(1)))
func thermostatSurvivesClose() async throws {
    let f = FakeThermostat(delay: .milliseconds(100)), t = await loaded(f)
    let poll = Task { await t.sync() }
    try await Task.sleep(for: .milliseconds(30))
    await t.step(up: true) // joins the poll in flight
    poll.cancel()
    try await Task.sleep(for: .milliseconds(400))
    #expect(f.written == [["2": .int(230)]])
}

@MainActor @Test("R49: a change the thermostat refused is rolled back by the next poll")
func thermostatRefuses() async {
    let f = FakeThermostat(refuses: "4"), t = await loaded(f)
    await t.setSchedule(true)
    #expect(t.state?.schedule == true)
    await t.sync()
    #expect(t.state?.schedule == false)
}

@MainActor @Test("R50: leaving the schedule returns to the mode before it, also after a restart")
func thermostatSchedule() async {
    let d = UserDefaults(suiteName: UUID().uuidString)!
    let f = FakeThermostat(["4": .string("cold")]), t = await loaded(f, d)
    await t.setSchedule(false) // already manual: nothing to send
    await t.setSchedule(true)
    let again = await loaded(f, d)
    await again.setSchedule(false)
    #expect(f.written == [["4": .string("program")], ["4": .string("cold")]])
    let fresh = FakeThermostat(["4": .string("program")])
    await loaded(fresh).setSchedule(false)
    #expect(fresh.written == [["4": .string("hot")]])
}

@MainActor @Test("R44: the lock toggles")
func thermostatLock() async {
    let f = FakeThermostat(), t = await loaded(f)
    await t.toggleLock()
    #expect(f.written == [["8": .bool(true)]] && t.state?.locked == true)
}

@MainActor @Test("R51: reopening forgets old readings, so a press can't start from them")
func thermostatReset() async {
    let f = FakeThermostat(), t = await loaded(f)
    t.reset()
    await t.step(up: true)
    #expect(t.state == nil && f.written.isEmpty)
}

@MainActor @Test("R51: reopening during a slow request forgets old readings too")
func thermostatResetWhileBusy() async throws {
    let f = FakeThermostat(delay: .milliseconds(100)), t = await loaded(f)
    let poll = Task { await t.sync() }
    try await Task.sleep(for: .milliseconds(30))
    t.reset()
    #expect(t.state == nil)
    await t.step(up: true)
    await poll.value
    #expect(t.state?.target == 225 && f.written.isEmpty)
}

@MainActor @Test("R50: a reply without a mode doesn't replace the remembered one")
func thermostatNoMode() async {
    let d = UserDefaults(suiteName: UUID().uuidString)!
    _ = await loaded(FakeThermostat(["4": .string("cold")]), d)
    _ = await loaded(FakeThermostat(["4": .int(1)]), d)
    let f = FakeThermostat(["4": .string("program")])
    await loaded(f, d).setSchedule(false)
    #expect(f.written == [["4": .string("cold")]])
}
