import Foundation

/// `https://` for every container and Kubernetes service name that serves web pages: nginx in the VM ends TLS with a certificate from
/// Harbor's own certificate authority, and passes the request to the container's web port. Port 443 of each name
/// leads to nginx (`Aliases.script`), unless the container serves 443 itself.
///
/// The authority's key stays on the VM's disk. Its certificate is limited to `harbor.local` names (a name
/// constraint), so trusting it on the Mac vouches for nothing else, even if the key leaked.
public enum HTTPS {
    /// nginx's port in the VM; an unusual one, so `-p 443:443` still publishes.
    static let port = 48443
    static let keys = "/data/harbor/tls"
    static let run = "/run/harbor-https"

    /// The authority's certificate on the Mac, for the trust button in Settings.
    public static var authorityFile: URL { Harbor.root.appendingPathComponent("tls/harbor-ca.crt") }

    /// Name → the container address and web port behind it, for every running container and service with one. A custom
    /// domain with its own port (`admin@8081`) leads to that port.
    static func routes(_ containers: [ContainerView], closed: Set<String>, webPorts: [String: Int], services: [ServiceRow] = []) -> [String: String] {
        var out: [String: String] = [:]
        for s in services where served(s, webPorts: webPorts) {
            if let name = s.domain?.lowercased(), let ip = s.clusterIP, let port = webPorts[s.webKey] { out[name] = "\(ip):\(port)" }
        }
        for c in containers where c.isRunning && !c.isKubernetes {
            guard let target = Aliases.open(c, closed: closed).first else { continue }
            if let port = webPorts[c.id] {
                for name in c.names { out[name] = "\(target):\(port)" }
                for d in c.customDomains where d.port == nil { out[d.name] = "\(target):\(port)" }
            }
            for d in c.customDomains { if let port = d.port { out[d.name] = "\(target):\(port)" } }
        }
        return out
    }

    /// Containers whose port 443 goes to nginx: those with a route that don't listen on 443 themselves.
    static func served(_ c: ContainerView, webPorts: [String: Int]) -> Bool {
        (webPorts[c.id] != nil || c.customDomains.contains { $0.port != nil }) && !c.ports.contains { $0.privatePort == 443 }
    }

    static func served(_ s: ServiceRow, webPorts: [String: Int]) -> Bool {
        webPorts[s.webKey] != nil && !s.ports.contains { $0.port == 443 }
    }

    static func config(_ routes: [String: String]) -> String {
        let map = routes.sorted { $0.key < $1.key }.map { "        .\($0.key) \($0.value);" }.joined(separator: "\n")
        return """
            user nginx;
            worker_processes 1;
            worker_rlimit_nofile 16384;
            pid \(run)/nginx.pid;
            error_log \(run)/error.log warn;
            events { worker_connections 4096; }
            http {
                access_log off;
                default_type text/plain;
                client_body_temp_path \(run)/body;
                proxy_temp_path \(run)/proxy;
                fastcgi_temp_path \(run)/fastcgi;
                uwsgi_temp_path \(run)/uwsgi;
                scgi_temp_path \(run)/scgi;
                map_hash_bucket_size 512;  # room for the longest names, or nginx doesn't start
                # Each name and its subdomains, as Harbor's DNS answers them.
                map $host $harbor_upstream {
                    hostnames;
                    default "";
            \(map)
                }
                map $http_upgrade $connection_upgrade { default upgrade; "" close; }
                server {
                    listen \(port) ssl;
                    http2 on;
                    ssl_certificate \(run)/cert.pem;
                    ssl_certificate_key \(keys)/leaf.key;
                    location / {
                        if ($harbor_upstream = "") { return 502 "Harbor found no web server for $host.\\n"; }
                        proxy_pass http://$harbor_upstream;
                        proxy_http_version 1.1;
                        proxy_set_header Host $host;
                        proxy_set_header Upgrade $http_upgrade;
                        proxy_set_header Connection $connection_upgrade;
                        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
                        proxy_set_header X-Forwarded-Proto https;
                        proxy_set_header X-Forwarded-Host $host;
                        proxy_buffering off;
                        proxy_request_buffering off;
                        client_max_body_size 0;
                        proxy_read_timeout 1h;
                    }
                }
            }
            """
    }

