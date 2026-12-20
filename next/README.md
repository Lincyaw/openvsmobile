# openvsmobile-next

Mobile code workbench for Android and its paired Node backend.
See the [platform design](../docs/design/mobile-code-platform.md).

## Layout

```
next/
├── backend/   # Node 25+ / TypeScript backend (auth + workspace + fs + terminal)
└── app/       # Flutter Android client (Files / Terminal / Ports / Settings)
```

## Install the backend

For normal use, install the released backend tarball instead of running from
source. The same one-liner works on Linux and macOS:

```bash
curl -fsSL https://raw.githubusercontent.com/Lincyaw/openvsmobile/main/install.sh | bash -s -- <version>
```

Example:

```bash
curl -fsSL https://raw.githubusercontent.com/Lincyaw/openvsmobile/main/install.sh | bash -s -- 0.4.12
```

What it does:

- Detects `linux` / `darwin` and `x64` / `arm64`.
- Downloads `openvsmobile-backend-<platform>-<arch>.tar.gz` from GitHub Releases.
- Installs under `~/.local/share/openvsmobile/` and updates the `current` symlink.
- Starts a per-user service: `systemd --user` on Linux, LaunchAgent on macOS.
- Prints one JSON line on stdout and, in interactive terminals, a pairing QR on stderr.

Iroh is bundled and enabled by default. The QR normally pairs the app through
Iroh, with the bearer token still required for auth. Use
`OPENVSMOBILE_IROH=0` only when you explicitly need a WebSocket-only backend:

```bash
curl -fsSL https://raw.githubusercontent.com/Lincyaw/openvsmobile/main/install.sh | OPENVSMOBILE_IROH=0 bash -s -- <version>
```

In the Android app, pair it from:

```text
Backends -> Add backend -> Scan QR
```

Useful service commands:

```bash
# Linux
systemctl --user status openvsmobile.service
systemctl --user restart openvsmobile.service

# macOS
launchctl print "gui/$(id -u)/dev.lincyaw.openvsmobile.backend"
launchctl kickstart -k "gui/$(id -u)/dev.lincyaw.openvsmobile.backend"
```

## Run the backend from source

Requirements: Node ≥ 25, pnpm (or npm), a C/C++ toolchain (for the
`node-pty` native build).

```bash
cd next/backend
pnpm install        # builds node-pty
pnpm run typecheck  # tsc --noEmit
pnpm run dev        # default port 7860, ws path /rpc
```

On first start the backend generates a bearer token, writes it to
`~/.config/openvsmobile-next/config.json` (mode 0600), and logs it to
stderr. Copy that token into the Flutter app's Settings screen. To
override, set `OPENVSMOBILE_TOKEN` before launching — when the token
comes from the environment it is NOT printed to the log.

To override the port: `PORT=8123 pnpm run dev`.

### Iroh remote transport

To prevent automatic n0 discovery on Android, build the APK with
`--dart-define=OPENVSMOBILE_PRIVATE_IROH=true`. Configure the backend with
`OPENVSMOBILE_IROH_RELAY_URLS` for a private relay or
`OPENVSMOBILE_IROH_RELAY_MODE=disabled` for direct connections only.
Scan a fresh pairing QR after changing the backend configuration. The private
build refuses Iroh targets with missing or n0 settings before dialing.

