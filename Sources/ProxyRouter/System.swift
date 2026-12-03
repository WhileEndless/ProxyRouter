import Foundation
import SystemConfiguration
import Darwin
import ProxyRouterShared

// MARK: - DNS

enum DNS {
    struct Resolution {
        var ipv4: [String]
        var hasIPv6: Bool
    }

    static func resolve(_ host: String) -> Resolution {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0 else { return Resolution(ipv4: [], hasIPv6: false) }
        defer { freeaddrinfo(res) }

        var ipv4: [String] = []
        var hasIPv6 = false
        var p = res
        while let ai = p {
            if ai.pointee.ai_family == AF_INET, let sa = ai.pointee.ai_addr {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var addr = sin.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
                    let s = String(cString: buf)
                    if !ipv4.contains(s) { ipv4.append(s) }
                }
            } else if ai.pointee.ai_family == AF_INET6 {
                hasIPv6 = true
            }
            p = ai.pointee.ai_next
        }
        return Resolution(ipv4: ipv4, hasIPv6: hasIPv6)
    }

    static func resolveIPv4(_ host: String) -> [String] {
        resolve(host).ipv4
    }
}

// MARK: - Interfaces

struct NetInterface: Identifiable, Hashable {
    var name: String
    var addresses: [String]
    var ipv6Addresses: [String] = []
    var isUp: Bool
    var isRunning: Bool = true
    var isPointToPoint: Bool
    var serviceName: String?

    var id: String { name }

    /// True when the interface is up, running, and has at least one IPv4 address assigned
    var isUsable: Bool { isUp && isRunning && !addresses.isEmpty }

    var label: String {
        var s = name
        if let serviceName { s += " — \(serviceName)" }
        if !addresses.isEmpty { s += " (\(addresses.joined(separator: ", ")))" }
        else if !isUsable { s += " (not ready)" }
        return s
    }
}

enum Interfaces {
    /// Returns every non-loopback network interface (including down/disconnected ones)
    /// so RoutePlanner can distinguish missing vs down vs no-address interfaces accurately.
    static func all() -> [NetInterface] {
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0 else { return [] }
        defer { freeifaddrs(ptr) }

        var map: [String: NetInterface] = [:]
        var order: [String] = []
        var p = ptr
        while let ifa = p {
            let name = String(cString: ifa.pointee.ifa_name)
            let flags = Int32(ifa.pointee.ifa_flags)
            if map[name] == nil {
                map[name] = NetInterface(
                    name: name,
                    addresses: [],
                    ipv6Addresses: [],
                    isUp: flags & IFF_UP != 0,
                    isRunning: flags & IFF_RUNNING != 0,
                    isPointToPoint: flags & IFF_POINTOPOINT != 0
                )
                order.append(name)
            }
            if let sa = ifa.pointee.ifa_addr {
                if sa.pointee.sa_family == UInt8(AF_INET) {
                    sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                        var addr = sin.pointee.sin_addr
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
                        let s = String(cString: buf)
                        if !(map[name]?.addresses.contains(s) ?? false) {
                            map[name]?.addresses.append(s)
                        }
                    }
                } else if sa.pointee.sa_family == UInt8(AF_INET6) {
                    sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                        var addr = sin6.pointee.sin6_addr
                        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                        inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN))
                        let s = String(cString: buf)
                        if !s.hasPrefix("fe80:") && !(map[name]?.ipv6Addresses.contains(s) ?? false) {
                            map[name]?.ipv6Addresses.append(s)
                        }
                    }
                }
            }
            p = ifa.pointee.ifa_next
        }
        return order.compactMap { map[$0] }.filter { $0.name != "lo0" }
    }

    /// Active interfaces suitable for displaying in UI pickers (usable IPv4 interfaces first)
    static func list() -> [NetInterface] {
        all()
            .filter { $0.isUp && ($0.isRunning || !$0.addresses.isEmpty) }
            .sorted { ($0.isUsable ? 0 : 1, $0.name) < ($1.isUsable ? 0 : 1, $1.name) }
    }

    /// Default IPv4 gateway scoped to the given interface.
    /// Reads SCDynamicStore first (fast, zero subprocesses), falling back to `/sbin/route`.
    static func defaultGateway(for iface: String) -> String? {
        if let gw = dynamicStoreGateway(for: iface) { return gw }
        let r = Shell.run("/sbin/route", ["-n", "get", "-ifscope", iface, "default"])
        guard r.status == 0 else { return nil }
        for line in r.out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("gateway:") {
                let g = t.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
                return IPv4.parse(g) != nil ? g : nil
            }
        }
        return nil
    }

    private static func dynamicStoreGateway(for iface: String) -> String? {
        guard let store = SCDynamicStoreCreate(nil, "ProxyRouter" as CFString, nil, nil) else { return nil }
        if let v = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(iface)/IPv4" as CFString) as? [String: Any],
           let r = v["Router"] as? String, IPv4.parse(r) != nil {
            return r
        }
        guard let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String] else {
            return nil
        }
        for key in keys {
            guard let v = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  (v["InterfaceName"] as? String) == iface,
                  let r = v["Router"] as? String,
                  IPv4.parse(r) != nil else { continue }
            return r
        }
        return nil
    }
}

