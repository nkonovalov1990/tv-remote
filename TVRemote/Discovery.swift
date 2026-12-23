import Foundation
import Network
import Observation

struct TV: Identifiable, Hashable {
    let name: String
    let host: String
    var id: String { name }
}

@Observable @MainActor
final class Discovery {
    var tvs: [TV] = []
    @ObservationIgnored private var browser: NWBrowser?

    nonisolated static func hostString(_ h: NWEndpoint.Host) -> String? {
        switch h {
        case .ipv4(let a): "\(a)".split(separator: "%").first.map(String.init)
        case .ipv6(let a): "\(a)".split(separator: "%").first.map(String.init)
        default: nil
        }
    }

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_androidtvremote2._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() } // queue is .main
        }
        b.start(queue: .main)
        browser = b
    }

    // R31: also called when the popover opens, since a new IP alone may not fire the browser's handler.
    func refresh() {
        var names: Set<String> = []
        for r in browser?.browseResults ?? [] {
            guard case .service(let name, _, _, _) = r.endpoint else { continue }
            names.insert(name)
            resolve(name, r.endpoint)
        }
        tvs.removeAll { !names.contains($0.name) }
    }

    func found(_ tv: TV) {
        if let i = tvs.firstIndex(where: { $0.name == tv.name }) { tvs[i] = tv } else { tvs.append(tv) }
    }

    // Connecting is the simplest way to turn a Bonjour service into an IP.
    private func resolve(_ name: String, _ endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let c = NWConnection(to: endpoint, using: params)
        c.stateUpdateHandler = { [weak self] state in
            if case .failed = state { c.cancel() } // R23: don't leak connections to unresponsive TVs
            if case .waiting = state { c.cancel() }
            guard case .ready = state else { return }
            let host: String? = if case .hostPort(let h, _) = c.currentPath?.remoteEndpoint { Self.hostString(h) } else { nil }
            c.cancel()
            guard let host else { return }
            MainActor.assumeIsolated { self?.found(TV(name: name, host: host)) }
        }
        c.start(queue: .main)
    }
}
