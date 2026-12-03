import SwiftUI
import AppKit
import ProxyRouterShared

/// Lightweight, read-only, on-demand connection inspector.
/// Scans ONLY while this screen is visible; stops immediately on disappear so idle CPU stays at 0%.
struct ConnectionsView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var monitor: ConnectionMonitor
    @State private var search = ""
    @State private var protoFilter: NetProto?
    @State private var onlyActive = true
    @State private var expanded: Set<String> = []
    @State private var addSheet: AppConnections?

    var body: some View {
        let activeProfiles = model.profiles.filter(\.isActive)
        Form {
            Section {
                HStack {
                    TextField("Search", text: $search, prompt: Text("App, IP address or host name"))
                    Picker("Protocol", selection: $protoFilter) {
                        Text("TCP + UDP").tag(NetProto?.none)
                        ForEach(NetProto.allCases, id: \.self) { Text($0.rawValue).tag(NetProto?.some($0)) }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    Toggle("Open now", isOn: $onlyActive)
                }
            } header: {
                Text("Active app connections (read-only)")
            } footer: {
                Text("Scans your open TCP and UDP sockets every 3 seconds ONLY while this screen is open (0% CPU in the background). Use it to see which IP and interface an app uses, then copy or add IPs to a profile rule.")
            }

            if visibleApps.isEmpty {
                Section {
                    Text(monitor.running ? "No matching connections seen yet." : "Scanning is paused.")
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(visibleApps) { app in
                let dests = destinations(of: app)
                Section {
                    DisclosureGroup(isExpanded: Binding(
                        get: { expanded.contains(app.id) },
                        set: { if $0 { expanded.insert(app.id) } else { expanded.remove(app.id) } }
                    )) {
                        if dests.isEmpty {
                            Text("Only connected locally (ports: \(app.loopbackPorts.sorted().map(String.init).joined(separator: ", "))) — e.g. a local proxy or helper.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(dests) { d in
                            DestinationRow(
                                d: d,
                                name: monitor.names[d.ip],
                                outcome: outcome(d, activeProfiles)
                            )
                        }
                    } label: {
                        AppHeader(
                            app: app,
                            visibleCount: dests.count,
                            onAddIPs: { addSheet = app }
                        )
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Connections")
        .toolbar {
            ToolbarItemGroup {
                Button { monitor.refreshOnce() } label: {
                    Label("Refresh", systemImage: "arrow.triangle.2.circlepath")
                }
                .help("Scan connections once right now")
                Button { monitor.running ? monitor.pause() : monitor.resume() } label: {
                    Label(monitor.running ? "Pause" : "Resume",
                          systemImage: monitor.running ? "pause.circle" : "play.circle")
                }
                .help(monitor.running ? "Pause scanning" : "Resume scanning")
                Button { monitor.clear() } label: { Label("Clear", systemImage: "trash") }
                    .help("Clear this list")
            }
        }
        .onAppear { monitor.startIfNotPaused() }
        .onDisappear { monitor.stop() }
        .sheet(item: $addSheet) { app in
            AddIPsSheet(app: app).environmentObject(model)
        }
    }

    private var visibleApps: [AppConnections] {
        monitor.apps.values
            .filter { !destinations(of: $0).isEmpty || showsLocalOnly($0) }
            .sorted { $0.lastSeen > $1.lastSeen }
    }

    private func showsLocalOnly(_ app: AppConnections) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return !app.loopbackPorts.isEmpty && protoFilter != .udp
            && (q.isEmpty || app.app.name.lowercased().contains(q) || app.app.key.contains(q))
    }

    private func destinations(of app: AppConnections) -> [Destination] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let appMatches = q.isEmpty || app.app.name.lowercased().contains(q) || app.app.key.contains(q)
        return app.destinations.values
            .filter { protoFilter == nil || $0.proto == protoFilter }
            .filter { !onlyActive || $0.active }
            .filter { d in appMatches || d.ip.contains(q) || (monitor.names[d.ip]?.lowercased().contains(q) ?? false) }
            .sorted { ($0.active ? 0 : 1, $0.ip, $0.port) < ($1.active ? 0 : 1, $1.ip, $1.port) }
    }

    private func outcome(_ d: Destination, _ active: [Profile]) -> String {
        guard d.isIPv4 else { return "IPv6" }
        let e = Evaluator.evaluate(input: d.ip, profiles: active, dnsLookup: { _ in [] })
        if let profile = e.profileName { return "\(profile): \(e.action)" }
        if !e.excludedBy.isEmpty { return "excluded → direct" }
        return "direct"
    }
}

private struct AppHeader: View {
    let app: AppConnections
    let visibleCount: Int
    let onAddIPs: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: IconCache.icon(forPath: app.app.path))
                .resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.app.name).fontWeight(.medium)
                Text(app.app.bundleID ?? app.app.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text("\(visibleCount) address\(visibleCount == 1 ? "" : "es")" + (app.activeCount > 0 ? " · \(app.activeCount) open" : ""))
                .font(.caption).foregroundStyle(.secondary)
            if visibleCount > 0 {
                Button("Add IPs…", action: onAddIPs)
                    .controlSize(.small)
            }
        }
    }
}

private struct DestinationRow: View {
    let d: Destination
    let name: String?
    let outcome: String

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(d.active ? Color.green : Color.secondary.opacity(0.4)).frame(width: 7, height: 7)
                .help(d.active ? "Open right now" : "Seen \(d.lastSeen.formatted(date: .omitted, time: .standard))")
            Text(d.proto.rawValue)
                .font(.caption2.monospaced().bold())
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(d.proto == .udp ? Color.orange.opacity(0.2) : Color.blue.opacity(0.15), in: .rect(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 1) {
                Text("\(d.isIPv4 ? d.ip : "[\(d.ip)]"):\(String(d.port))").font(.system(.body, design: .monospaced))
                if let name { Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            .textSelection(.enabled)
            Spacer()
            if let i = d.interface {
                Badge("via \(i)", color: .teal).help("Leaves this Mac through \(i)")
            }
            Text(outcome).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contextMenu {
            Button("Copy IP (\(d.ip))") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(d.ip, forType: .string)
            }
        }
    }
}

private struct AddIPsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let app: AppConnections

    enum Kind: String, CaseIterable {
        case rule = "Add as Rule"
        case exception = "Add to Exceptions"
    }

    @State private var kind: Kind = .rule
    @State private var widen = false
    @State private var profileID: UUID?
    @State private var selected: Set<String> = []

    private var ipv4: [String] {
        Array(Set(app.destinations.values.filter(\.isIPv4).map(\.ip))).sorted {
            (IPv4.parse($0) ?? 0) < (IPv4.parse($1) ?? 0)
        }
    }

    private var targets: [String] {
        let ips = ipv4.filter(selected.contains).compactMap(IPv4.parse)
        let bits = widen ? 24 : 32
        let mask: UInt32 = bits >= 32 ? ~0 : ~UInt32(0) << UInt32(32 - bits)
        let nets = Set(ips.map { $0 & mask }).sorted()
        return nets.map { bits == 32 ? IPv4.format($0) : "\(IPv4.format($0))/\(bits)" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: IconCache.icon(forPath: app.app.path)).resizable().frame(width: 28, height: 28)
                Text(app.app.name).font(.headline)
            }
            Picker("", selection: $kind) {
                ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()

            Picker("Profile", selection: $profileID) {
                if kind == .rule { Text("New profile").tag(UUID?.none) }
                ForEach(model.profiles) { Text($0.name.isEmpty ? "Untitled" : $0.name).tag(UUID?.some($0.id)) }
            }

            List(ipv4, id: \.self) { ip in
                Toggle(isOn: Binding(get: { selected.contains(ip) },
                                     set: { if $0 { selected.insert(ip) } else { selected.remove(ip) } })) {
                    Text(ip).font(.system(.body, design: .monospaced))
                }
            }
            .frame(minHeight: 160)

            Toggle("Widen selected IPs to /24 subnets", isOn: $widen)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    switch kind {
                    case .rule: model.addRule(named: app.app.name, targets: targets, to: profileID)
                    case .exception: if let id = profileID { model.addExceptions(targets, to: id, source: app.app.name) }
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(targets.isEmpty || (kind == .exception && profileID == nil))
            }
        }
        .padding(20)
        .frame(width: 460, height: 420)
        .onAppear {
            selected = Set(ipv4)
            if case .profile(let id) = model.selection { profileID = id }
            else if let first = model.profiles.first(where: \.isActive) { profileID = first.id }
        }
        .onChange(of: kind) { _, k in
            if k == .exception && profileID == nil { profileID = model.profiles.first?.id }
        }
    }
}
