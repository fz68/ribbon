import Foundation
import Darwin
import os

/// Sends one request line to the herdr socket and delivers the first answer.
///
/// herdr answers one request per connection and then closes it, so a transport
/// is a connection factory, not a client: every call opens a fresh socket and no
/// state survives a request. Delivery happens on an internal queue, never on the
/// caller's, so a blocking read cannot stall the bridge.
protocol HerdrTransport: Sendable {
    /// Sends one JSON line (the transport appends the newline) on a fresh
    /// connection and delivers the first response line, without its newline.
    ///
    /// The completion runs exactly once: either with the response, with a
    /// transport failure, or with `.transport("cancelled")` after `cancelAll()`.
    func request(_ line: String,
                 completion: @escaping @Sendable (Result<String, HerdrTransportError>) -> Void)
    /// Aborts every in-flight request. New requests fail immediately afterwards:
    /// a cancelled transport is spent, and the owner builds a fresh one.
    func cancelAll()
}

/// Builds the newline-free JSON lines herdr expects.
///
/// Request building lives in exactly one place so the envelope shape (echoed
/// `id`, `method`, `params`) cannot drift between the poll and the focus call.
enum HerdrRequest {
    /// A fresh request id, prefixed so a ribbon request is recognisable in the
    /// server's own log.
    static func makeID() -> String {
        "ribbon-" + UUID().uuidString
    }

    /// The periodic poll. Returns the id so the answer can be matched.
    static func agentList() -> (id: String, line: String) {
        make(method: "agent.list", params: [:])
    }

    /// Focuses one pane, which is how a chip tap lands the user in herdr.
    static func focus(paneID: String) -> (id: String, line: String) {
        make(method: "agent.focus", params: ["target": paneID])
    }

    /// Moves herdr to a workspace without touching tabs; the agent focus that
    /// follows then lands on the right pane there.
    static func workspaceFocus(workspaceID: String) -> (id: String, line: String) {
        make(method: "workspace.focus", params: ["workspace_id": workspaceID])
    }

    private static func make(method: String, params: [String: String]) -> (id: String, line: String) {
        let id = makeID()
        let envelope: [String: Any] = ["id": id, "method": method, "params": params]
        // The envelope is a fixed-shape dictionary of strings, so serialization
        // cannot fail; `sortedKeys` only makes the output stable. The empty
        // fallback exists so this stays force-unwrap free, and an empty line is
        // answered by herdr as an `invalid_request`, never sent as silence.
        let data = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])) ?? Data()
        return (id, String(decoding: data, as: UTF8.self))
    }
}

/// The real transport: one blocking POSIX unix-socket connection per request.
///
/// Blocking I/O runs on a private concurrent queue so the caller is never
/// stalled, and `cancelAll()` interrupts it by shutting the sockets down from
/// another thread. The live file descriptors sit inside a lock, which is also
/// what keeps a shutdown from racing a close (and therefore from ever touching
/// a descriptor number after the kernel has recycled it).
///
/// Sendability: every stored property is immutable and the only mutable state
/// is inside `state`, so the implicit conformance is sound without an
/// `@unchecked` opt-out.
final class HerdrSocketTransport: HerdrTransport {
    /// Descriptors currently in flight, plus the cancelled flag.
    private struct SocketState: Sendable {
        var cancelled = false
        var open: Set<Int32> = []
    }

    /// Cap on the bytes buffered for one response line, so a server that never
    /// sends a newline cannot grow the process without bound.
    private static let maxLineBytes = 1 << 20
    /// Per-request read and write timeout, matching the bridge's own patience.
    private static let timeoutSeconds = 5

    private let socketPath: URL
    private let queue = DispatchQueue(label: "local.ribbon.herdr.socket",
                                      attributes: .concurrent)
    private let state = OSAllocatedUnfairLock(initialState: SocketState())

    init(socketPath: URL) {
        self.socketPath = socketPath
    }

    func request(_ line: String,
                 completion: @escaping @Sendable (Result<String, HerdrTransportError>) -> Void) {
        let path = socketPath.path
        queue.async { [self] in
            completion(perform(line, path: path))
        }
    }

