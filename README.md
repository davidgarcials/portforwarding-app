<p align="center">
  <img src="Resources/logo.svg" alt="PortForwarding App" width="200"/>
</p>

<h1 align="center">PortForwarding App</h1>

<p align="center">
  A native macOS menu bar application for managing <code>kubectl port-forward</code> connections.<br/>
  Start, stop, and monitor multiple port forwards from a single interface instead of juggling terminal windows.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-lightgrey?style=for-the-badge&logo=apple" alt="macOS 14+"/>
  &nbsp;
  <img src="https://img.shields.io/github/v/release/davidgarcials/portforwarding-app?style=for-the-badge" alt="Latest Release"/>
</p>

> **Quick install:** Run this in Terminal:
> ```bash
> curl -sL https://github.com/davidgarcials/portforwarding-app/releases/latest/download/PortForwarding.app.zip -o /tmp/pf.zip \
>   && unzip -o /tmp/pf.zip -d /tmp/pf > /dev/null \
>   && rm -rf /Applications/PortForwarding.app \
>   && mv /tmp/pf/PortForwarding.app /Applications/ \
>   && xattr -cr /Applications/PortForwarding.app \
>   && rm -rf /tmp/pf /tmp/pf.zip \
>   && open /Applications/PortForwarding.app
> ```

---

## Screenshots

### Menu bar icon
The app lives in the macOS menu bar as a minimal icon, always accessible.

<p align="center">
  <img src="Resources/screenshots/menubar-icon.png" alt="Menu bar icon" width="600"/>
</p>

### Quick access popover
Click the menu bar icon to see all your port forwards at a glance with live status indicators and start/stop controls.

<p align="center">
  <img src="Resources/screenshots/menubar-popover.png" alt="Menu bar popover" width="400"/>
</p>

### Settings window
Manage all your port forward configurations — connect, disconnect, edit, or delete entries. Use **Connect All** to start everything at once.

<p align="center">
  <img src="Resources/screenshots/settings-window.png" alt="Settings window" width="700"/>
</p>

### Add forward
Add new forwards by browsing namespaces and services directly from your cluster — no manual typing needed.

<p align="center">
  <img src="Resources/screenshots/add-forward.png" alt="Add forward form" width="500"/>
</p>

---

## Features

- **Workspace-based configuration** — each workspace folder has its own `.portforwards.json`, add multiple workspaces via folder picker
- **Menu bar popover** with status dots (green/yellow/red/gray) and per-forward start/stop controls, grouped by workspace
- **Settings window** for managing workspaces and port forward configurations
- **Kubectl discovery** — add new forwards by browsing namespaces, services, and ports directly from your cluster
- **Service port details** — see available ports with type (grpc, http, metrics) and target port info
- **Connect All** launches all enabled forwards sequentially across all workspaces
- **Per-workspace connect/disconnect** — start or stop all forwards in a single workspace
- **Port conflict detection** prevents starting two forwards on the same local port
- **Startup detection** checks which ports are already listening and initializes state accordingly
- **Health monitoring** polls ports every 10 seconds to detect dropped connections and external changes
- **Process death detection** updates the UI immediately when a kubectl process exits unexpectedly
- **Auto-reconnect (opt-in, off by default)** — when enabled in Settings, a forward that drops after being connected is retried automatically (bounded retries, waits for re-authentication)
- **Refresh workspace** — reload a workspace's `.portforwards.json` from disk after editing it by hand, without restarting the app. Live connections survive the refresh; entries removed from the file are stopped
- **Hand-writable config** — `id`, `enabled` and `sortOrder` are optional in `.portforwards.json`; a five-field entry is enough. Decode errors name the offending entry and field
- **Reveal in Finder** — click a workspace path in Settings to open its `.portforwards.json` in Finder

## Requirements

- macOS 14+
- `kubectl` available in PATH
- A configured kubeconfig with access to your clusters

## Build

```bash
# Run tests
make test

# Build the .app bundle
make bundle

# Build and launch
make run

# Clean
make clean
```

The app bundle is created at `build/PortForwarding.app`. Copy it to `/Applications` or run it from anywhere.

## Usage

1. **Launch** the app — a custom icon appears in the menu bar
2. **Add workspaces** via the gear icon → Settings → Add Workspace, selecting folders that contain (or will contain) `.portforwards.json`
3. **Click** the menu bar icon to see all configured forwards grouped by workspace with their connection status
4. **Start/stop** individual forwards with the play/stop buttons, or use **Connect All** / **Disconnect All**
5. **Add forwards** per workspace via the **+** button on each workspace header, which discovers namespaces and services from your cluster
6. **Import forwards** — click the ↓ button on a workspace header to import forwards from a configuration file (any name, as long as the content follows the `.portforwards.json` format). Duplicate local ports are skipped automatically.
7. **Monitor** — the app checks port health every 10 seconds and updates status automatically

### Status indicators

| Color  | Meaning |
|--------|---------|
| Green  | Connected and port is responding |
| Yellow | Connecting / waiting for readiness |
| Gray   | Idle / stopped |
| Red    | Failed or disconnected |

## Configuration

### App config

Workspace paths are stored in:

```
~/Library/Application Support/PortForwardingApp/config.json
```

This file also holds the `autoReconnect` flag (off by default), toggled from the Settings window.

### Per-workspace config

Each workspace folder contains a `.portforwards.json` file with the forward entries for that workspace:

```
<workspace-folder>/.portforwards.json
```

Each entry defines:

| Field | Description |
|-------|-------------|
| `name` | Human-readable label (e.g. `pf-my-api`) |
| `service` | Kubernetes service name |
| `namespace` | Kubernetes namespace |
| `localPort` | Port on localhost |
| `remotePort` | Port on the service |
| `enabled` | Included in "Connect All" |
| `sortOrder` | Launch order for sequential connect |

Example `.portforwards.json`:

```json
{
  "forwards": [
    {
      "name": "pf-my-api",
      "service": "my-api",
      "namespace": "my-namespace",
      "localPort": 3010,
      "remotePort": 80,
      "enabled": true,
      "sortOrder": 0
    }
  ]
}
```

### Sharing and importing configurations

To share your port forward setup with a teammate:

1. Send them the `.portforwards.json` file from your workspace folder (the file can be renamed to anything)
2. The recipient opens **Settings**, finds the target workspace, and clicks the **↓** (import) button
3. Select the received file — forwards are merged into the workspace, skipping any with duplicate local ports
4. UUIDs are regenerated on import, so the same file can be imported safely into multiple workspaces

You can also commit `.portforwards.json` to your project repository so the whole team shares the same configuration. When a teammate clones the repo and adds the folder as a workspace, the forwards are loaded automatically.

## Architecture

```
Sources/
├── App/              # SwiftUI views (@main, MenuBarView, SettingsView)
├── Domain/           # Business logic (ForwardManager, ConfigStore, PortForward, KubectlDiscovery)
└── Process/          # Child process management (ProcessRunner)
```

| Component | Responsibility |
|-----------|----------------|
| **ForwardManager** | Central `ObservableObject` — owns state, orchestrates connections, runs health checks |
| **ProcessRunner** | Wraps `Foundation.Process`, detects readiness via stdout marker (`Forwarding from`), reports process death |
| **ConfigStore** | JSON persistence with atomic writes to `~/Library/Application Support/` |
| **KubectlDiscovery** | Fetches namespaces and services from kubectl for the add-forward form |
| **PortChecker** | TCP probe on local ports to detect existing connections |

## License

Private project.
