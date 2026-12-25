import Foundation
import NIOCore
import NIOPosix

final class TestTCPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let onData: @Sendable (Data) -> Void
    private let onDisconnect: @Sendable (Error?) -> Void

    init(
        onData: @escaping @Sendable (Data) -> Void,
        onDisconnect: @escaping @Sendable (Error?) -> Void
    ) {
        self.onData = onData
        self.onDisconnect = onDisconnect
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) {
            onData(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onDisconnect(nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onDisconnect(error)
        context.fireErrorCaught(error)
    }
}

final class TestTCPClient: @unchecked Sendable {
    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    private let lock = NSLock()
    private var bufferedData = Data()
    private var waiters:
        [(id: UUID, minBytes: Int, continuation: CheckedContinuation<Data, Error>)] = []
    private var isClosed = false
    private var disconnectError: Error?

    init() {
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    func connect(host: String, port: Int) async throws {
        let client = self
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(
                ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1
            )
            .channelInitializer { ch in
                let handler = TestTCPClientHandler(
                    onData: { data in
                        client.handleData(data)
                    },
                    onDisconnect: { error in
                        client.handleDisconnect(error: error)
                    }
                )
                return ch.pipeline.addHandler(handler)
            }

        self.channel = try await bootstrap.connect(host: host, port: port).get()
    }

    func handleData(_ data: Data) {
        let resolutions = lock.withLock {
            () -> [(CheckedContinuation<Data, Error>, Result<Data, Error>)] in
            guard !isClosed else { return [] }
            bufferedData.append(data)
            return drainWaitersLocked()
        }
        for (continuation, result) in resolutions {
            continuation.resume(with: result)
        }
    }

    private func handleDisconnect(error: Error?) {
        let resolutions = lock.withLock {
            () -> [(CheckedContinuation<Data, Error>, Result<Data, Error>)] in
            guard !isClosed else { return [] }
            isClosed = true
            disconnectError = error
            return drainWaitersLocked()
        }
        for (continuation, result) in resolutions {
            continuation.resume(with: result)
        }
    }

    private func cancelWaiter(id: UUID) {
        let (cancelled, resolutions) = lock.withLock {
            () -> (
                CheckedContinuation<Data, Error>?,
                [(CheckedContinuation<Data, Error>, Result<Data, Error>)]
            ) in
            let removed: CheckedContinuation<Data, Error>?
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                removed = waiters.remove(at: index).continuation
            } else {
                removed = nil
            }
            return (removed, drainWaitersLocked())
        }
        cancelled?.resume(throwing: CancellationError())
        for (continuation, result) in resolutions {
            continuation.resume(with: result)
        }
    }

    func send(_ data: Data) async throws {
        let currentChannel: Channel? = lock.withLock {
            guard !isClosed else { return nil }
            return self.channel
        }
        guard let currentChannel else {
            throw POSIXError(.ENOTCONN)
        }
        var buffer = currentChannel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        try await currentChannel.writeAndFlush(buffer).get()
    }

    private func consumeBufferedLocked(minBytes: Int) -> Data? {
        if minBytes == 0 {
            guard !bufferedData.isEmpty else { return nil }
            let chunk = Data(bufferedData)
            bufferedData = Data()
            return chunk
        }
        guard bufferedData.count >= minBytes else { return nil }
        let chunk = Data(bufferedData.prefix(minBytes))
        bufferedData = Data(bufferedData.dropFirst(minBytes))
        return chunk
    }

    private func nextBufferedResultLocked(minBytes: Int) -> Result<Data, Error>? {
        if let chunk = consumeBufferedLocked(minBytes: minBytes) {
            return .success(chunk)
        }
        if let error = disconnectError {
            return .failure(error)
        }
        if isClosed {
            return .failure(POSIXError(.ECONNRESET))
        }
        return nil
    }

    private func drainWaitersLocked() -> [(CheckedContinuation<Data, Error>, Result<Data, Error>)] {
        var resolutions: [(CheckedContinuation<Data, Error>, Result<Data, Error>)] = []
        while let first = waiters.first {
            guard let result = nextBufferedResultLocked(minBytes: first.minBytes) else { break }
            waiters.removeFirst()
            resolutions.append((first.continuation, result))
        }
        return resolutions
    }

    var pendingWaiterCountForTesting: Int {
        lock.withLock { waiters.count }
    }

    func receiveNext(timeout: TimeInterval = 3.0) async throws -> Data {
        try await receive(minBytes: 0, timeout: timeout)
    }

    func receiveExactly(_ count: Int, timeout: TimeInterval = 3.0) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await receive(minBytes: count, timeout: timeout)
    }

    private func receive(minBytes: Int, timeout: TimeInterval) async throws -> Data {
        if let immediate = lock.withLock({
            waiters.isEmpty ? nextBufferedResultLocked(minBytes: minBytes) : nil
        }) {
            return try immediate.get()
        }

        let waiterID = UUID()

        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        self.lock.withLock {
                            if Task.isCancelled {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            if self.waiters.isEmpty,
                                let buffered = self.nextBufferedResultLocked(minBytes: minBytes)
                            {
                                continuation.resume(with: buffered)
                                return
                            }
                            self.waiters.append(
                                (id: waiterID, minBytes: minBytes, continuation: continuation))
                        }
                    }
                } onCancel: {
                    self.cancelWaiter(id: waiterID)
                }
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw POSIXError(.ETIMEDOUT)
            }

            do {
                let result = try await group.next()!
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    func close() async {
        let pendingWaiters: [CheckedContinuation<Data, Error>] = lock.withLock {
            isClosed = true
            let continuations = waiters.map(\.continuation)
            waiters.removeAll()
            return continuations
        }
        for continuation in pendingWaiters {
            continuation.resume(throwing: POSIXError(.ECONNRESET))
        }
        _ = try? await channel?.close().get()
        channel = nil
        try? await group.shutdownGracefully()
    }
}