    func cancelAll() {
        state.withLock { state in
            state.cancelled = true
            for descriptor in state.open {
                // Wakes a request blocked in read or write; its own owner then
                // closes the descriptor under the same lock.
                _ = shutdown(descriptor, SHUT_RDWR)
            }
        }
    }

    // MARK: - One request

    private func perform(_ line: String, path: String) -> Result<String, HerdrTransportError> {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard !pathBytes.isEmpty,
              pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return .failure(.transport("socket path too long"))
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            return .failure(.transport("socket: \(errnoText())"))
        }
        // A peer that closes mid-write must not raise SIGPIPE in the app.
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                       socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: Self.timeoutSeconds, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))

        guard register(descriptor) else {
            closeSocket(descriptor)
            return .failure(.transport("cancelled"))
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let reason = errnoText()
            closeSocket(descriptor)
            return .failure(.transport(isCancelled() ? "cancelled" : "connect: \(reason)"))
        }

        if let failure = write(line + "\n", to: descriptor) {
            closeSocket(descriptor)
            return .failure(failure)
        }
        let answer = readLine(from: descriptor)
        closeSocket(descriptor)
        return answer
    }

    /// Writes the whole payload, or reports why it could not.
    private func write(_ payload: String, to descriptor: Int32) -> HerdrTransportError? {
        let bytes = Array(payload.utf8)
        var written = 0
        while written < bytes.count {
            let sent: Int = bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return -1 }
                return send(descriptor, base.advanced(by: written), buffer.count - written, 0)
            }
            guard sent > 0 else {
                let timedOut = errno == EAGAIN || errno == EWOULDBLOCK
                let reason = errnoText()
                if isCancelled() { return .transport("cancelled") }
                return .transport(timedOut ? "timeout" : "write: \(reason)")
            }
            written += sent
        }
        return nil
    }

    /// Reads until the first newline or EOF.
    private func readLine(from descriptor: Int32) -> Result<String, HerdrTransportError> {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count: Int = buffer.withUnsafeMutableBufferPointer { pointer in
                guard let base = pointer.baseAddress else { return -1 }
                return recv(descriptor, base, pointer.count, 0)
            }
            if count < 0 {
                let timedOut = errno == EAGAIN || errno == EWOULDBLOCK
                let reason = errnoText()
                if isCancelled() { return .failure(.transport("cancelled")) }
                return .failure(.transport(timedOut ? "timeout" : "read: \(reason)"))
            }
            if count == 0 { break }
            response.append(contentsOf: buffer[0..<count])
            if let newline = response.firstIndex(of: 0x0A) {
                response = response[response.startIndex..<newline]
                break
            }
            if response.count > Self.maxLineBytes {
                return .failure(.transport("response line too long"))
            }
        }
        if isCancelled() { return .failure(.transport("cancelled")) }
        guard !response.isEmpty else { return .failure(.transport("empty response")) }
        guard let text = String(data: response, encoding: .utf8) else {
            return .failure(.transport("response is not UTF-8"))
        }
        return .success(text)
    }

    // MARK: - Descriptor bookkeeping

    /// Records `descriptor` as live, or reports that the transport is spent.
    private func register(_ descriptor: Int32) -> Bool {
        state.withLock { state in
            guard !state.cancelled else { return false }
            state.open.insert(descriptor)
            return true
        }
    }

    /// Closes `descriptor` only while the lock excludes `cancelAll()`, so a
    /// shutdown can never aim at a descriptor number the kernel has reused.
    private func closeSocket(_ descriptor: Int32) {
        state.withLock { state in
            state.open.remove(descriptor)
            _ = close(descriptor)
        }
    }

    private func isCancelled() -> Bool {
        state.withLock { $0.cancelled }
    }

    /// The system's text for the current `errno`, which is fixed locale text,
    /// never a path or a payload.
    private func errnoText() -> String {
        String(cString: strerror(errno))
    }
}
