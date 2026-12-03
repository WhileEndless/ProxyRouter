import Foundation
import Darwin

// MARK: - Shared Helper Constants

public enum HelperConstants {
    public static let label = "io.github.whileendless.proxyrouter.helper"
    public static let socketPath = "/var/run/io.github.whileendless.proxyrouter.helper.sock"
    public static let binaryPath = "/Library/PrivilegedHelperTools/io.github.whileendless.proxyrouter.helper"
    public static let plistPath = "/Library/LaunchDaemons/io.github.whileendless.proxyrouter.helper.plist"
    public static let protocolVersion = 1
}

// MARK: - IPv4 Helpers (shared between app and helper)

public enum IPv4 {
    /// "a.b.c.d" -> host byte order
    public static func parse(_ s: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, s, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    public static func format(_ v: UInt32) -> String {
        "\(v >> 24).\((v >> 16) & 255).\((v >> 8) & 255).\(v & 255)"
    }

    /// Splits [lo, hi] into the smallest set of CIDR blocks
    public static func cidrs(_ lo: UInt32, _ hi: UInt32) -> [(UInt32, Int)] {
        var out: [(UInt32, Int)] = []
        var start = UInt64(lo)
        let end = UInt64(hi)
        while start <= end {
            var bits = start == 0 ? 32 : min(32, start.trailingZeroBitCount)
            while bits > 0 && start + (UInt64(1) << UInt64(bits)) - 1 > end { bits -= 1 }
            out.append((UInt32(start), 32 - bits))
            start += UInt64(1) << UInt64(bits)
        }
        return out
    }

    /// Removes the `excluded` ranges from `ranges`
    public static func subtract(_ ranges: [(UInt32, UInt32)], _ excluded: [(UInt32, UInt32)]) -> [(UInt32, UInt32)] {
        var out = ranges
        for (elo, ehi) in excluded {
            out = out.flatMap { (lo, hi) -> [(UInt32, UInt32)] in
                if ehi < lo || elo > hi { return [(lo, hi)] }
                var parts: [(UInt32, UInt32)] = []
                if elo > lo { parts.append((lo, elo - 1)) }
                if ehi < hi { parts.append((ehi + 1, hi)) }
                return parts
            }
        }
        return out
    }
}

// MARK: - Helper IPC Protocol (strictly validated allowlist, never runs arbitrary shell)

public struct HelperRoute: Codable, Hashable, Sendable {
    public var network: String
    public var prefix: Int
    public var interface: String
    public var gateway: String

    public init(network: String, prefix: Int, interface: String, gateway: String) {
        self.network = network
        self.prefix = prefix
        self.interface = interface
        self.gateway = gateway
    }

    public var id: String { "\(network)/\(prefix)" }

    /// Strict validation before passing to `/sbin/route` (no shell interpretation)
    public var isValid: Bool {
        guard IPv4.parse(network) != nil else { return false }
        guard (8...32).contains(prefix) else { return false }
        guard !interface.isEmpty, interface.count <= 16,
              interface.unicodeScalars.allSatisfy({ ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) })
        else { return false }
        if !gateway.isEmpty, IPv4.parse(gateway) == nil { return false }
        return true
    }

    /// Strict validation for delete (does not require interface/gateway)
    public var isValidForDelete: Bool {
        IPv4.parse(network) != nil && (8...32).contains(prefix)
    }
}

public struct HelperProxyChange: Codable, Hashable, Sendable {
    public var service: String
    public var url: String?
    public var enabled: Bool

    public init(service: String, url: String?, enabled: Bool) {
        self.service = service
        self.url = url
        self.enabled = enabled
    }

    public var isValid: Bool {
        guard !service.isEmpty, service.count <= 128, !service.hasPrefix("-") else { return false }
        guard service.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else { return false }
        if let url, !url.isEmpty {
            guard url.count <= 1024 else { return false }
            let lower = url.lowercased()
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
            guard url.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 }) else { return false }
        }
        return true
    }
}

public enum HelperAction: Codable, Sendable {
    case ping
    case applyRoutes(remove: [HelperRoute], add: [HelperRoute])
    case applyAutoProxy(changes: [HelperProxyChange])
}

public struct HelperRequest: Codable, Sendable {
    public var version: Int
    public var action: HelperAction

    public init(version: Int = HelperConstants.protocolVersion, action: HelperAction) {
        self.version = version
        self.action = action
    }
}

public struct HelperRouteFailure: Codable, Hashable, Sendable {
    public var route: HelperRoute
    public var reason: String

    public init(route: HelperRoute, reason: String) {
        self.route = route
        self.reason = reason
    }
}

public struct HelperResponse: Codable, Sendable {
    public var ok: Bool
    public var version: Int
    public var message: String
    public var appliedRoutes: [HelperRoute]
    public var removedRoutes: [HelperRoute]
    public var failedRoutes: [HelperRouteFailure]

    public init(ok: Bool,
                version: Int = HelperConstants.protocolVersion,
                message: String = "",
                appliedRoutes: [HelperRoute] = [],
                removedRoutes: [HelperRoute] = [],
                failedRoutes: [HelperRouteFailure] = []) {
        self.ok = ok
        self.version = version
        self.message = message
        self.appliedRoutes = appliedRoutes
        self.removedRoutes = removedRoutes
        self.failedRoutes = failedRoutes
    }
}

// MARK: - Unix Domain Socket Transport

public enum HelperSocketClient {
    public static func send(_ request: HelperRequest,
                            socketPath: String = HelperConstants.socketPath,
                            timeoutSeconds: Int = 10) -> Result<HelperResponse, Error> {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
        }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            return .failure(NSError(domain: "ProxyRouterHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: "Socket path too long"]))
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: pathBytes.count + 1) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
                dst[pathBytes.count] = 0
            }
        }

        let connectOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectOK == 0 else {
            return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
        }

        do {
            var payload = try JSONEncoder().encode(request)
            payload.append(0x0A) // newline delimiter
            let sent = payload.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var offset = 0
                while offset < payload.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), payload.count - offset)
                    if n <= 0 { return false }
                    offset += n
                }
                return true
            }
            guard sent else {
                return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
            }
            Darwin.shutdown(fd, SHUT_WR)

            var responseData = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while responseData.count < 512 * 1024 {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    responseData.append(contentsOf: buf[0..<n])
                } else if n == 0 {
                    break
                } else {
                    if errno == EINTR { continue }
                    return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
                }
            }
            let resp = try JSONDecoder().decode(HelperResponse.self, from: responseData)
            return .success(resp)
        } catch {
            return .failure(error)
        }
    }
}
