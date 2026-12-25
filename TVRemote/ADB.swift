import Foundation
import Network

struct ADBError: LocalizedError {
    var errorDescription: String?
}

enum ConnectResult: Equatable, Sendable { case connected, unauthorized, failed(String) }

struct ADB: Sendable {
    /// Takes adb arguments (without the binary), returns combined stdout+stderr.
    var run: @Sendable ([String]) async throws -> String

    // R6: host goes into argv, so accept only literal IPs (rejects "-H", shell junk, hostnames).
    static func isValidHost(_ s: String) -> Bool {
        // IPv4Address("1.2.3") succeeds (inet_aton shorthand), so insist on 4 octets.
        (IPv4Address(s) != nil && s.split(separator: ".", omittingEmptySubsequences: false).count == 4) || IPv6Address(s) != nil
    }

    private func serial(_ host: String) -> String {
        host.contains(":") ? "[\(host)]:5555" : "\(host):5555"
    }

    func connect(_ host: String, askAgain: Bool = true) async -> ConnectResult {
        guard Self.isValidHost(host) else { return .failed("invalid host") }
        do {
            // adb connect exits 0 even on failure, so parse the text.
            var out = try await run(["connect", serial(host)]).trimmingCharacters(in: .whitespacesAndNewlines)
            // R18: a server orphaned by a quit app instance loses Local Network access; respawn it from this app once.
            if out.contains("No route to host") {
                _ = try await run(["kill-server"])
                out = try await run(["connect", serial(host)]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if out.contains("failed to authenticate") { return .unauthorized }
            guard out.contains("connected to"),
                  !["failed", "unable", "cannot"].contains(where: out.contains) else { return .failed(out) }
            // "connected" is also printed before the TV has accepted the RSA key.
            let state = try await run(["-s", serial(host), "get-state"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if state == "device" { return .connected }
            guard state.contains("unauthorized") else { return .failed(state) }
            // R39: adb keeps the refused connection open; only a new one makes the TV check the key again.
            guard askAgain, out.contains("already connected") else { return .unauthorized }
            _ = try await run(["disconnect", serial(host)])
            return await connect(host, askAgain: false)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func press(_ key: Key, host: String) async throws {
        guard Self.isValidHost(host) else { throw ADBError(errorDescription: "invalid host") }
        let out = try await run(["-s", serial(host), "shell", "input", "keyevent", "\(key.rawValue)"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // R26: keyevent prints nothing on success, and adb failures don't always say "error".
        if !out.isEmpty { throw ADBError(errorDescription: out) }
    }

    // `grep -m1` makes the dumps print "Broken pipe" noise, and PlaybackState contains "error=", so only output with nothing recognisable is an error (R29).
    static let stateCommand = [
        "dumpsys power | grep -m1 mWakefulness=",
        "dumpsys window | grep -m1 mCurrentFocus",
        "cmd media_session volume --stream 3 --get",
        "dumpsys media_session | grep -E 'package=|state=PlaybackState|metadata:'",
    ].joined(separator: "; ")

    func state(host: String) async throws -> TVState {
        guard Self.isValidHost(host) else { throw ADBError(errorDescription: "invalid host") }
        let out = try await run(["-s", serial(host), "shell", Self.stateCommand])
        let state = TVState(parsing: out)
        if state == TVState() { throw ADBError(errorDescription: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return state
    }

    static let live = ADB { args in
        let candidates = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                          NSString("~/Library/Android/sdk/platform-tools/adb").expandingTildeInPath]
        guard let bin = candidates.first(where: FileManager.default.isExecutableFile) else {
            throw ADBError(errorDescription: "adb not found — brew install android-platform-tools")
        }
        return try await exec(bin, args)
    }

    // R22: a hung adb is terminated after `timeout` so the press queue keeps moving.
    static func exec(_ bin: String, _ args: [String], timeout: Duration = .seconds(5)) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            let pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = args
            p.standardOutput = pipe
            p.standardError = pipe
            // shortcut: output is read after exit; fine for tiny adb output, would deadlock past the 64KB pipe buffer.
            p.terminationHandler = { p in
                if p.terminationReason == .uncaughtSignal { cont.resume(throwing: ADBError(errorDescription: "ТВ не отвечает")); return } // R26
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                cont.resume(returning: String(decoding: data, as: UTF8.self))
            }
            do { try p.run() } catch { cont.resume(throwing: error); return }
            Task {
                try? await Task.sleep(for: timeout)
                if p.isRunning { p.terminate() }
            }
        }
    }
}
