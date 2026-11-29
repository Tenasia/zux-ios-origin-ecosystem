import Testing
import Foundation
@testable import OrbitKit

@Suite struct FrameTests {
    @Test func roundTrip() throws {
        let payload = Data("hello".utf8)
        let framed = try Frame.encode(payload)
        #expect(framed == Data([0, 0, 0, 5]) + payload)
        var d = FrameDecoder()
        #expect(try d.append(framed) == [payload])
    }

    @Test func splitAcrossThreeReads() throws {
        let payload = Data("split me".utf8)
        let framed = try Frame.encode(payload)
        var d = FrameDecoder()
        #expect(try d.append(framed.prefix(2)).isEmpty)       // partial header
        #expect(try d.append(framed.dropFirst(2).prefix(3)).isEmpty) // partial body
        #expect(try d.append(framed.dropFirst(5)) == [payload])
    }

    @Test func multipleFramesInOneRead() throws {
        let a = Data("a".utf8), b = Data("bb".utf8)
        var d = FrameDecoder()
        #expect(try d.append(Frame.encode(a) + Frame.encode(b)) == [a, b])
    }

    @Test func oversizeRejected() throws {
        #expect(throws: FrameError.self) { try Frame.encode(Data(count: Frame.maxLength + 1)) }
        var d = FrameDecoder()
        #expect(throws: FrameError.self) { try d.append(Data([0, 0x10, 0, 1])) } // 1 MiB + 1
        var ok = FrameDecoder()
        #expect(try ok.append(Data([0, 0x10, 0, 0])).isEmpty) // exactly 1 MiB is allowed (body pending)
    }
}
