import Foundation

/// New versions of the app. Homebrew installs Harbor, so it installs these too: Harbor says when there is one, has
/// Homebrew put it in place, and starts again as it.
public enum Updates {
    public struct Update: Equatable, Sendable {
        public let version: String
        /// It's in the app's place already, by the app or by `brew upgrade` in Terminal, and runs once Harbor restarts.
        public let installed: Bool
        public var page: URL { URL(string: "https://github.com/abeldzan/harbor/releases/tag/v\(version)")! }
    }

    /// What Homebrew installs from, so a version shows once `brew upgrade` has it, not when its release is made.
    static let caskFile = URL(string: "https://raw.githubusercontent.com/abeldzan/homebrew-tap/HEAD/Casks/harbor.rb")!
    /// Where Homebrew is on Apple silicon, which Harbor needs.
    static let homebrew = "/opt/homebrew"

    /// A version newer than this one, if there is one.
    public static func check() async throws -> Update? {
        if let update = inPlace() { return update }
        let (data, response) = try await URLSession.shared.data(from: caskFile)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let version = version(inCask: String(decoding: data, as: UTF8.self)) else {
            throw VM.Failure("Could not read Harbor's newest version.")
        }
        return isNewer(version) ? Update(version: version, installed: false) : nil
    }

    /// Whether Homebrew installed this app, rather than a dmg or a build.
    public static let homebrewed = isHomebrewed(Bundle.main.bundleURL, caskroom: URL(fileURLWithPath: "\(homebrew)/Caskroom/harbor"))

    /// Has Homebrew put the newest version in this one's place, which goes on running until `relaunch`.
    public static func install() async throws -> Update {
        let brew = "\(homebrew)/bin/brew"
        // Its own update first: it does that by itself only once a day. One tap that fails doesn't matter to Harbor's.
        let said = await Task.detached { Daemon.shell("/bin/sh", ["-c", "\(brew) update --quiet; \(brew) upgrade --cask abeldzan/tap/harbor"]) }.value
        trace("update: \(said)")
        guard let update = inPlace() else {
            throw VM.Failure("Homebrew didn't update Harbor. In Terminal, try: brew upgrade --cask abeldzan/tap/harbor\n\n\(said.split(separator: "\n").suffix(5).joined(separator: "\n"))")
        }
        return update
    }

    /// Opens the app again once this process has quit, which the caller does next.
    public static func relaunch() throws {
        _ = try VM.spawnDetached("/bin/sh", ["-c", "while kill -0 \(getpid()); do sleep 0.2; done; open \"$0\"", Bundle.main.bundlePath], log: "/dev/null", env: [])
    }

    /// The app on the disk, when it's newer than the one that runs. Not through Bundle, which remembers what it read.
    static func inPlace(_ app: URL = Bundle.main.bundleURL) -> Update? {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let version = info?["CFBundleShortVersionString"] as? String, isNewer(version) else { return nil }
        return Update(version: version, installed: true)
    }

    /// Homebrew keeps a link to each app it installed, in a folder named after the version.
    static func isHomebrewed(_ app: URL, caskroom: URL) -> Bool {
        let versions = (try? FileManager.default.contentsOfDirectory(at: caskroom, includingPropertiesForKeys: nil)) ?? []
        return versions.contains { $0.appendingPathComponent("Harbor.app").resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path }
    }

    static func version(inCask cask: String) -> String? {
        cask.firstMatch(of: #/(?m)^\s*version "([0-9.]+)"/#).map { String($0.1) }
    }

    static func isNewer(_ version: String, than current: String = Harbor.version) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }
}
