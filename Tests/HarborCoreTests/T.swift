import Foundation
import ImageIO
import Security
import Testing
@testable import HarborCore
import Yams

@Test func dnsAnswersARecordForKnownName() {
    let dns = DNSServer()
    dns.update(records: ["web.harbor.local": ["192.168.64.10"]], networks: [])
    // Query: id 0xBEEF, RD, one question web.harbor.local A IN
    var q: [UInt8] = [0xBE, 0xEF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in ["web", "harbor", "local"] { q.append(UInt8(label.count)); q += Array(label.utf8) }
    q += [0, 0, 1, 0, 1]
    let r = dns.respond(to: q, from: 0x7F00_0001)!
    #expect(r[0] == 0xBE && r[1] == 0xEF)
    #expect(r[3] & 0x0F == 0)  // NOERROR
    #expect(r[7] == 1)  // one answer
    #expect(Array(r.suffix(4)) == [192, 168, 64, 10])
}

@Test func dnsRefusesStrangersAndNXDomainsUnknownHarborNames() {
    let dns = DNSServer()
    dns.update(records: [:], networks: [(subnet: "192.168.64.0", prefix: 24, gateway: "192.168.64.1")])
    var q: [UInt8] = [0, 1, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in ["nope", "harbor", "local"] { q.append(UInt8(label.count)); q += Array(label.utf8) }
    q += [0, 0, 1, 0, 1]
    #expect(dns.respond(to: q, from: 0x0A00_0005)![3] & 0x0F == 5)  // 10.0.0.5: REFUSED
    #expect(dns.respond(to: q, from: 0xC0A8_4005)![3] & 0x0F == 3)  // container: NXDOMAIN
}

/// A `docker ps -a` entry, as Docker's API lists it.
func summary(_ name: String, state: String = "running", status: String = "Up 2 minutes", labels: [String: String] = [:],
             ports: [[String: Any]] = [], ip: String = "10.87.1.2", id: String = "abc123def456789") -> ContainerView {
    ContainerView([
        "Id": id, "Names": ["/\(name)"], "Image": "nginx:alpine", "ImageID": "sha256:1", "Labels": labels,
        "State": state, "Status": status, "Created": 1_700_000_000, "Ports": ports,
        "NetworkSettings": ["Networks": ["bridge": ["IPAddress": ip]]],
        "Mounts": [["Type": "volume", "Name": "data", "Source": "/var/lib/docker/volumes/data/_data", "Destination": "/data"]],
    ])
}

@Test func containersReadDockerSummaries() {
    let web = summary("web", status: "Up 3 hours (unhealthy)", ports: [
        ["IP": "0.0.0.0", "PrivatePort": 80, "PublicPort": 8080, "Type": "tcp"],
        ["IP": "::", "PrivatePort": 80, "PublicPort": 8080, "Type": "tcp"],
        ["PrivatePort": 443, "Type": "tcp"],
    ])
    #expect(web.name == "web" && web.isRunning && web.ipAddress == "10.87.1.2" && web.domain == "web.harbor.local")
    #expect(web.health?.status == "unhealthy")
    #expect(web.portRows == ["0.0.0.0:8080->80/tcp"])  // the IPv6 twin and the unpublished port are left out
    #expect(web.webURL == URL(string: "http://web.harbor.local"))
    // Exposed ports are listed too; each reaches the Mac by domain, and published ones by localhost.
    #expect(web.endpoints.map(\.port) == [80, 443] && web.endpoints[0].hostPorts == [8080] && web.endpoints[1].hostPorts.isEmpty)
    #expect(web.addresses(web.endpoints[0]) == ["web.harbor.local:80", "localhost:8080"])
    #expect(web.mountRows == [MountRow(source: "data", destination: "/data", isVolume: true)])
    let done = summary("job", state: "exited", status: "Exited (137) 5 minutes ago", labels: ["com.docker.compose.project": "app", "com.docker.compose.service": "job"])
    #expect(!done.isRunning && done.exitCode == 137 && done.health == nil && done.domain == "job.app.harbor.local")
    #expect(summary("k8s_web", labels: ["io.kubernetes.pod.namespace": "default"]).isKubernetes)
}

@Test func dockerLogFramesSplitAcrossChunks() {
    func frame(_ stream: UInt8, _ s: String) -> Data {
        let b = Array(s.utf8)
        return Data([stream, 0, 0, 0, 0, 0, UInt8(b.count >> 8), UInt8(b.count & 0xFF)] + b)
    }
    let all = frame(1, "out line\n") + frame(2, "err line\n")
    var buffer = all.prefix(12)  // the first frame is cut in its payload
    #expect(Docker.demux(&buffer).isEmpty)
    buffer.append(all.dropFirst(12))
    let frames = Docker.demux(&buffer)
    #expect(frames.map(\.stderr) == [false, true])
    #expect(frames.map { String(decoding: $0.data, as: UTF8.self) } == ["out line\n", "err line\n"])
    #expect(buffer.isEmpty)
    let (time, text) = Docker.splitTimestamp("2026-12-17T03:09:36.133819583Z hello world")
    #expect(text == "hello world" && time == JSON.time("2026-12-17T03:09:36.133819583Z"))
}

@Test func logTimesKeepTheirFraction() throws {
    // A project's services are put in order by it.
    let whole = try Date("2026-12-17T03:09:36Z", strategy: .iso8601)
    #expect(JSON.time("2026-12-17T03:09:36Z") == whole)
    #expect(abs(try #require(JSON.time("2026-12-17T03:09:36.133819583Z")).timeIntervalSince(whole) - 0.133819583) < 1e-6)
    #expect(JSON.time("Setting") == nil && JSON.time("") == nil)
}

@Test func logLinesSplitAcrossChunks() {
    // A terminal's \r\n, and a character, each cut between two chunks; the last line isn't finished.
    let all = Data("a\r\nSetting up…\n\nrest".utf8)
    for cut in 0...all.count {
        var pending = Data(all.prefix(cut))
        let first = Docker.lines(&pending)
        pending.append(all.dropFirst(cut))
        #expect(first + Docker.lines(&pending) == ["a", "Setting up…", ""] && pending == Data("rest".utf8))
    }
}

@Test func pullsOneTag() {
    #expect(["postgres", "localhost:5000/a", "a:1", "a@sha256:0"].map(Docker.tagged) == ["postgres:latest", "localhost:5000/a:latest", "a:1", "a@sha256:0"])
}

@Test func relayFramesArriveWhole() {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let (a, b) = (fds[0], fds[1])
    let sent = (0..<65536).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    Thread {  // more than the socket holds, so it sends while the test reads
        var out = [0, 0, 0, 0] + sent
        _ = Relay.sendFrame(a, &out, sent.count) && Relay.sendFrame(a, &out, 0)
        _ = write(a, [0, 0, 0, 9, 1] as [UInt8], 5)  // cut short
        close(a)
    }.start()
    var buf = [UInt8](repeating: 0, count: 65536)
    #expect(Relay.readFrame(b, &buf) == 65536 && buf == sent)
    #expect(Relay.readFrame(b, &buf) == 0)
    #expect(Relay.readFrame(b, &buf) == -1)
    close(b)
}

@Test func portsOpenOnceTheirHolderLetsGo() throws {
    let holder = try Relay.tcp("127.0.0.1", 0, to: "tcp:127.0.0.1:1")
    let web = summary("web", ports: [["IP": "127.0.0.1", "PrivatePort": 80, "PublicPort": Int(holder.port), "Type": "tcp"]])
    func answers() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var to = sockaddr_in()
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = holder.port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &to.sin_addr)
        return withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
    }
    // Within a second: a program that another test starts has a copy of this one's sockets for an instant.
    func closes() -> Bool {
        for _ in 0..<100 {
            if !answers() { return true }
            usleep(10_000)
        }
        return false
    }
    let ports = PortForwards()
    ports.sync([web])
    holder.stop()
    #expect(closes())
    ports.sync([web])
    #expect(answers())
    ports.sync([])
    #expect(closes())
}

@Test func portForwardsFollowPublishedPorts() {
    #expect(PortForwards.covered(["0.0.0.0:80": "service", "127.0.0.1:80": "container", "127.0.0.1:81": "own"]) == ["0.0.0.0:80": "service", "127.0.0.1:81": "own"])
    let a = summary("a", ports: [["IP": "0.0.0.0", "PrivatePort": 80, "PublicPort": 8080, "Type": "tcp"], ["IP": "127.0.0.1", "PrivatePort": 81, "PublicPort": 8080, "Type": "tcp"]])
    let b = summary("b", ports: [["IP": "127.0.0.1", "PrivatePort": 5432, "PublicPort": 5432, "Type": "tcp"], ["IP": "0.0.0.0", "PrivatePort": 53, "PublicPort": 53, "Type": "udp"]])
    let stopped = summary("c", state: "exited", status: "Exited (0)", ports: [["IP": "0.0.0.0", "PrivatePort": 80, "PublicPort": 9000, "Type": "tcp"]])
    #expect(PortForwards.wanted([a, b, stopped]) == ["0.0.0.0:8080": "tcp:127.0.0.1:8080", "127.0.0.1:5432": "tcp:127.0.0.1:5432", "udp:0.0.0.0:53": "dgram:10.87.1.2:53"])
    // UDP goes to the container's own address (docker-proxy drops empty datagrams); one with none, to the VM's port.
    let hostNet = summary("h", ports: [["IP": "0.0.0.0", "PrivatePort": 53, "PublicPort": 5353, "Type": "udp"]], ip: "")
    #expect(PortForwards.wanted([hostNet]) == ["udp:0.0.0.0:5353": "dgram:127.0.0.1:5353"])
    let lb = ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"web"},"spec":{"type":"LoadBalancer","ports":[{"port":8081,"protocol":"TCP"},{"port":53,"protocol":"UDP"}]}}]}"#)![0])
    let plain = ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"db"},"spec":{"type":"ClusterIP","ports":[{"port":5432}]}}]}"#)![0])
    #expect(PortForwards.wanted([lb, plain]) == ["0.0.0.0:8081": "tcp:\(VM.guestIP):8081"])
    // NodePorts open on localhost too, a LoadBalancer's included; the name reaches the cluster IP.
    let np = ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"web","namespace":"shop"},"spec":{"type":"NodePort","clusterIP":"10.87.20.43","ports":[{"port":80,"nodePort":30080,"protocol":"TCP"}]}}]}"#)![0])
    let lb2 = ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"api"},"spec":{"type":"LoadBalancer","ports":[{"port":18090,"nodePort":30650,"protocol":"TCP"}]}}]}"#)![0])
    #expect(PortForwards.wanted([np, lb2, plain]) == ["0.0.0.0:30080": "tcp:\(VM.guestIP):30080", "0.0.0.0:18090": "tcp:\(VM.guestIP):18090", "0.0.0.0:30650": "tcp:\(VM.guestIP):30650"])
    #expect(np.addresses(np.ports[0]) == ["web.shop.svc.harbor.local:80", "localhost:30080"])
    #expect(DNSServer.records([], services: [np, plain])["web.shop.svc.harbor.local"] == ["10.87.20.43"])
    #expect(DNSServer.records([], services: [np, plain])["k8s.harbor.local"] == [VM.guestIP])
    #expect(DNSServer.records([], services: [])["k8s.harbor.local"] == nil)
    // A headless service answers with its running pods' IPs, and each pod by name under it.
    let headless = ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"db","namespace":"shop"},"spec":{"clusterIP":"None","selector":{"app":"db"}}}]}"#)![0])
    let pods = Kubernetes.items(#"{"items":[{"metadata":{"name":"db-0","namespace":"shop","labels":{"app":"db"}},"status":{"phase":"Running","podIP":"10.87.30.5"}},{"metadata":{"name":"web-1","namespace":"shop","labels":{"app":"web"}},"status":{"phase":"Running","podIP":"10.87.30.6"}}]}"#)!.map(PodRow.init)
    let r = DNSServer.records([], services: [headless], pods: pods)
    #expect(r["db.shop.svc.harbor.local"] == ["10.87.30.5"])
    #expect(r["db-0.db.shop.svc.harbor.local"] == ["10.87.30.5"])
    #expect(r["web-1.db.shop.svc.harbor.local"] == nil)
}

@Test func dnsRecordsNameContainersAndComposeServices() {
    let r = DNSServer.records([
        summary("Web"),
        summary("app-db-1", labels: ["com.docker.compose.project": "app", "com.docker.compose.service": "db"], ip: "10.87.128.3"),
        summary("k8s_pod", labels: ["io.kubernetes.pod.namespace": "default"], ip: "10.87.64.9"),
        summary("old", state: "exited", status: "Exited (0)"),
    ])
    #expect(r == ["web.harbor.local": ["10.87.1.2"], "db.app.harbor.local": ["10.87.128.3"], "app-db-1.harbor.local": ["10.87.128.3"], "app-db-1.app.harbor.local": ["10.87.128.3"]])
}

