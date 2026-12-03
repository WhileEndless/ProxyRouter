import Foundation
import AppKit
import Darwin
import ProxyRouterShared

// MARK: - Socket snapshot (libproc, on-demand only — never runs in background)

enum NetProto: String, Hashable, CaseIterable {
    case tcp = "TCP"
    case udp = "UDP"
}

/// One open, connected socket of a process
struct SocketSample: Hashable {
    var pid: pid_t
    var proto: NetProto
    var remoteIP: String
    var remotePort: Int
    var isIPv4: Bool
    var isLoopback = false
    /// Interface the connection leaves through, from its local address (nil when unknown)
    var interface: String?
    var localIP: String?
    var localPort = 0
}

enum SocketScanner {
    /// Connected TCP/UDP sockets of every process this user can inspect (no root needed;
    /// processes of other users, e.g. system daemons, are skipped).
    static func scan() -> [SocketSample] {
        var out: [SocketSample] = []
        let ifaces = interfaceByAddress()
        for pid in allPIDs() where pid > 0 {
            for fd in socketFDs(pid) {
                if var s = sample(pid: pid, fd: fd) {
                    s.interface = s.localIP.flatMap { ifaces[$0] }
                    out.append(s)
                }
            }
        }
        return out
    }

    /// Local IPv4 address -> interface name
    private static func interfaceByAddress() -> [String: String] {
        var out: [String: String] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return out }
        defer { freeifaddrs(list) }
        var p = list
        while let ifa = p {
            if let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    if let ip = ntop(AF_INET, &a, INET_ADDRSTRLEN) { out[ip] = String(cString: ifa.pointee.ifa_name) }
                }
            }
            p = ifa.pointee.ifa_next
        }
        return out
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    private static func allPIDs() -> [pid_t] {
        let n = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) / MemoryLayout<pid_t>.size + 64)
        let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return [] }
        return Array(pids.prefix(Int(got) / MemoryLayout<pid_t>.size))
    }

    private static func socketFDs(_ pid: pid_t) -> [Int32] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return [] }
        return fds.prefix(Int(got) / stride)
            .filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }
            .map(\.proc_fd)
    }

    private static func sample(pid: pid_t, fd: Int32) -> SocketSample? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { return nil }
        let si = info.psi
        guard si.soi_family == AF_INET || si.soi_family == AF_INET6 else { return nil }

        let proto: NetProto
        let ini: in_sockinfo
        switch Int(si.soi_kind) {
        case Int(SOCKINFO_TCP) where si.soi_protocol == IPPROTO_TCP:
            proto = .tcp
            ini = si.soi_proto.pri_tcp.tcpsi_ini
        case Int(SOCKINFO_IN) where si.soi_protocol == IPPROTO_UDP:
            proto = .udp
            ini = si.soi_proto.pri_in
        default:
            return nil
        }

        let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)))
        let lport = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
        guard port != 0 else { return nil }   // listening / unconnected

        var ip: String?
        var local: String?
        var v4 = false
        if ini.insi_vflag & UInt8(INI_IPV4) != 0 {
            var a = ini.insi_faddr.ina_46.i46a_addr4
            ip = ntop(AF_INET, &a, INET_ADDRSTRLEN)
            var l = ini.insi_laddr.ina_46.i46a_addr4
            local = ntop(AF_INET, &l, INET_ADDRSTRLEN)
            v4 = true
        } else if ini.insi_vflag & UInt8(INI_IPV6) != 0 {
            var a = ini.insi_faddr.ina_6
            ip = ntop(AF_INET6, &a, INET6_ADDRSTRLEN)
            if let s = ip, s.hasPrefix("::ffff:"), IPv4.parse(String(s.dropFirst(7))) != nil {
                ip = String(s.dropFirst(7))
                var l = ini.insi_laddr.ina_6
                local = ntop(AF_INET6, &l, INET6_ADDRSTRLEN).map { $0.hasPrefix("::ffff:") ? String($0.dropFirst(7)) : $0 }
                v4 = true
            }
        }
        guard let ip else { return nil }
        if isLoopback(ip) {
            var s = SocketSample(pid: pid, proto: proto, remoteIP: ip, remotePort: port, isIPv4: v4, isLoopback: true)
            s.localPort = lport
            return s
        }
        guard !isUnroutable(ip) else { return nil }
        var s = SocketSample(pid: pid, proto: proto, remoteIP: ip, remotePort: port, isIPv4: v4)
        s.localIP = local
        s.localPort = lport
        return s
    }

    private static func ntop(_ family: Int32, _ addr: UnsafeRawPointer, _ len: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(len))
        guard inet_ntop(family, addr, &buf, socklen_t(len)) != nil else { return nil }
        return String(cString: buf)
    }

    private static func isLoopback(_ ip: String) -> Bool {
        if let v = IPv4.parse(ip) { return v >> 24 == 127 }
        return ip == "::1"
    }

    private static func isUnroutable(_ ip: String) -> Bool {
        if let v = IPv4.parse(ip) { return v == 0 || v >> 28 == 0xE }
        return ip == "::" || ip.hasPrefix("fe80:") || ip.hasPrefix("ff")
    }
}

// MARK: - Apps

struct AppIdentity: Hashable {
    var name: String
    var path: String
    var bundleID: String?

    var key: String { (bundleID ?? path).lowercased() }

