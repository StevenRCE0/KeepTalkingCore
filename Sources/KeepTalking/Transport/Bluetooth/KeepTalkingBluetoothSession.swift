import Crypto
import Foundation
import NIOConcurrencyHelpers

/// One pipe to a nearby device, made into what a link needs: the other
/// side's key proven, everything encrypted, and three lanes that don't wait
/// on each other.
///
/// **Handshake.** Both sides send a fresh X25519 key; from then on everything
/// is sealed. Each then sends its radio's key and a signature, by that key,
/// over both fresh keys and its role, so a recording can't be replayed and
/// neither key shows to anyone listening:
///
/// ```
/// dialler  → "KTB1" ‖ fresh key
/// acceptor → fresh key ‖ sealed(radio key ‖ signature)
/// dialler  → sealed(radio key ‖ signature)
/// ```
///
/// **Records.** `u16 length ‖ ChaCha20-Poly1305(chunk)`, the nonce a counter
/// per direction. A chunk is one byte — the lane, high bit set on a frame's
/// last chunk — and up to `chunkLength` bytes of the frame. Frames on a lane
/// go whole and in order; between chunks the writer always takes the most
/// urgent lane with something to send, so a large bulk frame holds a control
/// frame up by one chunk at most.
final class KeepTalkingBluetoothSession: @unchecked Sendable {
    typealias Lane = KeepTalkingEnvelopeLane
    typealias Pipe = KeepTalkingBluetoothPipe

    enum Role: UInt8, Sendable {
        case dialler = 0x44
        case acceptor = 0x41
    }

    static let magic = Data("KTB1".utf8)
    static let chunkLength = 2048
    private static let label = Data("keeptalking/bluetooth/1".utf8)
    private static let lanes: [Lane] = [.control, .interactive, .bulk]
    private static let lastChunk: UInt8 = 0x80

    let remoteID: Data
    private let pipe: any Pipe
    private let reader: Reader
    private let sealKey: SymmetricKey
    private let openKey: SymmetricKey
    private let state: NIOLockedValueBox<State>
    private let bells: AsyncStream<Void>
    private let bell: AsyncStream<Void>.Continuation

    private struct Outgoing {
        let bytes: Data
        var offset = 0
        let done: CheckedContinuation<Void, Error>
    }