@Test func kubernetesParsesPodsAndServices() {
    let pods = Kubernetes.items(#"""
        {"items":[
          {"metadata":{"name":"web","namespace":"default","labels":{"app":"web"},"creationTimestamp":"2026-12-17T02:55:36Z"},
           "spec":{"containers":[{"name":"web","image":"nginx"}],"nodeName":"harbor"},
           "status":{"phase":"Running","podIP":"10.244.0.4","containerStatuses":[{"name":"web","ready":true,"restartCount":0,"state":{"running":{}}}]}},
          {"metadata":{"name":"bad","namespace":"default","labels":{"app":"web"}},
           "spec":{"containers":[{"image":"a"},{"image":"b"}]},
           "status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":1,"state":{}},{"ready":false,"restartCount":4,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
          {"metadata":{"name":"local","namespace":"default"},"spec":{"containers":[{"image":"app:dev"}]},
           "status":{"phase":"Pending","containerStatuses":[{"ready":false,"image":"app:dev","state":{"waiting":{"reason":"ErrImageNeverPull"}}}]}}
        ]}
        """#)!.map(PodRow.init)
    #expect(pods[0].status == "Running" && pods[0].ready == "1/1" && pods[0].isHealthy && pods[0].created != nil)
    #expect(pods[1].status == "CrashLoopBackOff" && pods[1].ready == "1/2" && pods[1].restarts == 5 && !pods[1].isHealthy)
    #expect(pods[0].containers == [PodRow.Container(name: "web", image: "nginx", state: "running", ready: true)])
    #expect(pods[1].containers.map(\.state) == ["Waiting", "Waiting"])  // statuses here carry no names

    let svc = ServiceRow(Kubernetes.items(#"""
        {"items":[{"metadata":{"name":"web","namespace":"default"},
          "spec":{"type":"NodePort","clusterIP":"10.96.0.10","selector":{"app":"web"},
                  "ports":[{"port":80,"targetPort":"http","nodePort":31193,"protocol":"TCP"}]},
          "status":{"loadBalancer":{"ingress":[{"ip":"192.168.64.151"}]}}}]}
        """#)![0])
    #expect(svc.ports == [ServiceRow.Port(port: 80, target: "http", nodePort: 31193, proto: "TCP")])
    #expect(pods.prefix(2).allSatisfy(svc.selects) && !svc.selects(pods[2]) && !svc.isSystem)
    #expect(svc.loadBalancerIP == "192.168.64.151")
}

@Test func kubernetesLogLinesSplitTimestamps() {
    let (t, text) = Kubernetes.parseLogLine("2026-12-17T03:09:36.133819583Z 2026/12/17 [notice] start worker")
    #expect(text == "2026/12/17 [notice] start worker")
    #expect(t == JSON.time("2026-12-17T03:09:36.133819583Z"))
    #expect(Kubernetes.parseLogLine("Error from server: not found") == (nil, "Error from server: not found"))
}

@Test func kubernetesMergesAndRemovesKubeconfig() throws {
    let k3s = """
        apiVersion: v1
        clusters:
        - cluster:
            certificate-authority-data: Q0E=
            server: https://127.0.0.1:6443
          name: default
        contexts:
        - context: {cluster: default, user: default}
          name: default
        current-context: default
        kind: Config
        users:
        - name: default
          user: {client-certificate-data: Q0VSVA==, client-key-data: S0VZ}
        """
    let mine = """
        apiVersion: v1
        clusters:
        - cluster: {server: https://127.0.0.1:26443}
          name: other
        contexts:
        - context: {cluster: other, user: other}
          name: other
        current-context: other
        kind: Config
        users:
        - name: other
          user: {token: abc}
        """
    // Merging twice replaces Harbor's entries instead of duplicating them.
    let merged = try Kubernetes.mergeKubeconfig(existing: try Kubernetes.mergeKubeconfig(existing: mine, k3s: k3s), k3s: k3s)
    let m = try #require(try Yams.load(yaml: merged) as? [String: Any])
    let clusters = try #require(m["clusters"] as? [[String: Any]])
    #expect(clusters.compactMap { $0["name"] as? String } == ["other", "harbor"])
    #expect((clusters[1]["cluster"] as? [String: Any])?["server"] as? String == "https://10.87.0.2:6443")
    #expect((clusters[1]["cluster"] as? [String: Any])?["certificate-authority-data"] as? String == "Q0E=")
    #expect(m["current-context"] as? String == "other")  // the user's own stays
    #expect(((m["users"] as? [[String: Any]])?.last?["user"] as? [String: Any])?["client-key-data"] as? String == "S0VZ")

    let removed = try #require(try Yams.load(yaml: try Kubernetes.removeFromKubeconfig(merged)) as? [String: Any])
    #expect((removed["contexts"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["other"])
    #expect(removed["current-context"] as? String == "other")
    // Harbor's own stays current when it's turned on again, and when a reset deletes it and adds it back.
    let onHarbor = Kubernetes.withCurrentContext("harbor", in: merged)
    #expect(try Kubernetes.mergeKubeconfig(existing: onHarbor, k3s: k3s).contains("current-context: harbor"))
    let deleted = try Kubernetes.removeFromKubeconfig(onHarbor)
    #expect((try Yams.load(yaml: deleted) as? [String: Any])?["current-context"] as? String == "")
    #expect(try Kubernetes.mergeKubeconfig(existing: deleted, k3s: k3s).contains("current-context: harbor"))
    // No kubeconfig yet: Harbor writes a whole one.
    #expect(try Kubernetes.mergeKubeconfig(existing: "", k3s: k3s).contains("current-context: harbor"))
}

@Test func apiLoginReadsTokenAndCAThroughNoise() throws {
    let out = """
        Warning: some exec noise
        eyJhbGciOiJSUzI1NiJ9.e30.sig
        -----BEGIN CERTIFICATE-----
        MIIBVzCB/qADAgECAhQvH7Jnu0Z4BjbD10AXjTJoEPW/GjAKBggqhkjOPQQDAjAS
        MRAwDgYDVQQDDAd0ZXN0LWNhMB4XDTI2MTIxNzAzNTQ1OFoXDTM2MTIxNDAzNTQ1
        OFowEjEQMA4GA1UEAwwHdGVzdC1jYTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IA
        BANCsNtjVFtOnsOCQ4tdDKksaiuFGk0F9oMEJeUoJAG3Dmqc5YoclvcJaDCWGYNO
        XC5jYWNgaHuhNOygwB4VjeGjMjAwMB0GA1UdDgQWBBQ7LK/fOuHi/e1M2UXGUa+N
        a96oVDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQCJ823REAwE
        9oIzVaDeqfEIAjGDChsxlzFsAibNodi5PQIgSGoUGyIX/4xsJRI7y3hC1BOpcnpO
        7NvTILosjxMlyjM=
        -----END CERTIFICATE-----
        """
    let (token, ca) = try #require(Kubernetes.parseLogin(out))
    #expect(token == "eyJhbGciOiJSUzI1NiJ9.e30.sig")
    #expect(SecCertificateCopySubjectSummary(ca) as String? == "test-ca")
    // kubectl prints the token without a newline; the certificate then starts on the same line.
    #expect(Kubernetes.parseLogin(out.replacingOccurrences(of: "sig\n-----BEGIN", with: "sig-----BEGIN"))?.token == "eyJhbGciOiJSUzI1NiJ9.e30.sig")
    // kubectl failed (e.g. still starting): no token, no login.
    #expect(Kubernetes.parseLogin("error: the server could not find the requested resource") == nil)
}

@Test func logoKeysNameTheRepositoryWithoutTagOrDigest() {
    #expect(Logos.key("nginx:alpine") == "docker.io/library/nginx")
    #expect(Logos.key("docker.io/library/postgres:17@sha256:abc") == "docker.io/library/postgres")
    #expect(Logos.key("grafana/grafana:latest") == "docker.io/grafana/grafana")
    #expect(Logos.key("ghcr.io/traefik/whoami:latest") == "ghcr.io/traefik/whoami")
    #expect(Logos.key("localhost:5000/app:1") == "localhost:5000/app")
    #expect(Logos.key("Redis") == "docker.io/library/redis")
    #expect(Logos.key("sha256:0123abcd") == nil)
    #expect(Logos.key("") == nil)
    // Every machine and desktop has a logo to look up, under its own name.
    let systems = Machines.distros.map(\.logo) + Desktops.systems.map(\.logo)
    #expect(systems.allSatisfy { Logos.key($0)?.hasPrefix("docker.io/") == true || Logos.key($0)?.hasPrefix("ghcr.io/") == true })
}

@Test func imagePlatformsListStoredVariantsOnly() {
    let image: [String: Any] = ["Manifests": [
        ["Kind": "image", "Available": true, "ImageData": ["Platform": ["architecture": "amd64"]]],
        ["Kind": "image", "Available": false, "ImageData": ["Platform": ["architecture": "arm64"]]],
        ["Kind": "attestation", "Available": true, "ImageData": ["Platform": ["architecture": "unknown"]]],
        ["Kind": "image", "Available": true, "ImageData": ["Platform": ["architecture": "amd64"]]],
    ]]
    #expect(Engine.platforms(image) == ["amd64"])
    #expect(Platform.isEmulated("amd64") && !Platform.isEmulated("arm64"))
}

@Test func buildLogsBecomeSteps() {
    let log = """
    #1 [internal] load build definition from Dockerfile
    #1 transferring dockerfile: 1.14kB done
    #1 DONE 0.0s

    #7 [builder 2/3] RUN apk add git
    #7 CACHED

    #5 [builder 1/3] FROM golang
    #5 DONE 0.1s

    #9 [builder 3/3] RUN go build ./...
    #9 0.812 compiling
    #9 ERROR: process "/bin/sh -c go build ./..." did not complete successfully: exit code: 1

    #8 [stage-1 1/2] RUN apt-get update
    #8 1.233 Get:1 http://deb.debian.org/debian trixie InRelease
    #8 CANCELED
    #8 [stage-1 1/2] RUN apt-get update
    """
    let steps = BuildStep.parse(log)
    // The builder stage (first scheduled as #5) in Dockerfile order, then stage-1.
    #expect(steps.map(\.id) == [1, 5, 7, 9, 8])
    #expect(steps[0].isInternal && steps[0].state == .done && steps[0].seconds == 0 && steps[0].output == ["transferring dockerfile: 1.14kB done"])
    #expect(steps[2].state == .cached && !steps[2].isInternal)
    #expect(steps[4].state == .canceled && steps[4].output == ["Get:1 http://deb.debian.org/debian trixie InRelease"])
    #expect(steps[3].state == .failed && steps[3].output.count == 2 && steps[3].output[0] == "compiling")
    let row = BuildRow(["ref": "default/default/abc", "name": "kluff/backend", "status": "Completed",
                        "created_at": "2026-12-17T16:25:02.278371594Z", "completed_at": "2026-12-17T16:27:32.854982958Z"])
    #expect(row?.id == "abc" && row?.service == "backend" && row?.duration == 150)
}

@Test func containersOutsideHarborsNetworkGetAnAlias() {
    let pinned = summary("kluff-web-1", labels: ["com.docker.compose.project": "kluff", "com.docker.compose.service": "web"], ip: "172.30.80.10", id: "aaa")
    let other = summary("db", ip: "172.30.80.11", id: "bbb")
    let inside = summary("shop", ip: "10.87.128.2", id: "ccc")
    let map = Aliases.assign([pinned, other, inside])
    #expect(map.count == 2 && map["ccc"] == nil)
    #expect(map["aaa"]?.target == "172.30.80.10" && map["aaa"]!.alias.hasPrefix("10.87.") && map["aaa"]!.alias != map["bbb"]!.alias)
    let third = Int(map["aaa"]!.alias.split(separator: ".")[2])!
    #expect((32..<64).contains(third))
    // The same containers keep their aliases.
    #expect(Aliases.assign([inside, other, pinned]).mapValues(\.alias) == map.mapValues(\.alias))
    let r = DNSServer.records([pinned, inside], aliases: map.mapValues(\.alias))
    #expect(r["web.kluff.harbor.local"] == [map["aaa"]!.alias] && r["shop.harbor.local"] == ["10.87.128.2"])
    #expect(Aliases.script(map).contains("--to-destination 172.30.80.10"))
    // On an app network and an internal one (Docker cuts that one off): the name goes to the app side.
    let api = ContainerView([
        "Id": "ddd", "Names": ["/kluff-api-1"], "State": "running", "Created": 1_700_000_000,
        "Labels": ["com.docker.compose.project": "kluff", "com.docker.compose.service": "api"],
        "NetworkSettings": ["Networks": ["kluff_app": ["IPAddress": "172.30.80.3"], "kluff_data": ["IPAddress": "10.87.129.2"]]],
    ])
    let both = Aliases.assign([api], closed: ["kluff_data"])
    #expect(both["ddd"]?.target == "172.30.80.3")
    #expect(DNSServer.records([api], aliases: both.mapValues(\.alias), closed: ["kluff_data"])["api.kluff.harbor.local"] == [both["ddd"]!.alias])
}

@Test func namesServeWebPagesOnPort80AndTheirSubdomains() {
    // web listens on 8080 only, on a network outside Harbor's range; shop on 3000 inside it.
    var web = summary("kluff-web-1", labels: ["com.docker.compose.project": "kluff", "com.docker.compose.service": "web",
                                              "dev.harbor.domains": "kluff.local,admin.kluff@8081,*.app.harbor.local"],
                      ports: [["PrivatePort": 8080, "Type": "tcp"]], ip: "172.30.80.10", id: "aaa")
    let shop = summary("shop", ports: [["PrivatePort": 3000, "Type": "tcp"]], ip: "10.87.128.2", id: "bbb")
    #expect(web.customDomains.map(\.name) == ["kluff.harbor.local", "admin.kluff.harbor.local", "app.harbor.local"])
    #expect(web.customDomains.map(\.port) == [nil, 8081, nil])
    // Names go into nginx's configuration: anything else in a label is left out.
    let odd = summary("odd", labels: ["dev.harbor.domains": "a b, x 1; } server { .y, $h, n\nl, ok_1", "com.docker.compose.project": "p;q"])
    #expect(odd.customDomains.map(\.name) == ["ok_1.harbor.local"] && odd.names == ["odd.harbor.local"])

    let alias = Aliases.assign([web, shop])
    #expect(alias.count == 2 && alias["aaa@admin.kluff.harbor.local"]?.target == "172.30.80.10")
    let redirects = Aliases.webRedirects([web, shop], aliases: alias, closed: [], webPorts: ["aaa": 8080, "bbb": 3000])
    #expect(Set(redirects.map { "\($0.ip)>\($0.target):\($0.port)" }) == [
        "\(alias["aaa"]!.alias)>172.30.80.10:8080", "10.87.128.2>10.87.128.2:3000",
        "\(alias["aaa@admin.kluff.harbor.local"]!.alias)>172.30.80.10:8081",
    ])
    #expect(Aliases.script(alias, web: redirects).contains("-A HARBOR-WEB -d 10.87.128.2 -p tcp --dport 80 -j DNAT --to-destination 10.87.128.2:3000"))

    let r = DNSServer.records([web, shop], aliases: alias.mapValues(\.alias))
    #expect(r["kluff.harbor.local"] == [alias["aaa"]!.alias] && r["admin.kluff.harbor.local"] == [alias["aaa@admin.kluff.harbor.local"]!.alias])
    // Subdomains answer as their parent; unknown names under the domain still have none.
    #expect(DNSServer.match("tenant1.web.kluff.harbor.local", in: r) == [alias["aaa"]!.alias])
    #expect(DNSServer.match("x.app.harbor.local", in: r) == r["app.harbor.local"])
    #expect(DNSServer.match("nope.harbor.local", in: r) == nil && DNSServer.match("example.com", in: r) == nil)

    #expect(WebPorts.pick([50051, 4456, 8080]) == 8080 && WebPorts.pick([9001, 4321]) == 4321)
    #expect(WebPorts.labelled(summary("x", labels: ["dev.harbor.http-port": "5000"])) == 5000)
    web.webPort = 8080
    #expect(web.webURL == URL(string: "http://web.kluff.harbor.local"))
    #expect(web.addresses(web.endpoints[0]) == ["https://web.kluff.harbor.local", "web.kluff.harbor.local", "web.kluff.harbor.local:8080"])
}

/// Against the running VM: HARBOR_LIVE=1 swift test --filter transfers
@Test(.enabled(if: ProcessInfo.processInfo.environment["HARBOR_LIVE"] == "1"))
func transfersRoundTripThroughTheMac() async throws {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/dev/native-docker/build/scratch/transfers")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    _ = try await Transfers.run("docker volume rm -f harbor-t1 harbor-t1-copy harbor-t1-back >/dev/null; docker volume create harbor-t1 >/dev/null && docker run --rm -v harbor-t1:/v alpine:3 sh -c 'echo hello > /v/a.txt && mkdir /v/d && echo deep > /v/d/b.txt'")
    try await Transfers.cloneVolume("harbor-t1", to: "harbor-t1-copy")
    #expect(try await Transfers.run("docker run --rm -v harbor-t1-copy:/v alpine:3 cat /v/d/b.txt") == "deep")
    let tgz = dir.appendingPathComponent("harbor-t1.tar.gz")
    try await Transfers.exportVolume("harbor-t1", to: tgz)
    #expect(FileManager.default.fileExists(atPath: tgz.path))
    try await Transfers.importVolume(tgz, as: "harbor-t1-back")
    #expect(try await Transfers.run("docker run --rm -v harbor-t1-back:/v alpine:3 cat /v/a.txt") == "hello")
    let tar = dir.appendingPathComponent("alpine.tar")
    try await Transfers.exportImage("alpine:3", to: tar)
    #expect(((try? FileManager.default.attributesOfItem(atPath: tar.path)[.size] as? Int) ?? 0) > 1_000_000)
    #expect(try await Transfers.importImage(tar).contains("alpine:3"))
    await #expect(throws: Docker.Failure.self) { try await Transfers.exportImage("alpine:3", to: URL(fileURLWithPath: "/Library/x.tar")) }
    _ = try await Transfers.run("docker volume rm harbor-t1 harbor-t1-copy harbor-t1-back >/dev/null")
    #expect(Transfers.freeName("data", taken: ["data", "data-2"]) == "data-3")
}

@Test func httpsRoutesEveryNameToItsWebPort() {
    let web = summary("kluff-web-1", labels: ["com.docker.compose.project": "kluff", "com.docker.compose.service": "web",
                                              "dev.harbor.domains": "kluff,admin@8081"],
                      ports: [["PrivatePort": 8080, "Type": "tcp"]], ip: "172.30.80.10", id: "aaa")
    let tls = summary("proxy", ports: [["PrivatePort": 443, "Type": "tcp"], ["PrivatePort": 80, "Type": "tcp"]], ip: "10.87.128.5", id: "bbb")
    let db = summary("db", ports: [["PrivatePort": 5432, "Type": "tcp"]], ip: "10.87.128.6", id: "ccc")
    let ports = ["aaa": 8080, "bbb": 80]
    let routes = HTTPS.routes([web, tls, db], closed: [], webPorts: ports)
    #expect(routes["web.kluff.harbor.local"] == "172.30.80.10:8080" && routes["kluff.harbor.local"] == "172.30.80.10:8080")
    #expect(routes["admin.harbor.local"] == "172.30.80.10:8081" && routes["db.harbor.local"] == nil)
    // A container serving 443 itself keeps it; the others' names lead to nginx.
    let alias = Aliases.assign([web, tls, db])
    let https = Set(Aliases.httpsAddresses([web, tls, db], aliases: alias, closed: [], webPorts: ports))
    #expect(https == [alias["aaa"]!.alias, alias["aaa@admin.harbor.local"]!.alias])
    #expect(Aliases.script(alias, https: Array(https)).contains("--dport 443 -j DNAT --to-destination \(VM.guestIP):\(HTTPS.port)"))
    let script = HTTPS.script(routes)
    #expect(script.contains("DNS:web.kluff.harbor.local,DNS:*.web.kluff.harbor.local") && script.contains("nameConstraints=critical,permitted;DNS:harbor.local"))
    #expect(script.contains("        .web.kluff.harbor.local 172.30.80.10:8080;"))
    // Heredoc terminators must start their lines.
    #expect(script.contains("\nCONF\n") && script.contains("\nEXT\n"))
}

@Test func httpsServesKubernetesServices() {
    func service(_ name: String, ip: String, ports: String) -> ServiceRow {
        ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"\#(name)","namespace":"shop"},"spec":{"clusterIP":"\#(ip)","ports":[\#(ports)]}}]}"#)![0])
    }
    let api = service("api", ip: "10.87.17.1", ports: #"{"port":8000},{"port":4455}"#)
    let own = service("own", ip: "10.87.17.2", ports: #"{"port":80},{"port":443}"#)  // serves 443 itself, and keeps it
    let db = service("db", ip: "10.87.17.3", ports: #"{"port":5432}"#)
    let headless = service("pods", ip: "None", ports: #"{"port":80}"#)
    let all = [api, own, db, headless], ports = [api.webKey: 8000, own.webKey: 80, headless.webKey: 80]
    #expect(HTTPS.routes([], closed: [], webPorts: ports, services: all) == ["api.shop.svc.harbor.local": "10.87.17.1:8000"])
    #expect(Aliases.httpsAddresses([], aliases: [:], closed: [], webPorts: ports, services: all) == ["10.87.17.1"])
}

/// Writes the HTTPS script for a dry run: HARBOR_DUMP=dir swift test --filter dumpHTTPSScript
@Test(.enabled(if: ProcessInfo.processInfo.environment["HARBOR_DUMP"] != nil))
func dumpHTTPSScript() throws {
    let routes = ["web.kluff.harbor.local": "127.0.0.1:8080", "kluff.harbor.local": "127.0.0.1:8080"]
    try HTTPS.script(routes).write(toFile: ProcessInfo.processInfo.environment["HARBOR_DUMP"]! + "/https.sh", atomically: true, encoding: .utf8)
    try HTTPS.trustScript(["$IDS"]).write(toFile: ProcessInfo.processInfo.environment["HARBOR_DUMP"]! + "/trust.sh", atomically: true, encoding: .utf8)
}

@Test func fileBrowserResolvesLinksInsideTheRoot() {
    #expect(FileBrowser.resolve("usr/lib", in: "/") == "/usr/lib")
    #expect(FileBrowser.resolve("../share/zoneinfo/UTC", in: "/usr/lib") == "/usr/share/zoneinfo/UTC")
    #expect(FileBrowser.resolve("/usr/bin", in: "/bin") == "/usr/bin")
    #expect(FileBrowser.resolve("../../../..", in: "/a") == "/")
}

/// Against the running VM: HARBOR_LIVE=1 swift test --filter fileBrowserLists
@Test(.enabled(if: ProcessInfo.processInfo.environment["HARBOR_LIVE"] == "1"))
func fileBrowserListsAContainer() async throws {
    let c = try #require(try await Engine.shared.containers().first { $0.name == "kluff-web-1" })
    let top = try await FileBrowser.list(.container(c.id), "/")
    #expect(top.contains { $0.name == "etc" && $0.isDirectory })
    let etc = try await FileBrowser.list(.container(c.id), "/etc/nginx")
    #expect(etc.contains { $0.name == "nginx.conf" && !$0.isDirectory && $0.size > 0 })
    let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("harbor-nginx.conf")
    try await FileBrowser.export(.container(c.id), "/etc/nginx/nginx.conf", isDirectory: false, to: out)
    #expect(try String(contentsOf: out, encoding: .utf8).contains("http"))
    try? FileManager.default.removeItem(at: out)
}

/// Uploads into a throwaway container and volume: HARBOR_LIVE=1 swift test --filter fileBrowserUploads
@Test(.enabled(if: ProcessInfo.processInfo.environment["HARBOR_LIVE"] == "1"))
func fileBrowserUploads() async throws {
    let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("harbor-upload.txt")
    try "hello".write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let id = try await Transfers.run("docker run -d alpine:3 sleep 120").trimmingCharacters(in: .whitespacesAndNewlines)
    try await FileBrowser.upload([file], to: .container(id), "/tmp")
    #expect(try await FileBrowser.list(.container(id), "/tmp").contains { $0.name == "harbor-upload.txt" && $0.size == 5 })
    try await Transfers.run("docker rm -f \(id)")

    try await Transfers.run("docker volume create harbor-upload-test && docker run --rm -v harbor-upload-test:/v alpine:3 ln -s /etc /v/escape")
    let mount = try await Transfers.run("docker volume inspect -f '{{.Mountpoint}}' harbor-upload-test").trimmingCharacters(in: .whitespacesAndNewlines)
    try await FileBrowser.upload([file], to: .volume(mountpoint: mount), "/")
    #expect(try await FileBrowser.list(.volume(mountpoint: mount), "/").contains { $0.name == "harbor-upload.txt" })
    await #expect(throws: (any Error).self) { try await FileBrowser.upload([file], to: .volume(mountpoint: mount), "/escape") }
    try await Transfers.run("docker volume rm harbor-upload-test")
}

@Test func onlyThisMacCountsAsLocal() {
    func addr(_ s: String) -> in_addr { var a = in_addr(); inet_pton(AF_INET, s, &a); return a }
    #expect(Relay.isLocal(addr("127.0.0.1")))
    #expect(Relay.isLocal(addr("127.5.0.1")))
    #expect(!Relay.isLocal(addr("8.8.8.8")))
    if let mine = Host.current().addresses.first(where: { $0.contains(".") && !$0.hasPrefix("127.") }) {
        #expect(Relay.isLocal(addr(mine)))
        #expect(!Relay.allows(addr(mine), wildcard: true, loopbackOnly: true))
    }
    // A low port on 127.0.0.1 listens on every address, and still answers only loopback.
    #expect(Relay.binding("127.0.0.1", 443) == ("0.0.0.0", true) && Relay.binding("127.0.0.1", 8080) == ("127.0.0.1", false))
    #expect(Relay.allows(addr("127.0.0.1"), wildcard: true, loopbackOnly: true) && !Relay.allows(addr("192.168.1.9"), wildcard: true, loopbackOnly: true))
}

@Test func kubeconfigIsWrittenThroughALink() throws {
    let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let link = dir.appendingPathComponent("config"), file = dir.appendingPathComponent("dotfiles.yaml")
    try "old".write(to: file, atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles.yaml")
    try Kubernetes.save("new", to: link)
    #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "dotfiles.yaml")
    #expect(try String(contentsOf: file, encoding: .utf8) == "new")
}

@Test func switchingContextKeepsTheRestOfTheKubeconfig() {
    let text = "# mine\napiVersion: v1\ncurrent-context: other\ncontexts: []\n"
    #expect(Kubernetes.withCurrentContext("harbor", in: text) == "# mine\napiVersion: v1\ncurrent-context: harbor\ncontexts: []\n")
    #expect(Kubernetes.withCurrentContext("a b", in: "kind: Config") == "current-context: \"a b\"\nkind: Config")
}

@Test func sshAgentFollowsTheSSHConfig() {
    let env = ["SSH_AUTH_SOCK": "/tmp/launchd.sock", "OTHER": "/tmp/other.sock"]
    #expect(VM.agent(sshConfig: "user abel\nport 22\n", env: env) == "/tmp/launchd.sock")
    #expect(VM.agent(sshConfig: "identityagent /Users/a/Library/Group Containers/x/agent.sock\n", env: env) == "/Users/a/Library/Group Containers/x/agent.sock")
    #expect(VM.agent(sshConfig: "identityagent SSH_AUTH_SOCK\n", env: env) == "/tmp/launchd.sock")
    #expect(VM.agent(sshConfig: "identityagent $OTHER\n", env: env) == "/tmp/other.sock")
    #expect(VM.agent(sshConfig: "identityagent none\n", env: env) == nil)
}

@Test func logosRejectsSingleColorPlaceholders() {
    /// A 32×32 PNG, blue all over, or with a white bar across it.
    func png(bar: Bool) -> Data {
        let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        if bar { ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); ctx.fill(CGRect(x: 4, y: 12, width: 24, height: 8)) }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
    #expect(Logos.isFlat(png(bar: false)))
    #expect(!Logos.isFlat(png(bar: true)))
    #expect(!Logos.isFlat(Data([0x89, 0x50, 0x4E, 0x47])))  // not decodable: left to the other checks
}

@Test func vmReadsDiskUsageFromDF() {
    let out = """
        Filesystem           1-blocks       Used Available Use% Mounted on
        /dev/vdb             67049664512 55679647744 7917268992  88% /data

        """
    let d = VM.parseDF(out)
    #expect(d?.size == 67_049_664_512 && d?.used == 55_679_647_744 && d?.free == 7_917_268_992)
    #expect(VM.parseDF("sh: df: not found") == nil)
}

@Test func fileEventsRepeatEachChangeOnceAndSkipTheirOwnEcho() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let f = dir + "/a.js"
    try "1".write(toFile: f, atomically: false, encoding: .utf8)
    let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated), modified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
    let removed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)
    var sent: [String: timespec] = [:]
    var since = timespec()  // the watch began before a.js was made
    func changes(_ events: [(String, FSEventStreamEventFlags)]) -> [String] { FileEvents.targets(events, roots: [dir], since: since, sent: &sent).map { "\($0.change) \($0.path)" } }
    #expect(changes([(f, created), ("/elsewhere/x", created), (dir + "/.git/index", modified)]) == ["created \(f)"])
    #expect(changes([(f, created)]) == [])  // the VM's touch, echoed: same mtime
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: f)
    #expect(changes([(f, created | modified)]) == ["modified \(f)"])  // a real edit, of a file already passed on
    try FileManager.default.removeItem(atPath: f)
    #expect(changes([(f, removed)]) == ["removed \(f)"])
    #expect(changes([(dir + "/b.swp", created | removed)]) == [])  // made and gone between two reports
    #expect(FileEvents.script([(f, .modified)]).contains("touch -c -m"))
    #expect(changes([(dir, modified)]) == [])  // the folder's touch for a deletion, echoed
    // Nothing is ever made, renamed or deleted: the files are the Mac's own.
    let all = FileEvents.script([(f, .modified), (f, .created), (f, .removed), (dir + "/d", .removedFolder)])
    #expect(!all.contains("mv ") && !all.contains("rm ") && !all.contains("mkdir"))
    // A file older than the watch, edited for the first time since: a change, though FSEvents may still say created.
    let g = dir + "/b.js"
    try "1".write(toFile: g, atomically: false, encoding: .utf8)
    since = timespec(tv_sec: time(nil) + 60, tv_nsec: 0)
    #expect(changes([(g, created | modified)]) == ["modified \(g)"])
}

@Test func autoProxyFollowsAPACFile() throws {
    let js = "function FindProxyForURL(url, host) { return host == 'registry-1.docker.io' ? 'PROXY corp.example:3128; DIRECT' : 'DIRECT'; }"
    let inline = VM.autoProxy(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigJavaScript": js])
    #expect(inline?.0 == "corp.example" && inline?.1 == 3128)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pac")
    try js.write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let fetched = VM.autoProxy(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": file.absoluteString])
    #expect(fetched?.0 == "corp.example" && fetched?.1 == 3128)
    #expect(VM.autoProxy(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigJavaScript": "function FindProxyForURL(u, h) { return 'DIRECT'; }"]) == nil)
    #expect(VM.autoProxy([:]) == nil)
}

@Test func proxyEnvPointsTheGuestAtTheMacsProxies() {
    #expect(VM.proxyEnv([:]) == "")
    #expect(VM.proxyEnv(["HTTPEnable": 0, "HTTPProxy": "p", "HTTPPort": 1]) == "")
    let env = VM.proxyEnv(["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 3128, "ExceptionsList": ["*.corp"]])
    #expect(env.contains("export HTTPS_PROXY='http://10.87.0.1:3128'\n"))
    #expect(env.contains("export https_proxy='http://10.87.0.1:3128'\n"))
    #expect(env.contains("export NO_PROXY='*.corp,localhost,127.0.0.1,10.87.0.1/16,.harbor.local,host.docker.internal'\n"))
    #expect(!env.contains("HTTP_PROXY="))
}

// MARK: Linux desktops

@Test func sha512PasswordHashMatchesCrypt() {
    // From `openssl passwd -6`.
    #expect(PasswordHash.sha512("harbortest", salt: "abcdefgh") == "$6$abcdefgh$8cNgYBDKXngkgdLX7IrHTcsAiNcwCBH01g6bbKP1gmAmvHnLwXmLlXeCxnlmjQKckvBHP6ZoxRAIs.ITMMvRa.")
    #expect(PasswordHash.sha512("Hello world!", salt: "saltstring") == "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1")
    #expect(PasswordHash.sha512("pässwörd, a long one with more than sixty-four bytes in it, so that blocks repeat", salt: "0123456789abcdef")
        == "$6$0123456789abcdef$TmFvbt3t2DCf3mhE4CwIHm2VDbxRQsTFh9Xflu1fgR..E56REDeotfbG2ixcs9IdYMulnddi62fnSppoEusJS/")
}

@Test func qcow2ConvertsPlainCompressedAndEmptyClusters() throws {
    // Three clusters of 64 KiB: one as it is, one compressed, one that was never written; and half of a fourth.
    let cluster = 65536
    let plain = (0..<cluster).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }, text = (0..<cluster).map { UInt8(truncatingIfNeeded: ($0 &* 1_103_515_245 &+ 12345) >> 16 &* $0 >> 3 & 31) }
    let packed = try (Data(text) as NSData).compressed(using: .zlib) as Data  // raw deflate, as in qcow2
    #expect(packed.count > 10 * 512)  // longer than what a wrong length, from the low bits of its place, would read
    func big(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).reversed().map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
    var image = [UInt8](repeating: 0, count: 5 * cluster)
    func put(_ at: Int, _ b: [UInt8]) { image.replaceSubrange(at..<at + b.count, with: b) }
    put(0, [0x51, 0x46, 0x49, 0xFB] + big(3, 4)); put(20, big(16, 4)); put(24, big(UInt64(3 * cluster + cluster / 2), 8))
    put(36, big(1, 4)); put(40, big(UInt64(cluster), 8)); put(100, big(104, 4))
    put(cluster, big(1 << 63 | UInt64(2 * cluster), 8))
    let at = 4 * cluster + 520, sectors = (at % 512 + packed.count - 1) / 512
    put(2 * cluster, big(1 << 63 | UInt64(3 * cluster), 8))
    put(2 * cluster + 8, big(1 << 62 | UInt64(sectors) << 54 | UInt64(at), 8))
    put(2 * cluster + 24, big(1 << 63 | UInt64(3 * cluster), 8))
    put(3 * cluster, plain); put(at, Array(packed))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let from = dir.appendingPathComponent("a.img"), to = dir.appendingPathComponent("b.img")
    try Data(image).write(to: from); try Data().write(to: to)
    try QCOW2.convert(from, to: to)
    #expect(try Data(contentsOf: to) == Data(plain + text + [UInt8](repeating: 0, count: cluster) + plain.prefix(cluster / 2)))
    try Data(image.prefix(4 * cluster)).write(to: from); try Data().write(to: to)
    #expect(throws: VM.Failure.self) { try QCOW2.convert(from, to: to) }  // cut off
    try Data(repeating: 7, count: 4096).write(to: from)
    #expect(throws: VM.Failure.self) { try QCOW2.convert(from, to: to) }
}

@Test func desktopInstallersGetTheirAnswers() throws {
    let d = Desktop(name: "box", system: "ubuntu", user: "ada", cpus: 4, memoryMiB: 4096, net: 3, sharesFiles: true)
    let scripts = try Desktops.systems.filter { $0.id != "omarchy" && !$0.isWindows }.map { system in
        let machine = Desktop(name: "box", system: system.id, user: "ada", cpus: 4, memoryMiB: 4096, net: 3, sharesFiles: true, x86: system.x86Only)
        let files = Dictionary(uniqueKeysWithValues: try DesktopSetup.answers(machine, password: "it's", key: "ssh-ed25519 AAAA harbor"))
        #expect(!files["user-data"]!.contains("it's"))  // only the password's hash
        let config = try #require(JSONSerialization.jsonObject(with: Data(files["user-data"]!.drop { $0 != "{" }.utf8)) as? [String: Any])
        let script = try #require((config["runcmd"] as? [[String]])?.first?.last)
        #expect(script.contains("fex-emu") == system.x86Only && script.contains("AutomaticLogin=ada") != script.contains("User=ada"))
        return script
    }
    let finish = DesktopSetup.omarchyFinish(d, key: "ssh-ed25519 AAAA harbor")
    #expect(!finish.contains("fex-emu"))
    for s in scripts + [finish] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try s.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(Daemon.shell("/bin/bash", ["-n", file.path]) == "")  // it parses
        #expect(!s.contains("\\n            E"))  // here-documents end at the margin
    }
    #expect(d.address == "10.88.3.2" && d.domain == "box.harbor.local")
    let disk = try #require(try DesktopSetup.omarchy(d, password: "x").first { $0.0 == "user_configuration.json" })
    #expect((try JSONSerialization.jsonObject(with: Data(disk.1.utf8)) as? [String: Any])?["hostname"] as? String == "box")
    // An x86-64 one boots through FEX; the ones from before there was a choice are arm64.
    let x86 = Desktop(name: "box", system: "ubuntu", user: "ada", cpus: 4, memoryMiB: 4096, net: 3, sharesFiles: true, x86: true)
    let kernel = URL(filePath: "/k"), initrd = URL(filePath: "/i")
    let boots = try [x86, d].map { try DesktopSetup.boot($0, image: nil, dir: URL(filePath: "/d"), kernel: kernel, x86Initrd: initrd) }
    #expect(boots.map(\.initrd) == [initrd, nil] && boots.map { $0.cmdline.contains("rdinit=/harbor-init") } == [true, false])
    #expect(DesktopSetup.omarchyFinish(x86, key: "k").contains("fex-emu/Config.json"))  // seccomp filters need it
    let old = #"{"name":"a","system":"ubuntu","user":"u","cpus":2,"memoryMiB":4096,"net":1,"sharesFiles":true}"#
    #expect(try !JSONDecoder().decode(Desktop.self, from: Data(old.utf8)).isX86)
    #expect(try JSONDecoder().decode(Desktop.self, from: Data(old.utf8)).gpu == nil)  // one without the driver keeps its old card
    #expect(!Desktops.isValidName("../x") && !Desktops.isValidName(String(repeating: "a", count: 41)) && Desktops.isValidName("my-box"))
}

@Test func foldersAreSharedAndUnsharedByPathOrName() throws {
    let here = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-share-\(UUID().uuidString)")
    let one = here.appendingPathComponent("a/Code").path, two = here.appendingPathComponent("b/Code").path
    for p in [one, two] { try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: here) }
    var d = Desktop(name: "box", system: "ubuntu", user: "ada", cpus: 4, memoryMiB: 4096, net: 3, sharesFiles: false)
    #expect(try d.share([one + "/", two]).count == 2 && d.shares?.count == 2)
    _ = try d.share([one])
    #expect(d.shares?.count == 2)  // once each
    #expect(throws: VM.Failure.self) { try d.share([here.appendingPathComponent("nope").path]) }
    #expect(throws: VM.Failure.self) { try d.unshare([one, "nope"]) }
    #expect(d.shares?.count == 2)
    // A folder that's gone from the Mac still goes from the list.
    try FileManager.default.removeItem(atPath: one)
    #expect(try d.unshare(["Code 2"]) == [two])
    _ = try d.unshare([one])
    #expect(d.shares == nil && Desktops.sharePlace(d, "Code") == "/media/ada/Mac/Code")
}

@Test func urlsAreWhatAnswersFromTheMac() {
    var web = summary("shop-web-1", labels: ["com.docker.compose.project": "shop", "com.docker.compose.service": "web", "dev.harbor.domains": "shop,admin@9000"],
                      ports: [["IP": "0.0.0.0", "PrivatePort": 3000, "PublicPort": 8080, "Type": "tcp"], ["PrivatePort": 5432, "Type": "tcp"]])
    web.webPort = 3000
    let rows = web.urls(closed: [])
    #expect(rows.map(\.port) == ["3000/tcp", "5432/tcp", "9000/tcp"])
    #expect(rows[0].urls == ["https://web.shop.harbor.local", "http://web.shop.harbor.local", "http://web.shop.harbor.local:3000", "http://localhost:8080", "http://shop.harbor.local"])
    #expect(rows[1].urls == ["web.shop.harbor.local:5432", "shop.harbor.local:5432"] && rows[2].urls == ["http://admin.harbor.local"])
    #expect(web.urls(closed: ["bridge"]).isEmpty && summary("off", state: "exited").urls(closed: []).isEmpty)
    #expect(summary("tls", ports: [["PrivatePort": 443, "Type": "tcp"]]).urls(closed: []).map(\.urls) == [["https://tls.harbor.local:443"]])
    #expect(summary("dev").urls(closed: []).map(\.urls) == [["dev.harbor.local"]])

    let api = ServiceRow(Kubernetes.items(#"{"items":[{"metadata":{"name":"api","namespace":"shop"},"spec":{"type":"NodePort","clusterIP":"10.87.17.1","ports":[{"port":8000,"nodePort":30080},{"port":53,"protocol":"UDP"}]}}]}"#)![0])
    let k = api.urls(webPorts: [api.webKey: 8000])
    #expect(k.map(\.port) == ["8000/tcp", "53/udp"] && k[1].urls == ["api.shop.svc.harbor.local:53"])
    #expect(k[0].urls == ["https://api.shop.svc.harbor.local", "http://api.shop.svc.harbor.local:8000", "http://localhost:30080"])
}

@Test func sharedFoldersGetNamesOfTheirOwn() {
    var d = Desktop(name: "box", system: "ubuntu", user: "ada", cpus: 4, memoryMiB: 4096, net: 3, sharesFiles: false)
    d.shares = ["/Users/ada/Code", "/Volumes/Code", "/Users/ada/harbor", "/Users/ada/a:\"b", "/Users/ada/" + String(repeating: "é", count: 20), "/"]
    #expect(Desktops.shareTags(d).map(\.tag) == ["Code", "Code 2", "harbor 2", "ab", String(repeating: "é", count: 16), "Mac"])
    #expect(Desktops.shareTags(d).map(\.path) == d.shares)
    #expect(DesktopSetup.mounts(d).contains("/media/ada/$tag") && !DesktopSetup.mounts(d).contains("/Users virtiofs"))
}

@Test func windowsGetsItsAnswers() throws {
    func machine(_ name: String, user: String = "ada") -> Desktop { Desktop(name: name, system: "windows", user: user, cpus: 4, memoryMiB: 8192, net: 3, sharesFiles: false) }
    let answers = WindowsSetup.answers(machine("my-windows-desktop"), password: "a<b>&\"c", scale: 200, locale: Locale(identifier: "de_AT"), timeZone: TimeZone(identifier: "Europe/London")!)
    let xml = try XMLDocument(xmlString: answers)
    func all(_ name: String) throws -> [String] { try xml.nodes(forXPath: "//*[local-name()='\(name)']").compactMap(\.stringValue) }
    #expect(try all("Value") == ["a<b>&\"c", "a<b>&\"c"] && all("ComputerName") == ["my-windows-desk"] && all("Username") == ["ada"])
    #expect(try all("TimeZone") == ["GMT Standard Time"] && all("UserLocale") == ["de-AT"])
    #expect(try all("CommandLine").first?.hasSuffix(#"-File "C:\Program Files\Harbor\scale.ps1" 200"#) == true && all("CommandLine").last?.hasSuffix(#"smooth.ps1""#) == true && all("Path").first!.utf8.count < 260)
    #expect(WindowsSetup.region(Locale(identifier: "en_PT")) == "en-US")  // Windows stops at one it doesn't know
    #expect(["ada", "12345", "a-machine-name-x"].map { WindowsSetup.computerName(machine($0)) } == ["pc-ada", "pc-12345", "a-machine-name"])
    #expect(!WindowsSetup.isValidUser("administrator") && !WindowsSetup.isValidUser(String(repeating: "a", count: 21)) && WindowsSetup.isValidUser("ada"))
}

@Test func healthChecksAreNotChanges() {
    #expect(!Engine.isChange(Data(#"{"Type":"container","Action":"exec_start: redis-cli ping","Actor":{}}"#.utf8)))
    #expect(Engine.isChange(Data(#"{"Type":"container","Action":"health_status: healthy","Actor":{}}"#.utf8)))
    #expect(Engine.isChange(Data(#"{"Type":"container","Action":"start","Actor":{"Attributes":{"x":"\"Action\":\"exec_"}}}"#.utf8)))
}

@Test func aDeadChildIsNotAlive() async throws {
    let pid = try VM.spawnDetached("/bin/sleep", ["30"], log: "/dev/null", env: [])
    #expect(VM.isAlive(pid))
    kill(pid, SIGKILL)  // and nothing else waits for it, as when the VM crashes
    for _ in 0..<100 where VM.isAlive(pid) { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!VM.isAlive(pid))
}

@Test func aDetachedProcessCanBeTerminated() async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-spawn-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: log) }
    // From a thread that blocks signals, as Swift's own do.
    let pid = try await Task.detached { try VM.spawnDetached("/bin/sleep", ["30"], log: log.path, env: []) }.value
    kill(pid, SIGTERM)
    var status: Int32 = 0
    for _ in 0..<100 where waitpid(pid, &status, WNOHANG) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    kill(pid, SIGKILL)
    #expect(status & 0x7f == SIGTERM)
}

@Test func debugShellToolboxHasItsScripts() throws {
    // Each file goes in as base64 and comes out as written; the scripts parse.
    let files = DebugShell.dockerfile.split(separator: "\n").filter { $0.hasPrefix("RUN echo ") }.map { line in
        String(decoding: Data(base64Encoded: String(line.split(separator: " ")[2]))!, as: UTF8.self)
    }
    #expect(files == [DebugShell.enter, DebugShell.nixConf, DebugShell.harborCommand, DebugShell.start, DebugShell.zshrc].map { $0 + "\n" })
    for (shell, script) in [("/bin/bash", DebugShell.harborCommand), ("/bin/bash", DebugShell.start), ("/bin/zsh", DebugShell.zshrc)] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-n", "-c", script]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "\(shell) -n")
    }
    // Harbor's socket, or another host's through a docker context; every debug shell shares the volume.
    let here = DebugShell.command("abc", name: "web").args, there = DebugShell.command("abc", name: "web", context: "servy").args
    #expect(here.prefix(2) == ["-H", "unix://\(Harbor.socketPath)"] && there.prefix(2) == ["--context", "servy"])
    #expect(here.contains("harbor-debug:/harbor") && here.contains("harbor-debug-nix-2:/nix") && here.contains("--privileged"))
    #expect(here.last == "/nix/harbor/bin/harbor-debug" && here.contains("HARBOR_CONTAINER=web"))
}

@Test func mcpTurnsToolCallsIntoHbCommands() {
    var ran: [[String]] = []
    func send(_ line: String, status: Int32 = 0) -> [String: Any]? {
        MCP.reply(to: line) { args, _ in ran.append(args); return (status, "out") }.flatMap { JSON.decode(Data($0.utf8)) }
    }
    let hello = send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)!
    #expect(hello.dict("result").string("protocolVersion") == "2025-03-26")
    #expect(send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    let tools = send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)!.dict("result")["tools"] as! [[String: Any]]
    #expect(tools.map { $0["name"] as! String }.contains("run"))

    let call = send(#"{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"run","arguments":{"name":"dev","command":"ls -l"}}}"#)!
    #expect(call["id"] as? String == "a")
    #expect(ran.last == ["run", "dev", "sh", "-c", "ls -l"])
    #expect(call.dict("result")["isError"] as? Bool == false)
    #expect(send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"logs","arguments":{"name":"web","lines":5}}}"#, status: 1)!
        .dict("result")["isError"] as? Bool == true)
    #expect(ran.last == ["logs", "web", "-n", "5"])
    _ = send(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"create_machine","arguments":{"name":"box","distro":"alpine","temporary":true,"files":false,"network":false}}}"#)
    #expect(ran.last == ["new", "box", "alpine", "--temp", "--no-files", "--offline"])
    _ = send(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"rollback","arguments":{"name":"box"}}}"#)
    #expect(ran.last == ["rollback", "box"])

    _ = send(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"share_folder","arguments":{"name":"box","folder":"/Users/ada/Code"}}}"#)
    #expect(ran.removeLast() == ["share", "box", "/Users/ada/Code"])
    #expect(send(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"share_folder","arguments":{"name":"box","folder":"Code"}}}"#)!
        .dict("result")["isError"] as? Bool == true && ran.count == 4)

    // Nor does a sandbox that would have the Mac's files after all.
    for wrong in [#""files":"false""#, #""file":false"#] {
        let r = send(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"create_machine","arguments":{"name":"box",\#(wrong)}}}"#)!
        #expect(r.dict("result")["isError"] as? Bool == true && ran.count == 4)
    }

    // A name that looks like a flag never reaches hb.
    let flag = send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"delete","arguments":{"name":"-f"}}}"#)!
    #expect(flag.dict("result")["isError"] as? Bool == true && ran.count == 4)
    #expect(send(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"nope"}}"#)!.dict("error").int("code") == -32602)
    #expect(send("not json")!.dict("error").int("code") == -32700)
}

@Test func desktopKeysAndPictureSize() {
    #expect(LinuxKeys.combo("ctrl+alt+t") == [29, 56, 20])
    #expect(LinuxKeys.combo("Super") == [125])
    #expect(LinuxKeys.combo("f12") == [88])
    #expect(LinuxKeys.combo("ctrl+nope") == nil)
    #expect(LinuxKeys.typing("A")! == (30, true))
    #expect(LinuxKeys.typing("/")! == (53, false))
    #expect(LinuxKeys.typing("?")! == (53, true))
    #expect(LinuxKeys.typing("é") == nil)
    #expect(DesktopControl.fit(CGSize(width: 2560, height: 1600)) == CGSize(width: 1024, height: 640))
    #expect(DesktopControl.fit(CGSize(width: 3840, height: 1080)) == CGSize(width: 1024, height: 288))
    #expect(DesktopControl.fit(CGSize(width: 1024, height: 768)) == CGSize(width: 1024, height: 768))  // never larger
}

@Test func mcpDesktopToolsAnswerWithPictures() throws {
    var ran: [String] = []
    let call = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"desktop_screenshot","arguments":{"name":"win"}}}"#
    let reply = MCP.reply(to: call) { args, _ in
        ran = args
        try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: args.last!))
        return (0, "")
    }!
    #expect(Array(ran.prefix(3)) == ["screen", "win", "shot"])
    #expect(!FileManager.default.fileExists(atPath: ran.last!))  // the picture's file is gone once it's sent
    let content = JSON.decode(Data(reply.utf8))!.dict("result")["content"] as! [[String: Any]]
    #expect(content.last?["type"] as? String == "image" && content.last?["data"] as? String == "iVBORw==")

    // An action answers with a picture too, of the screen once it settles: one call to act and see.
    let clicked = MCP.reply(to: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desktop_click","arguments":{"name":"win","x":10,"y":20,"button":"right","double":true}}}"#) { args, _ in
        ran = args
        try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: args[3]))
        return (0, "")
    }!
    #expect(ran.count == 9 && Array(ran.prefix(3)) == ["screen", "win", "--shot"] && ran[3].hasSuffix(".png"))
    #expect(Array(ran.suffix(5)) == ["click", "10", "20", "right", "double"])
    #expect((JSON.decode(Data(clicked.utf8))!.dict("result")["content"] as! [[String: Any]]).last?["type"] as? String == "image")
    _ = MCP.reply(to: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desktop_click","arguments":{"name":"win","x":1,"y":2,"keys":"ctrl+shift","screenshot":false}}}"#) { args, _ in
        ran = args
        return (0, "")
    }
    #expect(ran == ["screen", "win", "click", "1", "2", "left", "ctrl+shift"])
    // What it's for goes before the action, for the app to show under the agent's pointer; nothing comes after the text.
    _ = MCP.reply(to: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"desktop_type","arguments":{"name":"win","text":"hi","intent":"Naming the file","screenshot":false}}}"#) { args, _ in
        ran = args
        return (0, "")
    }
    #expect(ran == ["screen", "win", "--intent", "Naming the file", "type", "hi"])
    // wait: the picture once an opening app has drawn, rather than the agent sleeping a fixed time.
    _ = MCP.reply(to: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"desktop_screenshot","arguments":{"name":"win","wait":8}}}"#) { args, _ in
        ran = args
        return (0, "")
    }
    #expect(Array(ran.prefix(5)) == ["screen", "win", "--wait", "8.0", "shot"])
}

@Test func machineOptionsLiveInLabels() {
    let sandbox = Machines.Options(temporary: true, files: false, network: false)
    let args = Machines.run("box", distro: "alpine", platform: "linux/arm64", options: sandbox, image: "harbor-snapshot/box:v1", setUp: true)
    var labels: [String: String] = [:]
    for (k, a) in args.enumerated() where a == "--label" {
        let kv = args[k + 1].split(separator: "=", maxSplits: 1).map(String.init)
        labels[kv[0]] = kv[1]
    }
    #expect(Machines.Options(labels: labels) == sandbox)
    #expect(args.contains("--rm") && !args.contains("--restart") && !args.contains("/Users:/Users"))
    #expect(args.contains("none"))  // a set-up offline machine starts without a network
    let plain = Machines.run("box", distro: "alpine", platform: "linux/arm64", options: .init(), image: "alpine:3.22")
    #expect(plain.contains("/Users:/Users") && plain.contains("unless-stopped") && !plain.contains("none"))
    #expect(Machines.Options(labels: [:]) == .init())  // machines made before these options
    #expect(Machines.isValidSnapshotName("before-upgrade_2.1") && !Machines.isValidSnapshotName("-x") && !Machines.isValidSnapshotName("a b"))
}

@Test func systemdRunsMachines() {
    func run(_ distro: String, _ options: Machines.Options = .init(), setUp: Bool = false) -> [String] {
        Machines.run("box", distro: distro, platform: "linux/arm64", options: options, image: "image", setUp: setUp)
    }
    let label = "dev.harbor.machine.systemd"
    let ubuntu = run("ubuntu")
    #expect(ubuntu.contains("writable-cgroups=true") && ubuntu.contains("\(label)=1") && ubuntu.contains("HARBOR_SYSTEMD=1"))
    #expect(ubuntu[ubuntu.firstIndex(of: "--cgroupns")! + 1] == "private" && ubuntu[ubuntu.firstIndex(of: "--stop-signal")! + 1] == "RTMIN+3")
    #expect(ubuntu.contains("/run") && ubuntu.contains("/run/lock"))
    #expect(!ubuntu.contains("--init") && !ubuntu.contains("--privileged") && !ubuntu.contains("--cap-add") && !ubuntu.contains { $0.hasPrefix("/sys/fs/cgroup") })
    // Exactly what a machine was before systemd: Alpine, a sandbox, and a snapshot without the label.
    let before = ["run", "-d", "--name", "box", "--hostname", "box", "--platform", "linux/arm64", "--init", "--label"]
    let old = Machines.Options(labels: ["dev.harbor.machine": "ubuntu"])
    for args in [run("alpine"), run("ubuntu", .init(files: false)), run("ubuntu", old, setUp: true)] {
        #expect(Array(args.prefix(before.count)) == before)
        #expect(!args.contains { $0.contains("cgroup") || $0.contains("tmpfs") || $0.contains("SYSTEMD=") || $0.hasPrefix(label) || $0 == "-t" })
    }
    // A snapshot with it keeps it.
    #expect(run("ubuntu", .init(labels: [label: "1"]), setUp: true) == ubuntu)
}

@Test func desktopsNameTheMac() throws {
    let d = Desktop(name: "box", system: "ubuntu", user: "me", cpus: 2, memoryMiB: 4096, net: 7, sharesFiles: false)
    let arg = DesktopSetup.macNames(d)
    let unit = String(decoding: Data(base64Encoded: String(arg.split(separator: ":").last!))!, as: UTF8.self)
    #expect(arg.hasPrefix("systemd.wants=harbor-mac.service systemd.set_credential_binary=systemd.extra-unit.harbor-mac.service:"))
    #expect(unit.contains("10.88.7.1 host.docker.internal host.harbor.local # harbor"))
    #expect(unit.contains(#"'[Resolve]\nDNS=10.88.7.1\nDomains=~harbor.local\n'"#))  // harbor.local's names are asked of Harbor
    #expect(unit.contains("'/ # harbor$$/d'"))  // $$ is systemd's way to write $
    #expect(unit.contains("&& sh /run/harbor-mac/video.sh"))  // puts the video driver in place
    #expect(unit.contains("; sh /run/harbor-mac/trust.sh"))
    #expect(unit.contains("mount -o remount,bind,ro /run/harbor-mac") && !unit.contains("-o ro "))  // nor may the installer's be read-only
    // Linux cuts off what's past 2048 bytes, without a word. The longest is an installed x86-64 one's.
    let longest = Desktop(name: "box", system: "fedora", user: "me", cpus: 2, memoryMiB: 4096, net: 250, sharesFiles: false, x86: true)
    let file = URL(fileURLWithPath: "/tmp")
    #expect(try DesktopSetup.boot(longest, image: nil, dir: file, kernel: file, x86Initrd: file).cmdline.utf8.count < 2048)
}

/// fnOS's media service is told the Mac's GPU is AMD's, and nothing else is: its own copy of the list says so, not the system's.
@Test func fnOSFindsTheMacsGPU() throws {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let install = try String(contentsOf: repo.appending(path: "vm/desktop/video/install.sh"), encoding: .utf8)
    let script = String(try #require(install.components(separatedBy: "fnos.sh <<'M'\n").last?.components(separatedBy: "\nM\n").first))
    let fm = FileManager.default
    for (vendor, found) in [("0x1af4", true), ("0x10de", false)] {
        let root = URL(fileURLWithPath: "/tmp/harbor-fnos-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        func read(_ path: String) -> String? { try? String(contentsOf: root.appending(path: path), encoding: .utf8).trimmingCharacters(in: .newlines) }
        for (slot, vendor, device) in [("0000:00:01.0", vendor, "0x1050"), ("0000:00:02.0", "0x1af4", "0x1041")] {
            let card = root.appending(path: "sys/devices/pci0000:00/\(slot)")
            try fm.createDirectory(at: card, withIntermediateDirectories: true)
            try "\(vendor)\n".write(to: card.appending(path: "vendor"), atomically: true, encoding: .utf8)
            try "\(device)\n".write(to: card.appending(path: "device"), atomically: true, encoding: .utf8)
        }
        try fm.createDirectory(at: root.appending(path: "sys/class/drm/renderD128"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appending(path: "sys/class/drm/renderD128/device"), withDestinationURL: root.appending(path: "sys/devices/pci0000:00/0000:00:01.0"))
        try fm.createDirectory(at: root.appending(path: "run"), withIntermediateDirectories: true)
        for again in [false, true] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            // The Mac has no flock.
            p.arguments = ["-c", script.replacingOccurrences(of: "/sys/", with: root.path + "/sys/").replacingOccurrences(of: "/run/", with: root.path + "/run/").replacingOccurrences(of: "&& flock 9", with: "")]
            try p.run()
            p.waitUntilExit()
            // The second service leaves the list as the first one has it.
            if found, !again { try "kept".write(to: root.appending(path: "run/harbor-fnos/pci/mark"), atomically: true, encoding: .utf8) }
        }
        #expect(read("run/harbor-fnos/pci/mark") == (found ? "kept" : nil))
        #expect(read("run/harbor-fnos/env")?.contains("LIBVA_DRIVER_NAME=harbor") == (found ? true : nil))
        #expect(read("run/harbor-fnos/pci/0000:00:01.0/vendor") == (found ? "0x1002" : nil))
        #expect(read("run/harbor-fnos/pci/0000:00:01.0/device") == (found ? "0x1050" : nil))
        #expect(read("run/harbor-fnos/pci/0000:00:02.0/vendor") == (found ? "0x1af4" : nil))
        #expect(read("sys/devices/pci0000:00/0000:00:01.0/vendor") == vendor)
    }
}

@Test func macPortsDecideWhereARequestGoes() {
    let vm = VM.guestIP
    func target(_ line: String, peer: String = VM.guestIP, loopback: Bool = true, harbor: Set<UInt16> = [2375]) -> MacPorts.Target? {
        MacPorts.target(line, peer: peer, local: "10.87.0.1", loopback: loopback, sandboxes: ["10.87.1.9"], harbor: { harbor })
    }
    #expect(target("5173 10.87.1.5") == .loopback(5173))                       // a machine: the Mac's loopback
    #expect(target("5173 10.87.1.9") == .address("10.87.0.1", 5173))          // a sandbox: only every address
    #expect(target("5173 10.87.1.5", loopback: false) == .address("10.87.0.1", 5173))  // Settings' switch off
    #expect(target("2375 10.87.1.5") == nil)                                   // Harbor's own (the Docker API)
    #expect(target("\(MacPorts.port) 10.87.1.5") == nil)
    #expect(target("0 10.87.1.5") == nil && target("70000 10.87.1.5") == nil && target("junk") == nil)
    // A desktop has no sandboxes: what it says about who connected doesn't matter.
    #expect(target("5173 10.87.1.9", peer: "10.88.3.2") == .loopback(5173))
    let desktops = [("ubuntu", 3), ("windows", 4), ("iso", 5)].map { Desktop(name: $0.0, system: $0.0, user: "", cpus: 2, memoryMiB: 4096, net: $0.1, sharesFiles: false) }
    #expect(MacPorts.isHarbor(vm, desktops: []) && MacPorts.isHarbor("10.88.3.2", desktops: desktops))
    // Not systems Harbor knows nothing of, nor others on the network.
    for peer in ["10.88.4.2", "10.88.5.2", "10.88.6.2", "10.88.3.7", "10.87.1.5", "192.168.1.20"] { #expect(!MacPorts.isHarbor(peer, desktops: desktops)) }
}

@Test func macPortsRelayToTheMacsLoopback() throws {
    // A server only on this Mac's loopback, which says hello and echoes a line.
    let server = socket(AF_INET, SOCK_STREAM, 0)
    var a = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                        sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    var n = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, n) } }
    listen(server, 4)
    _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(server, $0, &n) } }
    let serverPort = UInt16(bigEndian: a.sin_port)
    Thread {
        let c = accept(server, nil, nil)
        var buf = [UInt8](repeating: 0, count: 64)
        let got = read(c, &buf, 64)
        let reply = Array("hello ".utf8) + buf.prefix(max(got, 0))
        _ = write(c, reply, reply.count)
        close(c)
    }.start()

    let relay = MacPorts(peers: { $0 == "127.0.0.1" }, harborPorts: { [] })
    let port = try relay.start(on: "127.0.0.1", port: 0)
    func ask(_ line: String) -> [UInt8] {
        let c = socket(AF_INET, SOCK_STREAM, 0)
        var to = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: port.bigEndian,
                             sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        _ = withUnsafeMutablePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        let out = Array((line + "\n").utf8) + Array("mac".utf8)
        _ = write(c, out, out.count)
        shutdown(c, SHUT_WR)
        var all: [UInt8] = [], buf = [UInt8](repeating: 0, count: 64)
        while case let got = read(c, &buf, 64), got > 0 { all += buf.prefix(got) }
        close(c)
        return all
    }
    #expect(ask("\(serverPort) 10.87.1.5") == [1] + Array("hello mac".utf8))
    #expect(ask("\(MacPorts.port) 10.87.1.5").isEmpty)  // refused: closed without the 1
}

@Test func desktopsRelayTheMacsPorts() {
    let d = Desktop(name: "box", system: "ubuntu", user: "me", cpus: 2, memoryMiB: 4096, net: 7, sharesFiles: false)
    let arg = DesktopSetup.macNames(d)
    let unit = String(decoding: Data(base64Encoded: String(arg.split(separator: ":").last!))!, as: UTF8.self)
    #expect(unit.contains("ip daddr 10.88.7.1 tcp dport != { 53, \(MacPorts.port) } redirect to :\(MacPorts.port + 1)"))
    #expect(unit.contains("ExecStart=/run/harbor-mac/harbor-mac \(MacPorts.port + 1) 10.88.7.1 \(MacPorts.port)"))
}

@Test func theGuideIsASkillAndEveryToolIsInIt() {
    #expect(Skill.text.hasPrefix("---\nname: harbor\ndescription: "))
    let body = Skill.text.split(separator: "---", maxSplits: 2).last!
    for tool in MCP.tools.map(\.name) where tool != "guide" {
        #expect(body.contains(tool.replacingOccurrences(of: "desktop_", with: "")), "the guide doesn't name \(tool)")
    }
}

@Test func mcpServesTheGuideAsASkill() throws {
    func send(_ line: String) -> [String: Any] { JSON.decode(Data(MCP.reply(to: line) { _, _ in (0, "") }!.utf8))! }
    let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
    let hello = send(#"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(meta)}}"#).dict("result")
    #expect(hello["supportedVersions"] as? [String] == ["2026-07-28"] && hello.string("resultType") == "complete")
    #expect(send(#"{"jsonrpc":"2.0","id":9,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2099-01-01"}}}"#).dict("error").int("code") == -32022)
    #expect(hello.dict("capabilities").dict("extensions")["io.modelcontextprotocol/skills"] != nil)
    #expect(hello.dict("capabilities")["resources"] != nil)

    let list = send(#"{"jsonrpc":"2.0","id":2,"method":"skills/list","params":{}}"#).dict("result")
    #expect(list.string("resultType") == "complete" && list.int("ttlMs") == 300_000)
    let skill = (list["skills"] as! [[String: Any]])[0]
    #expect(skill.string("uri") == "skill://harbor/SKILL.md")
    #expect(skill.dict("frontmatter").string("name") == "harbor" && skill.dict("frontmatter").string("description")?.hasPrefix("Harbor runs") == true)

    // The file a client reads is the one the digest and size describe.
    let read = send(#"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"skill://harbor/SKILL.md"}}"#).dict("result")
    let text = (read["contents"] as! [[String: Any]])[0].string("text")!
    let manifest = (skill["resources"] as! [[String: Any]])[0]
    #expect(manifest.int("size") == Data(text.utf8).count)
    let shasum = Process()
    shasum.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
    shasum.arguments = ["-a", "256"]
    let input = Pipe(), output = Pipe()
    shasum.standardInput = input
    shasum.standardOutput = output
    try shasum.run()
    input.fileHandleForWriting.write(Data(text.utf8))
    try input.fileHandleForWriting.close()
    shasum.waitUntilExit()
    let hex = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).prefix(64)
    #expect(manifest.string("digest") == "sha256:\(hex)")

    #expect(send(#"{"jsonrpc":"2.0","id":4,"method":"skills/get","params":{"uri":"skill://harbor/SKILL.md"}}"#).dict("result").dict("skill").string("uri") == "skill://harbor/SKILL.md")
    #expect(send(#"{"jsonrpc":"2.0","id":5,"method":"skills/get","params":{"uri":"skill://nope/SKILL.md"}}"#).dict("error").int("code") == -32602)
}

@Test func desktopsRenameTheirFolder() async throws {
    // A shut-down desktop's folder and name move together; a running one, a taken name and a bad one are refused.
    let old = "zz-rename-\(UInt32.random(in: 0...UInt32.max))", new = old + "-b"
    let d = Desktop(name: old, system: "ubuntu", user: "me", cpus: 1, memoryMiB: 1024, net: 250, sharesFiles: false)
    try FileManager.default.createDirectory(at: Desktops.dir(old), withIntermediateDirectories: true)
    defer { for n in [old, new] { try? FileManager.default.removeItem(at: Desktops.dir(n)) } }
    try Desktops.save(d)
    try Desktops.writeSSH(d)
    await #expect(throws: (any Error).self) { try await Desktops.rename(d, to: "Bad Name") }
    try await Desktops.rename(d, to: new)
    #expect(!FileManager.default.fileExists(atPath: Desktops.dir(old).path))
    #expect(Desktops.list().contains { $0.name == new && $0.memoryMiB == 1024 } && !Desktops.list().contains { $0.name == old })
    // What each start does: the command it's reached with follows the folder.
    let renamed = Desktops.list().first { $0.name == new }!
    try Desktops.writeSSH(renamed)
    let ssh = try String(contentsOf: Desktops.file(renamed, "ssh"), encoding: .utf8)
    #expect(ssh.contains("\(new)/key") && ssh.contains("\(new)/ssh.sock") && !ssh.contains("\(old)/"))
    try FileManager.default.createDirectory(at: Desktops.dir(old), withIntermediateDirectories: true)
    await #expect(throws: (any Error).self) { try await Desktops.rename(Desktops.list().first { $0.name == new }!, to: old) }
}

@Test func desktopsShutDownWithTheMacButNotWithHarbor() {
    func quit(_ why: OSType?) -> NSAppleEventDescriptor {
        let e = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEQuitApplication, targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let why { e.setAttribute(NSAppleEventDescriptor(typeCode: why), forKeyword: kAEQuitReason) }
        return e
    }
    #expect([kAEShutDown, kAERestart, kAEReallyLogOut].allSatisfy { Desktops.macIsEnding(quit($0)) })
    #expect(!Desktops.macIsEnding(nil))  // Harbor's own Quit, and its restart after an update
    #expect(!Desktops.macIsEnding(quit(nil)))  // the Dock's, or another program's
    #expect(!Desktops.macIsEnding(quit(kAEQuitAll)))
}

@Test func aDesktopIsNotDeletedWhileItIsExported() async throws {
    let d = Desktop(name: "zz-delete-\(UInt32.random(in: 0...UInt32.max))", system: "iso", user: "", cpus: 1, memoryMiB: 1024, net: 250, sharesFiles: false)
    try FileManager.default.createDirectory(at: Desktops.dir(d.name), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: Desktops.dir(d.name)) }
    try Desktops.save(d)
    // As Desktops.export has it until the copy is complete.
    let lock = open(Desktops.file(d, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(flock(lock, LOCK_EX) == 0)
    await #expect { try await Desktops.delete(d) } throws: { "\($0)".contains("being exported") }
    #expect(FileManager.default.fileExists(atPath: Desktops.file(d, "desktop.json").path))
    close(lock)
    try await Desktops.delete(d)
    #expect(!FileManager.default.fileExists(atPath: Desktops.dir(d.name).path))
}

@Test func desktopsLinkTheFoldersTheyShare() throws {
    let fm = FileManager.default, here = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: here) }
    var d = Desktop(name: "box", system: "windows", user: "ada", cpus: 4, memoryMiB: 4096, net: 3, sharesFiles: false)
    d.shares = ["/Users/ada/My Code", "/Users/ada/Music"]
    try Desktops.linkShares(d, in: here)
    #expect(try fm.destinationOfSymbolicLink(atPath: here.path + "/My Code") == "/Users/ada/My Code")
    // One goes, one now leads elsewhere under the same name, and what isn't Harbor's goes too.
    d.shares = ["/Volumes/Music"]
    try "".write(to: here.appendingPathComponent("stray"), atomically: true, encoding: .utf8)
    try Desktops.linkShares(d, in: here)
    #expect(try fm.contentsOfDirectory(atPath: here.path) == ["Music"])
    #expect(try fm.destinationOfSymbolicLink(atPath: here.path + "/Music") == "/Volumes/Music")
}

@Test func aVMsCostIsItsChildProcessesNotItsOwn() async throws {
    let owner = Process()
    owner.executableURL = URL(fileURLWithPath: "/bin/sh")
    owner.arguments = ["-c", "/usr/bin/yes >/dev/null & echo $! >&2; wait"]
    let said = Pipe()
    owner.standardError = said
    try owner.run()
    let child = try #require(pid_t(String(decoding: said.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    defer { kill(child, SIGKILL) }
    let traffic = FileManager.default.temporaryDirectory.appendingPathComponent("traffic-\(child)")
    defer { try? FileManager.default.removeItem(at: traffic) }
    try [UInt64(700), 300].withUnsafeBytes { try Data($0).write(to: traffic) }
    let a = try #require(VM.sample(owner: owner.processIdentifier, memoryMiB: 2048, traffic: traffic))
    try await Task.sleep(for: .milliseconds(400))
    let b = try #require(VM.sample(owner: owner.processIdentifier, memoryMiB: 2048, traffic: traffic))
    #expect(b.rate(\.cpuUsec, since: a) > 50_000 && b.rate(\.cpuUsec, since: a) < 1_200_000)  // up to one CPU
    #expect(a.rx == 700 && a.tx == 300 && a.memory > 0 && a.memoryLimit == 2 << 30)
    #expect(a.rate(\.cpuUsec, since: b) == 0)  // one that started over
    #expect(VM.sample(owner: child, memoryMiB: 1) == nil)  // it has no child
}

@Test func updatesAreFoundInTheCaskAndOnTheDisk() throws {
    #expect(Updates.version(inCask: "cask \"harbor\" do\n  version \"0.1.10\"\n  sha256 \"e4\"\n") == "0.1.10")
    #expect(Updates.version(inCask: "404: Not Found") == nil)
    #expect(Updates.isNewer("0.1.10", than: "0.1.9") && !Updates.isNewer("0.1.9", than: "0.1.9") && !Updates.isNewer("0.1.9", than: "0.1.10"))

    let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let app = dir.appendingPathComponent("Harbor.app"), caskroom = dir.appendingPathComponent("Caskroom")
    try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    func put(_ version: String) throws {
        try (["CFBundleShortVersionString": version] as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
    }
    try put(Harbor.version)
    #expect(Updates.inPlace(app) == nil)
    try put("999.0")
    #expect(Updates.inPlace(app) == Updates.Update(version: "999.0", installed: true))

    // Homebrew's record links to the app it installed, which may not be this one.
    #expect(!Updates.isHomebrewed(app, caskroom: caskroom))
    let record = caskroom.appendingPathComponent("0.1.3")
    try fm.createDirectory(at: record, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: record.appendingPathComponent("Harbor.app"), withDestinationURL: app)
    #expect(Updates.isHomebrewed(app, caskroom: caskroom))
    #expect(!Updates.isHomebrewed(dir.appendingPathComponent("dist/Harbor.app"), caskroom: caskroom))
}

@Test func anISOHasToStartAnARMProcessor() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-\(UUID().uuidString).iso")
    defer { try? FileManager.default.removeItem(at: file) }
    func check(_ content: String) throws { try Data(content.utf8).write(to: file); try Desktops.checkISO(file, name: "nas.iso") }
    try check("CD001 BOOTX64 EFI BOOTAA64EFI")  // some start both
    #expect { try check("CD001 BOOTX64 EFI") } throws: { "\($0)".contains("for Intel processors") }
    #expect { try check("") } throws: { "\($0)".contains("isn't an ISO") }
    #expect(!Desktops.systems.contains(Desktops.ownISO))  // Harbor can't download it
}

@Test func aDesktopOnTheHomeNetworkHasAnAddressOfItsOwn() throws {
    // One made before there was a choice.
    var d = try JSONDecoder().decode(Desktop.self, from: Data(#"{"name":"nas","system":"iso","iso":"nas.iso","user":"","cpus":2,"memoryMiB":4096,"net":3,"sharesFiles":false}"#.utf8))
    #expect(d.address == "10.88.3.2" && d.mac == nil && d.drives == nil && d.autostart == nil && d.isISO && !d.takesCommands && d.systemName == "nas.iso")
    d.bridge = "en0"
    let mac = try #require(d.mac)
    #expect(mac.range(of: "^52(:[0-9a-f]{2}){5}$", options: .regularExpression) != nil)  // given out by nobody, for one card
    #expect(d.address.isEmpty)  // until its router has given it one
    d.lan = "192.168.1.50"
    #expect(d.address == "192.168.1.50")
    // It keeps that until it starts again, whatever its settings say by now.
    d.bridge = nil
    #expect(d.address == "192.168.1.50")
    d.lan = nil
    #expect(d.address == "10.88.3.2")
    d.bridge = "en1"
    #expect(d.mac == mac)  // the router knows it by this
}

@Test func aDriveIsTheOneThatWasChosenOrNone() throws {
    let red = Drive(name: "WD Red", serial: "A1", bytes: 4_000_787_030_016), twin = Drive(name: "WD Red", serial: "A2", bytes: 4_000_787_030_016)
    #expect(try Drives.device(of: twin, among: [(red, "/dev/disk4", 512), (twin, "/dev/disk5", 512)]) == "/dev/disk5")
    #expect { try Drives.device(of: red, among: [(twin, "/dev/disk5", 512)]) } throws: { "\($0)".contains("isn't connected") }
    #expect { try Drives.device(of: red, among: [(red, "/dev/disk4", 512), (red, "/dev/disk5", 512)]) } throws: { "\($0)".contains("can't tell") }
    #expect { try Drives.device(of: red, among: [(red, "/dev/disk4", 4096)]) } throws: { "\($0)".contains("4096 bytes") }

    // As diskutil lists them: APFS's volumes on a disk of their own, disk40 on none of these.
    let disks: [[String: Any]] = [
        ["DeviceIdentifier": "disk4", "Partitions": [["DeviceIdentifier": "disk4s1", "VolumeName": "EFI"], ["DeviceIdentifier": "disk4s2", "VolumeName": "Films"], ["DeviceIdentifier": "disk4s3"]]],
        ["DeviceIdentifier": "disk5", "APFSPhysicalStores": [["DeviceIdentifier": "disk4s3"]], "APFSVolumes": [["VolumeName": "Time Machine"]]],
        ["DeviceIdentifier": "disk41", "APFSPhysicalStores": [["DeviceIdentifier": "disk40s1"]], "APFSVolumes": [["VolumeName": "Other"]]],
    ]
    #expect(Drives.volumes(on: "/dev/disk4", disks) == ["Films", "Time Machine"] && Drives.volumes(on: "/dev/disk6", disks).isEmpty)

    // Linux's names for them are of 20 characters, for good, and no two have the same.
    func id(_ serial: String, _ bytes: Int64 = 1) -> String { Drives.id(Drive(name: "WD Red", serial: serial, bytes: bytes)) }
    #expect(id("WD-WX 12é:") == "WD-WX12-b8ea" && id("0123456789ABCDEFGHIJKLMN") == "9ABCDEFGHIJKLMN-712f" && id("???") == "-6c6a")
    #expect(id("A") != id("A", 2))
}

@Test func aDriveSaysWhyItCantBeUsed() {
    let red = Drive(name: "WD Red", serial: "A1", bytes: 4), twin = Drive(name: "Dock", serial: "D", bytes: 4), mine = Drive(name: "SSD", serial: "S", bytes: 2)
    let found = Drives.found([(red, "/dev/disk4", 512), (Drive(name: "Stick", serial: "", bytes: 1), "/dev/disk5", 512), (Drive(name: "Big", serial: "B", bytes: 8), "/dev/disk6", 4096),
                              (twin, "/dev/disk7", 512), (twin, "/dev/disk8", 512), (mine, "/dev/disk9", 512)],
                             [["DeviceIdentifier": "disk4", "Partitions": [["DeviceIdentifier": "disk4s2", "VolumeName": "Films"]]]], taken: [mine: "ubuntu"])
    #expect(found[0].problem == nil && found[0].volumes == ["Films"])
    for (f, why) in zip(found.dropFirst(), ["serial number", "4096 bytes", "the same one", "the same one", "ubuntu has it"]) { #expect(f.problem?.contains(why) == true) }
    #expect(Set(found.map(\.id)).count == 6)  // also of two that say the same
}

@Test func aServersPageIsWhereItAnswers() {
    var d = Desktop(name: "nas", system: "iso", user: "", cpus: 2, memoryMiB: 4096, net: 3, sharesFiles: false)
    func said(_ urls: String...) -> String { Desktops.webPages.map { "\($0.0)://\(d.address):\($0.1)/" }.map { "\($0) \(urls.contains($0) ? "302" : "000")" }.reversed().joined(separator: "\n") }
    #expect(Desktops.webPage(d, answers: said()) == nil)
    #expect(Desktops.webPage(d, answers: said("https://10.88.3.2:443/", "http://10.88.3.2:5666/"))?.absoluteString == "http://nas.harbor.local:5666/")
    d.lan = "10.88.3.2"  // as it is while it runs behind the Mac
    #expect(d.homeAddress == nil && Desktops.webPage(d, answers: said("https://10.88.3.2:443/"))?.absoluteString == "https://nas.harbor.local/")
    (d.bridge, d.lan) = ("en0", "192.168.1.50")  // which phones can open too
    #expect(Desktops.webPage(d, answers: said("http://192.168.1.50:80/"))?.absoluteString == "http://192.168.1.50/")
}

@Test func aDesktopRestartsForWhatItWasntStartedWith() {
    var d = Desktop(name: "nas", system: "iso", user: "", cpus: 2, memoryMiB: 4096, net: 3, sharesFiles: false)
    let red = Drive(name: "WD Red", serial: "A1", bytes: 4)
    let plain = "harbor-desktop --name nas --cpus 2 --memory 4096 --disk /x/disk.img\n", full = "harbor-desktop --cpus 2 --memory 4096 --bridge en0 --drive 3:\(Drives.id(red))"
    #expect(Desktops.wasStarted(plain, as: d) && !Desktops.wasStarted(full, as: d))
    d.autostart = true
    d.shares = ["/tmp"]
    #expect(Desktops.wasStarted(plain, as: d))  // it has these at once
    d.bridge = "en0"
    #expect(!Desktops.wasStarted(plain, as: d) && !Desktops.wasStarted(full, as: d))
    d.drives = [red]
    #expect(Desktops.wasStarted(full, as: d))
    d.disks = ["0123abcd"]
    #expect(!Desktops.wasStarted(full, as: d) && Desktops.wasStarted("\(full) --drive 4:harbor-0123abcd", as: d))
    d.disks = nil
    d.screen = false
    #expect(!Desktops.wasStarted(full, as: d) && Desktops.wasStarted("\(full) --screen 0", as: d))
    d.screen = nil
    #expect(Desktops.wasStarted(full, as: d) && !Desktops.wasStarted("\(full) --screen 0", as: d))
    d.cpus = 4
    #expect(!Desktops.wasStarted(full, as: d))
}

@Test func aNewDesktopThatFailsLeavesNothingWhereItsDiskWasToGo() async throws {
    let fm = FileManager.default, name = "zz-new-\(UInt32.random(in: 0...9999))", away = fm.temporaryDirectory.appendingPathComponent(name)
    try fm.createDirectory(at: away, withIntermediateDirectories: true)
    defer { for f in [Desktops.dir(name), away] { try? fm.removeItem(at: f) } }
    let iso = away.appendingPathComponent("x.iso"), disk = away.appendingPathComponent("\(name).img")
    func make(in folder: URL) async throws { try await Desktops.create(name: name, iso: iso, memoryGiB: 1, diskGiB: 32, in: folder, progress: { _ in }) }
    try Data("BOOTX64".utf8).write(to: iso)
    await #expect { try await make(in: away) } throws: { "\($0)".contains("Intel") }
    #expect(!fm.fileExists(atPath: disk.path) && !fm.fileExists(atPath: Desktops.dir(name).path))
    // A file that's there isn't taken for its disk, nor deleted.
    try Data("BOOTAA64".utf8).write(to: iso)
    try Data("mine".utf8).write(to: disk)
    // Without what `just windows` builds (its firmware), as on GitHub, it stops before the disk.
    let built = (try? WindowsSetup.files()) != nil
    await #expect { try await make(in: away) } throws: { !built || "\($0)".contains("already is") }
    #expect(try String(contentsOf: disk, encoding: .utf8) == "mine" && !fm.fileExists(atPath: Desktops.dir(name).path))
    await #expect { try await make(in: away.appendingPathComponent("nowhere")) } throws: { "\($0)".contains("no folder") }
}

@Test func aSystemFromAnISOHasFoldersWhereSomebodyPutThem() throws {
    let fm = FileManager.default, name = "zz-places-\(UInt32.random(in: 0...UInt32.max))"
    var d = Desktop(name: name, system: "iso", user: "", cpus: 1, memoryMiB: 1024, net: 250, sharesFiles: false)
    try fm.createDirectory(at: Desktops.file(d, "setup"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: Desktops.dir(name)) }
    let places = Desktops.file(d, "setup/places"), folder = try #require(d.share([fm.temporaryDirectory.path]).first), tag = try #require(Desktops.shareTags(d).first?.tag)
    #expect(Desktops.sharePlace(d, tag) == "/mnt/\(tag)")
    for bad in ["vol1/a", "/", "/vol1/", "/vol1/../etc", "/vol1//a", "/a\tb", "/a\nb", "/mnt/a"] { #expect(throws: VM.Failure.self, "\(bad)") { try d.put(folder, at: bad) } }
    try d.put(folder, at: "/vol1/1000/My Photos")
    #expect(Desktops.sharePlace(d, tag) == "/vol1/1000/My Photos")
    // The system can put a link there, which isn't written through.
    let other = Desktops.file(d, "other")
    try Data("mine".utf8).write(to: other)
    try fm.createSymbolicLink(at: places, withDestinationURL: other)
    try Desktops.save(d)
    #expect(try String(contentsOf: places, encoding: .utf8) == "/vol1/1000/My Photos\t\(tag)\n" && String(contentsOf: other, encoding: .utf8) == "mine")
    #expect(try Desktops.list().first { $0.name == name }?.places == d.places)
    _ = try d.unshare([folder])
    try Desktops.save(d)
    #expect(try String(contentsOf: places, encoding: .utf8).isEmpty)
}

@Test func disksStayWhereTheyWerePut() async throws {
    let fm = FileManager.default, name = "zz-disks-\(UInt32.random(in: 0...UInt32.max))", away = fm.temporaryDirectory.appendingPathComponent(name)
    let one = Desktop(name: name, system: "iso", user: "", cpus: 1, memoryMiB: 1024, net: 250, sharesFiles: false), own = Desktops.file(one, "disk.img")
    try fm.createDirectory(at: Desktops.dir(name), withIntermediateDirectories: true)
    try fm.createDirectory(at: away, withIntermediateDirectories: true)
    defer { for f in [Desktops.dir(name), away] { try? fm.removeItem(at: f) } }
    try Desktops.save(one)
    try Data(repeating: 7, count: 1 << 20).write(to: own)
    func now() throws -> Desktop { try #require(Desktops.list().first { $0.name == name }) }

    let near = try Desktops.addDisk(name, gib: 2), far = try Desktops.addDisk(name, gib: 3, in: away)
    #expect(try now().disks == [near.id, far.id] && Desktops.disks(now()) == [near, far])
    #expect(near.size == 2 << 30 && near.used == 0 && !near.isElsewhere && far.size == 3 << 30 && far.isElsewhere && far.file.path.hasPrefix(away.standardizedFileURL.path))
    #expect(throws: VM.Failure.self) { try Desktops.useDisk(name, far.file) }  // it has it
    #expect(throws: VM.Failure.self) { try Desktops.useDisk(name, own) }
    for (mark, at) in [("QFI\u{FB}", 0), ("koly", (1 << 20) - 512)] {  // not a plain disk
        var data = Data(repeating: 0, count: 1 << 20)
        data.replaceSubrange(at..<at + 4, with: mark.unicodeScalars.map { UInt8($0.value) })
        try data.write(to: away.appendingPathComponent("other.img"))
        #expect { try Desktops.useDisk(name, away.appendingPathComponent("other.img")) } throws: { "\($0)".contains("raw disk") }
    }

    // One machine at a time has a disk.
    let opened = try Desktops.openDisks(now())
    #expect(opened.count == 2 && opened.allSatisfy { $0 >= 64 })
    #expect { try Desktops.openDisks(now()) } throws: { "\($0)".contains("Another machine") }
    opened.forEach { close($0) }

    // Moved, each is found, and the old file is gone.
    try Desktops.moveDisk(name, Desktops.systemDisk, to: away)
    try Desktops.moveDisk(name, near.id, to: away)
    let moved = try now(), system = Desktops.disk(moved, Desktops.systemDisk)
    #expect(system.isElsewhere && system.file.lastPathComponent == "\(name).img" && Desktops.diskUse(moved)?.size == 1 << 20)
    #expect(try Data(contentsOf: own) == Data(repeating: 7, count: 1 << 20) && Desktops.disks(moved).allSatisfy(\.isElsewhere))
    try Desktops.moveDisk(name, near.id, to: nil)
    func left() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: away.path)) }
    #expect(try !Desktops.disk(now(), near.id).isElsewhere)
    #expect(try left() == ["\(name)-\(far.id).img", "\(name).img", "other.img"])

    // Without one it doesn't start, and says which.
    let hidden = away.appendingPathComponent("hidden")
    try fm.moveItem(at: far.file, to: hidden)
    #expect(try Desktops.diskProblem(now())?.contains(far.file.path) == true)
    await #expect(throws: VM.Failure.self) { try await Desktops.launch(now(), installing: nil) }
    try fm.moveItem(at: hidden, to: far.file)
    #expect(try Desktops.diskProblem(now()) == nil)

    // While it runs or is exported, they stay as they are.
    let lock = open(Desktops.file(one, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(flock(lock, LOCK_EX) == 0)
    #expect { try Desktops.removeDisk(name, far.id) } throws: { "\($0)".contains("Shut") }
    #expect { try Desktops.moveDisk(name, far.id, to: nil) } throws: { "\($0)".contains("Shut") }
    close(lock)

    #expect(try Desktops.removeDisk(name, far.id) == far.file && fm.fileExists(atPath: far.file.path) && now().disks == [near.id])
    #expect(try Desktops.useDisk(name, far.file).size == 3 << 30)
    // Its own disk goes with it, and what somebody put elsewhere stays.
    try await Desktops.delete(now())
    #expect(!fm.fileExists(atPath: Desktops.dir(name).path))
    #expect(try left() == ["\(name)-\(far.id).img", "other.img"])
}

@Test func theMacComesBackAloneOnlyWithoutFileVault() {
    let on = " standby 0\n autorestart          1\n sleep 0", off = " autorestart 0\n"
    #expect(Unattended(power: on, vault: "FileVault is Off.", user: "ada") == Unattended(power: on, vault: "", user: "ada"))
    let ready = Unattended(power: on, vault: "FileVault is Off.", user: "ada"), locked = Unattended(power: off, vault: "FileVault is On.", user: "ada")
    #expect(ready.startsUp == true && ready.logsIn && !ready.fileVault)
    #expect(locked.startsUp == false && !locked.logsIn && locked.fileVault)
    #expect(Unattended(power: " sleep 1", vault: "", user: nil).startsUp == nil)  // a MacBook
}

@Test func anISOsMachineIsNamedAfterIt() {
    #expect(["fnos_Mainland-PE_arm_1.2.iso", "TrueNAS-25.iso", "debian-13.1.0-arm64.iso", "2026-nas.iso", "飞牛.iso", ".iso"].map(Desktops.name) == ["fnos", "truenas", "debian", "iso-desktop", "iso-desktop", "iso-desktop"])
}

@Test func aDriveIsHandedOverAndReachesTheMachine() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let drive = dir.appendingPathComponent("drive"), log = dir.appendingPathComponent("log"), authopen = dir.appendingPathComponent("authopen")
    try "what's on it".write(to: drive, atomically: true, encoding: .utf8)
    // In place of macOS's, which asks for a password: the same answer over the same socket.
    try """
        #!/usr/bin/python3 -I
        import array, os, socket, sys
        assert sys.argv[1:4] == ["-stdoutpipe", "-o", "2"]
        fd = os.open(sys.argv[4], os.O_RDWR)
        socket.socket(fileno=1).sendmsg([b"x"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])
        """.write(to: authopen, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: authopen.path)
    let fd = try Drives.openAsAdmin(drive.path, name: "WD Red", authopen: authopen.path)
    defer { close(fd) }
    #expect(fd >= 64)
    // Only what it's given goes to the machine's process.
    let other = fcntl(fd, F_DUPFD, 200)  // not 3, which the drive is there
    defer { close(other) }
    let pid = try VM.spawnDetached("/bin/sh", ["-c", "cat <&3; [ -e /dev/fd/\(other) ] && echo leaked"], log: log.path, inherit: [fd], env: [])
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    #expect(try String(contentsOf: log, encoding: .utf8) == "what's on it")
    #expect(throws: Drives.Asked.self) { try Drives.openAsAdmin(drive.path, name: "WD Red", authopen: "/usr/bin/false") }  // Cancel
    try "#!/bin/sh\necho \"couldn't open $4\" >&2\nexit 1\n".write(to: authopen, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: authopen.path)
    #expect { try Drives.openAsAdmin(drive.path, name: "WD Red", authopen: authopen.path) } throws: { "\($0)".contains("couldn't open \(drive.path)") }
}

@Test func theDriveHelperOpensOnlyWhatAnAdministratorListed() throws {
    let dir = URL(fileURLWithPath: "/tmp/h\(UInt32.random(in: 0...UInt32.max))"), list = dir.appendingPathComponent("list.json").path, socketPath = dir.appendingPathComponent("s").path
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func file(_ name: String) throws -> String { let f = dir.appendingPathComponent(name); try name.write(to: f, atomically: true, encoding: .utf8); return f.path }
    let mine = Drive(name: "WD Red", serial: "A1", bytes: 4), other = Drive(name: "Family Photos", serial: "B2", bytes: 4), gone = Drive(name: "Old", serial: "C3", bytes: 4), me = "\(getuid())"
    let there = [(drive: mine, device: try file("red"), sector: 512), (drive: other, device: try file("photos"), sector: 512)]
    func allow(_ all: [String: [Drive]]) throws { try JSONEncoder().encode(all).write(to: URL(fileURLWithPath: list)); chmod(list, 0o644) }

    // As launchd does: a connection, and the helper for it.
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(listener) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
    try #require(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0 && listen(listener, 4) == 0)
    nonisolated(unsafe) var removed = false
    func served(owner: uid_t = getuid(), connected: [(drive: Drive, device: String, sector: Int)]? = nil, _ asking: () -> (fd: Int32?, said: String)?) -> (fd: Int32?, said: String)? {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let all = connected ?? there
        Thread.detachNewThread {
            let c = accept(listener, nil, nil)
            DriveHelper.serve(c, list: list, owner: owner, connected: { all }, uninstall: { removed = true })
            close(c)
            done.signal()
        }
        defer { done.wait() }
        return asking()
    }
    func ask(_ what: DriveHelper.Request.What, _ drive: Drive) -> (fd: Int32?, said: String)? { served { DriveHelper.ask(.init(what: what, drive: drive), at: socketPath) } }
    func refuses(_ drive: Drive, _ why: String, _ what: DriveHelper.Request.What = .open, owner: uid_t = getuid(), connected: [(drive: Drive, device: String, sector: Int)]? = nil) -> Bool {
        let a = served(owner: owner, connected: connected) { DriveHelper.ask(.init(what: what, drive: drive), at: socketPath) }
        return a?.fd == nil && a?.said.contains(why) == true
    }
    let nobody = "No administrator has allowed"

    #expect(refuses(mine, nobody))  // no list
    try allow(["0": [mine, other], "\(getuid() + 1)": [mine]])
    #expect(refuses(mine, nobody))  // another user's
    try allow([me: [mine, gone]])
    #expect(refuses(other, nobody) && refuses(other, nobody, .check) && refuses(other, nobody, .forget))
    #expect(refuses(Drive(name: "WD Red", serial: "A1", bytes: 5), nobody) && refuses(Drive(name: "WD Red", serial: "../B2", bytes: 4), nobody))
    #expect(refuses(mine, nobody, owner: getuid() + 1))  // a list that someone else wrote
    chmod(list, 0o666)
    #expect(refuses(mine, nobody))  // or that others can change
    chmod(list, 0o644)
    let aside = dir.appendingPathComponent("aside").path
    rename(list, aside)
    symlink(aside, list)
    #expect(refuses(mine, nobody))  // or a link to one
    unlink(list)
    rename(aside, list)
    #expect(refuses(gone, "isn't connected") && refuses(mine, "can't tell which", connected: there + there) && refuses(mine, "sectors of 4096", connected: [(mine, there[0].device, 4096)]))
    // What isn't a request, or is too much of one, or names a device.
    for junk in ["", "{", #"{"what":"open","drive":"/dev/rdisk0"}"#, #"{"what":"erase","drive":{"name":"WD Red","serial":"A1","bytes":4}}"#, String(repeating: "x", count: 9000)] {
        let answer = served {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            guard VM.connectUnix(fd, socketPath) else { return nil }
            _ = Array(junk.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            shutdown(fd, SHUT_WR)
            return Drives.receive(fd)
        }
        #expect(answer?.fd == nil && answer?.said != "+")
    }

    let red = try #require(ask(.open, mine)?.fd)
    var text = [UInt8](repeating: 0, count: 3)
    #expect(red >= 64 && read(red, &text, 3) == 3 && String(decoding: text, as: UTF8.self) == "red" && fcntl(red, F_GETFL) & O_ACCMODE == O_RDWR)
    #expect(refuses(mine, "Another machine is using"))  // while the first has it
    close(red)
    let again = try #require(ask(.open, mine)?.fd)
    close(again)
    let checked = ask(.check, mine)
    #expect(checked?.said == "+" && checked?.fd == nil)

    #expect(ask(.forget, gone)?.said == "+" && !removed && DriveHelper.drives(in: list, owner: getuid()) == [me: [mine]])
    #expect(ask(.forget, mine)?.said == "+" && removed)  // with the last, itself

    // Several at once: none is lost, and none comes back.
    let many = (0..<20).map { Drive(name: "D", serial: "\($0)", bytes: 1) }
    DispatchQueue.concurrentPerform(iterations: 20) { k in _ = try? DriveHelper.change(list, owner: getuid()) { $0[me, default: []].append(many[k]) } }
    #expect(Set(DriveHelper.drives(in: list, owner: getuid())[me] ?? []) == Set(many))
    DispatchQueue.concurrentPerform(iterations: 19) { k in _ = try? DriveHelper.change(list, owner: getuid()) { $0[me]?.removeAll { $0 == many[k] } } }
    #expect(DriveHelper.drives(in: list, owner: getuid()) == [me: [many[19]]])

    // What a drive calls itself doesn't get to be part of what root runs.
    let command = DriveHelper.installCommand(from: "/Applications/It's Harbor.app/x", adding: try JSONEncoder().encode([Drive(name: "'; touch /tmp/owned; echo \"$(id)\" `id`", serial: "1", bytes: 1)]))
    #expect(!command.contains("owned") && !command.contains("id)") && command.contains("'/Applications/It'\\''s Harbor.app/x'"))
    #expect((try PropertyListSerialization.propertyList(from: Data(DriveHelper.jobPlist().utf8), format: nil) as? [String: Any])?["Label"] as? String == "dev.harbor.drives")
}

@Test func aDiskIsCopiedWithItsHoles() throws {
    let files = ["from", "to"].map { FileManager.default.temporaryDirectory.appendingPathComponent("zz-\($0)-\(UUID())") }
    defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
    let fds = files.map { open($0.path, O_RDWR | O_CREAT | O_EXCL, 0o600) }, size: Int64 = 64 << 20
    defer { fds.forEach { close($0) } }
    try #require(ftruncate(fds[0], size) == 0)
    // At odd places, longer than what's copied at once, and none at the end.
    for (at, count) in [(5, 3), (1 << 20, 9 << 20), ((30 << 20) + 777, 70_000)] {
        #expect(pwrite(fds[0], [UInt8](repeating: UInt8(count % 251), count: count), count, off_t(at)) == count)
    }
    #expect(Desktops.copyData(fds[0], fds[1], size: size))
    let (from, to) = (try Data(contentsOf: files[0]), try Data(contentsOf: files[1]))
    #expect(from == to && to.count == size)
    var s = stat()
    #expect(fstat(fds[1], &s) == 0 && s.st_blocks * 512 < 12 << 20)
}

@Test func aCopyHasTheWholeDiskAndTakesNoMore() async throws {
    let fm = FileManager.default, to = fm.temporaryDirectory.appendingPathComponent("harbor-\(UUID().uuidString)"), copy = to.appendingPathExtension("harbor")
    let d = Desktop(name: "zz-export-\(UInt32.random(in: 0...UInt32.max))", system: "iso", user: "", cpus: 1, memoryMiB: 1024, net: 250, sharesFiles: false)
    try fm.createDirectory(at: Desktops.dir(d.name).appendingPathComponent("setup"), withIntermediateDirectories: true)
    try fm.createDirectory(at: to, withIntermediateDirectories: true)
    defer { for f in [Desktops.dir(d.name), to, copy] { try? fm.removeItem(at: f) } }
    try Desktops.save(d)
    try Data().write(to: Desktops.file(d, "setup/installed"))
    // 64 KB in every 8 MB. macOS would fill what's between them here too (Desktops.unpack).
    let disk = open(Desktops.file(d, "disk.img").path, O_RDWR | O_CREAT, 0o600), piece = (0..<65536).map { _ in UInt8.random(in: 1...255) }
    defer { close(disk) }
    #expect(pwrite(disk, [0], 1, 1 << 43) == 1 && fcntl(disk, F_NOCACHE, 1) == 0)
    for k in 0..<20 { #expect(pwrite(disk, piece, piece.count, off_t(k << 23)) == piece.count) }
    ftruncate(disk, 1 << 30)

    // One in its folder, and one that was put elsewhere.
    let away = to.appendingPathExtension("away")
    try fm.createDirectory(at: away, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: away) }
    let more = [try Desktops.addDisk(d.name, gib: 1), try Desktops.addDisk(d.name, gib: 1, in: away)]
    for (k, m) in more.enumerated() {
        let f = try FileHandle(forWritingTo: m.file)
        try f.seek(toOffset: 900 << 20)
        try f.write(contentsOf: Data(repeating: UInt8(k + 1), count: 65536))
        try f.close()
    }

    try await Desktops.export(#require(Desktops.list().first { $0.name == d.name }), to: copy)
    #expect(try fm.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int == 0o600)
    #expect(try await Desktops.unpack(copy, in: to).disks == more.map(\.id))
    for m in more {
        let made = to.appendingPathComponent("disks/\(m.id).img")
        var s = stat()
        #expect(lstat(made.path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && s.st_size == 1 << 30 && s.st_blocks < 16 << 11 && fm.contentsEqual(atPath: made.path, andPath: m.file.path))
    }
    let made = to.appendingPathComponent("disk.img")
    #expect(fm.contentsEqual(atPath: made.path, andPath: Desktops.file(d, "disk.img").path))
    var s = stat()
    #expect(stat(made.path, &s) == 0 && s.st_size == 1 << 30 && s.st_blocks < 16 << 11)
}

@Test func aCopyFromAStrangerIsOnlyADesktop() async throws {
    let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent("harbor-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: dir) }
    /// Packs `d` as a copy, once `change` has done something to its folder.
    func unpack(_ d: Desktop, _ change: (URL) throws -> Void = { _ in }) async throws -> Desktop {
        try? fm.removeItem(at: dir)
        let from = dir.appendingPathComponent("from"), to = dir.appendingPathComponent("to"), copy = dir.appendingPathComponent("nas.harbor")
        for f in [from.appendingPathComponent("setup"), to] { try fm.createDirectory(at: f, withIntermediateDirectories: true) }
        try JSONEncoder().encode(d).write(to: from.appendingPathComponent("desktop.json"))
        for f in ["disk.img", "setup/installed"] { try Data("x".utf8).write(to: from.appendingPathComponent(f)) }
        try change(from)
        #expect(Daemon.shell("/usr/bin/tar", ["-c", "--gzip", "-f", copy.path, "-C", from.path] + (try fm.contentsOfDirectory(atPath: from.path))).isEmpty)
        return try await Desktops.unpack(copy, in: to)
    }
    func nas(_ system: String = "iso", user: String = "") -> Desktop { Desktop(name: "nas", system: system, user: user, cpus: 2, memoryMiB: 4096, net: 3, sharesFiles: false) }
    #expect(try await unpack(nas()).name == "nas")
    #expect(try await unpack(nas("ubuntu", user: "ada")).user == "ada")
    // The machine would write to that file of the Mac's.
    await #expect(throws: VM.Failure.self) { try await unpack(nas()) { try fm.removeItem(at: $0.appendingPathComponent("disk.img")); try fm.createSymbolicLink(at: $0.appendingPathComponent("disk.img"), withDestinationURL: URL(filePath: "/etc/hosts")) } }
    // The machine would have that folder of the Mac's.
    let folder = fm.temporaryDirectory.appendingPathComponent("harbor-\(UUID().uuidString)")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    try Data().write(to: folder.appendingPathComponent("installed"))
    await #expect(throws: VM.Failure.self) { try await unpack(nas()) { try fm.removeItem(at: $0.appendingPathComponent("setup")); try fm.createSymbolicLink(at: $0.appendingPathComponent("setup"), withDestinationURL: folder) } }
    // Harbor runs this one on the Mac.
    await #expect(throws: VM.Failure.self) { try await unpack(nas()) { try Data("x".utf8).write(to: $0.appendingPathComponent("ssh")) } }
    await #expect(throws: VM.Failure.self) { try await unpack(nas()) { try fm.removeItem(at: $0.appendingPathComponent("disk.img")) } }
    await #expect(throws: VM.Failure.self) { try await unpack(nas("beos", user: "ada")) }
    // Disks only where Harbor has them, and all that it says it has.
    func with(_ disks: [String]) -> Desktop { var d = nas(); d.disks = disks; return d }
    func put(_ id: String) -> (URL) throws -> Void {
        { from in
            try fm.createDirectory(at: from.appendingPathComponent("disks"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: from.appendingPathComponent("disks/\(id).img"))
        }
    }
    #expect(try await unpack(with(["0123abcd"]), put("0123abcd")).disks == ["0123abcd"])
    for (id, there) in [("../disk", "0123abcd"), ("0123abcd", "4567abcd")] { await #expect(throws: VM.Failure.self) { try await unpack(with([id]), put(there)) } }
    await #expect(throws: VM.Failure.self) { try await unpack(with(["0123abcd", "0123abcd"]), put("0123abcd")) }
    await #expect(throws: VM.Failure.self) { try await unpack(with(["0123abcd"])) { try fm.createSymbolicLink(at: $0.appendingPathComponent("disks"), withDestinationURL: folder) } }
    await #expect(throws: VM.Failure.self) { try await unpack(nas("ubuntu", user: "a; reboot")) }
}

@Test func tabsKeepTheirOrderAndKnowWhoNeedsTheVM() {
    var f = Features()
    #expect(f.shown == [.machines, .docker])
    f.move(.docker, by: -1)
    #expect(f.shown == [.docker, .machines])
    f.move(.docker, by: -1)  // already first
    #expect(f.order == [.docker, .machines, .kubernetes])
    f.put(.kubernetes, at: .docker)
    #expect(f.order == [.kubernetes, .docker, .machines])
    f.put(.kubernetes, at: .machines)
    #expect(f.order == [.docker, .machines, .kubernetes])
    // One that's off is skipped over, not swapped with.
    f = Features(order: ["docker", "kubernetes", "machines"], on: ["docker", "machines"])
    f.move(.machines, by: -1)
    #expect(f.shown == [.machines, .docker])
    // Another version's names, repeats, and ones that are missing.
    f = Features(order: ["podman", "docker", "docker"], on: ["podman"])
    #expect(f.order == [.docker, .machines, .kubernetes] && f.shown.isEmpty)
    #expect(!f.needsVM(linuxMachines: false) && f.needsVM(linuxMachines: true))
    #expect(!Features(on: ["machines"]).needsVM(linuxMachines: false) && Features(on: ["kubernetes"]).needsVM(linuxMachines: false))
}
