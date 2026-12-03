import Foundation
import SwiftUI
import ServiceManagement
import ProxyRouterShared

enum SidebarItem: Hashable {
    case profile(UUID)
    case status
    case test
    case connections
    case settings
}

struct LogLine: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
    let isError: Bool
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var profiles: [Profile] = [] { didSet { profilesChanged() } }
    @Published var settings = AppSettings() {
        didSet {
            guard !isLoading else { return }
            scheduleSave()
        }
    }
    @Published var selection: SidebarItem?

    @Published private(set) var services: [ServiceStatus] = []
    @Published private(set) var interfaces: [NetInterface] = []
    @Published private(set) var allInterfaces: [NetInterface] = []
    @Published private(set) var effectiveProxy: [String] = []
    @Published private(set) var appliedRoutes: [RouteEntry] = []
    @Published private(set) var routeWarnings: [RouteWarning] = []
    /// Interfaces referenced by active rules that are currently disconnected/unavailable
    @Published private(set) var waitingInterfaces: Set<String> = []
    @Published private(set) var routesPending = false
    /// Why the last route change did not go through (cancelled, route command failed)
    @Published private(set) var routeIssue: String?
    @Published private(set) var busy = false
    @Published private(set) var log: [LogLine] = []
    @Published var serverRunning = false
    @Published private(set) var helperStatus: PrivilegeManager.HelperStatus = .notInstalled

    /// On-demand read-only connections viewer (ONLY scans while ConnectionsView is open)
    let connections = ConnectionMonitor()

    let privilege = PrivilegeManager()
    var runtime = RuntimeState()
    private let server = PACServer()
    private let networkWatcher = NetworkWatcher()
    private var appliedPAC: [String: String] = [:]
    private var revision = Int(Date().timeIntervalSince1970)
    private var isLoading = false
    private var isShuttingDown = false
    private var configUnreadable = false
    private var saveTask: Task<Void, Never>?
    private var applyDebounce: Task<Void, Never>?
    private var applyChain: Task<Void, Never>?
    private var networkChangeTask: Task<Void, Never>?
    private var lastNetworkSnapshot: NetworkSnapshot?

    private struct NetworkSnapshot: Equatable {
        var primaryService: String?
        /// interface name -> (isUsable, sorted IPv4 addresses)
        var interfaces: [String: InterfaceState]
        struct InterfaceState: Equatable {
            var isUsable: Bool
            var addresses: [String]
        }
    }

    var anyActive: Bool { profiles.contains { $0.isActive } }
    /// Routes on the system do not match the rules (not applied yet, or permission refused)
    var routesNeedAttention: Bool { routesPending || routeIssue != nil }
    var hasWaitingInterfaces: Bool { !waitingInterfaces.isEmpty }

    func routesNeedAttention(_ p: Profile) -> Bool {
        routesNeedAttention && p.rules.contains { $0.enabled && $0.usesInterface }
    }

    func hasWaitingInterface(_ p: Profile) -> Bool {
        guard p.isActive else { return false }
        return p.rules.contains { r in
            r.enabled && r.usesInterface && waitingInterfaces.contains(r.outInterface.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Warning if any currently managed network service also has a manual proxy enabled (can override PAC)
    var manualProxyConflict: String? {
        let managed = services.filter { s in
            s.autoProxyEnabled && s.autoProxyURL.hasPrefix(pacBaseURL) && s.hasManualProxy
        }
        guard !managed.isEmpty else { return nil }
        let names = managed.map(\.name).joined(separator: ", ")
        return "\(names) also has a manual proxy enabled in System Settings, which can override ProxyRouter’s PAC rules."
    }

    var pacBaseURL: String { "http://127.0.0.1:\(settings.pacPort)" }
    var primaryService: ServiceStatus? { services.first { $0.isPrimary } }

    var summaryLine: String {
        let n = profiles.filter(\.isActive).count
        var s = n == 0 ? "No active profiles" : (n == 1 ? "1 profile active" : "\(n) profiles active")
        if !appliedRoutes.isEmpty { s += " · \(appliedRoutes.count) route\(appliedRoutes.count == 1 ? "" : "s")" }
        if !waitingInterfaces.isEmpty {
            s += " · waiting for \(waitingInterfaces.sorted().joined(separator: ", "))"
        }
        return s
    }

    // MARK: - Files

    static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("ProxyRouter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var configURL: URL { supportDir.appendingPathComponent("config.json") }
    private static var runtimeURL: URL { supportDir.appendingPathComponent("runtime.json") }

    // MARK: - Lifecycle

    func start() {
        let isFirstLaunch = !FileManager.default.fileExists(atPath: Self.configURL.path)
        isLoading = true
        loadConfig()
        loadRuntime()
        isLoading = false
        appliedRoutes = runtime.appliedRoutes

        server.onEvent = { [weak self] msg in Task { @MainActor in self?.addLog(msg, error: true) } }
        startServer()

        // Event-driven SCDynamicStore watcher (0% CPU when idle; catches Wi-Fi, Ethernet, VPN utun*, and link changes)
        networkWatcher.start { [weak self] in
            Task { @MainActor in self?.networkChanged() }
        }

        Task {
            await refreshStatus()
            lastNetworkSnapshot = currentNetworkSnapshot()
            if isFirstLaunch { createSampleProfile() }
            let needsRoutes = hasActiveInterfaceRules || !runtime.appliedRoutes.isEmpty
            enqueueApply(routes: needsRoutes, allowSilent: !anyActive && !runtime.appliedRoutes.isEmpty)
        }
    }

    func shutdown() {
        isShuttingDown = true
        networkWatcher.stop()
        networkChangeTask?.cancel()
        applyDebounce?.cancel()
        connections.stop()
        flushSave()
        guard settings.restoreOnQuit else {
            server.stop()
            return
        }

        let proxyRestore: [HelperProxyChange] = runtime.originals.keys.sorted().map { svc in
            let o = runtime.originals[svc]!
            return HelperProxyChange(service: svc, url: o.url.isEmpty ? nil : o.url, enabled: o.enabled)
        }
        if !proxyRestore.isEmpty {
            privilege.restoreAutoProxySync(proxyRestore)
            runtime.originals = [:]
        }

        server.stop()

        if settings.removeRoutesOnQuit && !runtime.appliedRoutes.isEmpty {
            if privilege.removeRoutesSync(runtime.appliedRoutes) {
                runtime.appliedRoutes = []
            }
        }
        saveRuntime()
    }

    func startServer() {
        do {
            try server.start(port: settings.pacPort)
            serverRunning = true
            addLog("PAC server listening on \(pacBaseURL)")
        } catch {
            serverRunning = false
            addLog("Could not start the PAC server on port \(settings.pacPort): \(error)", error: true)
        }
    }

    func restartServer() {
        startServer()
        appliedPAC = [:]
        enqueueApply(routes: false)
    }

    // MARK: - Profile operations

    func binding(for id: UUID) -> Binding<Profile>? {
        guard profiles.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { self.profiles.first { $0.id == id } ?? Profile(name: "") },
            set: { new in
                if let i = self.profiles.firstIndex(where: { $0.id == id }) { self.profiles[i] = new }
            }
        )
    }

    func update(_ id: UUID, _ change: (inout Profile) -> Void) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        change(&profiles[i])
    }

    func setActive(_ id: UUID, _ on: Bool) {
        update(id) { $0.isActive = on }
        applyNow()
    }

    func routingChanged(in id: UUID) {
        guard profiles.first(where: { $0.id == id })?.isActive == true else { return }
        applyNow()
    }

    func deactivateAll() {
        for i in profiles.indices { profiles[i].isActive = false }
        applyNow()
    }

    @discardableResult
    func addProfile() -> UUID {
        var p = Profile(name: "New Profile")
        p.rules = [Rule()]
        profiles.append(p)
        selection = .profile(p.id)
        return p.id
    }

    func duplicate(_ id: UUID) {
        guard var p = profiles.first(where: { $0.id == id }) else { return }
        p.id = UUID()
        p.name += " copy"
        p.isActive = false
        p.rules = p.rules.map { var r = $0; r.id = UUID(); return r }
        profiles.append(p)
        selection = .profile(p.id)
    }

    func delete(_ id: UUID) {
        let wasActive = profiles.first { $0.id == id }?.isActive ?? false
        profiles.removeAll { $0.id == id }
        if selection == .profile(id) { selection = profiles.first.map { .profile($0.id) } }
        if wasActive { applyNow() }
    }

    private func createSampleProfile() {
        var p = Profile(name: "Example: Google via local proxy")
        var r = Rule()
        r.name = "Google ranges"
        r.targets = "142.250.0.0/15\n172.217.0.0/16\n216.58.192.0 - 216.58.223.255\n8.8.8.8\n*.google.com"
        p.rules = [r]
        profiles = [p]
        selection = .profile(p.id)
    }

    /// Adds observed IP targets from the read-only Connections screen into a new or existing profile
    func addRule(named name: String, targets: [String], to profileID: UUID?) {
        var r = Rule()
        r.name = name
        r.targets = targets.joined(separator: "\n")
        r.action = .direct
        r.enabled = false
        let id = profileID ?? addProfile()
        if profileID == nil { update(id) { $0.name = name; $0.rules = [] } }
        update(id) { $0.rules.append(r) }
        selection = .profile(id)
        addLog("Added the rule “\(name)” with \(targets.count) destination\(targets.count == 1 ? "" : "s")")
    }

    func addExceptions(_ targets: [String], to profileID: UUID, source: String) {
        update(profileID) { p in
            let existing = Set(p.parsedExcludes.map { $0.raw.lowercased() })
            let new = targets.filter { !existing.contains($0.lowercased()) }
            guard !new.isEmpty else { return }
            p.excludes += (p.excludes.isEmpty || p.excludes.hasSuffix("\n") ? "" : "\n")
                + "# \(source)\n" + new.joined(separator: "\n")
        }
        selection = .profile(profileID)
        addLog("Added \(targets.count) destination\(targets.count == 1 ? "" : "s") of \(source) to the exceptions")
    }

    /// Turns manually configured system proxy settings into a profile
    func importProfile(from st: ServiceStatus) {
        var p = Profile(name: "Imported from \(st.name)")
        p.services = [st.name]
        p.followPrimary = false
        let bypass = st.bypass.joined(separator: "\n")
        if !bypass.isEmpty {
            var r = Rule()
            r.name = "Bypassed hosts"
            r.action = .direct
            r.targets = bypass
            p.rules.append(r)
        }
        func proxyRule(_ name: String, _ kind: ProxyKind, _ ep: ProxyEndpoint) -> Rule {
            var r = Rule()
            r.name = name
            r.targets = "*"
            r.proxyKind = kind
            r.proxyHost = ep.host
            r.proxyPort = ep.port
            return r
        }
        if let h = st.http ?? st.https { p.rules.append(proxyRule("All traffic", .http, h)) }
        else if let s = st.socks { p.rules.append(proxyRule("All traffic", .socks5, s)) }
        profiles.append(p)
        selection = .profile(p.id)
        addLog("Imported the proxy settings of \(st.name) as a new profile")
    }

    // MARK: - Applying

    private var hasActiveInterfaceRules: Bool {
        profiles.contains { p in p.isActive && p.rules.contains { $0.enabled && $0.usesInterface } }
    }

    private var watchedInterfaceNames: Set<String> {
        var set = Set(runtime.appliedRoutes.map(\.interface))
        for p in profiles where p.isActive {
            for r in p.rules where r.enabled && r.usesInterface {
                set.insert(r.outInterface.trimmingCharacters(in: .whitespaces))
            }
        }
        return set
    }

    private func profilesChanged() {
        guard !isLoading else { return }
        scheduleSave()
        applyDebounce?.cancel()
        applyDebounce = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            enqueueApply(routes: false)
        }
    }

    /// Apply PAC and routes now (uses Touch ID if helper is installed, otherwise admin password)
    func applyNow(force: Bool = false) {
        applyDebounce?.cancel()
        enqueueApply(routes: true, force: force, allowSilent: false)
    }

    private func enqueueApply(routes: Bool, force: Bool = false, allowSilent: Bool = false) {
        let previous = applyChain
        applyChain = Task {
            await previous?.value
            await performApply(routes: routes, force: force, allowSilent: allowSilent)
        }
    }

    func pacPath(for service: String) -> String {
        let slug = service.lowercased().unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? String($0) : "-" }
            .joined()
        return "/pac/\(slug).pac"
    }

    func appliesTo(_ p: Profile, service: String) -> Bool {
        p.services.contains(service) || (p.followPrimary && primaryService?.name == service)
    }

    func pacContent(for service: String) -> String? {
        let ps = profiles.filter { $0.isActive && appliesTo($0, service: service) }
        return ps.isEmpty ? nil : PACGenerator.generate(profiles: ps, title: service)
    }

    private func performApply(routes includeRoutes: Bool, force: Bool, allowSilent: Bool) async {
        guard !isShuttingDown else { return }
        busy = true
        defer { busy = false }
        if services.isEmpty { await refreshStatus() }

        // 1) PAC content per network service
        var desired: [String: String] = [:]
        for st in services {
            if let pac = pacContent(for: st.name) { desired[st.name] = pac }
        }
        var files: [String: String] = [:]
        for (svc, pac) in desired { files[pacPath(for: svc)] = pac }
        server.update(files)

        // 2) Auto-proxy updates via networksetup (unprivileged first, Touch ID helper / fallback if needed)
        var proxyChanges: [HelperProxyChange] = []
        var pendingOriginals = runtime.originals
        var pendingAppliedPAC = appliedPAC

        for svc in desired.keys.sorted() {
            let st = services.first { $0.name == svc }
            let url = pacBaseURL + pacPath(for: svc)
            let pointsToUs = (st?.autoProxyEnabled ?? false) && (st?.autoProxyURL.hasPrefix(url) ?? false)
            if !force && pointsToUs && appliedPAC[svc] == desired[svc] { continue }

            if pendingOriginals[svc] == nil {
                let ours = st?.autoProxyURL.hasPrefix("http://127.0.0.1:") == true && st?.autoProxyURL.contains("/pac/") == true
                pendingOriginals[svc] = ours
                    ? .init(url: "", enabled: false)
                    : .init(url: st?.autoProxyURL ?? "", enabled: st?.autoProxyEnabled ?? false)
            }
            revision += 1
            // ?v= busts macOS's PAC file cache
            proxyChanges.append(HelperProxyChange(service: svc, url: "\(url)?v=\(revision)", enabled: true))
            pendingAppliedPAC[svc] = desired[svc]
        }
        for svc in runtime.originals.keys.sorted() where desired[svc] == nil {
            let o = runtime.originals[svc]!
            proxyChanges.append(HelperProxyChange(service: svc, url: o.url.isEmpty ? nil : o.url, enabled: o.enabled))
            pendingOriginals[svc] = nil
            pendingAppliedPAC[svc] = nil
        }

        var didChangeSystem = false
        if !proxyChanges.isEmpty {
            runtime.originals = pendingOriginals
            saveRuntime()
            let res = await privilege.applyAutoProxy(
                proxyChanges,
                reason: "update macOS proxy settings",
                graceMinutes: settings.touchIDGraceMinutes,
                allowSilent: allowSilent
            )
            if res.ok {
                appliedPAC = pendingAppliedPAC
                didChangeSystem = true
                for c in proxyChanges {
                    if desired[c.service] != nil {
                        addLog("\(c.service): proxy rules applied")
                    } else {
                        addLog("\(c.service): previous proxy settings restored")
                    }
                }
            } else if res.userCancelled {
                addLog("Proxy settings change was cancelled", error: true)
            } else if let msg = res.errorMessage {
                addLog("Could not change proxy settings: \(msg)", error: true)
            }
        }

        guard !isShuttingDown else { return }

        // 3) Routes — skip planning completely when no active rule uses an interface and no routes exist!
        if !hasActiveInterfaceRules && runtime.appliedRoutes.isEmpty {
            routeWarnings = []
            waitingInterfaces = []
            routesPending = false
            routeIssue = nil
            if didChangeSystem { await refreshStatus() }
            return
        }

        let active = profiles.filter(\.isActive)
        let snapshotInterfaces = allInterfaces
        let plan = await Task.detached {
            RoutePlanner.plan(active, allInterfaces: snapshotInterfaces)
        }.value
        guard !isShuttingDown else { return }

        routeWarnings = plan.warnings
        waitingInterfaces = plan.waitingInterfaces

        let want = Set(plan.routes)
        let have = Set(runtime.appliedRoutes)
        let toRemove = Array(have.subtracting(want))
        let toAdd = Array(force ? want : want.subtracting(have))
        let routesChanged = !toRemove.isEmpty || !toAdd.isEmpty

        if includeRoutes && routesChanged {
            let onlyRemoving = toAdd.isEmpty && !toRemove.isEmpty
            let reason = onlyRemoving
                ? "remove \(toRemove.count) system route\(toRemove.count == 1 ? "" : "s")"
                : "update system routes (\(toAdd.count) add, \(toRemove.count) remove)"
            let res = await privilege.applyRoutes(
                remove: toRemove,
                add: toAdd,
                reason: reason,
                graceMinutes: settings.touchIDGraceMinutes,
                allowSilent: allowSilent || onlyRemoving
            )
            if res.userCancelled {
                routesPending = true
                routeIssue = helperStatus == .available
                    ? "Touch ID / authentication was cancelled, so routes were not changed."
                    : "Administrator permission was not given, so routes were not changed."
                addLog("Route changes were cancelled", error: true)
            } else {
                // Record ONLY the routes that actually succeeded on the system
                var nextApplied = have
                for r in res.removed { nextApplied.remove(r) }
                for r in res.applied { nextApplied.insert(r) }
                let ordered = plan.routes.filter { nextApplied.contains($0) }
                    + nextApplied.filter { !plan.routes.contains($0) }
                runtime.appliedRoutes = ordered
                appliedRoutes = ordered
                saveRuntime()
                didChangeSystem = true

                if res.ok {
                    routesPending = false
                    routeIssue = nil
                    addLog("Routes updated: \(res.applied.count) added, \(res.removed.count) removed"
                           + (res.usedHelper ? " (via helper)" : ""))
                } else {
                    routesPending = true
                    let details = res.failed.map { "\($0.route.id): \($0.reason)" }.joined(separator: "; ")
                    let errMsg = [res.errorMessage, details.isEmpty ? nil : details].compactMap { $0 }.joined(separator: "; ")
                    routeIssue = "Some routes could not be applied: \(errMsg)"
                    addLog(routeIssue!, error: true)
                }
            }
        } else if includeRoutes && !routesChanged {
            routesPending = false
            routeIssue = nil
        } else {
            routesPending = routesChanged
        }

        if didChangeSystem { await refreshStatus() }
    }

    // MARK: - Dynamic Network & Interface Tracking

    private func currentNetworkSnapshot() -> NetworkSnapshot {
        var map: [String: NetworkSnapshot.InterfaceState] = [:]
        for i in allInterfaces {
            map[i.name] = .init(isUsable: i.isUsable, addresses: i.addresses.sorted())
        }
        return NetworkSnapshot(primaryService: primaryService?.name, interfaces: map)
    }

    private func networkChanged() {
        guard !isShuttingDown else { return }
        networkChangeTask?.cancel()
        networkChangeTask = Task {
            // Multiple events arrive while Wi-Fi / VPN settles; act once settled
            try? await Task.sleep(for: .seconds(1.0))
            guard !Task.isCancelled, !isShuttingDown else { return }

            let prev = lastNetworkSnapshot
            await refreshStatus()
            let now = currentNetworkSnapshot()
            lastNetworkSnapshot = now
            guard let prev else { return }

            let primaryChanged = now.primaryService != prev.primaryService
            if primaryChanged {
                addLog("Network in use is now \(now.primaryService ?? "none")")
            }

            // Detect interfaces referenced by active rules or applied routes coming up / going down / changing IP
            let watched = watchedInterfaceNames
            var interfaceCameUp: [String] = []
            var interfaceWentDown: [String] = []
            var interfaceChangedIP: [String] = []

            for name in watched {
                let was = prev.interfaces[name]
                let cur = now.interfaces[name]
                let wasUsable = was?.isUsable ?? false
                let curUsable = cur?.isUsable ?? false
                if !wasUsable && curUsable {
                    interfaceCameUp.append(name)
                } else if wasUsable && !curUsable {
                    interfaceWentDown.append(name)
                } else if curUsable && was?.addresses != cur?.addresses {
                    interfaceChangedIP.append(name)
                }
            }

            if !interfaceWentDown.isEmpty {
                addLog("Interface disconnected: \(interfaceWentDown.sorted().joined(separator: ", ")) — cleaning up its routes")
                // Removing dead routes via helper is silent so disconnected VPNs never leave black-hole routes
                let canSilent = helperStatus == .available
                enqueueApply(routes: canSilent, allowSilent: canSilent)
                return
            }

            if !interfaceCameUp.isEmpty || !interfaceChangedIP.isEmpty {
                let changed = (interfaceCameUp + interfaceChangedIP).sorted().joined(separator: ", ")
                addLog("Interface ready: \(changed)")
                if settings.autoApplyOnInterfaceChange && helperStatus == .available {
                    enqueueApply(routes: true, allowSilent: false)
                } else {
                    enqueueApply(routes: false)
                }
                return
            }

            if primaryChanged {
                enqueueApply(routes: false)
            }
        }
    }

    func refreshStatus() async {
        let (svcs, allIfs, eff, helper) = await Task.detached {
            (
                SystemReader.services(),
                Interfaces.all(),
                SystemReader.effectiveProxySummary(),
                PrivilegeManager.checkHelperStatus()
            )
        }.value

        services = svcs
        let enriched: [NetInterface] = allIfs.map { i in
            var copy = i
            copy.serviceName = svcs.first { $0.bsdName == i.name }?.name
            return copy
        }
        allInterfaces = enriched
        interfaces = enriched
            .filter { $0.isUp && ($0.isRunning || !$0.addresses.isEmpty) }
            .sorted { ($0.isUsable ? 0 : 1, $0.name) < ($1.isUsable ? 0 : 1, $1.name) }
        effectiveProxy = eff
        helperStatus = helper
    }

    // MARK: - Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                addLog("Could not change the launch-at-login setting: \(error.localizedDescription)", error: true)
            }
            objectWillChange.send()
        }
    }

    // MARK: - Persistence

    private func loadConfig() {
        guard let data = try? Data(contentsOf: Self.configURL) else { return }
        do {
            let cfg = try JSONDecoder().decode(ConfigFile.self, from: data)
            profiles = cfg.profiles
            settings = cfg.settings
            if cfg.version > ConfigFile.currentVersion {
                addLog("config.json was written by a newer version of the app; unknown settings are ignored", error: true)
            }
        } catch {
            configUnreadable = true
            let backup = Self.configURL.deletingPathExtension().appendingPathExtension("unreadable.json")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.copyItem(at: Self.configURL, to: backup)
            }
            addLog("config.json could not be read. It was left untouched (copy: \(backup.lastPathComponent)); changes made now will not be saved until it is fixed or removed.", error: true)
        }
    }

    private func loadRuntime() {
        guard let data = try? Data(contentsOf: Self.runtimeURL),
              let rt = try? JSONDecoder().decode(RuntimeState.self, from: data) else { return }
        runtime = rt
    }

    func saveRuntime() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(runtime) { try? data.write(to: Self.runtimeURL, options: .atomic) }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            flushSave()
        }
    }

    private func flushSave() {
        guard !configUnreadable else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(ConfigFile(profiles: profiles, settings: settings)) {
            try? data.write(to: Self.configURL, options: .atomic)
        }
    }

    func ruleLabel(_ ruleID: UUID) -> String {
        for p in profiles {
            if let i = p.rules.firstIndex(where: { $0.id == ruleID }) {
                let r = p.rules[i]
                return "\(p.name) / \(r.name.isEmpty ? "rule #\(i + 1)" : r.name)"
            }
        }
        return "Rule"
    }

    func addLog(_ text: String, error: Bool = false) {
        log.append(LogLine(text: text, isError: error))
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }
}
