import Testing
import Foundation
@testable import OrbitKit

/// Hand-written bytes (generated independently with Python, copied in docs/PROTOCOL.md) that any implementation,
/// including the future Kotlin app, must reproduce. JSON keys are sorted for encoding; decoders accept any order.
@Suite struct GoldenVectorTests {
    static let helloHex = "000000767b2263617073223a5b22617564696f5f7478222c2266696c65225d2c226964223a2230303030303030302d303030302d303030302d303030302d303030303030303030303031222c226b696e64223a2270686f6e65222c226e616d65223a2253696d222c2274223a2268656c6c6f222c2276223a317d"
    static let pingHex = "0000001f7b2274223a2270696e67222c227473223a313730303030303030303030307d"
    static let pairProofHex = "0000005b7b226d6163223a2237653037316337323036346334656661343834373661616164336566323133396531666136373438363138316530616539633430313566666136643430643664222c2274223a22706169725f70726f6f66227d"
    static let proofMac = "7e071c72064c4efa48476aaad3ef2139e1fa67486181e0ae9c4015ffa6d40d6d"

    static let vectors: [(String, Message)] = [
        (helloHex, .hello(id: "00000000-0000-0000-0000-000000000001", name: "Sim", kind: .phone, v: 1, caps: ["audio_tx", "file"])),
        (pingHex, .ping(ts: 1_700_000_000_000)),
        (pairProofHex, .pairProof(mac: proofMac)),
    ]

    @Test(arguments: vectors) func encodesToGoldenBytes(_ v: (String, Message)) throws {
        #expect(try v.1.framed().hex == v.0)
    }

    @Test(arguments: vectors) func decodesGoldenBytes(_ v: (String, Message)) throws {
        var d = FrameDecoder()
        let frames = try d.append(try #require(Data(hex: v.0)))
        #expect(frames.count == 1)
        #expect(try Message.decode(json: frames[0]) == v.1)
    }

    @Test func pairProofHMACMatchesGolden() {
        let fpMac = Data(0..<32), fpPeer = Data(32..<64)
        #expect(PairingProof.mac(code: "123456", fpMac: fpMac, fpPeer: fpPeer).hex == Self.proofMac)
        #expect(PairingProof.isValid(hex: Self.proofMac, code: "123456", fpMac: fpMac, fpPeer: fpPeer))
        #expect(!PairingProof.isValid(hex: Self.proofMac, code: "123456", fpMac: fpPeer, fpPeer: fpMac)) // order matters
    }
}