For a one-command private relay, run `python3 next/backend/pkg/relay.py --domain relay.example.com --email ops@example.com` from the repository root. See [relay setup](../docs/iroh-relay.md#one-command-setup) for prerequisites and backend configuration.

Iroh is the default remote transport. The backend also keeps the WebSocket
`/rpc` listener for local/LAN compatibility, but QR pairing prefers Iroh
whenever the runtime info contains an endpoint ticket.

```bash
cd next/backend
pnpm run dev
```

On startup the backend logs an Iroh endpoint id and ticket, and writes
the same fields into `~/.local/state/openvsmobile-next/runtime.json`.
The bearer token is still required; Iroh only replaces the network path,
not authentication. The generated Iroh secret key is persisted in
`~/.config/openvsmobile-next/config.json` so the endpoint id stays stable
across restarts.

Release installs bundle the Iroh dependency and start Iroh by default. The
installer includes the `iroh` object in its success JSON, so SSH bootstrap
and terminal QR pairing save the Iroh ticket automatically. For debugging or
restricted environments, set `OPENVSMOBILE_IROH=0` when running `install.sh`
to force a WebSocket-only backend.

When `install.sh` runs in an interactive terminal it also prints a backend
pairing QR code to stderr. In the Android app, open Backends, tap Add, then
Scan QR; the app stores the bearer token plus either the Iroh ticket or the
WebSocket host/port. The QR contains credentials, so treat it like a password.
Set `OPENVSMOBILE_PAIRING_QR=0` to suppress it, or
`OPENVSMOBILE_PAIRING_QR=1` to force it in a non-interactive SSH session.

Useful knobs:

| Env var | Default | Notes |
|---------|---------|-------|
| `OPENVSMOBILE_IROH` | `1` | Set to `0` / `false` only for WebSocket-only debugging. |
| `OPENVSMOBILE_IROH_ALPN` | `openvsmobile.rpc.v1` | Must match the app-side backend entry. |
| `OPENVSMOBILE_IROH_RELAY_MODE` | `default` | `default` / `n0`, `staging`, or `disabled`. |
| `OPENVSMOBILE_IROH_RELAY_URLS` | unset | Comma-separated custom relay URLs. |
| `OPENVSMOBILE_IROH_SECRET_KEY` | persisted config key | Optional fixed key, base64url or 64-char hex. |

The backend persists recents (per-user, not per-connection) to
`~/.config/openvsmobile-next/state.json`. Missing/corrupt files are
silently reinitialized.

### Health and protocol

- `GET /healthz` — plain `ok` for liveness probes.
- `GET ws://host:port/rpc` — the default WebSocket carrying JSON-RPC 2.0
  in both directions, exactly as described in §4.1 of the design doc.
  Handshake (`auth.handshake`) must be the first message; the
  connection is closed with code 1008 on a bad token.
- Iroh bi-stream — default remote transport for the same JSON-RPC frame
  stream. The first frame is still `auth.handshake`; bad tokens close the
  stream. Set `OPENVSMOBILE_IROH=0` to suppress the listener.
- `POST /notify` — Bearer-token-authed sender API for the notification
  system (§4.5). Same token as the WebSocket; mounted on the same HTTP
  server. Body is a `Notification` minus server-assigned fields. See
  the `mobile-notify` CLI in `bin/` for an out-of-the-box sender.

Released backend installs also run a best-effort agent-hook scan after the
service starts. If `~/.claude/settings.json` exists, the installer appends an
openvsmobile command to the Claude Code `Stop` hook list. If
`~/.codex/config.toml` exists, it installs and enables a local Codex hook
plugin. Both hooks call the bundled `mobile-notify` path and post a phone
notification when the agent finishes; existing hooks are left in place and the
operation is idempotent. New hook installs use `mobile-notify
--from-agent-hook`; the older `--from-claude-hook` spelling remains accepted as
a compatibility alias. When the hook can only see a zellij session name, the
notification still carries an `open-terminal` action with that external session
id so the app can adopt or reattach it lazily.

### Smoke-testing without the Flutter app

`scripts/smoke.mjs` opens a workspace under `mktemp -d`, lists it,
reads a text + binary file, opens a second workspace, activates the
first, spawns a PTY, sends `echo hello-smoke && exit`, waits for the
`terminal.exit` notification, and closes both workspaces. Exits
non-zero on any failure.

```bash
# Backend already running (with OPENVSMOBILE_TOKEN=secret on port 7861)
TOKEN=secret PORT=7861 node scripts/smoke.mjs
```

If you don't set `TOKEN`, the script reads it from
`~/.config/openvsmobile-next/config.json`.

## Running the Flutter client

Requirements: Flutter ≥ 3.44 stable, an Android SDK + emulator (or a
real device with USB debugging) when you want to run on hardware.

```bash
cd next/app
flutter pub get
flutter analyze            # zero warnings expected
flutter test               # one smoke test
flutter build apk --debug  # produces build/app/outputs/flutter-apk/app-debug.apk
flutter run                # device or emulator
```

When the app starts with no configured backend it opens the Backends
screen. Add the network-reachable address of the machine running the
backend (e.g. `192.168.1.10`, or `10.0.2.2` if you're on the Android
emulator talking to a backend on the host), the port, and the token
printed by the backend.

For the Iroh path, choose **Iroh** in the manual backend editor, paste
the ticket from the backend log or `runtime.json`, keep the ALPN at
`openvsmobile.rpc.v1` unless you changed it on the server, and enter the
same bearer token.

You can manage backends later from the top-level Settings tab. The
Backends screen can also export/import the backend list as JSON through
Android's document picker; the file includes bearer tokens, so keep it
private. On Android, the app opts into OS backup/device-transfer for the
Flutter preferences file that stores this list.

### App layout (this iteration)

- **App bar.** Tap the title in Files to choose a backend and workspace.
  In Ports, the title selects the same active backend without asking for
  a workspace. The bell opens notifications.
- **Workspace switcher** (modal bottom sheet) has three sections:
  1. **Open workspaces** — your active sessions. Tap to switch focus,
     long-press to close (confirm dialog).
  2. **Recent** — recently opened roots that aren't currently active.
     Tap to open as a new workspace.
  3. **Browse new…** — drills through directories step-by-step.
     Workspaces are opened via this picker; **there is no raw path
     text input anywhere in the UI**.
- **Bottom navigation.** Four tabs: **Files**, **Terminal**, **Ports**,
  and **Settings**.
- **Files.** Lazy-expand tree of the current workspace. Tap a text
  file to open a read-only viewer with syntax highlighting, line
  numbers, and in-file search; binary files show a placeholder. In
  Changes view, tapping a file opens a unified diff with old/new line
  numbers. Both viewers support text selection and copy.
- **Terminal.** PTY session list across configured backends.
  Tap a row to open the full-screen terminal; long-press for close /
  detach actions. The detail view includes a companion key bar and
  persists the terminal font size preference.
- **Ports.** Choose the backend shared with Files. Open a listening port
  with **HTTP** or **HTTPS**, or choose **Open port** to enter one manually.
  The list shows TCP listeners for the backend user that bind to loopback
  or all interfaces, excluding the backend RPC port. Only web services
  can be previewed. The app reads the list on entry, resume, reconnect
  and return from a preview. No terminal or workspace is required.
  For a link with a private path or launch token, use the terminal globe.
  See [web preview examples](examples/terminal-web/README.md).
- **Settings.** Backend management, SSH bootstrap, app update,
  notifications, webhook tokens, diagnostics, theme, and About.

Changing workspaces or closing a web preview leaves the PTYs running.
Reopening a terminal restores its buffered output.

## Protocol summary (implemented in this iteration)

Frontend → Backend:

| Method                | Notes |
|-----------------------|-------|
| `auth.handshake`      | `{ token, protocolVersion, client }` → `{ ok, serverVersion, protocolVersion, defaultCwd }`. Closes the socket on bad token. |
| `system.ping`         | `{}` → `{ now }`. Heartbeat used by the client to detect silent NAT drops. |
| `workspace.list`      | `{} → { active: Workspace[], recents: string[] }` |
| `workspace.open`      | `{ root, activate?: boolean = true, reuseExisting?: boolean = false }` → `{ workspace }`. Adds root to recents. With `activate:true` (default) sets the workspace as current; with `activate:false` the existing focus is preserved and the workspace is staged in the background. When `reuseExisting:true`, an already-active workspace with the same canonical root is returned instead of opening a duplicate. |
| `workspace.activate`  | `{ id }` → `{ workspace }`. Focus only — no filesystem touch. |
| `workspace.close`     | `{ id }` → `{}`. Kills all PTYs in the workspace, updates current. |
| `workspace.current`   | `{} → { workspace \| null }` |
| `fs.listDir`          | `{ workspaceId, path }` → `{ entries }`, or `{ path, picker: true }` for the workspace-less picker. Dirs first, then files, alphabetical. The workspace-scoped form realpath-resolves the target before any read, so symlinks cannot escape the workspace boundary. |
| `fs.readFile`         | `{ workspaceId, path }` → `{ contentBase64, encoding: "utf8"\|"binary" }`. 2 MiB cap; refused outside workspace. Scope is asserted before any IO, and out-of-scope vs. not-found errors are intentionally indistinguishable on the wire. |
| `workspace.findFiles` | `{ workspaceId, query, limit?: number = 50, includeIgnored?: boolean = false }` → `{ matches: { path, score }[], truncated }`. Fuzzy basename-weighted scoring; `limit` capped at 200. `.gitignore` + the hard-coded noise list (`node_modules`, `.git`, `dist`, `build`, `.dart_tool`, `target`, `vendor`) are skipped unless `includeIgnored:true`. Symlinks are never followed — out-of-workspace targets cannot leak via search. |
| `git.status`          | `{ workspaceId }` → `{ isGitRepo, branch \| null, ahead, behind, entries: { path, status: "M"\|"A"\|"D"\|"?"\|"U" }[] }`. Pull RPC for the current working-tree state. Returns `{ isGitRepo: false, branch: null, ahead: 0, behind: 0, entries: [] }` for non-repo workspaces; never throws. |
| `git.diff`            | `{ workspaceId, path, base?: string, head?: string\|null }` → `{ hunks, baseSha, headSha, isBinary, tooLarge? }`. Defaults are `base: "HEAD"` and `head: null` (= working tree), so the bare call diffs unstaged + staged changes against HEAD. Either side may also be a commit SHA, a branch name, or the literal `"INDEX"` (the staged blob). `Hunk = { oldStart, oldLines, newStart, newLines, header, lines: DiffLine[] }`; `DiffLine = { kind: "context"\|"add"\|"del", text }`. `baseSha` / `headSha` are resolved 40-char SHAs (commit SHA for refs, blob SHA for working tree and INDEX, all-zero sentinel when the slot has no blob — e.g. a deleted working-tree file); the client uses `(baseSha, headSha, path)` as a content-addressed cache key per first principle #3. Binary files surface as `isBinary: true` with `hunks: []`. Patches over 500 KiB surface as `tooLarge: true` with `hunks: []` (matches design-doc §2.2: "binary / >500KB / deleted files render an explanatory placeholder, not the diff"). A path that lives nowhere — not in the working tree, not in the index, and not in either side's commit tree — returns RpcError `-32602 invalid params`. |
| `git.log`             | `{ workspaceId, path?, limit, cursor? }` → `{ entries: LogEntry[], nextCursor? }`. `LogEntry = { sha, parents: string[], authorName, authorEmail, authorDate, committerDate, subject, body? }`, newest-first. `limit` clamped to `[1, 200]`; `0` or negative falls back to `50`. `cursor` is opaque (encoding is **not** part of the contract); pass the previous response's `nextCursor` verbatim to fetch the next page. A walk pins to the HEAD sha resolved on the first page, so commits landing during pagination don't shift entries between pages. `path` restricts to commits touching that path. Non-git workspace → `{ entries: [] }` with no error. Use `git log` in the terminal to browse history. |
| `terminal.create`     | `{ workspaceId, cols, rows, cwd? }` → `{ sessionId, workspaceId }` |
| `terminal.write`      | `{ sessionId, dataBase64 }` → `{}` |
| `terminal.resize`     | `{ sessionId, cols, rows }` → `{}` |
| `terminal.dispose`    | `{ sessionId }` → `{}` |
| `terminal.list` | `{ workspaceId?, includePreviews?, subscribePreviews? }` → `{ sessions, previews? }`. Global lists can include 512-byte tails and detached flags without spawning PTYs. Setting both options installs the preview subscription at the snapshot boundary. |
| `terminal.subscribe` | `{ ids?, previewIds? }` selects the session scope. Members of `previewIds` receive coalesced tails instead of full output. Lifecycle events reach both modes. |
| `terminal.history` | `{ sessionId, maxBytes?, streamId?, sinceSeq?, acceptEncoding? }` → `{ sessionId, streamId, mode, scrollbackBase64, scrollbackOffsetEnd, bytesDropped, lengthBytes, lastDataAt, encoding? }`. Offsets count uncompressed bytes. A matching stream returns `current` (empty) or `replay` (missing bytes). A new stream, a gap outside the ring or a delta larger than the requested limit returns a bounded `snapshot`. With `acceptEncoding: "gzip"`, a smaller compressed payload is marked `encoding: "gzip"`. |
| `terminal.listExternalSessions` | `{}` → `{ sessions: { name, status: "active"\|"exited", adopted: boolean }[] }`. Enumerates zellij sessions the backend can see via `zellij list-sessions` (NOT just `ovsm-`-prefixed ones — sessions the user spawned manually from a desktop terminal are listed too). Returns `[]` on hosts where the boot probe reported `kind: "none"`. The probe looks for `zellij` on the service PATH first and then in `~/.cargo/bin`, `~/.local/bin`, `~/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and `/snap/bin`, because `systemd --user` / launchd PATHs omit user-level installs; a hit outside PATH is prepended and logged at boot. `adopted: true` flags sessions already bound to a terminal in any active workspace's registry; the discovery sheet renders those disabled so a single session can't be double-attached. |
| `terminal.adoptExternalSession` | `{ workspaceId, sessionName, cols, rows, cwd? }` → `{ sessionId, workspaceId }`. Spawns `zellij attach --create <sessionName>` against an existing zellij session (typically one surfaced by `terminal.listExternalSessions`), creating a terminal chip in `workspaceId` that observes it. Unlike `terminal.create` the session name is the caller-supplied string, NOT auto-generated — that's the whole point of adoption: preserving whatever name zellij already knows. Refuses with `-32602` when `sessionName` is already adopted by any workspace. Conservative session-name filter rejects characters outside `[A-Za-z0-9._-]` (the kernel call doesn't go through a shell, but we still keep argv hygiene tight). |
| `notification.subscribe`     | `{}` → `{ ok: true }`. Per-connection toggle; fan-out skips unsubscribed connections. |
| `notification.unsubscribe`   | `{}` → `{ ok: true }`. |
| `notification.list`          | `{ since?, limit, source?, includeRead? }` → `{ items, cursor? }`. `cursor` (oldest returned timestamp) only present when the page filled. `includeRead` defaults to `true`; when `false` and the caller's `deviceId` is known, rows that include the caller's id in `read_by` are filtered out server-side. Calling `list` also triggers an opportunistic GC sweep at most once per hour. |
| `notification.markRead`      | `{ ids }` → `{ ok: true }`. Writes the connection's `deviceId` (from handshake) into each row's `read_by` array; broadcasts `notification.readChanged` to subscribed peers. Same id from the same device twice is a no-op (the array stays length-1). |
| `notification.delete`        | `{ ids }` → `{ ok: true }`. Broadcasts `notification.deleted`. Unknown ids are silently swallowed. |
| `notification.markImportant` | `{ id, important }` → `{ ok: true }`. Promote clears `ttl_until`. Demote always re-anchors at `now + 7d` (the original window is not preserved — promote wipes it). Unknown ids are silently swallowed. |
| `notification.agentHookStatus` | `{}` → `{ ok, exitCode, statuses, stdout, stderr }`. Read-only Claude Code / Codex Stop-hook status check; never writes agent config. |
| `notification.installAgentHooks` | `{}` → `{ ok, exitCode, statuses, stdout, stderr }`. Idempotently installs or repairs Claude Code / Codex Stop hooks. |
| `ports.list` | `{}` → `{ ports: number[] }`. Sorted and deduplicated on the backend. Discovery unavailable returns `-32003`. |
| `terminal.web.open` | `{ port, https?, sessionId? }` → `{ instance }`. The Ports tab omits the session ID. Terminal previews require a valid session. |
| `terminal.web.connect`, `terminal.web.write` | `{ instance, stream, data }` → `{}`. Base64 chunks. The initial chunk must begin with an HTTP request. |
| `terminal.web.close`, `terminal.web.dispose` | Close one stream with `{ instance, stream }` or release the browser with `{ instance }`. |

Backend → Frontend (notifications):

| Method              | Params |
|---------------------|--------|
| `terminal.data` | `{ sessionId, streamId, dataBase64, seqEnd, workspaceId?, workspaceRoot? }`. Each PTY attachment has a new stream ID. Deduplicate by byte offset within that stream. Clients with `client.terminalDelivery: "scoped"` at handshake opt out of default fan-out and repeated workspace metadata. |
| `terminal.preview` | `{ sessionId, streamId, seqEnd, dataBase64, lastDataAt, detached }`. A replacement tail, coalesced over 200 ms after output. |
| `terminal.exit`     | `{ sessionId, workspaceId, exitCode }` |
| `terminal.detached` | `{ sessionId, workspaceId }`. Fires when a zellij-backed terminal's CLIENT exited cleanly but the underlying SERVER session is still alive (typical `Ctrl-O d` detach). The chip is demoted to the hydrated state — `pty` torn down, scrollback dropped — but the row stays on disk and the next write/resize/history spawns a fresh `zellij attach`. `workspaceId` may be `null` if the owning workspace was closed while the post-exit `zellij list-sessions` probe was in flight. |
| `workspace.closed`  | `{ id }` — broadcast to every subscriber when a workspace is closed (user-initiated or on backend shutdown). |
| `notification.show`        | `{ notification }` — full Notification, sent on every new POST /notify (including supersedes-driven inserts). |
| `notification.superseded`  | `{ oldId, newId }` — fires before the matching `notification.show` when the new row has a `supersedes` field. |
| `notification.readChanged` | `{ ids, readByDevice, ts }` — multi-device read-state sync. |
| `notification.deleted`     | `{ ids }` — fires on `notification.delete` and on GC sweeps. |
| `terminal.web.data` | `{ instance, stream, version, data }`. Base64 bytes ordered per stream. |
| `terminal.web.closed` | `{ instance, stream, version }`. The response stream ended. |

Notification storage notes:

- `spoken: { title?, body, detail? }` carries accessible announcement text.
  Standard actions include opening the matching terminal. Old reply and
  widget fields are ignored when reading stored notifications.
- v0 has no hard upper bound on rows; misbehaving senders with
  `important: true` indefinitely accumulate. Watch
  `~/.local/state/openvsmobile-next/notifications.db` size. A row-count
  cap is a v1 task.

### Upgrading from v0.4.16

The backend no longer loads native panel extensions, bundles examples or
touches existing user extension directories. For the transition it answers
`plugin.list` with `{ plugins: [] }` and acknowledges `plugin.subscribe` and
`ui.subscribe` without registering a subscription. Older backends may still
require a terminal for manual web preview. Update both sides for full Ports
support. Claude Code and Codex Stop hooks are independent of these changes.

### Protocol notes

- **`defaultCwd`** — returned in the `auth.handshake` response. The
  client uses this as the starting directory for the workspace picker
  so it doesn't try to navigate to the phone's `$HOME` (which has no
  meaning on the backend). Older backends without this field cause the
  client to fall back to `/`.
- **`workspace.open` activation semantics** — by default opening a
  workspace also focuses it. Pass `activate: false` to add it without
  changing the user's current focus. Useful when the client wants to
  pre-stage a recently-opened workspace before the user explicitly
  switches to it.
- **`system.ping`** — application-layer heartbeat. The Flutter client
  uses a 5 s interval with a 3 s deadline during terminal interaction,
  25 s / 10 s elsewhere in the foreground and 45 s / 10 s in the
  background. A network handoff or resume probes the connection. Servers may
  treat `now` as opaque (it's a timestamp for debugging, not used for
  drift correction).
- **Session persistence (process-level state).** Backend state is
  process-global. Workspaces and PTYs survive client disconnects;
  closing the transport detaches the subscriber but disposes nothing.
  On reconnect, workspace and terminal synchronization start independently.
  The active backend shares one connection and terminal model with the hub.
  The app restores open terminals by stream and offset, requesting at most
  512 KiB each. Other sessions use previews. The server ring is
  bounded at 1 MiB per session by default (override with
  `OPENVSMOBILE_SCROLLBACK_BYTES`). See
  [`docs/design/mobile-code-platform.md`](../docs/design/mobile-code-platform.md)
  §5.1. Cross-process-restart persistence is explicitly **not** a goal
  — users who need that run `tmux` inside the terminal.

## Scope

The supported client is Android. Each backend serves one user with multiple
workspaces. The web preview supports HTTP/1.1 and WebSocket upgrades over
the authenticated connection. General-purpose TCP tunnels are out of scope.


## Manual acceptance walkthrough

1. Backend started with `pnpm run dev`; token printed to stderr.
2. Flutter app launched; Settings prompt → host/port/token entered →
   Save.
3. App shows the connecting → connected progression; app bar shows
   "(choose workspace)" once connected.
4. Tap the Files title → choose a backend → Browse new… → drill into a directory → "Select this
   directory" → app bar updates to that directory's basename.
5. Files tab shows the lazy-expand tree; tap a text file → read-only
   viewer opens with the content.
6. In Terminal use **+** on a backend to start a session. Type
   `echo hello` and press Enter to see `hello`.
7. Kill backend (Ctrl-C) → app shows the disconnected banner; does
   not crash.
8. Restart backend, restart app → recent workspace appears in the
   switcher under "Recent" and can be re-opened.
9. Open two workspaces, switch focus between them via the switcher;
   confirm the PTY in workspace A keeps running while focused on
   workspace B (echo a counter loop and watch the buffer scroll back
   when you return).
10. With a local web service running, choose Ports and open its HTTP or
    HTTPS entry. Go back and confirm the service still runs. Repeat using
    **Open port** without an active terminal.

## Open questions

- **Per-session buffer cap.** 256 KB is a guess. Once a real chatty
  background PTY (e.g. `tail -f`) exists we'll know whether that's
  too generous or too stingy.
- **`fs.listDir` symlinks.** Currently treated as `file` so they
  surface in the picker but don't drill in. If we want first-class
  symlink-to-directory behavior we'd need to follow + cycle-detect.
- **Reconnection model.** The client maintains a persistent socket
  with a "WeChat-style" always-on behaviour:
  - Auto-reconnect with exponential backoff `[1, 2, 4, 8, 16, 30, …]` s
    capped at 30 s; reset on a successful handshake.
  - Authentication failures (`-32002`) move to the terminal `failed`
    state — the user must update settings to recover.
  - The OS connectivity state is observed via `connectivity_plus`:
    losing all links parks the client in `waitingForNetwork`;
    regaining a link triggers an immediate reconnect.
  - On `AppLifecycleState.resumed` we short-circuit the backoff.
  - Retry delays include up to 20% downward jitter. Dial and handshake
    deadlines are 12 s and 8 s. Other RPCs default to 45 s.
  - At most 128 allowlisted read requests wait up to 15 s for connectivity.
    Terminal input and mutations never enter the offline queue. A write
    interrupted after sending has an unknown outcome.
  - WebSocket peers can negotiate per-message deflate for messages of at
    least 1 KiB. Set `OPENVSMOBILE_WS_COMPRESSION=0` to disable it. The
    Iroh client opts into gzip for terminal history only.

### Command-line client

The `ovsm` client connects to named backend machines and existing terminal
sessions over the same Iroh or WebSocket RPC as the app. It supports interactive attach
and JSON commands for scripts and agent skills. Start with the
[CLI quick start](cli/README.md#quick-start); use the
[relay guide](../docs/iroh-relay.md) to connect a backend through a private relay.
