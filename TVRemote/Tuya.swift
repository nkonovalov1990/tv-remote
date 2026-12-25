import CommonCrypto
import CryptoKit
import Foundation

/// Value of one Tuya data point.
enum DP: Codable, Equatable, Sendable {
    case bool(Bool), int(Int), string(String)

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else { self = .string((try? c.decode(String.self)) ?? "") } // a type we don't use must not break the rest
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        }
    }
}

enum TuyaError: Error { case offline, noKey }

/// Tuya local protocol 3.3 (ADR-0004).
struct Tuya: Sendable {
    /// Writes the given data points (none = only read) and returns what the device reports.
    var run: @Sendable ([String: DP]) async throws -> [String: DP]

    enum Command: UInt32 { case control = 7, query = 10 }
    private struct Device: Decodable { var id, key: String }

    static let live = Tuya { changes in
        let file = URL.homeDirectory.appending(path: "thermostat/device.json")
        guard let data = try? Data(contentsOf: file), let device = try? JSONDecoder().decode(Device.self, from: data) else { throw TuyaError.noKey }
        // Blocking sockets, so off the cooperative pool.
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async { cont.resume(with: Result { try talk(to: device, changes) }) }
        }
    }

    private static func talk(to device: Device, _ changes: [String: DP]) throws -> [String: DP] {
        let defaults = UserDefaults.standard, slot = "thermostatHost"
        return try reach(defaults.string(forKey: slot), writing: !changes.isEmpty) {
            let host = try find(device.id)
            defaults.set(host, forKey: slot)
            return host
        } ask: { try exchange($0, device, changes) }
    }

    static func reach(_ saved: String?, writing: Bool, find: () throws -> String, ask: (String) throws -> [String: DP]) throws -> [String: DP] {
        if let saved {
            do { return try ask(saved) } catch where !writing {} // R52: a failed write may have arrived, so never repeat it
        }
        return try ask(find()) // first run, or the router gave it a new IP
    }

    // MARK: Packets

    static func pack(_ command: Command, seq: UInt32, _ json: Data, key: Data) throws -> Data {
        guard var body = crypt(kCCEncrypt, json, key: key) else { throw TuyaError.noKey }
        if command == .control { body = Data("3.3".utf8) + Data(count: 12) + body }
        var d = Data()
        for v in [0x55AA, seq, command.rawValue, UInt32(body.count + 8)] { d.append(big: v) }
        d.append(body)
        d.append(big: crc32(d))
        d.append(big: 0xAA55)
        return d
    }

    /// Decrypted JSON of a whole packet; nil if it is empty, damaged or for another key.
    static func unpack(_ packet: Data, key: Data) -> Data? {
        let d = [UInt8](packet)
        guard d.count >= 24, bodyLength(d) == d.count - 16 else { return nil }
        var body = d[16..<(d.count - 8)]
        if body.starts(with: [0, 0, 0]) { body = body.dropFirst(4) } // return code
        if body.starts(with: Array("3.3".utf8)) { body = body.dropFirst(15) }
        return body.isEmpty ? nil : crypt(kCCDecrypt, Data(body), key: key)
    }

    static func dps(_ json: Data) throws -> [String: DP] {
        struct Reply: Decodable { var dps: [String: DP] }
        return try JSONDecoder().decode(Reply.self, from: json).dps
    }

    /// IP from the announcement a device broadcasts every few seconds.
    static func address(in packet: Data, id: String) -> String? {
        struct Hello: Decodable { var ip, gwId: String }
        let key = Data(Insecure.MD5.hash(data: Data("yGAdlopoPVldABfn".utf8))) // the same in every Tuya device
        guard let json = unpack(packet, key: key), let hello = try? JSONDecoder().decode(Hello.self, from: json), hello.gwId == id else { return nil }
        return hello.ip
    }

    /// Bytes after the 16-byte header, or nil if this isn't a Tuya header.
    private static func bodyLength(_ d: [UInt8]) -> Int? {
        guard d.count >= 16, d.starts(with: [0, 0, 0x55, 0xAA]) else { return nil }
        return d[12..<16].reduce(0) { $0 << 8 | Int($1) }
    }

    private static func crypt(_ op: Int, _ data: Data, key: Data) -> Data? {
        guard key.count == kCCKeySizeAES128 else { return nil }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128), n = 0
        let status = CCCrypt(CCOperation(op), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                             [UInt8](key), key.count, nil, [UInt8](data), data.count, &out, out.count, &n)
        return status == kCCSuccess ? Data(out.prefix(n)) : nil
    }

    private static func crc32(_ d: Data) -> UInt32 {
        ~d.reduce(~0) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { c, _ in c >> 1 ^ (c & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
    }

    // MARK: Network

    private static func exchange(_ host: String, _ device: Device, _ changes: [String: DP]) throws -> [String: DP] {
        struct Query: Encodable { var gwId, devId, uid, t: String }
        struct Control: Encodable { var devId, uid, t: String; var dps: [String: DP] }
        let key = Data(device.key.utf8), now = String(Int(Date.now.timeIntervalSince1970))
        let fd = try open(SOCK_STREAM, seconds: 3)
        defer { close(fd) }
        var on: Int32 = 1, wait: Int32 = 3
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &wait, 4)
        guard withAddress(host, 6668, { connect(fd, $0, $1) }) == 0 else { throw TuyaError.offline }

        if !changes.isEmpty {
            try send(fd, pack(.control, seq: 1, JSONEncoder().encode(Control(devId: device.id, uid: device.id, t: now, dps: changes)), key: key))
            _ = try? receive(fd) // the acknowledgement; whether the change was accepted shows in the next poll (R49)
        }
        try send(fd, pack(.query, seq: 2, JSONEncoder().encode(Query(gwId: device.id, devId: device.id, uid: device.id, t: now)), key: key))
        for _ in 0..<5 { // pushed updates may come before the answer
            let packet = try receive(fd)
            if packet[11] == UInt8(Command.query.rawValue), let json = unpack(packet, key: key) { return try dps(json) }
        }
        throw TuyaError.offline
    }

    private static func find(_ id: String) throws -> String {
        let fd = try open(SOCK_DGRAM, seconds: 2)
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, 4) // other Tuya programs may listen too
        guard withAddress("0.0.0.0", 6667, { bind(fd, $0, $1) }) == 0 else { throw TuyaError.offline }
        let deadline = ContinuousClock.now + .seconds(10)
        var buffer = [UInt8](repeating: 0, count: 2048)
        while ContinuousClock.now < deadline {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n > 0, let host = address(in: Data(buffer.prefix(n)), id: id) { return host }
        }
        throw TuyaError.offline
    }

    private static func open(_ type: Int32, seconds: Int) throws -> Int32 {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { throw TuyaError.offline }
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] { setsockopt(fd, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size)) }
        return fd
    }

    private static func withAddress(_ host: String, _ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { return -1 }
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) } }
    }

    private static func send(_ fd: Int32, _ d: Data) throws {
        guard Darwin.send(fd, [UInt8](d), d.count, 0) == d.count else { throw TuyaError.offline }
    }

    /// One whole packet.
    private static func receive(_ fd: Int32) throws -> Data {
        func read(_ n: Int) throws -> [UInt8] {
            var b = [UInt8](repeating: 0, count: n)
            guard recv(fd, &b, n, MSG_WAITALL) == n else { throw TuyaError.offline }
            return b
        }
        let header = try read(16)
        guard let n = bodyLength(header), (8...4096).contains(n) else { throw TuyaError.offline }
        return Data(header + (try read(n)))
    }
}

private extension Data {
    mutating func append(big v: UInt32) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}
