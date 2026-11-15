import Foundation
import Darwin

/// Watches for herdr's socket and reports when it exists.
///
/// The socket's existence is herdr's liveness signal: the server creates
/// `herdr.sock` when it starts and unlinks it when it stops. The watch sits on
/// the socket's directory, because opening a socket file with `open(2)` fails
/// with ENXIO - only a regular file can carry its own file descriptor. A file
/// source is installed when the path happens to be a regular file (which is how
/// tests exercise the file path); for a real socket the directory source sees
/// the entry appear and vanish, which is all the caller needs.
///
/// The config directory itself may not exist when ribbon launches, so the
/// locator watches the nearest existing ancestor and promotes the watch down as
/// soon as the directory appears, the same way `ServiceLocator` does for
/// opencode.
final class HerdrServiceLocator {
    /// The socket herdr listens on: `~/.config/herdr/herdr.sock`.
    static let defaultSocketPath = URL(fileURLWithPath: NSString(string: "~/.config/herdr/herdr.sock")
        .expandingTildeInPath)

    private let socketPath: URL
    private let onAppear: @Sendable (URL) -> Void
    private let onDisappear: @Sendable () -> Void
    private let queue = DispatchQueue(label: "local.ribbon.herdr.service-locator")
    private var fileSource: DispatchSourceFileSystemObject?
    private var directorySource: DispatchSourceFileSystemObject?
    /// True while the directory source sits on an ancestor because the socket's
    /// directory does not exist yet.
    private var watchingAncestor = false
    /// nil means "nothing reported yet", so `start()` always reports what it
    /// finds while later evaluations only report transitions.
    private var lastPresent: Bool?
    private var started = false

    init(socketPath: URL = HerdrServiceLocator.defaultSocketPath,
         onAppear: @escaping @Sendable (URL) -> Void,
         onDisappear: @escaping @Sendable () -> Void) {
        self.socketPath = socketPath
        self.onAppear = onAppear
        self.onDisappear = onDisappear
    }

    deinit {
        // Safety net for a locator dropped without stop(); the cancel handlers
        // close the descriptors on the locator's own queue.
        fileSource?.cancel()
        directorySource?.cancel()
    }

    /// Starts watching and evaluates the socket once. Calling it twice is a
    /// no-op until `stop()`.
    func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            lastPresent = nil
            installDirectorySource()
            installFileSource()
            evaluate()
        }
    }

    /// Cancels both sources. Pending callbacks already on the queue may still run.
    func stop() {
        queue.async { [self] in
            guard started else { return }
            started = false
            fileSource?.cancel()
            fileSource = nil
            directorySource?.cancel()
            directorySource = nil
        }
    }

    // MARK: - Sources

    /// Watches the socket's directory, or the nearest existing ancestor while
    /// that directory is still missing.
    ///
    /// Every call reinstalls from scratch, which is what lets an ancestor event
    /// promote the watch down once the real directory appears. Reinstalling only
    /// ever happens from `start()` and from an observed event, so there is no
    /// retry loop.
    private func installDirectorySource() {
        directorySource?.cancel()
        directorySource = nil

        let target = socketPath.deletingLastPathComponent().path
        var candidate = target
        while true {
            if let source = makeDirectorySource(at: candidate) {
                directorySource = source
                watchingAncestor = candidate != target
                return
            }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate || parent.isEmpty {
                // Reachable only if even "/" cannot be opened.
                log("herdr socket directory unavailable")
                Log.agent.error("herdr socket directory unavailable")
                watchingAncestor = false
                return
            }
            candidate = parent
        }
    }

    private func makeDirectorySource(at directory: String) -> DispatchSourceFileSystemObject? {
        let descriptor = open(directory, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename],
            queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleDirectoryEvent()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        return source
    }

    private func installFileSource() {
        fileSource?.cancel()
        fileSource = nil
        let descriptor = open(socketPath.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename],
            queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleFileEvent()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        fileSource = source
    }

    /// Handles a change in the watched directory (real or ancestor).
    ///
    /// A `.rename` or `.delete` leaves the file descriptor on an inode that is no
    /// longer the socket, so the file source is always replaced rather than
    /// reused; the existence check itself is cheap.
    private func handleDirectoryEvent() {
        guard started else { return }
        if watchingAncestor {
            installDirectorySource()
        }
        installFileSource()
        evaluate()
    }

    private func handleFileEvent() {
        guard started else { return }
        installFileSource()
        evaluate()
    }

    // MARK: - Reporting

    private func evaluate() {
        // `fileExists` is a stat, so it reports a socket entry as present even
        // though the file cannot be opened.
        let present = FileManager.default.fileExists(atPath: socketPath.path)
        if let lastPresent, lastPresent == present { return }
        lastPresent = present
        if present {
            Log.agent.notice("herdr socket available")
            onAppear(socketPath)
        } else {
            Log.agent.notice("herdr socket unavailable")
            onDisappear()
        }
    }
}
