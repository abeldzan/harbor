import Foundation
import SystemConfiguration

// What a desktop that serves a home, such as a NAS, needs from Harbor and from this Mac.

extension Desktops {
    /// Where servers have their web pages, the likeliest first: 5666 is fnOS's, 8123 Home Assistant's, 8096 Jellyfin's.
    static let webPages = [("http", 80), ("http", 5666), ("http", 8123), ("http", 8096), ("http", 5000), ("http", 8080), ("http", 3000),
                           ("https", 443), ("https", 9090), ("https", 8006), ("https", 8443)]

    /// The web page of one that runs, if it has one. Takes up to two seconds.
    public static func webPage(_ d: Desktop) -> URL? {
        guard !d.address.isEmpty else { return nil }
        // Its certificate is its own, if it has one at all.
        let said = Daemon.shell("/usr/bin/curl", ["-skZ", "--max-time", "2", "-w", "%{url} %{http_code}\n"]
                                + webPages.flatMap { ["-o", "/dev/null", "\($0.0)://\(d.address):\($0.1)/"] })
        return webPage(d, answers: said)
    }

    /// `answers`: a line for each page that was asked for, with its status, or 000 where nothing answered.
    static func webPage(_ d: Desktop, answers: String) -> URL? {
        let there = Set(answers.split(separator: "\n").filter { !$0.hasSuffix(" 000") }.compactMap { $0.split(separator: " ").first.map(String.init) })
        guard let (scheme, port) = webPages.first(where: { there.contains("\($0.0)://\(d.address):\($0.1)/") }) else { return nil }
        // On the home network, the address is what other devices open too.
        return URL(string: "\(scheme)://\(d.homeAddress ?? d.domain)\(["http": 80, "https": 443][scheme] == port ? "" : ":\(port)")/")
    }

    /// The Mac's interface to put one on the home network by: the one the Mac itself uses, if it can be.
    public static func homeNetwork(_ bridges: [(id: String, name: String)]) -> String? {
        let main = (SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any])?["PrimaryInterface"] as? String
        return (bridges.first { $0.id == main } ?? bridges.first)?.id
    }

    /// Whether one that runs was started with other settings than it has now.
    public static func needsRestart(_ d: Desktop) -> Bool {
        guard let pid = runningPID(d) else { return false }
        return !wasStarted(Daemon.shell("/bin/ps", ["-ww", "-o", "args=", "-p", "\(pid)"]), as: d)
    }

    static func wasStarted(_ command: String, as d: Desktop) -> Bool {
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        func given(_ flag: String) -> [String] { zip(words, words.dropFirst()).filter { $0.0 == flag }.map(\.1) }
        return given("--cpus") == ["\(d.cpus)"] && given("--memory") == ["\(d.memoryMiB)"] && given("--bridge") == (d.bridge.map { [$0] } ?? [])
            && given("--screen") == (d.screen == false ? ["0"] : [])
            && given("--drive").map { $0.split(separator: ":", maxSplits: 1).last.map(String.init) } == handedOver(d)
    }

    /// Whether anything has been put on its disk: an installer makes partitions first.
    public static func hasSystem(_ d: Desktop) -> Bool {
        // On a drive that isn't connected, there's nothing to install either.
        guard let disk = try? FileHandle(forReadingFrom: file(d, "disk.img")) else { return Self.disk(d, systemDisk).isElsewhere }
        defer { try? disk.close() }
        return (try? disk.read(upToCount: 512))?.suffix(2) == Data([0x55, 0xAA])
    }

    /// A name for one from this ISO: "fnos" from fnos_arm_1.2.iso.
    public static func name(forISO file: String) -> String {
        let word = String(file.lowercased().prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(20))
        return word.first?.isLetter == true && word != "iso" && isValidName(word) ? word : "\(ownISO.id)-desktop"
    }
}

/// Whether this Mac comes back after a power cut with nobody there, as far as macOS's settings go.
public struct Unattended: Sendable, Equatable {
    /// Missing on a MacBook, whose battery has it go on.
    public let startsUp: Bool?
    public let logsIn: Bool
    /// macOS doesn't log anyone in by itself while it's on.
    public let fileVault: Bool

    init(power: String, vault: String, user: String?) {
        let settings: [[Substring]] = power.split(separator: "\n").map { $0.split(separator: " ") }  // in one line with the next, Swift 6.2 gives up on it
        startsUp = settings.first { $0.first == "autorestart" }.map { $0.last == "1" }
        fileVault = vault.contains("FileVault is On")
        logsIn = user?.isEmpty == false && !fileVault
    }

    public static func read() -> Unattended {
        Unattended(power: Daemon.shell("/usr/bin/pmset", ["-g"]), vault: Daemon.shell("/usr/bin/fdesetup", ["status"]),
                   user: NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.loginwindow.plist")?["autoLoginUser"] as? String)
    }
}
