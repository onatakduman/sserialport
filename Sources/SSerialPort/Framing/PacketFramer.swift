import Foundation

/// Finds packets in a stream of bytes. Implement it for your own protocol and pass it to
/// `packets(using:maximumLength:)`.
public protocol PacketFramer: Sendable {
    /// Removes the first complete packet from the front of `buffer` and returns it.
    ///
    /// Return `nil` and leave the buffer alone if more bytes are needed. You may also remove bytes that
    /// belong to no packet. The method is called again until it returns `nil`.
    ///
    /// - Parameter buffer: The bytes that no packet has used so far. Its first index is `buffer.startIndex`,
    ///   which is not always 0.
    mutating func nextPacket(from buffer: inout Data) throws -> Data?
}

/// Packets that end with a fixed byte sequence, such as a newline. The delimiter is not part of the packet.
public struct DelimiterFramer: PacketFramer {
    fileprivate let delimiter: Data
    private let omittingEmptyPackets: Bool
    private var searched = 0

    public init(delimiter: Data, omittingEmptyPackets: Bool = true) {
        precondition(!delimiter.isEmpty, "delimiter must not be empty")
        self.delimiter = delimiter
        self.omittingEmptyPackets = omittingEmptyPackets
    }

    public mutating func nextPacket(from buffer: inout Data) -> Data? {
        while true {
            let start = buffer.startIndex + searched
            guard let match = buffer.range(of: delimiter, in: start..<buffer.endIndex) else {
                // The delimiter may be cut in half at the end of the buffer.
                searched = Swift.max(0, buffer.count - (delimiter.count - 1))
                return nil
            }
            let packet = buffer[buffer.startIndex..<match.lowerBound]
            buffer.removeFirst(match.upperBound - buffer.startIndex)
            searched = 0
            if !packet.isEmpty || !omittingEmptyPackets { return packet }
        }
    }
}

/// Packets that all have the same length.
public struct FixedLengthFramer: PacketFramer {
    private let length: Int

    public init(length: Int) {
        precondition(length > 0, "length must be positive")
        self.length = length
    }

    public func nextPacket(from buffer: inout Data) -> Data? {
        guard buffer.count >= length else { return nil }
        let packet = buffer.prefix(length)
        buffer.removeFirst(length)
        return packet
    }
}

/// The packets that a ``PacketFramer`` finds in a sequence of data chunks.
///
/// Bytes that arrived after the last packet stay in the iterator. If you leave the loop and start another one, they
/// are gone, so keep one loop or one iterator for as long as you need packets.
public struct PacketSequence<Base: AsyncSequence, Framer: PacketFramer>: AsyncSequence where Base.Element == Data {
    public typealias Element = Data

    private let base: Base
    private let framer: Framer
    private let maximumLength: Int

    init(base: Base, framer: Framer, maximumLength: Int) {
        precondition(maximumLength > 0, "maximumLength must be positive")
        self.base = base
        self.framer = framer
        self.maximumLength = maximumLength
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(base: base.makeAsyncIterator(), framer: framer, maximumLength: maximumLength)
    }

    public struct Iterator: AsyncIteratorProtocol {
        private var base: Base.AsyncIterator
        private var framer: Framer
        private let maximumLength: Int
        /// How many of the unfinished bytes may belong to a delimiter that is still arriving.
        private let delimiterAllowance: Int
        private var buffer = Data()
        private var isFinished = false

        fileprivate init(base: Base.AsyncIterator, framer: Framer, maximumLength: Int) {
            self.base = base
            self.framer = framer
            self.maximumLength = maximumLength
            delimiterAllowance = (framer as? DelimiterFramer).map { $0.delimiter.count - 1 } ?? 0
        }

        public mutating func next() async throws -> Data? {
            while !isFinished {
                if let packet = try framer.nextPacket(from: &buffer) {
                    guard packet.count <= maximumLength else { throw tooLong() }
                    // A slice keeps the indices of the buffer. A copy starts at 0, as callers expect.
                    return Data(packet)
                }
                guard buffer.count - delimiterAllowance <= maximumLength else { throw tooLong() }
                guard let chunk = try await base.next() else { return nil }
                // Removing from the front only moves the start of the slice. Copy to let go of the used bytes.
                if buffer.startIndex != 0 { buffer = Data(buffer) }
                buffer.append(chunk)
            }
            return nil
        }

        private mutating func tooLong() -> SerialError {
            isFinished = true
            buffer = Data()
            return .packetTooLong(limit: maximumLength)
        }
    }
}

extension PacketSequence: Sendable where Base: Sendable {}

extension AsyncSequence where Element == Data {
    /// Splits the data at a delimiter, for example `Data("\r\n".utf8)`. The delimiter is not part of the packets.
    ///
    /// Bytes after the last delimiter are dropped when the sequence ends.
    ///
    /// - Parameters:
    ///   - omittingEmptyPackets: Whether to skip packets without content, such as blank lines.
    ///   - maximumLength: The longest packet to accept. A longer one ends the loop with
    ///     ``SerialError/packetTooLong(limit:)``.
    public func packets(
        delimitedBy delimiter: Data,
        omittingEmptyPackets: Bool = true,
        maximumLength: Int = SerialConnection.defaultMaximumPacketLength
    ) -> PacketSequence<Self, DelimiterFramer> {
        packets(
            using: DelimiterFramer(delimiter: delimiter, omittingEmptyPackets: omittingEmptyPackets),
            maximumLength: maximumLength
        )
    }

    /// Splits the data into packets of `length` bytes. An incomplete last packet is dropped when the sequence ends.
    public func packets(ofLength length: Int) -> PacketSequence<Self, FixedLengthFramer> {
        packets(using: FixedLengthFramer(length: length), maximumLength: length)
    }

    /// Splits the data with your own ``PacketFramer``.
    ///
    /// - Parameter maximumLength: If a packet is longer, or more bytes than this wait for the rest of a packet, the loop
    ///   ends with ``SerialError/packetTooLong(limit:)``. Leave room for headers that are not part of your packets.
    public func packets<Framer: PacketFramer>(
        using framer: Framer,
        maximumLength: Int = SerialConnection.defaultMaximumPacketLength
    ) -> PacketSequence<Self, Framer> {
        PacketSequence(base: self, framer: framer, maximumLength: maximumLength)
    }
}
