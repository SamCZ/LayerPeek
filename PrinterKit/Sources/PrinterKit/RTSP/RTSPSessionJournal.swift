import Foundation

/// Remembers the camera sessions that are open, across launches.
///
/// Why this exists: the UniFormation GK3 Pro's camera server never gives a session up on its own. Closing
/// the connection, the announced 60 s timeout, even switching the stream off (Cmd 386) leave it running -
/// the printer goes on sending video to an address nobody listens on and counts the viewer for ever. Only
/// TEARDOWN ends a session, and it works from any later connection as long as it names the session. So
/// every session is written down the moment it exists and crossed out when it was torn down; whatever is
/// still written down when the camera is next opened (the app was killed, the phone left the Wi-Fi) is torn
/// down first.
public final class RTSPSessionJournal: @unchecked Sendable {
    public static let shared = RTSPSessionJournal(defaults: .standard)

    private let defaults: UserDefaults?
    private let key = "PrinterKit.openCameraSessions"
    private let lock = NSLock()
    private var memory: [String: [String]] = [:]

    /// `defaults: nil` keeps the notes in memory only (tests, the command-line probe).
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        if let stored = defaults?.dictionary(forKey: key) as? [String: [String]] {
            memory = stored
        }
    }

    public func record(session: String, for url: String) {
        change { entries in
            var list = entries[url] ?? []
            if !list.contains(session) { list.append(session) }
            entries[url] = Array(list.suffix(16))
        }
    }

    public func remove(session: String, for url: String) {
        change { entries in
            entries[url]?.removeAll(where: { $0 == session })
            if entries[url]?.isEmpty == true { entries[url] = nil }
        }
    }

    /// The sessions written down for a camera that were never torn down.
    public func sessions(for url: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return memory[url] ?? []
    }

    private func change(_ body: (inout [String: [String]]) -> Void) {
        lock.lock()
        body(&memory)
        let snapshot = memory
        lock.unlock()
        defaults?.set(snapshot, forKey: key)
    }
}
