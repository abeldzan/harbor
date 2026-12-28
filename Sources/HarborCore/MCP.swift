import Foundation

/// `hb mcp`: Harbor as an MCP server (JSON-RPC, a message a line on stdin and stdout), for AI agents. Each tool is an hb
/// command, run as a child of hb itself, so an agent gets what a person typing it gets, errors included.
public enum MCP {
    struct Bad: Error { let message: String }

    struct Tool {
        let name: String, description: String
        var properties: [String: Any] = ["name": nameProperty]
        var required = ["name"]
        let annotations: [String: Any]
        /// It answers with a picture: the PNG file its command names with `picture`, when it does.
        var image = false
        /// The hb command it is, and how many seconds it may take.
        let command: ([String: Any]) throws -> (args: [String], timeout: Double)
    }

    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let nameProperty: [String: Any] = ["type": "string", "description": "A name from list. A pod can be namespace/name."]
    static let readOnly: [String: Any] = ["readOnlyHint": true, "openWorldHint": false]
    static let changes: [String: Any] = ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": false]

    static let instructions = """
        Harbor runs Docker, Kubernetes, Linux machines and desktops on this Mac. list shows them all. Each has a domain \
        the Mac reaches (NAME.\(Harbor.domain), or SERVICE.PROJECT.\(Harbor.domain) for compose), with every port open. \
        A machine is a Linux system with the user's account and the Mac's /Users at the same path: run code there \
        rather than on the Mac, and remember that changing files under /Users changes them on the Mac.
        For code you don't trust, make a sandbox: create_machine with files false (no /Users), network false (offline once \
        set up, so install what it needs first in another machine, or leave the network on), and temporary true. \
        snapshot a machine before a risky step, and rollback to undo everything since, even after a temporary one is gone.
        A desktop (in list with "desktop": Linux or Windows, with a screen) is used as a person would: desktop_screenshot \
        shows its screen, and places for desktop_click and the others are pixels of that picture. Each of them answers \
        with a picture of the screen once it settles (or says it didn't change), so look at that rather than taking another. \
        For an app that is still opening or a page still loading, desktop_screenshot with wait answers once it has, rather than sleeping. \
        In a Linux desktop, run \
        is quicker than clicking for anything a command does.
        urls gives the addresses of what runs, and share_folder gives a desktop a folder of the Mac.
        guide returns the whole guide to Harbor: read it before working with desktops, sandboxes, or addresses and ports.
        """

    /// A name an hb command takes: not empty, and not taken for a flag.
    static func name(_ a: [String: Any]) throws -> String {
        guard let n = a["name"] as? String, !n.isEmpty, !n.hasPrefix("-") else { throw Bad(message: "name: give a name from list.") }
        return n
    }

    /// An argument that a tool passed over would be one an agent counts on: a sandbox that has the Mac's files.
    static func check(_ arguments: [String: Any], for tool: Tool) throws {
        for (key, value) in arguments {
            guard let property = tool.properties[key] as? [String: Any] else {
                throw Bad(message: "\(key): \(tool.name) has no such argument. It takes: \(tool.properties.keys.sorted().joined(separator: ", ")).")
            }
            if property["type"] as? String == "boolean", !(value is Bool) { throw Bad(message: "\(key): true or false, without quotes.") }
        }
    }

    static func place(_ a: [String: Any], _ x: String = "x", _ y: String = "y") throws -> [String] {
        guard let px = a[x] as? NSNumber, let py = a[y] as? NSNumber else { throw Bad(message: "\(x), \(y): a place in desktop_screenshot's picture.") }
        return ["\(px.intValue)", "\(py.intValue)"]
    }
    static let placeProperties: [String: Any] = [
        "name": ["type": "string", "description": "A desktop from list."],
        "x": ["type": "integer", "description": "Pixels from the left of desktop_screenshot's picture."],
        "y": ["type": "integer", "description": "Pixels from its top."],
        "screenshot": ["type": "boolean", "description": "Answer with a picture of the screen once it settles (default true). false is quicker, for an action you follow right away without looking."],
        "intent": ["type": "string", "description": "What this step is for, in a few words, as \"Opening Settings\": the person watching the desktop sees it under your pointer."],
    ]
    static func screen(_ tool: String, _ description: String, properties: [String: Any] = [:], required: [String] = [],
                       _ action: @escaping ([String: Any]) throws -> [String]) -> Tool {
        Tool(name: tool, description: description, properties: placeProperties.merging(properties) { $1 }, required: ["name"] + required,
             annotations: ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": true], image: true) { a in
            let intent = (a["intent"] as? String).flatMap { $0.isEmpty ? nil : ["--intent", $0] } ?? []
            let shot = a["screenshot"] as? Bool == false ? [] : ["--shot", picture]
            return (["screen", try name(a)] + intent + shot + (try action(a)), 300)
        }
    }

