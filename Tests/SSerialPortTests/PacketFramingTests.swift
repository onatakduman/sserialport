import Foundation
import Testing
@testable import SSerialPort

@Suite("Packet framing", .timeLimit(.minutes(1)))
struct PacketFramingTests {
    // The first three tests use the data of PacketFlowTest in kserialport.

    @Test func delimiterAcrossChunks() async throws {
        let input = chunks([Data([1, 2, 3, 10]), Data([4, 5]), Data([6, 10, 7])])
        let packets = try await input.packets(delimitedBy: Data([10])).collect()
        #expect(packets == [Data([1, 2, 3]), Data([4, 5, 6])])
    }

    @Test func severalPacketsInOneChunk() async throws {
        let input = chunks([Data([1, 10, 2, 10]), Data([3, 10])])
        let packets = try await input.packets(delimitedBy: Data([10])).collect()
        #expect(packets == [Data([1]), Data([2]), Data([3])])
    }

    @Test func fixedLength() async throws {
        let input = chunks([Data([1, 2, 3]), Data([4, 5, 6, 7])])
        let packets = try await input.packets(ofLength: 3).collect()
        #expect(packets == [Data([1, 2, 3]), Data([4, 5, 6])])
    }

    @Test(arguments: 1...12)
    func longDelimiterCutAnywhere(chunkSize: Int) async throws {
        let bytes = "one\r\ntwo\r\rthree\r\n\r\nfour\r\n".data
        let input = chunks(stride(from: 0, to: bytes.count, by: chunkSize).map {
            Data(bytes[$0..<min($0 + chunkSize, bytes.count)])
        })
        let packets = try await input.packets(delimitedBy: "\r\n".data).collect()
        #expect(packets == ["one".data, "two\r\rthree".data, "four".data])
    }

    @Test func emptyPacketsOnRequest() async throws {
        let input = chunks(["a\n\nb\n".data])
        let packets = try await input.packets(delimitedBy: "\n".data, omittingEmptyPackets: false).collect()
        #expect(packets == ["a".data, Data(), "b".data])
    }

    @Test func packetsStartAtIndexZero() async throws {
        let input = chunks(["ab\ncd\n".data])
        for try await packet in input.packets(delimitedBy: "\n".data) {
            #expect(packet.startIndex == 0)
        }
        for try await packet in input.packets(ofLength: 3) {
            #expect(packet.startIndex == 0)
        }
    }