// MARK: - Event-Driven Network Watcher (SCDynamicStore, 0% CPU when idle)

/// Watches macOS SystemConfiguration for ANY primary service, interface IPv4, link state,
/// VPN tunnel (`utun*`), or proxy change without polling.
final class NetworkWatcher {
    private var store: SCDynamicStore?
    private let queue = DispatchQueue(label: "proxyrouter.netwatch")
    private var onChange: (() -> Void)?

    func start(onChange: @escaping () -> Void) {
        stop()
        self.onChange = onChange
        var ctx = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let watcher = Unmanaged<NetworkWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.onChange?()
        }
        guard let s = SCDynamicStoreCreate(nil, "ProxyRouter.Watcher" as CFString, callback, &ctx) else { return }
        let keys: [CFString] = [
            "State:/Network/Global/IPv4" as CFString,
            "State:/Network/Global/Proxies" as CFString
        ]
        let patterns: [CFString] = [
            "State:/Network/Interface/[^/]+/IPv4" as CFString,
            "State:/Network/Interface/[^/]+/Link" as CFString
        ]
        SCDynamicStoreSetNotificationKeys(s, keys as CFArray, patterns as CFArray)
        SCDynamicStoreSetDispatchQueue(s, queue)
        store = s
    }

    func stop() {
        if let s = store {
            SCDynamicStoreSetDispatchQueue(s, nil)
            store = nil
        }
        onChange = nil
    }

    deinit {
        stop()
    }
}

// MARK: - Shell

enum Shell {
    struct Result {
        var status: Int32
        var out: String
        var err: String
        var ok: Bool { status == 0 }
        var userCancelled: Bool { err.contains("-128") || err.localizedCaseInsensitiveContains("cancel") }
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let o = Pipe(), e = Pipe()
        p.standardOutput = o
        p.standardError = e
        do { try p.run() } catch { return Result(status: -1, out: "", err: "\(error)") }
        let od = o.fileHandleForReading.readDataToEndOfFile()
        let ed = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Result(status: p.terminationStatus,
                      out: String(decoding: od, as: UTF8.self),
                      err: String(decoding: ed, as: UTF8.self))
    }

    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Fallback when the Touch ID helper daemon is not installed: runs commands behind a single admin prompt.
    static func runPrivileged(_ commands: [String]) -> Result {
        let script = commands.joined(separator: "; ")
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }
}

enum NetworkSetup {
    static let bin = "/usr/sbin/networksetup"

    /// networksetup often exits 0 even on failure, so check the output too
    static func run(_ args: [String]) -> Bool {
        let r = Shell.run(bin, args)
        let text = (r.out + r.err).lowercased()
        return r.ok && !text.contains("error") && !text.contains("requires admin")
    }

    static func shellLine(_ args: [String]) -> String {
        ([bin] + args).map(Shell.quote).joined(separator: " ")
    }
}

// MARK: - Reading system state (SystemConfiguration, no privileges needed)

struct ProxyEndpoint: Hashable {
    var host: String
    var port: Int
    var text: String { "\(host):\(port)" }
}

struct ServiceStatus: Identifiable, Hashable {
    var id: String
    var name: String
    var bsdName: String
    var hardware: String
    var enabled: Bool
    var isPrimary: Bool
    var autoProxyEnabled: Bool
    var autoProxyURL: String
    var http: ProxyEndpoint?
    var https: ProxyEndpoint?
    var socks: ProxyEndpoint?
    var bypass: [String]
    var excludeSimple: Bool

