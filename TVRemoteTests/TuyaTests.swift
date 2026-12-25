// Covers R47 (Tuya 3.3 wire format, finding the device), R52 (no repeated writes). Reference packets were built by tinytuya with a made-up key and id.
import Testing
import Foundation
@testable import TVRemote

private let key = Data("0123456789abcdef".utf8)
private func hex(_ s: String) -> Data {
    Data(stride(from: 0, to: s.count, by: 2).map { i in
        let a = s.index(s.startIndex, offsetBy: i)
        return UInt8(s[a..<s.index(a, offsetBy: 2)], radix: 16)!
    })
}

private let query = "000055aa000000010000000a00000048030aef846845f9d8a71c5153978cdbc93e9c2f99a535673389962ffee2155f2e17ad0c1e6e561162e8bcb8a91f3c1b3d377222e061a924c591cd9c27ea163ed4bb797a480000aa55"
private let write = "000055aa000000020000000700000057332e33000000000000000000000000030aef846845f9d8a71c5153978cdbc94de2cb9236d84344cb6701ea1a19f74880d6c3a5b16f818ab996b473fe550a1611b204887b62553d463ae951de83bb615c2d4d060000aa55"
private let reply = "000055aa000000010000000a0000004c00000000c27ee03f8be481e63320de7dc6eb4296a46df72a985d4c5b30a419636e1db2abdb7f0cf2bcee647d9bdd1a0853423628001dd0bd72b71f944c53b3625ee63f49ae1908990000aa55"
private let push = "000055aa00000000000000080000003b00000000332e33000000000000000000000000da962e8b5b0a39c8d95ece2f0048ddeb03000aeb4ff51d29188f82e4a162a1f6ab5f099b0000aa55"
private let cast = "000055aa00000000000000130000004c00000000d09766676f3369eb10b5e9f132fd802aef2ffa2bd5819ad06917e85bf0ce982ba12cca4d6fbacc176ce6a40154ed7232627f2c3d9c4744585e471b6a2fc479ca312f07030000aa55"

@Test("R47: a status query matches tinytuya's bytes")
func tuyaQuery() throws {
    let json = #"{"devId":"dev","gwId":"dev","t":"1","uid":"dev"}"#
    #expect(try Tuya.pack(.query, seq: 1, Data(json.utf8), key: key) == hex(query))
}

@Test("R47: a write matches tinytuya's bytes")
func tuyaWrite() throws {
    let json = #"{"devId":"dev","dps":{"2":225},"t":"1","uid":"dev"}"#
    #expect(try Tuya.pack(.control, seq: 2, Data(json.utf8), key: key) == hex(write))
}

@Test("R47: a reply is decoded; values of an unknown type don't break the rest")
func tuyaReply() throws {
    let dps = try Tuya.dps(try #require(Tuya.unpack(hex(reply), key: key)))
    #expect(dps["1"] == .bool(true) && dps["2"] == .int(260) && dps["3"] == .int(222) && dps["4"] == .string("hot") && dps["8"] == .bool(false))
}

@Test("R47: a pushed update with the 3.3 header is decoded")
func tuyaPush() throws {
    #expect(try Tuya.dps(try #require(Tuya.unpack(hex(push), key: key))) == ["2": .int(225)])
}

@Test("R47: the thermostat's own announcement gives its IP; another device's doesn't")
func tuyaBroadcast() {
    #expect(Tuya.address(in: hex(cast), id: "dev") == "192.168.1.9")
    #expect(Tuya.address(in: hex(cast), id: "other") == nil)
}

@Test("R47: junk from the network is ignored, not a crash", arguments: ["", "00", "000055aa", "000055aa00000000000000130000000c000000000000000000000000", String(cast.dropLast(40)), String(repeating: "ff", count: 64)])
func tuyaJunk(s: String) {
    #expect(Tuya.address(in: hex(s), id: "dev") == nil)
    #expect(Tuya.unpack(hex(s), key: key) == nil)
}

@Test("R47: a read that fails at the saved address is repeated at the new one")
func tuyaMoved() throws {
    let dps = try Tuya.reach("old", writing: false, find: { "new" }, ask: { if $0 == "old" { throw TuyaError.offline }; return ["2": .int(225)] })
    #expect(dps == ["2": .int(225)])
}

@Test("R52: a failed write is not sent again: it may have arrived, and someone may have changed the thermostat since")
func tuyaNoRepeatedWrite() {
    var asked = 0
    #expect(throws: TuyaError.self) { try Tuya.reach("old", writing: true, find: { "new" }, ask: { _ in asked += 1; throw TuyaError.offline }) }
    #expect(asked == 1)
}
