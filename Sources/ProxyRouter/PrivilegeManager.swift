import Foundation
import AppKit
import LocalAuthentication
import ProxyRouterShared

/// Manages privileged system operations (routes & networksetup) using the installed
/// ProxyRouterHelper LaunchDaemon + Touch ID (`LAContext`), with automatic fallback
/// to the standard macOS administrator password prompt if the helper is not installed.
final class PrivilegeManager: @unchecked Sendable {
    enum HelperStatus: Equatable {
        case available
        case versionMismatch(helperVersion: Int)
        case notInstalled
    }

    struct RouteApplyResult {
        var applied: [RouteEntry]
        var removed: [RouteEntry]
        var failed: [(route: RouteEntry, reason: String)]
        var userCancelled: Bool
        var usedHelper: Bool
        var errorMessage: String?

        var ok: Bool { !userCancelled && failed.isEmpty && errorMessage == nil }
    }

    struct ProxyApplyResult {
        var ok: Bool
        var userCancelled: Bool
        var usedHelper: Bool
        var errorMessage: String?
    }

    private enum AuthOutcome {
        case authorized
        case cancelled
        case failed(String)
    }

    private let authLock = NSLock()
    private var lastAuthDate: Date?

    /// True if Touch ID / biometrics is currently enrolled on this Mac
    static var biometricsAvailable: Bool {
        let ctx = LAContext()
        var err: NSError?
        return ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    /// Checks whether the privileged helper daemon is running and protocol-compatible
    nonisolated static func checkHelperStatus() -> HelperStatus {
        guard FileManager.default.fileExists(atPath: HelperConstants.socketPath) else {
            return .notInstalled
        }
        switch HelperSocketClient.send(HelperRequest(action: .ping), timeoutSeconds: 2) {
        case .success(let resp):
            if resp.ok && resp.version == HelperConstants.protocolVersion {
                return .available
            }
            return .versionMismatch(helperVersion: resp.version)
        case .failure:
            return .notInstalled
        }
    }

    func invalidateSessionAuth() {
        authLock.lock()
        lastAuthDate = nil
        authLock.unlock()
    }

    private func isWithinGrace(minutes: Int) -> Bool {
        authLock.lock()
        let last = lastAuthDate
        authLock.unlock()
        guard let last else { return false }
        if minutes < 0 { return true }   // until quit
        if minutes == 0 { return false } // always prompt
        return Date().timeIntervalSince(last) < Double(minutes) * 60.0
    }

    private func recordAuth() {
        authLock.lock()
        lastAuthDate = Date()
        authLock.unlock()
    }

    /// Prompts the user via native macOS Touch ID / Apple Watch / login password (`LAContext`)
    private func authenticate(reason: String, graceMinutes: Int, allowSilent: Bool) async -> AuthOutcome {
        if allowSilent || isWithinGrace(minutes: graceMinutes) {
            return .authorized
        }
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
        }
        let ctx = LAContext()
        ctx.localizedCancelTitle = "Cancel"
        var canErr: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &canErr) else {
            return .failed(canErr?.localizedDescription ?? "Authentication is unavailable on this Mac.")
        }
        return await withCheckedContinuation { cont in
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] ok, err in
                if ok {
                    self?.recordAuth()
                    cont.resume(returning: .authorized)
                    return
                }
                if let la = err as? LAError,
                   [.userCancel, .appCancel, .systemCancel].contains(la.code) {
                    cont.resume(returning: .cancelled)
                } else {
                    cont.resume(returning: .failed(err?.localizedDescription ?? "Authentication failed."))
                }
            }
        }
    }

    // MARK: - Routes

    func applyRoutes(remove: [RouteEntry],
                     add: [RouteEntry],
                     reason: String,
                     graceMinutes: Int,
                     allowSilent: Bool) async -> RouteApplyResult {
        guard !remove.isEmpty || !add.isEmpty else {
            return RouteApplyResult(applied: [], removed: [], failed: [], userCancelled: false, usedHelper: false, errorMessage: nil)
        }

        let status = await Task.detached { Self.checkHelperStatus() }.value
        if status == .available {
            let auth = await authenticate(reason: reason, graceMinutes: graceMinutes, allowSilent: allowSilent)
            switch auth {
            case .cancelled:
                return RouteApplyResult(applied: [], removed: [], failed: [], userCancelled: true, usedHelper: true, errorMessage: nil)
            case .failed(let msg):
                return RouteApplyResult(applied: [], removed: [], failed: [], userCancelled: false, usedHelper: true, errorMessage: msg)
            case .authorized:
                let req = HelperRequest(action: .applyRoutes(
                    remove: remove.map(\.helperRoute),
                    add: add.map(\.helperRoute)
                ))
                let result = await Task.detached { HelperSocketClient.send(req) }.value
                switch result {
                case .success(let resp):
                    return RouteApplyResult(
                        applied: resp.appliedRoutes.map(RouteEntry.init),
                        removed: resp.removedRoutes.map(RouteEntry.init),
                        failed: resp.failedRoutes.map { (RouteEntry($0.route), $0.reason) },
                        userCancelled: false,
                        usedHelper: true,
                        errorMessage: (!resp.ok && resp.failedRoutes.isEmpty) ? resp.message : nil
                    )
                case .failure(let err):
                    return RouteApplyResult(applied: [], removed: [], failed: [], userCancelled: false, usedHelper: true, errorMessage: "Helper error: \(err.localizedDescription)")
                }
            }
        }

        // Fallback: osascript administrator prompt with per-route result reporting (never swallows errors)
        return await applyRoutesViaOSAScript(remove: remove, add: add)
    }

    /// Synchronous route removal used during `applicationWillTerminate`
    func removeRoutesSync(_ routes: [RouteEntry]) -> Bool {
        guard !routes.isEmpty else { return true }
        if Self.checkHelperStatus() == .available {
            let req = HelperRequest(action: .applyRoutes(remove: routes.map(\.helperRoute), add: []))
            if case .success(let resp) = HelperSocketClient.send(req, timeoutSeconds: 5) {
                return resp.ok
            }
        }
        let cmds = routes.map { "\($0.deleteCommand) >/dev/null 2>&1" } + ["true"]
        return Shell.runPrivileged(cmds).ok
    }

    private func applyRoutesViaOSAScript(remove: [RouteEntry], add: [RouteEntry]) async -> RouteApplyResult {
        var sh: [String] = []
        for (i, r) in remove.enumerated() {
            sh.append("out=$(\(r.deleteCommand) 2>&1); st=$?; if [ $st -eq 0 ] || echo \"$out\" | grep -qi 'not in table'; then echo 'DEL_OK:\(i)'; else echo \"DEL_FAIL:\(i):$out\"; fi")
        }
        for (i, r) in add.enumerated() {
            sh.append("out=$(\(r.addCommand) 2>&1); st=$?; if [ $st -ne 0 ] && echo \"$out\" | grep -qi 'file exists'; then out=$(\(r.changeCommand) 2>&1); st=$?; fi; if [ $st -eq 0 ]; then echo 'ADD_OK:\(i)'; else echo \"ADD_FAIL:\(i):$out\"; fi")
        }
        sh.append("exit 0")

        let res = await Task.detached { Shell.runPrivileged(sh) }.value
        if res.userCancelled {
            return RouteApplyResult(applied: [], removed: [], failed: [], userCancelled: true, usedHelper: false, errorMessage: nil)
        }
        if !res.ok {
            let err = res.err.trimmingCharacters(in: .whitespacesAndNewlines)
            return RouteApplyResult(applied: [], removed: [], failed: [], userCancelled: false, usedHelper: false,
                                    errorMessage: err.isEmpty ? "Administrator command failed" : err)
        }

        var applied: [RouteEntry] = []
        var removed: [RouteEntry] = []
        var failed: [(RouteEntry, String)] = []

        for line in res.out.split(separator: "\n").map(String.init) {
            if line.hasPrefix("DEL_OK:"), let idx = Int(line.dropFirst(7)), remove.indices.contains(idx) {
                removed.append(remove[idx])
            } else if line.hasPrefix("DEL_FAIL:") {
                let parts = line.dropFirst(9).split(separator: ":", maxSplits: 1)
                if let idx = Int(parts.first ?? ""), remove.indices.contains(idx) {
                    failed.append((remove[idx], parts.count > 1 ? String(parts[1]) : "delete failed"))
                }
            } else if line.hasPrefix("ADD_OK:"), let idx = Int(line.dropFirst(7)), add.indices.contains(idx) {
                applied.append(add[idx])
            } else if line.hasPrefix("ADD_FAIL:") {
                let parts = line.dropFirst(9).split(separator: ":", maxSplits: 1)
                if let idx = Int(parts.first ?? ""), add.indices.contains(idx) {
                    failed.append((add[idx], parts.count > 1 ? String(parts[1]) : "add failed"))
                }
            }
        }
        return RouteApplyResult(applied: applied, removed: removed, failed: failed, userCancelled: false, usedHelper: false, errorMessage: nil)
    }

    // MARK: - Auto Proxy (networksetup)

    func applyAutoProxy(_ changes: [HelperProxyChange],
                        reason: String,
                        graceMinutes: Int,
                        allowSilent: Bool) async -> ProxyApplyResult {
        guard !changes.isEmpty else {
            return ProxyApplyResult(ok: true, userCancelled: false, usedHelper: false, errorMessage: nil)
        }

        // 1) Try unprivileged first (most macOS systems allow networksetup without root)
        let failedUnprivileged: [HelperProxyChange] = await Task.detached {
            changes.filter { !Self.runNetworkSetupChange($0) }
        }.value
        if failedUnprivileged.isEmpty {
            return ProxyApplyResult(ok: true, userCancelled: false, usedHelper: false, errorMessage: nil)
        }

        // 2) Use Touch ID + Helper if available
        let status = await Task.detached { Self.checkHelperStatus() }.value
        if status == .available {
            let auth = await authenticate(reason: reason, graceMinutes: graceMinutes, allowSilent: allowSilent)
            switch auth {
            case .cancelled:
                return ProxyApplyResult(ok: false, userCancelled: true, usedHelper: true, errorMessage: nil)
            case .failed(let msg):
                return ProxyApplyResult(ok: false, userCancelled: false, usedHelper: true, errorMessage: msg)
            case .authorized:
                let req = HelperRequest(action: .applyAutoProxy(changes: failedUnprivileged))
                let result = await Task.detached { HelperSocketClient.send(req) }.value
                switch result {
                case .success(let resp):
                    return ProxyApplyResult(ok: resp.ok, userCancelled: false, usedHelper: true, errorMessage: resp.ok ? nil : resp.message)
                case .failure(let err):
                    return ProxyApplyResult(ok: false, userCancelled: false, usedHelper: true, errorMessage: err.localizedDescription)
                }
            }
        }

        // 3) Fallback: osascript
        let lines = failedUnprivileged.flatMap(Self.networkSetupLines)
        let r = await Task.detached { Shell.runPrivileged(lines) }.value
        if r.userCancelled {
            return ProxyApplyResult(ok: false, userCancelled: true, usedHelper: false, errorMessage: nil)
        }
        let err = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProxyApplyResult(ok: r.ok, userCancelled: false, usedHelper: false, errorMessage: r.ok ? nil : (err.isEmpty ? "Could not update proxy settings" : err))
    }

    /// Synchronous proxy restore used during `applicationWillTerminate`
    func restoreAutoProxySync(_ changes: [HelperProxyChange]) {
        guard !changes.isEmpty else { return }
        let failed = changes.filter { !Self.runNetworkSetupChange($0) }
        guard !failed.isEmpty else { return }
        if Self.checkHelperStatus() == .available {
            let req = HelperRequest(action: .applyAutoProxy(changes: failed))
            if case .success(let resp) = HelperSocketClient.send(req, timeoutSeconds: 5), resp.ok {
                return
            }
        }
        _ = Shell.runPrivileged(failed.flatMap(Self.networkSetupLines))
    }

    private static func runNetworkSetupChange(_ c: HelperProxyChange) -> Bool {
        if let url = c.url, !url.isEmpty {
            if !NetworkSetup.run(["-setautoproxyurl", c.service, url]) { return false }
        }
        return NetworkSetup.run(["-setautoproxystate", c.service, c.enabled ? "on" : "off"])
    }

    private static func networkSetupLines(_ c: HelperProxyChange) -> [String] {
        var out: [String] = []
        if let url = c.url, !url.isEmpty {
            out.append(NetworkSetup.shellLine(["-setautoproxyurl", c.service, url]))
        }
        out.append(NetworkSetup.shellLine(["-setautoproxystate", c.service, c.enabled ? "on" : "off"]))
        return out
    }
}