    private struct State {
        var queues: [Lane: [Outgoing]] = [:]
        var isClosed = false
        var isStarted = false
        var sealed: UInt64
        var opened: UInt64
        var bytesSent: UInt64 = 0
        var bytesReceived: UInt64 = 0
        var tasks: [Task<Void, Never>] = []
        var closeWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private init(
        remoteID: Data, pipe: any Pipe, reader: Reader, sealKey: SymmetricKey, openKey: SymmetricKey,
        sealed: UInt64, opened: UInt64
    ) {
        self.remoteID = remoteID
        self.pipe = pipe
        self.reader = reader
        self.sealKey = sealKey
        self.openKey = openKey
        state = NIOLockedValueBox(State(sealed: sealed, opened: opened))
        (bells, bell) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    var bytes: (sent: UInt64, received: UInt64) {
        state.withLockedValue { ($0.bytesSent, $0.bytesReceived) }
    }

    var queuedFrames: Int { state.withLockedValue { $0.queues.values.reduce(0) { $0 + $1.count } } }

    // MARK: - Handshake

    /// Runs the handshake on `pipe`. `expecting` is the key a dialler set out
    /// to reach; any other answer is refused. A pipe that fails is closed.
    static func establish(
        over pipe: any Pipe,
        role: Role,
        identity: Curve25519.Signing.PrivateKey,
        expecting: Data? = nil
    ) async throws -> KeepTalkingBluetoothSession {
        do {
            let reader = Reader(pipe)
            let fresh = Curve25519.KeyAgreement.PrivateKey()
            let mine = fresh.publicKey.rawRepresentation
            let theirs: Data
            switch role {
                case .dialler:
                    try await pipe.write(magic + mine)
                    theirs = try await reader.exactly(32)
                case .acceptor:
                    guard try await reader.exactly(magic.count) == magic else {
                        throw KeepTalkingBluetoothError.handshakeFailed
                    }
                    theirs = try await reader.exactly(32)
                    try await pipe.write(mine)
            }
            let (diallerKey, acceptorKey) = role == .dialler ? (mine, theirs) : (theirs, mine)
            let transcript = label + diallerKey + acceptorKey
            let secret = try fresh.sharedSecretFromKeyAgreement(
                with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs))
            func key(_ sender: Role) -> SymmetricKey {
                secret.hkdfDerivedSymmetricKey(
                    using: SHA256.self,
                    salt: Data("KTBluetoothSession".utf8),
                    sharedInfo: transcript + [sender.rawValue],
                    outputByteCount: 32
                )
            }
            let other: Role = role == .dialler ? .acceptor : .dialler
            let (sealKey, openKey) = (key(role), key(other))

            func proof() throws -> Data {
                let signature = try identity.signature(for: transcript + [role.rawValue])
                return try Self.seal(identity.publicKey.rawRepresentation + signature, counter: 0, key: sealKey)
            }
            func verify() async throws -> Data {
                let opened = try Self.open(try await reader.record(), counter: 0, key: openKey)
                guard opened.count == 32 + 64 else { throw KeepTalkingBluetoothError.handshakeFailed }
                let id = Data(opened.prefix(32))
                let signer = try Curve25519.Signing.PublicKey(rawRepresentation: id)
                guard signer.isValidSignature(opened.dropFirst(32), for: transcript + [other.rawValue]) else {
                    throw KeepTalkingBluetoothError.handshakeFailed
                }
                return id
            }
            let remoteID: Data
            switch role {
                case .dialler:
                    remoteID = try await verify()
                    if let expecting, remoteID != expecting { throw KeepTalkingBluetoothError.wrongDevice }
                    try await pipe.write(try proof())
                case .acceptor:
                    try await pipe.write(try proof())
                    remoteID = try await verify()
            }
            guard remoteID != identity.publicKey.rawRepresentation else {
                throw KeepTalkingBluetoothError.handshakeFailed
            }
            return KeepTalkingBluetoothSession(
                remoteID: remoteID, pipe: pipe, reader: reader, sealKey: sealKey, openKey: openKey,
                sealed: 1, opened: 1)
        } catch {
            pipe.close()
            throw error is KeepTalkingBluetoothError ? error : KeepTalkingBluetoothError.handshakeFailed
        }
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    /// `u16 length ‖ ciphertext ‖ tag`.
    private static func seal(_ plaintext: Data, counter: UInt64, key: SymmetricKey) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce(counter))
        let body = box.ciphertext + box.tag
        var record = Data(capacity: 2 + body.count)
        withUnsafeBytes(of: UInt16(body.count).bigEndian) { record.append(contentsOf: $0) }
        record.append(body)
        return record
    }

    private static func open(_ body: Data, counter: UInt64, key: SymmetricKey) throws -> Data {
        guard body.count >= 16 else { throw KeepTalkingBluetoothError.malformed }
        let box = try ChaChaPoly.SealedBox(
            nonce: nonce(counter), ciphertext: body.dropLast(16), tag: body.suffix(16))
        return try ChaChaPoly.open(box, using: key)
    }

    // MARK: - Frames

    /// Starts carrying frames. `onFrame` gets each whole frame as it arrives;
    /// `limit` is the largest one to take in right now.
    func start(
        onFrame: @escaping @Sendable (Data, Lane) -> Void,
        limit: @escaping @Sendable () -> Int
    ) {
        let tasks = [
            Task { await self.writeLoop() },
            Task { await self.readLoop(onFrame: onFrame, limit: limit) },
        ]
        let stale = state.withLockedValue { state -> Bool in
            guard !state.isClosed, !state.isStarted else { return true }
            state.isStarted = true
            state.tasks = tasks
            return false
        }
        if stale { tasks.forEach { $0.cancel() } }
    }

