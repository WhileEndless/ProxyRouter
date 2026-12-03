# Contributing to ProxyRouter

Thanks for taking the time to help. This document explains how the project is organised
and what is expected from a change.

## Development setup

- macOS 14 or later
- Xcode 15 or later (or the matching command line tools), Swift 5.9+

```sh
git clone https://github.com/WhileEndless/ProxyRouter.git
cd ProxyRouter
make test       # build & run automated unit tests
make build      # release build -> build/ProxyRouter.app
make install    # install /Applications/ProxyRouter.app + Touch ID helper & launch
```

There is no Xcode project; the app is a plain Swift package. `build.sh` wraps the release
binaries into an `.app` bundle with `Resources/Info.plist`, strips debug symbols, and signs
ad hoc.

## Code layout

| Path | Responsibility |
|---|---|
| `Sources/ProxyRouterShared/HelperProtocol.swift` | Shared IPv4 helpers, strict helper IPC types & validation |
| `Sources/ProxyRouterHelper/main.swift` | Minimal root LaunchDaemon for validated `route` / `networksetup` operations |
| `Sources/ProxyRouter/ProxyRouterApp.swift` | App entry point, menu bar menu, signal handling |
| `Sources/ProxyRouter/AppModel.swift` | State, persistence, applying and restoring settings |
| `Sources/ProxyRouter/PrivilegeManager.swift` | Touch ID (`LAContext`) + helper client with admin prompt fallback |
| `Sources/ProxyRouter/Models.swift` | Profiles, rules, target parsing, tolerant decoding |
| `Sources/ProxyRouter/PAC.swift` | PAC generation, local PAC server, test evaluator |
| `Sources/ProxyRouter/Routes.swift` | Route planning with missing/down interface handling |
| `Sources/ProxyRouter/System.swift` | DNS, interfaces, `SCDynamicStore` watcher, SystemConfiguration access |
| `Sources/ProxyRouter/Connections.swift` | Lightweight on-demand `libproc` socket inspector (0% idle CPU) |
| `Sources/ProxyRouter/AppInfo.swift` | Name, version, license and About window |
| `Sources/ProxyRouter/Views/` | SwiftUI screens |
| `Tests/ProxyRouterTests/` | Automated unit tests |

## Guidelines

### Never lose user data
- The configuration file belongs to the user. Never overwrite it with defaults.
- New fields must have defaults and be decoded with `c.value(.key, default)` in the
  `init(from:)` extensions in `Models.swift`, so older files keep loading.
- When a field changes meaning, write it under a new key and read the old keys through a
  separate container (see `Rule.LegacyKeys`), so old files are migrated instead of misread.
- The example profile is only created on the very first launch.

### Always be able to undo system changes
- Every change to system settings must be recorded in `RuntimeState` **before** it is made,
  so it can be restored on quit, after a signal, or after a crash on the next launch.
- Only record routes that actually succeeded on the system.
- Only touch the networks the user selected. Never change settings globally.

### Keep the helper minimal and safe
- `ProxyRouterHelper` must never execute arbitrary shell strings. Every parameter must be
  strictly validated and passed directly via `Process.arguments`.

### Keep the PAC file and the test screen in sync
- `PACGenerator` and `Evaluator` implement the same matching rules. Change both together
  and verify with unit tests (`make test`) and the Test screen.

### Privacy
- Do not commit personal data: local paths, host names, internal IP ranges, company or
  customer names, credentials. Use documentation ranges (`192.0.2.0/24`,
  `198.51.100.0/24`, `203.0.113.0/24`) or well-known public addresses in examples.

## Testing a change

1. Run `make test` and confirm all unit tests pass without compiler warnings.
2. Run `make build` (or `make install`) and confirm the release app bundle builds cleanly.
3. Verify proxy activation on **Current Status** and test matching on **Test an Address**.
4. Verify quitting restores previous proxy settings and removes added routes.

## License

By contributing you agree that your contributions are licensed under the
GNU Affero General Public License v3.0, the same license as the project.
