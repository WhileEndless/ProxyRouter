# ProxyRouter

A macOS menu bar app that decides, **per destination**, where network traffic goes:
through a specific proxy, straight to the internet, or out of a specific network interface.

Rules are grouped into **profiles** that you switch on and off from the menu bar. Proxy
settings follow the network you are connected to, interface routes automatically adapt when
VPNs or adapters connect and disconnect, and everything is restored cleanly when a profile
is turned off or the app quits.

- Send `198.51.100.0/24` through a SOCKS5 proxy, `*.example.com` through an HTTP proxy, and
  everything else directly.
- Force an IP range or host out of a VPN tunnel or a second network adapter — directly, or
  through a proxy running on your Mac.
- Authenticate route changes with **Touch ID / Apple Watch** instead of typing your
  administrator password (installed automatically via `make install`).
- Keep specific addresses out of a profile with an exception list.
- Inspect active per-app connections on demand (0% background CPU when closed).

Current version: **0.3.0** — see the [changelog](CHANGELOG.md).

---

## Requirements

- macOS 14 (Sonoma) or later
- Xcode 15+ or Xcode Command Line Tools (Swift 5.9+)
- An administrator account for `make install` and for rules with an "Out through" interface

## Installation

Clone the repository and run `make install`:

```sh
git clone https://github.com/WhileEndless/ProxyRouter.git
cd ProxyRouter
make install
```

`make install` builds the release app, installs `/Applications/ProxyRouter.app`, installs
the small Touch ID privileged helper daemon, and launches ProxyRouter in your menu bar.

Other targets:

```sh
make build      # Build build/ProxyRouter.app without installing
make test       # Run unit tests
make uninstall  # Quit app, remove /Applications/ProxyRouter.app and the helper daemon
make clean      # Remove build artifacts
```

You can also run `open build/ProxyRouter.app` directly without installing the helper daemon;
in that mode route changes fall back to the standard macOS administrator password prompt.

## Quick start

1. Click the menu bar icon → **Edit Profiles…**.
2. On first launch an example profile, *Example: Google via local proxy*, is created. Edit it
   or create your own profile with **+**.
3. Leave **Network in use** on under **Proxy settings are applied to** so proxy rules follow
   whichever network macOS is using.
4. Add or edit rules: enter destinations, choose **Proxy** or **Direct**, and optionally pick
   an interface under **Out through**.
5. Turn the profile on with its switch — in the sidebar, in the editor, or from the menu bar.
6. Open **Test an Address** to confirm which profile and rule handle any URL or IP.

## User guide

### Profiles & Exceptions

- Several profiles can be active at once. Drag profiles in the sidebar to change priority:
  **higher profiles win** when rules overlap.
- **Exceptions** is a per-profile exclude list using the same syntax as rules. Matching
  destinations skip every rule of the profile and fall through to the next active profile, or
  connect directly. Excluded IP ranges are cut out of routed CIDR blocks.

### Rules & Destination syntax

Rules are evaluated **top to bottom** and the **first match wins** (for both PAC proxy rules
and interface routes). Enter one destination per line (or comma-separated). Text after `#`
is a comment.

| You write | Matches |
|---|---|
| `198.51.100.0/24` | Any IP in the CIDR block |
| `192.0.2.1 - 192.0.2.50` | Any IP in the inclusive range (`–` and `—` also work) |
| `203.0.113.5` | That single IP |
| `api.example.com` | Exactly that host name |
| `*.example.com` or `.example.com` | `example.com` **and** every subdomain |
| `*cdn*`, `api-?.example.com` | Wildcards: `*` any text, `?` one character |
| `*` | Everything |

### Actions

- **Proxy** — HTTP, HTTPS, SOCKS5, or SOCKS4. Each rule has its own proxy server and optional
  *Connect directly if the proxy is unreachable* fallback.
- **Direct** — Connect without a proxy. Place above a broader Proxy rule to create exceptions.

### Out through (interface)

Every rule can route its traffic out of a specific network interface (e.g. a VPN tunnel
`utun…` or a second adapter `en…`):

| Action | Routed through the interface |
|---|---|
| Direct | The rule's destinations |
| Local proxy (`127.x.x.x`, `localhost`) | The rule's destinations (so the local proxy's outbound connections leave through that interface) |
| Remote proxy | The proxy server **and** the rule's destinations |

**Missing or disconnected interfaces:**
- If an interface is not connected, down, has no IPv4 address, or (for non-VPN adapters) has
  no gateway yet, ProxyRouter **skips that rule safely** instead of failing the batch or
  black-holing traffic, and marks it as waiting.
- ProxyRouter watches macOS SystemConfiguration events (`SCDynamicStore`, 0% idle CPU). When
  a watched interface disconnects, its stale routes are cleaned up; when it comes back up,
  its routes are applied automatically.

### Touch ID Authentication

When installed with `make install`, ProxyRouter installs a minimal LaunchDaemon
(`/Library/PrivilegedHelperTools/io.github.whileendless.proxyrouter.helper`).

- The helper listens on a root/admin-only Unix domain socket, verifies peer credentials and
  executable path, and **never executes shell commands** — it only accepts strictly validated
  `/sbin/route` and `/usr/sbin/networksetup` operations.
- Before applying changes, ProxyRouter prompts you with macOS **Touch ID / Apple Watch**
  (with configurable re-authentication interval in **Settings**).

### Connections (On-Demand Inspector)

The **Connections** screen lists open TCP and UDP connections per app along with the
outbound interface (`via en0`, `via utun4`) and how active rules evaluate each IPv4 address.

- Scanning runs **only while the Connections screen is open** and stops immediately when you
  switch tabs or close the window (0% background CPU).
- Use **Add IPs…** or right-click any address to copy an IP or add selected IPs / `/24`
  subnets into a profile rule or exception.

### Current Status & Test an Address

- **Current Status** displays the effective macOS proxy configuration, per-network settings
  (including warnings if a manual proxy conflicts with PAC), applied routes, interface
  readiness, full `netstat` table, and activity log.
- **Test an Address** runs the exact same evaluation logic as the generated PAC file.

## Data and privacy

- Configuration: `~/Library/Application Support/ProxyRouter/config.json`
- Runtime restore state: `~/Library/Application Support/ProxyRouter/runtime.json`
- ProxyRouter has no telemetry, no analytics, and makes no network connections other than
  DNS resolution for your own rules (and downloading a PAC file if you click *Show PAC File*).

## Uninstalling

```sh
make uninstall
```

Optionally remove `~/Library/Application Support/ProxyRouter/`.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Copyright © 2026 WhileEndless. Licensed under the GNU Affero General Public License v3.0
([LICENSE](LICENSE)).