    static func resolve(pid: pid_t) -> AppIdentity? {
        guard let exe = SocketScanner.executablePath(pid) else { return nil }
        if let r = exe.range(of: ".app/") {
            return bundle(at: String(exe[..<r.lowerBound]) + ".app")
        }
        if let r = exe.range(of: ".xpc/") {
            if let owner = responsiblePID(pid), owner != pid,
               let path = SocketScanner.executablePath(owner), let a = path.range(of: ".app/") {
                return bundle(at: String(path[..<a.lowerBound]) + ".app")
            }
            return bundle(at: String(exe[..<r.lowerBound]) + ".xpc")
        }
        return AppIdentity(name: URL(fileURLWithPath: exe).lastPathComponent, path: exe, bundleID: nil)
    }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsibleFn: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    private static func responsiblePID(_ pid: pid_t) -> pid_t? {
        guard let fn = responsibleFn else { return nil }
        let r = fn(pid)
        return r > 0 ? r : nil
    }

    static func bundle(at path: String) -> AppIdentity {
        let bundle = Bundle(path: path)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return AppIdentity(name: name, path: path, bundleID: bundle?.bundleIdentifier)
    }
}

// MARK: - Cached App Icons (avoids calling NSWorkspace.icon inside SwiftUI body on every render)

@MainActor
enum IconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(forPath path: String) -> NSImage {
        if let img = cache[path] { return img }
        let img = NSWorkspace.shared.icon(forFile: path)
        if cache.count > 200 { cache.removeAll() }
        cache[path] = img
        return img
    }
}

// MARK: - On-Demand Connection Monitor (0% CPU when Connections screen is not open)

struct Destination: Identifiable, Hashable {
    var proto: NetProto
    var ip: String
    var port: Int
    var isIPv4: Bool
    var firstSeen: Date
    var lastSeen: Date
    var active: Bool
    var interface: String?

    var id: String { "\(proto.rawValue) \(ip) \(port)" }
}

struct AppConnections: Identifiable {
    var app: AppIdentity
    var destinations: [String: Destination] = [:]
    var loopbackPorts: Set<Int> = []
    var id: String { app.key }
    var activeCount: Int { destinations.values.filter(\.active).count }
    var lastSeen: Date { destinations.values.map(\.lastSeen).max() ?? .distantPast }
}

@MainActor
final class ConnectionMonitor: ObservableObject {
    @Published private(set) var apps: [String: AppConnections] = [:]
    @Published private(set) var running = false
    @Published private(set) var pausedByUser = false
    @Published private(set) var lastScan: Date?
    @Published private(set) var names: [String: String] = [:]

    private var task: Task<Void, Never>?
    private var identities: [pid_t: AppIdentity] = [:]
    private var lookedUp: Set<String> = []
    private let dnsQueue = DispatchQueue(label: "proxyrouter.rdns", qos: .utility)

    /// Called when the Connections screen appears
    func startIfNotPaused() {
        guard !pausedByUser else { return }
        start()
    }

    func resume() {
        pausedByUser = false
        start()
    }

    func pause() {
        pausedByUser = true
        stop()
    }

    func start() {
        guard task == nil else { return }
        running = true
        task = Task { [weak self] in
            while !Task.isCancelled {
                let samples = await Task.detached(priority: .utility) { SocketScanner.scan() }.value
                guard !Task.isCancelled else { break }
                self?.ingest(samples)
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Always called when the Connections screen disappears so background CPU stays at 0%
    func stop() {
        task?.cancel()
        task = nil
        running = false
    }

    func refreshOnce() {
        Task { [weak self] in
            let samples = await Task.detached(priority: .utility) { SocketScanner.scan() }.value
            self?.ingest(samples)
        }
    }

    func clear() {
        apps = [:]
        identities = [:]
    }

    private func ingest(_ samples: [SocketSample]) {
        let now = Date()
        var seen: Set<String> = []
        var next = apps
        for key in next.keys {
            for d in next[key]!.destinations.keys { next[key]!.destinations[d]!.active = false }
            next[key]!.loopbackPorts = []
        }
        let livePIDs = Set(samples.map(\.pid))
        identities = identities.filter { livePIDs.contains($0.key) }

        let me = getpid()
        for s in samples where s.pid != me {
            let app: AppIdentity
            if let a = identities[s.pid] { app = a }
            else if let a = AppIdentity.resolve(pid: s.pid) { identities[s.pid] = a; app = a }
            else { continue }

            var entry = next[app.key] ?? AppConnections(app: app)
            if s.isLoopback {
                if s.proto == .tcp { entry.loopbackPorts.insert(s.remotePort) }
                next[app.key] = entry
                continue
            }
            let id = "\(s.proto.rawValue) \(s.remoteIP) \(s.remotePort)"
            if var d = entry.destinations[id] {
                d.lastSeen = now
                d.active = true
                if let i = s.interface { d.interface = i }
                entry.destinations[id] = d
            } else {
                entry.destinations[id] = Destination(proto: s.proto, ip: s.remoteIP, port: s.remotePort,
                                                     isIPv4: s.isIPv4, firstSeen: now, lastSeen: now, active: true,
                                                     interface: s.interface)
            }
            next[app.key] = entry
            seen.insert(s.remoteIP)
        }
        apps = next
        lastScan = now
        lookUpNames(seen.subtracting(lookedUp))
    }

    private func lookUpNames(_ ips: Set<String>) {
        guard !ips.isEmpty else { return }
        lookedUp.formUnion(ips)
        // Limit concurrent burst lookups so DNS never spikes
        for ip in ips.prefix(40) {
            dnsQueue.async { [weak self] in
                guard let name = Self.reverseLookup(ip) else { return }
                Task { @MainActor in
                    guard let self, self.running else { return }
                    self.names[ip] = name
                }
            }
        }
    }

    nonisolated private static func reverseLookup(_ ip: String) -> String? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, nil, &hints, &res) == 0, let ai = res else { return nil }
        defer { freeaddrinfo(res) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &host, socklen_t(host.count),
                          nil, 0, NI_NAMEREQD) == 0 else { return nil }
        return String(cString: host)
    }
}
