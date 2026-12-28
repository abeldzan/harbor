import Foundation

/// Windows 11 for ARM, put on a desktop's disk without Windows' own Setup: the machine starts Windows PE from a disk made
/// here out of the image Microsoft hands out, and vm/windows/startnet.cmd copies Windows and Harbor's drivers over.
enum WindowsSetup {
    /// Microsoft's server only has it without TLS; the checksum says whether it's the right file.
    // shortcut: one version, in English; products.cab at Microsoft lists the newest one in each language.
    static let image = (url: URL(string: "http://dl.delivery.mp.microsoft.com/filestreamingservice/files/37acc189-7f4f-4e07-976c-1cf0a099ec79/26100.4349.250607-1500.ge_release_svc_refresh_CLIENTCONSUMER_RET_A64FRE_en-us.esd")!,
                        sha256: "c01b6f474c772093159b63fb3a168d2666556b223d288f67efc37c4fbaeddd25")
    /// What Windows takes on the disk once it's copied, in bytes.
    static let installedSize: Int64 = 13_300_000_000
    static let volumes = (boot: "HARBORBOOT", data: "HARBORDATA")

    /// What `just windows` builds: the firmware, the drivers, and vm/windows.
    static func files() throws -> URL {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let places = [Harbor.resources.appendingPathComponent("vm"), source.appendingPathComponent("../../build/vm").standardized]
        guard let found = places.map({ $0.appendingPathComponent("windows") }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw VM.Failure("What installs Windows is missing from the app (just windows builds it).")
        }
        return found
    }

    /// The firmware's settings, such as which disk to start from: 64 MB, nearly all of it empty.
    static func makeVariables(at file: URL) throws {
        try Data(contentsOf: files().appendingPathComponent("firmware-vars.fd")).write(to: file)
        guard truncate(file.path, 64 << 20) == 0 else { throw VM.Failure("Could not write \(file.path)") }
    }

    /// Makes the disk that installs Windows, in `folder`: a volume Windows PE starts from, and one with the image.
    static func makeInstaller(_ disk: URL, image: URL, answers: String, gpu: Bool, in folder: URL) throws {
        let fm = FileManager.default, files = try files(), guest = files.appendingPathComponent("guest")
        let tool = Bundle.main.executableURL!.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("harbor-wim")
        guard fm.isExecutableFile(atPath: tool.path) else { throw VM.Failure("harbor-wim is missing from the app.") }
        let work = folder.appendingPathComponent("work")
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        // The image's first part is what's on Windows' installation disc, the third its Windows PE, the sixth Windows 11 Pro.
        let media = work.appendingPathComponent("media"), pe = work.appendingPathComponent("boot.wim"), unattend = work.appendingPathComponent("unattend.xml")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        try run(tool, ["extract", image.path, "1", media.path], "unpack Windows")
        try answers.write(to: unattend, atomically: true, encoding: .utf8)
        var added = ["\(unattend.path)=/harbor/unattend.xml"]
        for name in try fm.contentsOfDirectory(atPath: guest.path) {
            let to = ["startnet.cmd", "winpeshl.ini"].contains(name) ? "/Windows/System32" : "/harbor"
            added.append("\(guest.appendingPathComponent(name).path)=\(to)/\(name)")
        }
        // shortcut: it's the authority of now; one made later (Harbor's VM starting over) isn't trusted in this Windows.
        if fm.fileExists(atPath: HTTPS.authorityFile.path) { added.append("\(HTTPS.authorityFile.path)=/harbor/harbor-ca.crt") }
        let drivers = files.appendingPathComponent("drivers")
        for driver in try fm.contentsOfDirectory(atPath: drivers.path) {
            let from = drivers.appendingPathComponent(driver)
            for name in try fm.contentsOfDirectory(atPath: from.path) { added.append("\(from.appendingPathComponent(name).path)=/harbor/drivers/\(driver)/\(name)") }
        }
        if gpu {
            let from = files.appendingPathComponent("gpu")
            for name in try fm.contentsOfDirectory(atPath: from.path) { added.append("\(from.appendingPathComponent(name).path)=/harbor/gpu/\(name)") }
        }
        try run(tool, ["boot", image.path, "3", pe.path] + added, "unpack Windows")

        let size = try fm.attributesOfItem(atPath: image.path)[.size] as? Int64 ?? 0
        guard fm.createFile(atPath: disk.path, contents: nil, attributes: [.posixPermissions: 0o600]), truncate(disk.path, size + 2 << 30) == 0 else { throw VM.Failure("Could not create \(disk.path)") }
        try attached(disk) { device in
            try run(diskutil, ["partitionDisk", device, "GPT", "FAT32", volumes.boot, "1g", "ExFAT", volumes.data, "R"], "make the installation disk")
            let boot = try mounted(volumes.boot, of: device), data = try mounted(volumes.data, of: device)
            for name in ["bootmgr.efi", "boot", "efi"] { try fm.copyItem(at: media.appendingPathComponent(name), to: boot.appendingPathComponent(name)) }
            try fm.createDirectory(at: boot.appendingPathComponent("sources"), withIntermediateDirectories: true)
            try fm.copyItem(at: pe, to: boot.appendingPathComponent("sources/boot.wim"))
            try fm.copyItem(at: image, to: data.appendingPathComponent("install.esd"))
        }
    }

