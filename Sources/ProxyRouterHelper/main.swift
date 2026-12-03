import Foundation
import Darwin
import ProxyRouterShared

// Privileged LaunchDaemon for ProxyRouter.
// Runs as root, listens on a Unix domain socket accessible only to root/admin users,
// verifies peer credentials and executable path, and executes ONLY strictly validated
// `/sbin/route` and `/usr/sbin/networksetup` operations (never invokes a shell).

private let adminGID: gid_t = {
    if let gr = getgrnam("admin") { return gr.pointee.gr_gid }
    return 80
}()

private var listenFD: Int32 = -1

private func cleanupAndExit(_ code: Int32) -> Never {
    if listenFD >= 0 { Darwin.close(listenFD) }
    unlink(HelperConstants.socketPath)
    exit(code)
}

private func isAdminUser(_ uid: uid_t) -> Bool {
    if uid == 0 { return true }
    guard let pw = getpwuid(uid) else { return false }
    var groups = [Int32](repeating: 0, count: 64)
    var ngroups: Int32 = Int32(groups.count)
    let ok = getgrouplist(pw.pointee.pw_name, Int32(pw.pointee.pw_gid), &groups, &ngroups)
    if ok == -1 && ngroups > groups.count {
        groups = [Int32](repeating: 0, count: Int(ngroups))
        _ = getgrouplist(pw.pointee.pw_name, Int32(pw.pointee.pw_gid), &groups, &ngroups)
    }
    return groups.prefix(Int(max(0, ngroups))).contains(Int32(adminGID))
}

private func peerExecutablePath(_ clientFD: Int32) -> String? {
    var pid: pid_t = 0
    var len = socklen_t(MemoryLayout<pid_t>.size)
    // SOL_LOCAL = 0, LOCAL_PEERPID = 0x002 on macOS
    guard getsockopt(clientFD, 0, 0x002, &pid, &len) == 0, pid > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    return String(cString: buf)
}

private func isAuthorizedPeer(_ clientFD: Int32, allowAnyAdminForPing: Bool) -> (ok: Bool, isApp: Bool) {
    var euid: uid_t = 0
    var egid: gid_t = 0
    guard getpeereid(clientFD, &euid, &egid) == 0 else { return (false, false) }
    guard isAdminUser(euid) else { return (false, false) }
    guard let exe = peerExecutablePath(clientFD) else { return (allowAnyAdminForPing, false) }
    let isApp = exe.hasSuffix("/ProxyRouter.app/Contents/MacOS/ProxyRouter")
    return (isApp || allowAnyAdminForPing, isApp)
}

