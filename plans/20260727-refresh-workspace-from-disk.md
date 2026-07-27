# Feature: Refresh Workspace From Disk

Date: 2026-07-27
Status: Approved

## Problem

`ForwardManager.workspaces` is populated once in `init` (`ForwardManager.swift:72`). Nothing re-reads
`<workspace>/.portforwards.json` afterwards, so editing that file by hand — the natural way to add a
batch of forwards — has no visible effect until the app is restarted.

The existing "Import forwards" button (`SettingsView.swift:120`) is not a substitute: it opens a file
picker, dedupes by `localPort`, and reassigns fresh UUIDs. It imports, it does not reflect.

## Decision

A per-workspace **Refresh** button in the Settings window re-reads that workspace's
`.portforwards.json` and reconciles it into the live model. The operation is **read-only**: it never
writes to the workspace file.

### UI

`arrow.clockwise` borderless button in `workspaceHeader(_:)`, between the import button and
`workspaceConnectButton`, so the destructive `xmark` stays last. Result is reported through the
existing alert channel, with `ImportAlert` renamed to `MessageAlert` and shared by both features
rather than adding a second parallel mechanism.

### Reconciliation

`ForwardManager.refreshWorkspace(_:) -> RefreshResult`, where
`RefreshResult = .success(added:removed:updated:) | .failure(String)`.

1. Locate the workspace by path; not found → `.failure`.
2. Read via the **throwing** `ConfigStore.loadWorkspaceConfig(at:)`, never
   `loadWorkspaceConfigOrDefault` — a corrupt file must surface as an error instead of masquerading
   as "zero forwards" and wiping the list.
3. Reject duplicate ids before mutating anything.
4. Diff old vs new by `id`:
   - removed → `disconnect(fwd)` (also cancels any in-flight reconnect) then drop from `states`
   - added → `states[id] = .idle`
   - kept → `states` and `runners` untouched, so live connections survive a refresh
   - kept, but connection target (`service`/`namespace`/`localPort`/`remotePort`) changed while a
     runner is live → `disconnect(fwd)`, counted as `updated`. Otherwise the health check probes the
     new port ~10s later, sees it closed and reports `Connection lost`, which reads like a bug rather
     than a config change.
5. Assign the new forwards and probe ports **for newly added forwards only** — probing everything
   would race with the disconnects from step 4 and briefly show a just-killed forward as ready.

The refresh is atomic: every failure path returns before any mutation.

### Identity of hand-written entries

`PortForward` gets a custom `init(from:)` splitting fields into two tiers:

| Tolerant (defaulted)      | Required (decode error) |
| ------------------------- | ----------------------- |
| `id` → derived (see below)| `name`, `service`       |
| `enabled` → `true`        | `namespace`             |
| `sortOrder` → `0`         | `localPort`, `remotePort` |

The tolerant defaults match the memberwise init, so a minimal five-key hand-written entry is valid.
The required fields have no sane default; omitting one is corruption and must be reported.

A missing `id` is **derived from content**, not randomised:

```
identity = workspacePath | name | service | namespace | localPort | remotePort
id       = RFC-4122-shaped UUID from the first 16 bytes of SHA256(identity)
```

Randomising would mint a new id on every refresh, so the second refresh would read an unchanged
entry as remove + add and disconnect a live forward. Deriving makes repeated refreshes a true no-op
without writing anything back to disk. `workspacePath` (passed via `decoder.userInfo`) scopes the
hash so two workspaces holding an identical id-less entry cannot collide in the global `states`
dictionary. `CryptoKit` is a system framework — no `Package.swift` change.

Consequence: editing an id-less entry's name or ports changes its derived id, so the diff reads it as
remove + add. That matches the behaviour already chosen for edited-while-live forwards.

### Error reporting

`DecodingError.localizedDescription` is always *"The data couldn't be read because it isn't in the
correct format."* — useless for a file you edit by hand. `ConfigStore.describeLoadError(_:)` maps the
error via its `codingPath` to messages like `Entry #3: missing field 'service'`.

| Case                          | Behaviour                                                       |
| ----------------------------- | --------------------------------------------------------------- |
| File missing                  | `.failure`, no mutation — a deleted file must not drop connections |
| Malformed / missing required  | `.failure` naming the entry and field, no mutation              |
| Duplicate `id`                | `.failure`, no mutation                                          |
| `"forwards": []`              | `.success` — everything removed and disconnected, as the file says |
| Workspace no longer tracked   | `.failure`, no mutation                                          |

## Alternatives Considered

- **Wholesale replace** (drop and re-add all forwards): ~5 lines, but every UUID churns and `runners`
  is orphaned — live `kubectl` processes with no UI handle. Rejected as a leak.
- **Require an explicit `id`** in every entry: smallest diff, but forces `uuidgen` by hand for each
  new forward. Rejected as friction against the feature's own purpose.
- **Write derived ids back to the file**: makes ids stable, but a "refresh" that mutates your file is
  the wrong mental model, churns mtime and can clash with an open editor. Rejected in favour of
  content-derived ids, which get stability for free.
- **Auto-refresh on popover open / FSEvents watching**: rejected as YAGNI; the ask was an explicit
  manual button.
- **Refreshing `config.json` (`workspacePaths`) too**: out of scope, and hazardous — a corrupt app
  config would empty the workspace list and the next save would persist that loss.

## Implementation Notes

Scope: no menu bar changes, no file watching, no app-config reload.

Test-first, using the project's custom runner (`make test` → `swift run TestRunner`) with
`makeTempDir()`, `makeForward()`, `MockRunnerFactory` and `MockProcessRunner`. Fixtures are written
as raw JSON, not via `saveWorkspaceConfig`, since the point is to exercise hand-written and malformed
input.

Decoding:

1. Entry without `id` decodes to a derived id
2. Same content decoded twice yields the same id
3. Same entry under two workspace paths yields different ids
4. Missing `enabled`/`sortOrder` default to `true`/`0`
5. Explicit `id` is used verbatim
6. Missing `service` throws, message names the field and entry index

Reconciliation:

7. New entry in the file appears as `.idle`
8. Entry removed from the file is stopped and dropped from `states`
9. Unchanged connected forward stays `.ready` and `factory.madeCount` does not increase
10. Two consecutive refreshes over an id-less entry keep it connected
11. Connected forward whose `localPort` changed is disconnected and counted as `updated`
12. Corrupt file → `.failure` with `workspaces` and `states` intact
13. Missing file → `.failure`, nothing wiped
14. Duplicate ids → `.failure`, no mutation
15. `"forwards": []` removes and disconnects everything

Tests 9, 10 and 12 are the load-bearing ones: they cover the three failure modes that would do more
damage than the problem being solved.