    /// Queues `frame` on `lane` and returns once it has gone into the pipe.
    func send(_ frame: Data, lane: Lane) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let queued = state.withLockedValue { state -> Bool in
                guard !state.isClosed else { return false }
                state.queues[lane, default: []].append(Outgoing(bytes: frame, done: done))
                return true
            }
            if queued { bell.yield() } else { done.resume(throwing: KeepTalkingBluetoothError.closed) }
        }
    }

    private func nextChunk() -> (chunk: Data, counter: UInt64, done: CheckedContinuation<Void, Error>?)? {
        state.withLockedValue { state in
            guard !state.isClosed else { return nil }
            for lane in Self.lanes {
                guard var frame = state.queues[lane]?.first else { continue }
                let end = min(frame.offset + Self.chunkLength, frame.bytes.count)
                let last = end == frame.bytes.count
                var chunk = Data(capacity: 1 + end - frame.offset)
                chunk.append(lane.rawValue | (last ? Self.lastChunk : 0))
                chunk.append(frame.bytes[frame.bytes.startIndex + frame.offset..<frame.bytes.startIndex + end])
                frame.offset = end
                if last {
                    state.queues[lane]?.removeFirst()
                } else {
                    state.queues[lane]?[0] = frame
                }
                defer { state.sealed += 1 }
                return (chunk, state.sealed, last ? frame.done : nil)
            }
            return nil
        }
    }

    private func writeLoop() async {
        for await _ in bells {
            while let next = nextChunk() {
                do {
                    let record = try Self.seal(next.chunk, counter: next.counter, key: sealKey)
                    try await pipe.write(record)
                    state.withLockedValue { $0.bytesSent += UInt64(record.count) }
                    next.done?.resume()
                } catch {
                    next.done?.resume(throwing: KeepTalkingBluetoothError.closed)
                    close()
                    return
                }
            }
        }
    }

    private func readLoop(
        onFrame: @escaping @Sendable (Data, Lane) -> Void,
        limit: @escaping @Sendable () -> Int
    ) async {
        var partial: [Lane: Data] = [:]
        do {
            while let body = try await reader.recordOrEnd() {
                let counter = state.withLockedValue { state -> UInt64 in
                    defer { state.opened += 1 }
                    state.bytesReceived += UInt64(body.count + 2)
                    return state.opened
                }
                let chunk = try Self.open(body, counter: counter, key: openKey)
                guard let header = chunk.first, let lane = Lane(rawValue: header & ~Self.lastChunk) else {
                    throw KeepTalkingBluetoothError.malformed
                }
                partial[lane, default: Data()].append(chunk.dropFirst())
                guard partial[lane, default: Data()].count <= limit() else {
                    throw KeepTalkingBluetoothError.frameTooLarge
                }
                if header & Self.lastChunk != 0, let frame = partial.removeValue(forKey: lane) {
                    onFrame(frame, lane)
                }
            }
        } catch {}
        close()
    }

    // MARK: - Closing

    var isClosed: Bool { state.withLockedValue(\.isClosed) }

    func close() {
        let ended = state.withLockedValue {
            state -> (frames: [Outgoing], tasks: [Task<Void, Never>], waiters: [CheckedContinuation<Void, Never>])? in
            guard !state.isClosed else { return nil }
            state.isClosed = true
            defer {
                state.queues = [:]
                state.tasks = []
                state.closeWaiters = []
            }
            return (state.queues.values.flatMap { $0 }, state.tasks, state.closeWaiters)
        }
        guard let ended else { return }
        bell.finish()
        ended.frames.forEach { $0.done.resume(throwing: KeepTalkingBluetoothError.closed) }
        ended.tasks.forEach { $0.cancel() }
        pipe.close()
        ended.waiters.forEach { $0.resume() }
    }

    /// Returns once the session has closed, from either side.
    func closed() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let open = state.withLockedValue { state -> Bool in
                guard !state.isClosed else { return false }
                state.closeWaiters.append(waiter)
                return true
            }
            if !open { waiter.resume() }
        }
    }

    // MARK: - Reading the pipe

    /// Cuts the pipe's bytes into the lengths the protocol asks for. One
    /// reader at a time: the handshake, then the read loop.
    private final class Reader: @unchecked Sendable {
        private let pipe: any Pipe
        private var buffer = Data()

        init(_ pipe: any Pipe) {
            self.pipe = pipe
        }

        /// Nil when the pipe ended before the first of `count` bytes.
        private func take(_ count: Int) async throws -> Data? {
            while buffer.count < count {
                guard let more = try await pipe.read() else {
                    if buffer.isEmpty { return nil }
                    throw KeepTalkingBluetoothError.malformed
                }
                buffer.append(more)
            }
            let taken = Data(buffer.prefix(count))
            buffer = Data(buffer.dropFirst(count))
            return taken
        }

        func exactly(_ count: Int) async throws -> Data {
            guard let bytes = try await take(count) else { throw KeepTalkingBluetoothError.closed }
            return bytes
        }

        func recordOrEnd() async throws -> Data? {
            guard let prefix = try await take(2) else { return nil }
            let length = Int(prefix[prefix.startIndex]) << 8 | Int(prefix[prefix.startIndex + 1])
            return try await exactly(length)
        }

        func record() async throws -> Data {
            guard let record = try await recordOrEnd() else { throw KeepTalkingBluetoothError.closed }
            return record
        }
    }
}