    /// Makes the authority (once) and its key pair for names, signs a certificate for every name and its
    /// subdomains, writes nginx's configuration and (re)starts it. Prints the authority's certificate last.
    static func script(_ routes: [String: String]) -> String {
        let names = routes.keys.sorted()
        let san = (["DNS:\(Harbor.domain)"] + names.flatMap { ["DNS:\($0)", "DNS:*.\($0)"] }).joined(separator: ",")
        return """
            set -e
            mkdir -p \(keys) \(run)
            cd \(keys)
            if [ ! -s ca.key ]; then
                umask 077
                openssl ecparam -name prime256v1 -genkey -noout -out ca.key
                openssl req -x509 -new -key ca.key -sha256 -days 3650 -subj "/CN=Harbor Local Certificate Authority/O=Harbor" \\
                    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" \\
                    -addext "nameConstraints=critical,permitted;DNS:\(Harbor.domain)" -out ca.crt
                umask 022
            fi
            [ -s leaf.key ] || (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out leaf.key)
            cat > \(run)/ext <<'EXT'
            basicConstraints=critical,CA:FALSE
            keyUsage=critical,digitalSignature
            extendedKeyUsage=serverAuth
            subjectAltName=\(san)
            EXT
            openssl req -new -key leaf.key -subj "/CN=\(Harbor.domain)" -out \(run)/leaf.csr
            openssl x509 -req -in \(run)/leaf.csr -CA ca.crt -CAkey ca.key -set_serial 0x$(openssl rand -hex 16) \\
                -days 397 -sha256 -extfile \(run)/ext -out \(run)/cert.pem 2>/dev/null
            cat > \(run)/nginx.conf <<'CONF'
            \(config(routes))
            CONF
            nginx -t -q -e \(run)/error.log -c \(run)/nginx.conf
            # A restart, not a reload: a reloaded nginx went on serving its first certificate. QUIT lets requests
            # in flight finish; new connections wait only while it starts again.
            if [ -s \(run)/nginx.pid ] && old=$(cat \(run)/nginx.pid) && kill -QUIT "$old" 2>/dev/null; then
                i=0; while kill -0 "$old" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
            fi
            nginx -e \(run)/error.log -c \(run)/nginx.conf
            echo ===authority===
            cat ca.crt
            """
    }

    /// Bundles where distributions keep the trusted authorities (Debian, Ubuntu and Alpine; Fedora and RHEL; SUSE).
    static let bundles = ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt",
                          "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/ca-bundle.pem"]

    /// Appends Harbor's authority to each container's CA bundle, once, so https:// names work between containers
    /// too. Through `docker cp`, which keeps paths inside the container's root; a bundle that's a link is skipped
    /// (the file it leads to is in the list). Containers with a read-only root are left as they are.
    static func trustScript(_ ids: [String]) -> String {
        """
        cd \(keys) && [ -s ca.crt ] || exit 0
        mark=$(sed -n 2p ca.crt)
        for id in \(ids.joined(separator: " ")); do (  # containers in parallel: each docker cp takes about a second
            for p in \(bundles.joined(separator: " ")); do
                d=$(mktemp -d)
                if docker cp "$id:$p" - 2>/dev/null | tar xf - -C "$d" 2>/dev/null; then
                    f="$d/${p##*/}"
                    if [ -f "$f" ] && [ ! -L "$f" ] && ! grep -qF "$mark" "$f"; then
                        printf '\n# Harbor Local Certificate Authority: harbor.local names only\n' >> "$f"
                        cat ca.crt >> "$f"
                        tar cf - -C "$d" "${p##*/}" | docker cp - "$id:${p%/*}" 2>/dev/null && echo "trusted: $id $p"
                    fi
                fi
                rm -rf "$d"
            done
        ) & done
        wait
        """
    }
}

/// Keeps nginx's names and certificate current: on changes, and after the VM restarted (and lost them).
final class HTTPSSync: @unchecked Sendable {
    private var applied: (pid: Int32, routes: [String: String])?
    private var trusted: Set<String> = []

    /// Adds the authority to containers started since the last pass (not Kubernetes' or Harbor's own).
    func trust(_ containers: [ContainerView]) async {
        let ids = containers.filter { $0.isRunning && !$0.isKubernetes && $0.labels["dev.harbor.debug"] == nil }.map(\.id)
        trusted.formIntersection(ids)
        let new = ids.filter { !trusted.contains($0) }
        guard applied != nil, !new.isEmpty else { return }
        do {
            let out = try await VM.run(HTTPS.trustScript(new), timeout: 120)
            trusted.formUnion(new)
            for line in out.split(separator: "\n") where line.hasPrefix("trusted:") { trace("https: \(line)") }
        } catch {
            trace("https: trust: \(error)")
        }
    }

    func apply(_ routes: [String: String]) async {
        let pid = VM.runningPID() ?? 0
        if let a = applied, a.pid == pid, a.routes == routes { return }
        do {
            let out = try await VM.run(HTTPS.script(routes), timeout: 60)
            guard let r = out.range(of: "===authority===\n") else { throw Docker.Failure(description: out) }
            let pem = String(out[r.upperBound...])
            let file = HTTPS.authorityFile
            if (try? String(contentsOf: file, encoding: .utf8)) != pem {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try pem.write(to: file, atomically: true, encoding: .utf8)
            }
            applied = (pid, routes)
            trace("https: \(routes.count) name(s)")
        } catch {
            trace("https: \(error)")
        }
    }
}