    static func power(_ verb: String, _ what: String) -> Tool {
        Tool(name: verb, description: what, annotations: changes) { ([verb, try name($0)], 700) }  // Windows gets ten minutes to shut down
    }

    static func folder(_ a: [String: Any]) throws -> String {
        // hb takes a relative path from its own folder, which an agent doesn't know.
        guard let f = a["folder"] as? String, f.hasPrefix("/") || f.hasPrefix("~") else { throw Bad(message: "folder: give its whole path on the Mac.") }
        return f
    }
    static let folderProperties: [String: Any] = ["name": placeProperties["name"]!, "folder": ["type": "string", "description": "Its whole path on the Mac."]]

    static let tools: [Tool] = [
        Tool(name: "guide", description: "How Harbor works and how to use these tools well: machines, sandboxes and snapshots, addresses and ports (the Mac's included), and desktops' screens.",
             properties: [:], required: [], annotations: readOnly) { _ in (["skill"], 10) },
        Tool(name: "list", description: "List machines (Linux machines and desktops), containers and pods, as JSON: name, state, domain and more.",
             properties: ["all": ["type": "boolean", "description": "Include Kubernetes' own pods (kube-system)."]], required: [],
             annotations: readOnly) { a in (["ls", "--json"] + (a["all"] as? Bool == true ? ["-a"] : []), 60) },
        Tool(name: "run",
             description: "Run a shell command (sh -c) in a machine, container or pod, and return its output and exit status. "
                 + "In a machine it runs as the user, from their home, starting the machine if it's stopped. "
                 + "Windows desktops, ones from the user's own ISO (list says iso) and images without sh can't run commands.",
             properties: ["name": nameProperty, "command": ["type": "string", "description": "The command, for sh -c."],
                          "timeout_seconds": ["type": "integer", "description": "Stop it after this long (default 120, at most 3600)."]],
             required: ["name", "command"], annotations: ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": true]) { a in
            guard let command = a["command"] as? String, !command.isEmpty else { throw Bad(message: "command: give one.") }
            let timeout = min(max((a["timeout_seconds"] as? NSNumber)?.doubleValue ?? 120, 1), 3600)
            return (["run", try name(a), "sh", "-c", command], timeout)
        },
        Tool(name: "logs", description: "The last lines of a machine's, container's or pod's logs.",
             properties: ["name": nameProperty, "lines": ["type": "integer", "description": "How many (default 200)."]],
             annotations: readOnly) { a in
            let lines = max((a["lines"] as? NSNumber)?.intValue ?? 200, 1)
            return (["logs", try name(a), "-n", "\(lines)"], 60)
        },
        Tool(name: "urls",
             description: "The addresses that containers, Kubernetes services, machines and desktops answer on from the Mac, a line a port: URLs for the port that serves web pages, host:port for the others. Only what runs.",
             properties: ["name": ["type": "string", "description": "Only this one: a name from list, or a service, also as namespace/name."],
                          "all": ["type": "boolean", "description": "Include Kubernetes' own services."]], required: [], annotations: readOnly) { a in
            (["urls"] + (a["name"] == nil ? [] : [try name(a)]) + (a["all"] as? Bool == true ? ["-a"] : []), 60)
        },
        power("start", "Start a machine or container."),
        power("stop", "Stop a machine or container."),
        power("restart", "Restart a machine, container or pod."),
        Tool(name: "delete", description: "Delete a machine or container. A machine's disk and snapshots go with it: what is outside /Users and /Volumes is lost.",
             annotations: ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": false]) { (["rm", "-f", try name($0)], 300) },
        Tool(name: "create_machine",
             description: "Make a Linux machine: the user's account with sudo, the Mac's /Users, and NAME.\(Harbor.domain). Takes a minute or more.",
             properties: ["name": ["type": "string", "description": "Lowercase letters, digits and dashes, like my-box."],
                          "distro": ["type": "string", "enum": Machines.distros.map(\.id), "description": "ubuntu if left out."],
                          "intel": ["type": "boolean", "description": "Run it as x86-64 (translated, slower)."],
                          "temporary": ["type": "boolean", "description": "Deleted when it stops (its snapshots stay)."],
                          "files": ["type": "boolean", "description": "The Mac's /Users and /Volumes in it (default true). Without them it has no systemd."],
                          "network": ["type": "boolean", "description": "A network once it's set up (default true). Without, it reaches nothing and nothing reaches it."]],
             annotations: changes) { a in
            var args = ["new", try name(a)]
            if let distro = a["distro"] as? String, !distro.isEmpty { args.append(distro) }
            if a["intel"] as? Bool == true { args.append("--intel") }
            if a["temporary"] as? Bool == true { args.append("--temp") }
            if a["files"] as? Bool == false { args.append("--no-files") }
            if a["network"] as? Bool == false { args.append("--offline") }
            return (args, 900)
        },
        Tool(name: "snapshot", description: "Keep what a machine has now: its own folders, not /Users or /Volumes, which are the Mac's.",
             properties: ["name": nameProperty, "snapshot": ["type": "string", "description": "What to call it (the time if left out)."]],
             annotations: changes) { a in
            (["snapshot", try name(a)] + ((a["snapshot"] as? String).map { [$0] } ?? []), 1800)
        },
        Tool(name: "rollback",
             description: "Make a machine again as it was at a snapshot (the newest if left out), even once it's gone. What runs in it stops, and everything it got since is lost.",
             properties: ["name": nameProperty, "snapshot": ["type": "string"]],
             annotations: ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": false]) { a in
            (["rollback", try name(a)] + ((a["snapshot"] as? String).map { [$0] } ?? []), 600)
        },
        Tool(name: "snapshots", description: "List a machine's snapshots, newest first, or every machine's.",
             properties: ["name": nameProperty], required: [], annotations: readOnly) { a in
            (["snapshots"] + (a["name"] == nil ? [] : [try name(a)]), 60)
        },
        Tool(name: "share_folder",
             description: "Share a folder of the Mac with a desktop, and say where the desktop has it. It has it at once, also while it runs, and can change what's in it.",
             properties: folderProperties, required: ["name", "folder"], annotations: changes) { (["share", try name($0), try folder($0)], 30) },
        Tool(name: "shared_folders", description: "The Mac's folders a desktop has, or every desktop's, and where it has each.",
             properties: ["name": placeProperties["name"]!], required: [], annotations: readOnly) { a in
            (["shares"] + (a["name"] == nil ? [] : [try name(a)]), 30)
        },
        Tool(name: "unshare_folder", description: "Stop sharing a folder of the Mac with a desktop. Nothing in it is deleted.",
             properties: folderProperties, required: ["name", "folder"], annotations: changes) { (["unshare", try name($0), try folder($0)], 30) },
        Tool(name: "desktop_screenshot",
             description: "A picture of a desktop's screen, Linux's or Windows', at most \(Int(DesktopControl.largest.width))×\(Int(DesktopControl.largest.height)). "
                 + "Places for the other desktop_ tools are its pixels. With region, a part of it up close, from the screen's own pixels, for text too small to read; places stay those of the whole picture. "
                 + "It takes a fraction of a second, but a client may hold it until commands sent in the same message end: call it by itself, or run a slow command in the background.",
             properties: ["name": placeProperties["name"]!,
                          "region": ["type": "array", "items": ["type": "integer"], "minItems": 4, "maxItems": 4,
                                     "description": "x, y, width, height in the whole picture."],
                          "wait": ["type": "number", "description": "Seconds to wait at most for the screen to change and settle first, as while an app opens or a page loads; it answers as soon as it has, or at once if the screen changed since the last picture."]],
             annotations: readOnly, image: true) { a in
            let region = (a["region"] as? [NSNumber])?.map { "\($0.intValue)" } ?? []
            guard region.isEmpty || region.count == 4 else { throw Bad(message: "region: x, y, width, height.") }
            let wait = (a["wait"] as? NSNumber).map { ["--wait", "\(min(30, max(0, $0.doubleValue)))"] } ?? []
            return (["screen", try name(a)] + wait + ["shot", picture] + region, 60)
        },
        screen("desktop_click", "Click at a place on a desktop's screen.",
               properties: ["button": ["type": "string", "enum": ["left", "right", "middle"], "description": "left if left out."],
                            "double": ["type": "boolean", "description": "A double click."],
                            "keys": ["type": "string", "description": "Keys held down while it clicks, like shift or ctrl+shift."]], required: ["x", "y"]) { a in
            let keys = (a["keys"] as? String).map { $0.split(separator: " ").joined(separator: "+") }.flatMap { $0.isEmpty ? nil : $0 }
            return ["click"] + (try place(a)) + [a["button"] as? String ?? "left"] + (a["double"] as? Bool == true ? ["double"] : []) + (keys.map { [$0] } ?? [])
        },
        screen("desktop_move", "Move the pointer to a place, as to show what's under it.", required: ["x", "y"]) { ["move"] + (try place($0)) },
        screen("desktop_drag", "Press the left button at x, y, move to to_x, to_y, and let go.",
               properties: ["to_x": ["type": "integer"], "to_y": ["type": "integer"]], required: ["x", "y", "to_x", "to_y"]) { a in
            ["drag"] + (try place(a)) + (try place(a, "to_x", "to_y"))
        },
        screen("desktop_scroll", "Turn the mouse's wheel at a place.",
               properties: ["direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                            "notches": ["type": "integer", "description": "How far (default 3)."]], required: ["x", "y", "direction"]) { a in
            guard let way = a["direction"] as? String, ["up", "down", "left", "right"].contains(way) else { throw Bad(message: "direction: up, down, left or right.") }
            return ["scroll"] + (try place(a)) + [way, "\(max((a["notches"] as? NSNumber)?.intValue ?? 3, 1))"]
        },
        screen("desktop_type", "Type text on a desktop's keyboard, into whatever has the focus. Only what a US keyboard types; \\n is Enter.",
               properties: ["text": ["type": "string"]], required: ["text"]) { a in
            guard let text = a["text"] as? String, !text.isEmpty else { throw Bad(message: "text: give some.") }
            return ["type", text]
        },
        screen("desktop_key", "Press keys on a desktop, for whatever has the focus, so look first: alt+f4 with nothing open shuts Windows down. Each one in turn, the ones joined by + together, like \"ctrl+l\" or \"alt+f4 enter\". "
                   + "Names: ctrl, shift, alt, super (the Windows key), enter, tab, esc, backspace, delete, space, up, down, left, right, home, end, pageup, pagedown, f1-f12, and letters.",
               properties: ["keys": ["type": "string"]], required: ["keys"]) { a in
            let keys = (a["keys"] as? String ?? "").split(separator: " ").map(String.init)
            guard !keys.isEmpty else { throw Bad(message: "keys: give some, like ctrl+c.") }
            return ["key"] + keys
        },
    ]

    static let capabilities: [String: Any] = ["tools": [String: Any](), "resources": [String: Any](),
                                              "extensions": ["io.modelcontextprotocol/skills": [String: Any]()]]

    /// The revision without a handshake: each request names it in _meta, and server/discover replaces initialize.
    /// Claude Code takes skills from servers only through it.
    static let stateless = "2026-07-28"

    /// Results it asks to say how long a client may keep them.
    static let cachedMethods: Set = ["server/discover", "tools/list", "resources/list", "resources/read", "skills/list", "skills/get"]

    static let serverInfo = ["name": "harbor", "version": "1"]

    /// Stands for the picture's file in a tool's command.
    static let picture = "{picture}"

    static func encode(_ object: [String: Any]) -> String { String(decoding: JSON.encode(object), as: UTF8.self) }

    /// The answer to one message, or nil when it wants none (a notification). `run` runs hb with arguments and a timeout.
    public static func reply(to line: String, run: ([String], Double) -> (status: Int32, output: String)) -> String? {
        guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "not JSON"]])
        }
        guard let id = message["id"], let method = message["method"] as? String else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        func result(_ r: [String: Any]) -> String {
            var r = r  // what the stateless revision asks of every result, which older clients pass over
            r["resultType"] = "complete"
            r["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
            if cachedMethods.contains(method) { r["ttlMs"] = 300_000; r["cacheScope"] = "public" }
            return encode(["jsonrpc": "2.0", "id": id, "result": r])
        }
        func error(_ code: Int, _ text: String) -> String { encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": text]]) }
        if let asked = (params["_meta"] as? [String: Any])?["io.modelcontextprotocol/protocolVersion"] as? String, asked != stateless {
            return encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32022, "message": "Unsupported protocol version",
                                                                  "data": ["supported": [stateless] + versions, "requested": asked]]])
        }
        switch method {
        case "server/discover":
            return result(["supportedVersions": [stateless], "capabilities": capabilities, "instructions": instructions])
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return result(["protocolVersion": versions.contains(asked) ? asked : versions[0], "capabilities": capabilities,
                           "serverInfo": serverInfo, "instructions": instructions])
        // The guide as a skill (MCP's Skills extension, io.modelcontextprotocol/skills): clients that take skills
        // from servers load it by themselves. Others have the guide tool.
        case "skills/list":
            return result(["skills": [Skill.entry]])
        case "skills/get":
            guard params["uri"] as? String == Skill.uri else { return error(-32602, "no such skill") }
            return result(["skill": Skill.entry])
        case "resources/list":
            return result(["resources": [["uri": Skill.uri, "name": "harbor", "description": Skill.frontmatter["description"] ?? "", "mimeType": "text/markdown"]]])
        case "resources/read":
            guard params["uri"] as? String == Skill.uri else { return error(-32602, "no such resource") }
            return result(["contents": [["uri": Skill.uri, "mimeType": "text/markdown", "text": Skill.text]]])
        case "ping":
            return result([:])
        case "tools/list":
            return result(["tools": tools.map {
                ["name": $0.name, "description": $0.description, "annotations": $0.annotations,
                 "inputSchema": ["type": "object", "properties": $0.properties, "required": $0.required]]
            }])
        case "tools/call":
            guard let tool = tools.first(where: { $0.name == params["name"] as? String }) else { return error(-32602, "no such tool") }
            do {
                let arguments = (params["arguments"] as? [String: Any] ?? [:]).filter { !($0.value is NSNull) }
                try check(arguments, for: tool)
                var (args, timeout) = try tool.command(arguments)
                let picture = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-\(UUID().uuidString).png")
                args = args.map { $0 == MCP.picture ? picture.path : $0 }
                defer { try? FileManager.default.removeItem(at: picture) }
                let r = run(args, timeout)
                var text = r.output.isEmpty ? "(no output)" : r.output
                if r.status != 0 { text += "\n(exit status \(r.status))" }
                var content: [[String: Any]] = [["type": "text", "text": text]]
                if tool.image, r.status == 0, let png = try? Data(contentsOf: picture) {
                    content.append(["type": "image", "mimeType": "image/png", "data": png.base64EncodedString()])
                }
                return result(["content": content, "isError": r.status != 0])
            } catch {
                return result(["content": [["type": "text", "text": (error as? Bad)?.message ?? "\(error)"]], "isError": true])
            }
        default:
            return error(-32601, "no method \(method)")
        }
    }

    /// Runs hb, its output and errors as one text, stopping it after `timeout` seconds; keeps the end of long output.
    public static func run(hb: String, _ args: [String], timeout: Double) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: hb)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        let started = Date()
        do { try p.run() } catch { return (-1, "can't run \(hb): \(error)") }
        let timer = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        var out = String(decoding: data, as: UTF8.self)
        let limit = 60_000
        if out.count > limit { out = "(cut: only the last \(limit) characters)\n" + out.suffix(limit) }
        // The docker CLI can exit 0 when stopped, so the clock says whether it ran out of time; 124 as timeout(1) says it.
        if Date().timeIntervalSince(started) >= timeout { return (124, out + "\n(cut off after \(Int(timeout)) seconds: what it started may still be going)") }
        return (p.terminationStatus, out)
    }

    /// Answers messages from stdin until it closes.
    public static func serve(hb: String) {
        // shortcut: one call at a time, so a long run holds the next back; a task per call if agents need them side by side.
        while let line = readLine() {
            guard !line.allSatisfy(\.isWhitespace), let out = reply(to: line, run: { run(hb: hb, $0, timeout: $1) }) else { continue }
            print(out)
            fflush(stdout)
        }
    }
}
