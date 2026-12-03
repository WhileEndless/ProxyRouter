# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
uses [Semantic Versioning](https://semver.org/).

## [0.3.0] - 2026-12-03

### Added
- **Touch ID / Apple Watch authentication**: a strictly allowlisted `ProxyRouterHelper`
  LaunchDaemon paired with macOS `LocalAuthentication` (`LAContext`) replaces repeated
  administrator password prompts, with configurable grace periods in Settings and automatic
  fallback when the helper is not installed.
- **`Makefile`** with `make install`, `make uninstall`, `make build`, `make test`, and
  `make clean` for one-command installation to `/Applications/ProxyRouter.app` plus helper setup.
- **Smart missing-interface handling & event-driven tracking**: replaced primary-only
  `NWPathMonitor` checks with `SCDynamicStore` interface/link notifications. Disconnected,
  down, no-IP, or gateway-less interfaces are skipped safely (with a waiting indicator)
  instead of failing or black-holing traffic, stale routes are cleaned up on disconnect,
  and routes re-apply when interfaces come back online.
- **Lightweight, on-demand Connections inspector**: shows open TCP/UDP connections, owning
  app, outbound interface, and rule evaluation — runs only while the screen is open (0% CPU
  in the background) and lets you copy or add observed IPs / `/24` subnets to rules.
- **Manual proxy conflict detection** in Status and Profile Editor when a managed network
  service also has a manual HTTP/HTTPS/SOCKS proxy enabled.
- **Automated unit test suite** (`ProxyRouterTests`) covering IPv4/CIDR math, target parsing,
  PAC/Evaluator parity, missing/down interface route planning, helper validation security,
  and backward-compatible config decoding.

### Fixed
- **Eliminated intermittent high CPU usage**: removed continuous background socket scanning,
  per-connection process-table scans, unused `AppGateway` / `Interception` / `BundleHosts`
  subsystems, and redundant route/DNS planning on non-routing edits; added app icon caching
  and PAC server connection timeouts.
- **Fixed missing interface dead-code bug** in `RoutePlanner` where absent interfaces were
  never detected because `Interfaces.list()` pre-filtered down interfaces.
- **Fixed route priority and error reporting**: routes now follow the same top-to-bottom
  first-match priority as PAC rules, route errors are no longer swallowed by `/dev/null`,
  and only routes that actually succeeded are recorded as applied.
- **Zero-subprocess gateway detection**: reads interface routers from `SCDynamicStore` first
  before falling back to `/sbin/route`.

## [0.2.0] - 2026-09-25

### Added
- "Out through" interface on every rule. Direct rules route their destinations through it;
  proxy rules route their destinations too (so a proxy running on this Mac connects to them
  through that interface) and, for a remote proxy, the proxy server as well.
- Per-profile **Exceptions** list: matching destinations skip the profile in the PAC file, in
  the Test screen and when routes are built; excluded IP ranges are cut out of route ranges.
- **Network in use** option (on by default, also for existing profiles): proxy rules are
  applied to whichever network macOS is using and follow it when the network changes. Fixed
  networks can still be added on top.
- Warning in the profile editor when "Network in use" is off and the network macOS is using
  is not selected.
- Route problems are shown under the rule they belong to; pending route changes can be applied
  from the profile editor.
- Picking an interface or switching a routed rule on/off in an active profile applies the
  routes right away. If the password prompt is cancelled, a persistent warning with a
  **Try Again** button is shown in the editor, sidebar, toolbar and menu bar.

### Changed
- "Route via interface" is no longer a separate action; existing rules become Direct rules with
  an "Out through" interface. Configurations are migrated automatically.
- Redesigned rule editor: labelled rows, gateway moved under a disclosure arrow; the list of
  specific networks is collapsed by default.
- Routes of profiles that are active at launch are applied right away instead of waiting as
  pending changes.

## [0.1.0] - 2026-09-23

First public release.

### Added
- Menu bar app with profiles that can be turned on and off individually.
- Rules matching CIDRs, IP ranges, single IPs, exact host names, domains with subdomains,
  wildcards and "everything".
- Actions: HTTP / HTTPS / SOCKS5 / SOCKS4 proxy (each rule with its own server), direct
  connection, and routing through a chosen network interface.
- Per-network application of proxy rules through a generated PAC file served on 127.0.0.1.
- Current Status screen showing the system's proxy settings, each network's settings,
  routes, interfaces and an activity log; manual proxy settings can be imported as a profile.
- Test screen that shows which profile and rule would handle an address.
- Automatic restore of the original settings when a profile is turned off or the app quits,
  including termination by signal, with crash recovery on the next launch.
- Tolerant configuration loading so user data survives app updates.
- About window and version information.

[0.3.0]: https://github.com/WhileEndless/ProxyRouter/releases/tag/v0.3.0
[0.2.0]: https://github.com/WhileEndless/ProxyRouter/releases/tag/v0.2.0
[0.1.0]: https://github.com/WhileEndless/ProxyRouter/releases/tag/v0.1.0