    @Test func tooLongPacketThrows() async throws {
        let input = chunks([pattern(60), pattern(60)])
        await #expect(throws: SerialError.packetTooLong(limit: 100)) {
            _ = try await input.packets(delimitedBy: "no such text".data, maximumLength: 100).collect()
        }
    }

    @Test(arguments: [1, 7, 100, 101, 102, 500])
    func lengthLimitDoesNotDependOnChunks(chunkSize: Int) async throws {
        func packets(length: Int) async throws -> [Data] {
            let bytes = Data(repeating: 65, count: length) + "\r\n".data
            let input = chunks(stride(from: 0, to: bytes.count, by: chunkSize).map {
                Data(bytes[$0..<min($0 + chunkSize, bytes.count)])
            })
            return try await input.packets(delimitedBy: "\r\n".data, maximumLength: 100).collect()
        }
        #expect(try await packets(length: 100).map(\.count) == [100])
        await #expect(throws: SerialError.packetTooLong(limit: 100)) { _ = try await packets(length: 101) }
    }

    @Test func nothingFollowsATooLongPacket() async throws {
        let input = chunks([Data(repeating: 65, count: 11) + "\nnext\n".data])
        var iterator = input.packets(delimitedBy: "\n".data, maximumLength: 10).makeAsyncIterator()
        await #expect(throws: SerialError.packetTooLong(limit: 10)) { _ = try await iterator.next() }
        #expect(try await iterator.next() == nil)
    }

    @Test func noLimitIsPossible() async throws {
        let packets = try await chunks(["a\r".data, "\nb".data])
            .packets(delimitedBy: "\r\n".data, maximumLength: .max).collect()
        #expect(packets == ["a".data])
    }

    @Test func largeChunkOfSmallPacketsIsNotTooLong() async throws {
        let line = "0123456789\n".data
        let input = chunks([Data((0..<1000).flatMap { _ in line })])
        let packets = try await input.packets(delimitedBy: "\n".data, maximumLength: 100).collect()
        #expect(packets.count == 1000)
    }

    @Test func errorsPassThrough() async throws {
        let input = chunks(["a\nb".data], error: .disconnected("test"))
        var iterator = input.packets(delimitedBy: "\n".data).makeAsyncIterator()
        #expect(try await iterator.next() == "a".data)
        await #expect(throws: SerialError.disconnected("test")) { _ = try await iterator.next() }
    }

    @Test func customFramer() async throws {
        /// One length byte, then the payload.
        struct LengthPrefix: PacketFramer {
            func nextPacket(from buffer: inout Data) -> Data? {
                guard let length = buffer.first, buffer.count > Int(length) else { return nil }
                let packet = buffer.dropFirst().prefix(Int(length))
                buffer.removeFirst(Int(length) + 1)
                return packet
            }
        }
        let input = chunks([Data([2, 7, 8, 1]), Data([9, 3, 1]), Data([2, 3])])
        let packets = try await input.packets(using: LengthPrefix()).collect()
        #expect(packets == [Data([7, 8]), Data([9]), Data([1, 2, 3])])
    }

    // MARK: Idle gap

    @Test func pausesSplitPackets() async throws {
        let (stream, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        let sender = Task {
            for part in ["he", "llo"] { input.yield(part.data) }
            try await Task.sleep(for: .milliseconds(400))
            input.yield("world".data)
            try await Task.sleep(for: .milliseconds(400))
            input.finish()
        }
        let packets = try await stream.packets(idleGap: .milliseconds(150)).collect()
        try await sender.value
        #expect(packets == ["hello".data, "world".data])
    }

    @Test func packetArrivesWithoutWaitingForTheNextOne() async throws {
        let (stream, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        var iterator = stream.packets(idleGap: .milliseconds(50)).makeAsyncIterator()
        input.yield("only".data)
        // The stream stays open, so only the pause can deliver this.
        #expect(try await iterator.next() == "only".data)
        input.finish()
        #expect(try await iterator.next() == nil)
    }

    @Test func slowReaderStillSeesPauses() async throws {
        let (stream, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        var iterator = stream.packets(idleGap: .milliseconds(100)).makeAsyncIterator()
        input.yield("1".data)
        #expect(try await iterator.next() == "1".data)
        // Both arrive while nobody asks for the next packet.
        input.yield("2".data)
        try await Task.sleep(for: .milliseconds(300))
        input.yield("3".data)
        input.finish()
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await iterator.next() == "2".data)
        #expect(try await iterator.next() == "3".data)
        #expect(try await iterator.next() == nil)
    }

    @Test func lastPacketComesBeforeTheError() async throws {
        let input = chunks(["rest".data], error: .disconnected("test"))
        var iterator = input.packets(idleGap: .seconds(10)).makeAsyncIterator()
        #expect(try await iterator.next() == "rest".data)
        await #expect(throws: SerialError.disconnected("test")) { _ = try await iterator.next() }
        #expect(try await iterator.next() == nil)
    }

    @Test func endlessDataWithoutPauseThrows() async throws {
        let input = chunks([pattern(60), pattern(60)])
        await #expect(throws: SerialError.packetTooLong(limit: 100)) {
            _ = try await input.packets(idleGap: .seconds(10), maximumLength: 100).collect()
        }
    }

    @Test func unreadDataBehindASlowLoopIsLimited() async throws {
        let (stream, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        var iterator = IdleGapSequence(base: stream, gap: .milliseconds(50), maximumLength: 100, unreadLimit: 10)
            .makeAsyncIterator()
        input.yield("1".data)
        #expect(try await iterator.next() == "1".data)
        // All of this arrives while nobody asks for the next packet.
        for _ in 0..<5 { input.yield("1234".data) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await iterator.next() == "12341234".data)
        await #expect(throws: SerialError.receiveBufferFull(limit: 10)) { _ = try await iterator.next() }
        #expect(try await iterator.next() == nil)
    }

    @Test func tooLongPacketAfterAPauseThrows() async throws {
        let (stream, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        var iterator = stream.packets(idleGap: .milliseconds(50), maximumLength: 5).makeAsyncIterator()
        input.yield("1".data)
        #expect(try await iterator.next() == "1".data)
        // Both arrive while nobody asks for the next packet.
        input.yield("12345".data)
        try await Task.sleep(for: .milliseconds(200))
        input.yield("abcdef".data)
        input.finish()
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await iterator.next() == "12345".data)
        await #expect(throws: SerialError.packetTooLong(limit: 5)) { _ = try await iterator.next() }
        #expect(try await iterator.next() == nil)
    }
}