private func runTool(_ path: String, _ args: [String]) -> (status: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
    } catch {
        return (-1, "", error.localizedDescription)
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (
        p.terminationStatus,
        String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
        String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

private func routeDestArgs(_ r: HelperRoute) -> [String] {
    r.prefix == 32 ? ["-host", r.network] : ["-net", "\(r.network)/\(r.prefix)"]
}

private func routeTargetArgs(_ r: HelperRoute) -> [String] {
    r.gateway.isEmpty ? ["-interface", r.interface] : [r.gateway]
}

private func handleApplyRoutes(remove: [HelperRoute], add: [HelperRoute]) -> HelperResponse {
    var removed: [HelperRoute] = []
    var applied: [HelperRoute] = []
    var failed: [HelperRouteFailure] = []

    for r in remove {
        guard r.isValidForDelete else {
            failed.append(.init(route: r, reason: "Invalid route for delete"))
            continue
        }
        let res = runTool("/sbin/route", ["-n", "delete"] + routeDestArgs(r))
        let combined = (res.out + " " + res.err).lowercased()
        if res.status == 0 || combined.contains("not in table") {
            removed.append(r)
        } else {
            failed.append(.init(route: r, reason: res.err.isEmpty ? res.out : res.err))
        }
    }

    for r in add {
        guard r.isValid else {
            failed.append(.init(route: r, reason: "Invalid route parameters"))
            continue
        }
        let dest = routeDestArgs(r)
        let target = routeTargetArgs(r)
        var res = runTool("/sbin/route", ["-n", "add"] + dest + target)
        if res.status != 0 {
            let combined = (res.out + " " + res.err).lowercased()
            if combined.contains("file exists") {
                res = runTool("/sbin/route", ["-n", "change"] + dest + target)
            }
        }
        if res.status == 0 {
            applied.append(r)
        } else {
            let reason = [res.err, res.out].first { !$0.isEmpty } ?? "route exited with status \(res.status)"
            failed.append(.init(route: r, reason: reason))
        }
    }

    let ok = failed.isEmpty
    let msg = ok ? "OK" : failed.map { "\($0.route.id): \($0.reason)" }.joined(separator: "; ")
    return HelperResponse(ok: ok, message: msg, appliedRoutes: applied, removedRoutes: removed, failedRoutes: failed)
}

private func handleApplyAutoProxy(changes: [HelperProxyChange]) -> HelperResponse {
    var errors: [String] = []
    for c in changes {
        guard c.isValid else {
            errors.append("Invalid proxy change for service \(c.service)")
            continue
        }
        if let url = c.url, !url.isEmpty {
            let r1 = runTool("/usr/sbin/networksetup", ["-setautoproxyurl", c.service, url])
            let t1 = (r1.out + " " + r1.err).lowercased()
            if r1.status != 0 || t1.contains("error") || t1.contains("requires admin") {
                errors.append("\(c.service): \(r1.err.isEmpty ? r1.out : r1.err)")
                continue
            }
        }
        let r2 = runTool("/usr/sbin/networksetup", ["-setautoproxystate", c.service, c.enabled ? "on" : "off"])
        let t2 = (r2.out + " " + r2.err).lowercased()
        if r2.status != 0 || t2.contains("error") || t2.contains("requires admin") {
            errors.append("\(c.service): \(r2.err.isEmpty ? r2.out : r2.err)")
        }
    }
    return HelperResponse(ok: errors.isEmpty, message: errors.isEmpty ? "OK" : errors.joined(separator: "; "))
}

private func writeResponse(_ fd: Int32, _ response: HelperResponse) {
    guard var data = try? JSONEncoder().encode(response) else { return }
    data.append(0x0A)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < data.count {
            let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            if n <= 0 { break }
            offset += n
        }
    }
}

private func handleClient(_ clientFD: Int32) {
    defer { Darwin.close(clientFD) }

    var tv = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let auth = isAuthorizedPeer(clientFD, allowAnyAdminForPing: true)
    guard auth.ok else {
        writeResponse(clientFD, HelperResponse(ok: false, message: "Unauthorized caller"))
        return
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while data.count < 128 * 1024 {
        let n = Darwin.read(clientFD, &buf, buf.count)
        if n > 0 {
            data.append(contentsOf: buf[0..<n])
            if data.contains(0x0A) { break }
        } else if n == 0 {
            break
        } else {
            if errno == EINTR { continue }
            return
        }
    }

    guard let req = try? JSONDecoder().decode(HelperRequest.self, from: data) else {
        writeResponse(clientFD, HelperResponse(ok: false, message: "Invalid request"))
        return
    }
    guard req.version == HelperConstants.protocolVersion else {
        writeResponse(clientFD, HelperResponse(ok: false, message: "Protocol version mismatch"))
        return
    }

    switch req.action {
    case .ping:
        writeResponse(clientFD, HelperResponse(ok: true, message: "pong"))
    case .applyRoutes(let remove, let add):
        guard auth.isApp else {
            writeResponse(clientFD, HelperResponse(ok: false, message: "Caller must be ProxyRouter.app"))
            return
        }
        writeResponse(clientFD, handleApplyRoutes(remove: remove, add: add))
    case .applyAutoProxy(let changes):
        guard auth.isApp else {
            writeResponse(clientFD, HelperResponse(ok: false, message: "Caller must be ProxyRouter.app"))
            return
        }
        writeResponse(clientFD, handleApplyAutoProxy(changes: changes))
    }
}

// MARK: - Daemon Entry Point

signal(SIGPIPE, SIG_IGN)
signal(SIGTERM) { _ in cleanupAndExit(0) }
signal(SIGINT) { _ in cleanupAndExit(0) }

unlink(HelperConstants.socketPath)

listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
guard listenFD >= 0 else {
    fputs("ProxyRouterHelper: socket() failed: \(errno)\n", stderr)
    exit(1)
}

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(HelperConstants.socketPath.utf8)
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    ptr.withMemoryRebound(to: UInt8.self, capacity: pathBytes.count + 1) { dst in
        for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
        dst[pathBytes.count] = 0
    }
}

let bindOK = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard bindOK == 0 else {
    fputs("ProxyRouterHelper: bind() failed: \(errno)\n", stderr)
    cleanupAndExit(1)
}

_ = chown(HelperConstants.socketPath, 0, adminGID)
_ = chmod(HelperConstants.socketPath, 0o660)

guard Darwin.listen(listenFD, 16) == 0 else {
    fputs("ProxyRouterHelper: listen() failed: \(errno)\n", stderr)
    cleanupAndExit(1)
}

while true {
    let clientFD = Darwin.accept(listenFD, nil, nil)
    if clientFD < 0 {
        if errno == EINTR { continue }
        usleep(50_000)
        continue
    }
    autoreleasepool {
        handleClient(clientFD)
    }
}
