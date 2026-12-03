import Foundation
import ProxyRouterShared

/// A single entry added to the system routing table
struct RouteEntry: Codable, Hashable, Identifiable {
    var network: String
    var prefix: Int
    var interface: String
    var gateway: String

    var id: String { "\(network)/\(prefix)" }

    init(network: String, prefix: Int, interface: String, gateway: String) {
        self.network = network
        self.prefix = prefix
        self.interface = interface
        self.gateway = gateway
    }

    init(_ hr: HelperRoute) {
        self.network = hr.network
        self.prefix = hr.prefix
        self.interface = hr.interface
        self.gateway = hr.gateway
    }

    var helperRoute: HelperRoute {
        HelperRoute(network: network, prefix: prefix, interface: interface, gateway: gateway)
    }

    private var destArgs: String { prefix == 32 ? "-host \(network)" : "-net \(network)/\(prefix)" }
    private var targetArgs: String { gateway.isEmpty ? "-interface \(interface)" : gateway }

    var addCommand: String { "/sbin/route -n add \(destArgs) \(targetArgs)" }
    var changeCommand: String { "/sbin/route -n change \(destArgs) \(targetArgs)" }
    var deleteCommand: String { "/sbin/route -n delete \(destArgs)" }

    var summary: String { "\(id) → " + (gateway.isEmpty ? interface : "\(gateway) (\(interface))") }
}

/// A status note or problem found while turning a rule into routes
struct RouteWarning: Hashable, Identifiable {
    enum Kind: Hashable {
        /// The target interface is currently absent/down (normal for an off VPN; auto-applies when ready)
        case waiting
        /// Non-fatal limitation (e.g. wildcard domain cannot become an IP route)
        case warning
        /// Configuration error (invalid interface name or gateway)
        case error
    }

    var ruleID: UUID
    var kind: Kind = .warning
    var text: String
    var id: String { "\(ruleID)|\(text)" }
}

