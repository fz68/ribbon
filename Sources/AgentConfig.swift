import Foundation

/// The user's switches for the agent chip and its two backends.
struct AgentConfiguration: Codable, Equatable {
    /// False removes the chip entirely and stops both bridges.
    var enabled: Bool
    /// False keeps the opencode bridge but stops the herdr one.
    ///
    /// On by default, including for a legacy file that predates the key: the
    /// chip still hides itself while neither backend has anything to show.
    var herdrEnabled: Bool

    private enum CodingKeys: String, CodingKey {
        case enabled
        case herdrEnabled
    }

    init(enabled: Bool, herdrEnabled: Bool = true) {
        self.enabled = enabled
        self.herdrEnabled = herdrEnabled
    }

    /// Reads `herdrEnabled` as true when an older file does not carry it, so an
    /// existing agent.json keeps its meaning after the herdr backend lands.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        herdrEnabled = try container.decodeIfPresent(Bool.self, forKey: .herdrEnabled) ?? true
    }

    /// On by default: the chip hides itself while no service file exists, so a
    /// fresh install with no opencode running looks exactly as before.
    static let `default` = AgentConfiguration(enabled: true, herdrEnabled: true)
}

/// `agent.json`: the one switch that decides whether the chip exists at all.
///
/// Same pattern as `clock.json` and `ime.json`: a small JSON file in the app's
/// Application Support directory, read once and written atomically.
enum AgentConfig {
    /// Where the agent configuration is stored.
    ///
    /// Assigning a new path drops the cache, so a redirected path is picked up
    /// by the next read.
    static var configurationPath: String {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return storedPath
        }
        set {
            stateLock.lock()
            storedPath = newValue
            store.invalidate()
            stateLock.unlock()
        }
    }

    private static var storedPath = (NSString(string: "~/Library/Application Support/Ribbon/agent.json") as NSString)
        .expandingTildeInPath
    private static let stateLock = NSRecursiveLock()

    /// A file that does not decode is left alone, so a hand edit is never
    /// overwritten; the chip runs on the built-in default meanwhile.
    private static let store = JSONConfigStore<AgentConfiguration>(
        path: { configurationPath },
        fallback: { .default },
        malformed: .keepFile,
        label: "agent config"
    )

    static func current() -> AgentConfiguration {
        store.load()
    }

    /// Whether the chip is enabled. The controller reads this on every start and
    /// every publish, so a menu toggle takes effect without a restart.
    static var isEnabled: Bool {
        current().enabled
    }

    /// Whether the herdr backend may run. ANDed with `isEnabled` by the caller:
    /// the herdr switch is only meaningful while the chip itself exists.
    static var isHerdrEnabled: Bool {
        current().herdrEnabled
    }

    /// Writes the chip switch and returns whether the file was written.
    ///
    /// The herdr switch is carried over instead of resetting: the two switches
    /// share one file, and toggling one must not change the other.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        var configuration = current()
        configuration.enabled = enabled
        return store.save(configuration)
    }

    /// Writes the herdr switch, keeping the chip switch as it is.
    @discardableResult
    static func setHerdrEnabled(_ enabled: Bool) -> Bool {
        var configuration = current()
        configuration.herdrEnabled = enabled
        return store.save(configuration)
    }

    /// Drops the cached value so the next read comes from disk.
    static func invalidate() {
        store.invalidate()
    }
}