    var hasManualProxy: Bool { http != nil || https != nil || socks != nil }
}

enum SystemReader {
    static func services() -> [ServiceStatus] {
        guard let prefs = SCPreferencesCreate(nil, "ProxyRouter" as CFString, nil),
              let all = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else { return [] }

        var order: [String] = []
        if let set = SCNetworkSetCopyCurrent(prefs), let o = SCNetworkSetGetServiceOrder(set) as? [String] {
            order = o
        }
        let primary = primaryServiceID()

        let list: [ServiceStatus] = all.compactMap { svc in
            guard let idCF = SCNetworkServiceGetServiceID(svc), let nameCF = SCNetworkServiceGetName(svc) else { return nil }
            let id = idCF as String
            var bsd = "", hw = ""
            if let iface = SCNetworkServiceGetInterface(svc) {
                bsd = (SCNetworkInterfaceGetBSDName(iface) as String?) ?? ""
                hw = (SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?) ?? ""
            }
            var cfg: [String: Any] = [:]
            if let proto = SCNetworkServiceCopyProtocol(svc, kSCNetworkProtocolTypeProxies),
               let c = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] {
                cfg = c
            }
            func int(_ k: CFString) -> Int { (cfg[k as String] as? NSNumber)?.intValue ?? 0 }
            func str(_ k: CFString) -> String { cfg[k as String] as? String ?? "" }
            func ep(_ en: CFString, _ h: CFString, _ p: CFString) -> ProxyEndpoint? {
                int(en) != 0 && !str(h).isEmpty ? ProxyEndpoint(host: str(h), port: int(p)) : nil
            }
            return ServiceStatus(
                id: id,
                name: nameCF as String,
                bsdName: bsd,
                hardware: hw,
                enabled: SCNetworkServiceGetEnabled(svc),
                isPrimary: id == primary,
                autoProxyEnabled: int(kSCPropNetProxiesProxyAutoConfigEnable) != 0,
                autoProxyURL: str(kSCPropNetProxiesProxyAutoConfigURLString),
                http: ep(kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort),
                https: ep(kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort),
                socks: ep(kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort),
                bypass: cfg[kSCPropNetProxiesExceptionsList as String] as? [String] ?? [],
                excludeSimple: int(kSCPropNetProxiesExcludeSimpleHostnames) != 0
            )
        }
        return list.sorted {
            (order.firstIndex(of: $0.id) ?? Int.max) < (order.firstIndex(of: $1.id) ?? Int.max)
        }
    }

    static func primaryServiceID() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "ProxyRouter" as CFString, nil, nil),
              let v = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return v["PrimaryService"] as? String
    }

    /// Proxy configuration the system is actually using right now (same as scutil --proxy)
    static func effectiveProxySummary() -> [String] {
        guard let d = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return ["Could not be read"] }
        func int(_ k: CFString) -> Int { (d[k as String] as? NSNumber)?.intValue ?? 0 }
        func str(_ k: CFString) -> String { d[k as String] as? String ?? "" }
        var out: [String] = []
        if int(kSCPropNetProxiesProxyAutoConfigEnable) != 0 {
            out.append("Automatic proxy (PAC): \(str(kSCPropNetProxiesProxyAutoConfigURLString))")
        }
        if int(kSCPropNetProxiesProxyAutoDiscoveryEnable) != 0 { out.append("Auto proxy discovery (WPAD): on") }
        if int(kSCPropNetProxiesHTTPEnable) != 0 {
            out.append("HTTP: \(str(kSCPropNetProxiesHTTPProxy)):\(int(kSCPropNetProxiesHTTPPort))")
        }
        if int(kSCPropNetProxiesHTTPSEnable) != 0 {
            out.append("HTTPS: \(str(kSCPropNetProxiesHTTPSProxy)):\(int(kSCPropNetProxiesHTTPSPort))")
        }
        if int(kSCPropNetProxiesSOCKSEnable) != 0 {
            out.append("SOCKS: \(str(kSCPropNetProxiesSOCKSProxy)):\(int(kSCPropNetProxiesSOCKSPort))")
        }
        if let ex = d[kSCPropNetProxiesExceptionsList as String] as? [String], !ex.isEmpty {
            out.append("Bypassed: \(ex.joined(separator: ", "))")
        }
        return out.isEmpty ? ["No proxy — all traffic goes direct"] : out
    }

    static func routingTable() -> String {
        Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).out
    }
}