enum RoutePlanner {
    private static let safeChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    /// Builds the desired route list from active profiles' rules that specify an "Out through" interface.
    /// Rules are evaluated top-to-bottom so the first matching rule wins (consistent with PAC evaluation).
    /// Rules pointing at a missing, down, or unconfigured interface are safely skipped with a `.waiting`
    /// notice so they never black-hole traffic or fail the rest of the batch.
    static func plan(
        _ profiles: [Profile],
        allInterfaces: [NetInterface],
        gatewayLookup: (String) -> String? = Interfaces.defaultGateway,
        dnsLookup: (String) -> DNS.Resolution = DNS.resolve
    ) -> (routes: [RouteEntry], warnings: [RouteWarning], waitingInterfaces: Set<String>) {
        var routeByNet: [String: RouteEntry] = [:]
        var order: [String] = []
        var warnings: [RouteWarning] = []
        var waitingInterfaces: Set<String> = []
        var gatewayCache: [String: String?] = [:]
        var dnsCache: [String: DNS.Resolution] = [:]

        func resolveCached(_ host: String) -> DNS.Resolution {
            if let cached = dnsCache[host] { return cached }
            let r = dnsLookup(host)
            dnsCache[host] = r
            return r
        }

        func add(_ net: UInt32, _ prefix: Int, _ iface: String, _ gw: String) {
            // never a /0–/7 (would black-hole most of the internet); explicit private/large ranges
            // such as 10.0.0.0/8 for a split tunnel are allowed
            guard prefix >= 8 else { return }
            let key = "\(IPv4.format(net))/\(prefix)"
            // First matching rule wins (consistent with PAC top-to-bottom rule priority)
            guard routeByNet[key] == nil else { return }
            order.append(key)
            routeByNet[key] = RouteEntry(network: IPv4.format(net), prefix: prefix, interface: iface, gateway: gw)
        }

        for p in profiles where p.isActive {
            let excludes = p.parsedExcludes.compactMap(\.spec)
            let excludedRanges: [(UInt32, UInt32)] = excludes.compactMap {
                if case .ipRange(let lo, let hi) = $0 { return (lo, hi) }
                return nil
            }
            func isExcluded(_ host: String, _ ip: UInt32?) -> Bool {
                excludes.contains { spec in
                    if case .ipRange = spec { return spec.matches(host: host, ip: ip) }
                    return spec.matches(host: host, ip: nil)
                }
            }

            for r in p.rules where r.enabled && r.usesInterface {
                func warn(_ text: String, kind: RouteWarning.Kind = .warning) {
                    warnings.append(RouteWarning(ruleID: r.id, kind: kind, text: text))
                }

                let iface = r.outInterface.trimmingCharacters(in: .whitespaces)
                guard !iface.isEmpty, iface.count <= 16, iface.unicodeScalars.allSatisfy(safeChars.contains) else {
                    warn("Invalid interface name “\(iface)”", kind: .error)
                    continue
                }

                // Check interface availability across ALL system interfaces (not just up ones!)
                guard let match = allInterfaces.first(where: { $0.name == iface }) else {
                    waitingInterfaces.insert(iface)
                    warn("\(iface) is not connected — routes are skipped until it connects", kind: .waiting)
                    continue
                }
                guard match.isUp && match.isRunning else {
                    waitingInterfaces.insert(iface)
                    warn("\(iface) is down — routes are skipped until it comes up", kind: .waiting)
                    continue
                }
                guard !match.addresses.isEmpty else {
                    waitingInterfaces.insert(iface)
                    warn("\(iface) has no IPv4 address yet — waiting for connection", kind: .waiting)
                    continue
                }

                var gw = r.outGateway.trimmingCharacters(in: .whitespaces)
                if !gw.isEmpty && IPv4.parse(gw) == nil {
                    warn("Invalid gateway “\(gw)”", kind: .error)
                    continue
                }
                if gw.isEmpty && !match.isPointToPoint {
                    if gatewayCache[iface] == nil {
                        gatewayCache[iface] = .some(gatewayLookup(iface))
                    }
                    if let found = gatewayCache[iface] ?? nil {
                        gw = found
                    } else {
                        waitingInterfaces.insert(iface)
                        warn("No router/gateway found for \(iface) — routes are skipped until DHCP finishes (or enter a gateway manually)", kind: .waiting)
                        continue
                    }
                }

                // The proxy server itself, when the connection to it has to leave this Mac
                if r.action == .proxy && r.isProxyHostValid && !r.isLocalProxy {
                    let host = r.proxyHost.trimmingCharacters(in: .whitespaces).lowercased()
                    let ips = IPv4.parse(host) != nil ? [host] : resolveCached(host).ipv4
                    if ips.isEmpty { warn("Could not resolve the proxy server \(host)") }
                    for ip in ips { if let v = IPv4.parse(ip) { add(v, 32, iface, gw) } }
                }

                // Destinations (reached directly, or by a proxy running on this Mac);
                // the exclude list only concerns destinations
                if excludes.contains(.any) { continue }
                for pt in r.parsedTargets {
                    guard let spec = pt.spec else { continue }
                    switch spec {
                    case .ipRange(let lo, let hi):
                        for (a, b) in IPv4.subtract([(lo, hi)], excludedRanges) {
                            for (net, prefix) in IPv4.cidrs(a, b) { add(net, prefix, iface, gw) }
                        }
                    case .host(let h):
                        if isExcluded(h, nil) { continue }
                        let res = resolveCached(h)
                        if res.ipv4.isEmpty {
                            warn("Could not resolve \(h)")
                        } else {
                            for ip in res.ipv4 {
                                if let v = IPv4.parse(ip), !isExcluded(h, v) { add(v, 32, iface, gw) }
                            }
                            if res.hasIPv6 && match.ipv6Addresses.isEmpty {
                                warn("\(h) also has IPv6 addresses; traffic over IPv6 will bypass IPv4 routes on \(iface)")
                            }
                        }
                    case .any:
                        warn("“*” gets no route; the default route is never changed")
                    case .domain, .pattern:
                        warn("\(pt.raw) gets no route; wildcard domains cannot become routes (they still work for Proxy/Direct rules)")
                    }
                }
            }
        }
        let routes = order.compactMap { routeByNet[$0] }
        return (routes, warnings, waitingInterfaces)
    }
}
