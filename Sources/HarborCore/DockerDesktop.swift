import Foundation

/// Docker Desktop's images and volumes, copied into Harbor while Docker Desktop runs. Its engine writes each to a file
/// in ~/.harbor/tmp (Docker Desktop shares /Users by default), Harbor's reads it back (Transfers), and the file goes.
/// Containers aren't copied: `docker compose up` recreates them from the images and volumes.
public enum DockerDesktop {
    static var socket: String { FileManager.default.homeDirectoryForCurrentUser.path + "/.docker/run/docker.sock" }

    /// Docker Desktop's engine answers.
    public static var isRunning: Bool { (try? cli(["version", "-f", "{{.Server.Version}}"])) != nil }

    /// Copies every tagged image and every volume Harbor doesn't have yet; `progress` gets a line per step.
    /// Returns a summary.
    public static func importAll(progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let tmp = Harbor.root.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let images = try cli(["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]).split(separator: "\n").map(String.init)
            .filter { !$0.contains("<none>") }
        if !images.isEmpty {
            progress("Copying \(images.count) images…")
            // One archive: layers the images share are written once.
            let file = tmp.appendingPathComponent("docker-desktop-images.tar")
            defer { try? FileManager.default.removeItem(at: file) }
            try cli(["save", "-o", file.path] + images)
            try await Transfers.importImage(file)
        }
        let have = Set(try await Transfers.run("docker volume ls -q").split(separator: "\n").map(String.init))
        let volumes = try cli(["volume", "ls", "-q"]).split(separator: "\n").map(String.init)
        let copy = volumes.filter { !have.contains($0) }
        // Now, rather than after a volume is made.
        if !copy.isEmpty { try await Transfers.run("docker image inspect \(Transfers.tool) >/dev/null 2>&1 || docker pull -q \(Transfers.tool)") }
        for (i, name) in copy.enumerated() {
            progress("Copying volume \(name) (\(i + 1) of \(copy.count))…")
            let file = tmp.appendingPathComponent("docker-desktop-volume.tar.gz")
            defer { try? FileManager.default.removeItem(at: file) }
            try cli(["run", "--rm", "-v", "\(name):/v:ro", "-v", "\(tmp.path):/out", Transfers.tool, "tar", "czf", "/out/" + file.lastPathComponent, "-C", "/v", "."])
            do { try await Transfers.importVolume(file, as: name) } catch {
                // Half a volume would pass for a copied one the next time.
                _ = try? await Transfers.run("docker volume rm -f \(Transfers.q(name))")
                throw error
            }
        }
        let skipped = volumes.count - copy.count
        return "Copied \(images.count) images and \(copy.count) volumes" + (skipped > 0 ? " (\(skipped) already in Harbor, left as they are)." : ".")
    }

    /// Runs the docker CLI against Docker Desktop's engine; throws its output if it fails.
    @discardableResult
    static func cli(_ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Daemon.dockerCLI)
        p.arguments = ["-H", "unix://" + socket] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Docker.Failure(description: out) }
        return out
    }
}