    /// How the installation ended, which startnet.cmd left on its disk: nil if Windows is installed, else what went wrong.
    static func problem(on disk: URL) -> String? {
        var said: String? = "Windows' installer stopped before it was done."
        do {
            try attached(disk) { device in
                run(diskutil, ["mountDisk", device])
                let data = try mounted(volumes.data, of: device)
                if FileManager.default.fileExists(atPath: data.appendingPathComponent("installed").path) { said = nil; return }
                if let error = try? String(contentsOf: data.appendingPathComponent("error.txt"), encoding: .utf8) { said = error.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        } catch { said = "\(error)" }
        return said
    }

    // MARK: Windows' answers

    /// What Windows asks at its first start: its name, the user, and where they are. The user is logged in by itself, as on
    /// the Linux desktops.
    static func answers(_ d: Desktop, password: String, scale: Int, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        func xml(_ s: String) -> String {
            [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")].reduce(s) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        }
        func component(_ name: String, _ body: String) -> String {
            "<component name=\"Microsoft-Windows-\(name)\" processorArchitecture=\"arm64\" publicKeyToken=\"31bf3856ad364e35\" language=\"neutral\" versionScope=\"nonSxS\">\(body)</component>"
        }
        func script(_ name: String) -> String { xml("powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"C:\\Program Files\\Harbor\\\(name)") }
        let secret = "<Password><Value>\(xml(password))</Value><PlainText>true</PlainText></Password>", user = xml(d.user)
        let region = region(locale), zone = windowsName(of: timeZone).map { "<TimeZone>\(xml($0))</TimeZone>" } ?? ""
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <settings pass="specialize">
            \(component("Shell-Setup", "<ComputerName>\(computerName(d))</ComputerName>\(zone)"))
            \(component("Deployment", "<RunSynchronous><RunSynchronousCommand wcm:action=\"add\"><Order>1</Order><Path>\(script("setup.ps1\""))</Path></RunSynchronousCommand></RunSynchronous>"))
            </settings>
            <settings pass="oobeSystem">
            \(component("International-Core", "<InputLocale>\(region)</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>\(region)</UserLocale>"))
            \(component("Shell-Setup", """
                <OOBE><HideEULAPage>true</HideEULAPage><HideOEMRegistrationScreen>true</HideOEMRegistrationScreen><HideOnlineAccountScreens>true</HideOnlineAccountScreens>\
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE><ProtectYourPC>3</ProtectYourPC><SkipMachineOOBE>true</SkipMachineOOBE><SkipUserOOBE>true</SkipUserOOBE></OOBE>
                <UserAccounts><LocalAccounts><LocalAccount wcm:action="add"><Name>\(user)</Name><Group>Administrators</Group>\(secret)</LocalAccount></LocalAccounts></UserAccounts>
                <AutoLogon><Enabled>true</Enabled><LogonCount>9999999</LogonCount><Username>\(user)</Username>\(secret)</AutoLogon>
                <FirstLogonCommands><SynchronousCommand wcm:action="add"><Order>1</Order><CommandLine>\(script("scale.ps1\" \(scale)"))</CommandLine></SynchronousCommand>\
                <SynchronousCommand wcm:action="add"><Order>2</Order><CommandLine>\(script("smooth.ps1\""))</CommandLine></SynchronousCommand></FirstLogonCommands>
                """))
            </settings>
            </unattend>
            """
    }

    /// Windows names are 15 characters at most, not only digits, and not the user's.
    static func computerName(_ d: Desktop) -> String {
        var name = String(d.name.prefix(15))
        while name.hasSuffix("-") { name.removeLast() }
        return name == d.user || name.allSatisfy(\.isNumber) ? "pc-\(name.prefix(12))" : name
    }

    /// Names Windows has already given to others.
    static func isValidUser(_ name: String) -> Bool {
        !["administrator", "guest", "defaultaccount", "wdagutilityaccount", "system", "network", "local", "none", "con", "prn", "aux", "nul"].contains(name) && name.count <= 20
    }

    /// The keyboard and the formats. Windows stops at a region it doesn't know, so only sure ones.
    static func region(_ locale: Locale) -> String {
        let here = locale.identifier(.bcp47).split(separator: "-").map(String.init)
        guard let language = here.first, let region = locale.region?.identifier else { return "en-US" }
        let known = ["en-US", "en-GB", "en-CA", "en-AU", "en-NZ", "en-IE", "en-IN", "de-DE", "de-AT", "de-CH", "fr-FR", "fr-CA", "fr-BE", "fr-CH", "es-ES", "es-MX", "it-IT", "pt-PT", "pt-BR",
                     "nl-NL", "nl-BE", "sv-SE", "nb-NO", "da-DK", "fi-FI", "pl-PL", "cs-CZ", "hu-HU", "ro-RO", "tr-TR", "el-GR", "he-IL", "ja-JP", "ko-KR", "ru-RU", "uk-UA"]
        return known.first { $0 == "\(language)-\(region)" } ?? "en-US"
    }

    /// "GMT Standard Time" for Europe/London, from macOS' ICU, whose function for it has no header; nil if it's gone.
    static func windowsName(of zone: TimeZone) -> String? {
        typealias Find = @convention(c) (UnsafePointer<UInt16>, Int32, UnsafeMutablePointer<UInt16>, Int32, UnsafeMutablePointer<Int32>) -> Int32
        guard let icu = dlopen("/usr/lib/libicucore.dylib", RTLD_LAZY), let found = dlsym(icu, "ucal_getWindowsTimeZoneID") else { return nil }
        var name = [UInt16](repeating: 0, count: 128), error: Int32 = 0
        let id = Array(zone.identifier.utf16)
        let count = unsafeBitCast(found, to: Find.self)(id, Int32(id.count), &name, Int32(name.count), &error)
        return error <= 0 && count > 0 && count < name.count ? String(decoding: name.prefix(Int(count)), as: UTF16.self) : nil
    }

    // MARK: Disks

    private static let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil"), hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")

    @discardableResult
    private static func run(_ tool: URL, _ args: [String]) -> (status: Int32, said: String) {
        let p = Process(), out = Pipe()
        p.executableURL = tool; p.arguments = args; p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { return (-1, "\(error)") }
        let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, said)
    }
    @discardableResult
    private static func run(_ tool: URL, _ args: [String], _ what: String) throws -> String {
        let (status, said) = run(tool, args)
        guard status == 0 else { throw VM.Failure("Could not \(what): \(said.suffix(400))") }
        return said
    }

    private static func attached(_ disk: URL, _ use: (String) throws -> Void) throws {
        let said = try run(hdiutil, ["attach", "-nomount", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage", disk.path], "open the installation disk")
        // After a warning that hdiutil is getting old.
        guard let device = said.split(whereSeparator: \.isWhitespace).first(where: { $0.hasPrefix("/dev/disk") }).map(String.init) else { throw VM.Failure("Could not open the installation disk: \(said)") }
        defer { if run(hdiutil, ["detach", device]).status != 0 { run(hdiutil, ["detach", "-force", device]) } }
        try use(device)
    }

    private static func mounted(_ volume: String, of device: String) throws -> URL {
        for part in 1...3 {
            let said = Data(run(diskutil, ["info", "-plist", "\(device)s\(part)"]).said.utf8)
            let info = try? PropertyListSerialization.propertyList(from: said, format: nil) as? [String: Any]
            if info?["VolumeName"] as? String == volume, let at = info?["MountPoint"] as? String, !at.isEmpty { return URL(fileURLWithPath: at) }
        }
        throw VM.Failure("The installation disk has no volume \(volume).")
    }
}
