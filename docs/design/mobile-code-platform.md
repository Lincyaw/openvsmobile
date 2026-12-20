# Mobile Code Platform

Last updated 2026-12-20

## 1. Project identity

The Flutter workbench lets a developer read code, run terminals and open web
services on a paired machine. The backend owns workspaces, PTYs and notification
history. Each service runs independently and owns its web interface. The
workbench forwards web traffic over the existing authenticated connection.

The phone has no heavyweight editor, desktop VSCode runtime or native extension
panels. Launch tools such as Codex or Claude in a terminal. Tools can also
publish notifications through the sender APIs (§4.5).

## 2. Minimal core (v0 scope)

Features outside this list are deferred.

1. **Workspaces as window-like session contexts** — a workspace is a
   first-class object on the backend (`{ id: UUID, root, label,
   createdAt }`). Several workspaces can remain open on the same backend.
   Each scopes filesystem operations. Terminal sessions are backend-wide and
   can retain a workspace root when focus changes. Recent paths persist across
   restarts. The Files app bar opens a list of backends, active workspaces,
   recent directories and a step-by-step directory picker. The client never asks the user to
   type a raw filesystem path.
2. **File browser + git decorations + diff viewer.** The Files tab
   renders a single directory tree fed by `fs.listDir`; git status
   decorates each file in place (M / A / D / ? / U badges; folder
   entries show a neutral count badge — see §4.1 "Decoration is
   file-level"). A thin status bar at the top reads
   `<branch> · ↑N ↓M · K changed`; non-git workspaces show
   `Not a git repository` and the bar is inert. **The status bar is not
   a control surface** — branch switches, commits, fetches, pulls all
   happen in the terminal (first principle #6); the bar exists to
   observe, not to act. Tapping the bar enters a **Changes view**:
   same tree, filtered to changed files and their ancestor chains,
   with directory expansion state preserved across the toggle. Tapping
   a file in Changes view opens the diff (unified, hunks default
   expanded, binary / >500KB / deleted files render an explanatory
   placeholder, not the diff). Tapping a file in normal view opens
   the read-only viewer. Git writes and history browsing stay in the terminal.
3. **Code viewer** — read-only syntax highlighting, search, text selection
   and copy. Selected text stays on the phone.
4. **Terminal** — local PTY with ANSI rendering. Touch-friendly key
   bars, gestures for ctrl/tab/esc, paste from clipboard. The terminal can
   preview a user-started loopback HTTP or HTTPS server in a separate browser view.
   The browser has no native bridge. Closing a preview leaves
   the terminal and server running. See the [terminal web preview](../../next/examples/terminal-web/README.md).
5. **Auth / pairing** — bearer-token pairing between Flutter client and
   backend; QR-code first-run flow.
6. **Ports** — show listening ports for the active backend account, open an
   HTTP or HTTPS service and support manual port entry. No terminal is required.
7. **Notifications** — collect messages from the CLI, webhooks, agent completion
   hooks and the backend. Store them in SQLite, push them to subscribers and
   support actions such as returning to the matching terminal. See §4.5.

Flutter navigation is **Files / Terminal / Ports / Settings**. Files and Ports
use the active backend. Terminal can show sessions from multiple backends.
Settings owns pairing, backend management, notification preferences and About.

### 2.1 Command-line client

An additional CLI client (`ovsm`) projects the same §2 terminal and workspace
resources over the existing authenticated Iroh or WebSocket RPC. Local machine aliases
select endpoints; session UUIDs identify terminals within an endpoint. Interactive
selection and attachment serve human users, while explicit commands with JSON
output serve scripts and agent skills. Selecting a session does not activate a
workspace globally. Local detach closes only the client connection; terminal
writes remain user-directed. The CLI adds no AI runtime, polling, or separate
server-side session model. See [CLI usage](../../next/cli/README.md).

## 3. Ports and web previews

Use **Ports** when a server already runs on the backend. Select the backend
and choose **HTTP** or **HTTPS** next to its port. **Open port** accepts a
number from 1 to 65535, including ports that discovery cannot list. Starting
or stopping a process remains a terminal operation.

The globe in **Terminal** uses the same browser and transport. It can also
open a full loopback URL from terminal output including the path and private
launch query. The link stays associated with the terminal's own backend. The
Ports list contains only numbers and never harvests terminal output.

The browser is for trusted development services. Each preview uses a temporary
phone loopback origin, restricts navigation to that origin and exposes no
native JavaScript API. The backend can reach only its own loopback addresses
through this transport. No public port is opened. Host checks, absolute URLs,
secure cookies and cross-origin redirects can affect compatibility.

## 4. Communication contracts

### 4.1 Frontend ↔ Backend (Flutter ↔ Node)

Transport: **single persistent JSON-RPC stream** carrying JSON-RPC 2.0
in both directions. Iroh is the default remote physical transport for
NAT-traversed access; the backend also exposes a WebSocket at `/rpc` for
local/LAN compatibility and debugging. The auth story and eventing story
stay unified: the same `auth.handshake` is the first message on either
transport, and request/stream semantics do not change.

Envelope (TypeScript-style for readability):

```ts
type ClientMessage =
  | { jsonrpc: "2.0"; id: string | number; method: string; params?: unknown }
  | { jsonrpc: "2.0"; id: string | number; result?: unknown; error?: RpcError }
  | { jsonrpc: "2.0"; method: string; params?: unknown };  // notification

type RpcError = { code: number; message: string; data?: unknown };
```

Handshake (first message after the transport opens):

```json
{ "jsonrpc": "2.0", "id": 1, "method": "auth.handshake",
  "params": { "token": "<bearer>", "protocolVersion": "1.0",
              "client": { "name": "openvsmobile-flutter", "version": "0.1.0" } } }
```

Method surface (frontend → backend):

| Namespace    | Methods                                                              |
|--------------|----------------------------------------------------------------------|
| `auth`       | `handshake`, `rotateToken`                                           |
| `workspace`  | `list` (→ `{ active: Workspace[], recents: string[] }`), `open({ root, reuseExisting? })`, `activate({ id })`, `close({ id })`, `current`, `findFiles({ workspaceId, ... })`, `subscribe({ workspaceId, sinceVersion?, paths? })`, `unsubscribe({ workspaceId })` |
| `fs`         | `listDir({ workspaceId, path })` or `listDir({ path, picker: true })`; `readFile({ workspaceId, path, ifEtag? })` |
| `terminal`   | `create({ workspaceId, cols, rows, cwd? })`, `write`, `resize`, `dispose`, `list({ workspaceId? })`, `listExternalSessions()` (enumerate zellij sessions visible to the backend, annotated with `adopted`), `adoptExternalSession({ workspaceId, sessionName, cols, rows, cwd? })` (attach a workspace chip to an existing zellij session by name) |
| `git`        | `diff({ workspaceId, path, baseSha?, workingHash? })`, `log({ workspaceId, path?, limit, beforeSha? })` |
| `ports` | `list()` returns a snapshot for the authenticated backend (§4.2). |
| `terminal.web` | `open`, `connect`, `write`, `close`, `dispose` (§4.3). |

`Workspace = { id: string (UUID), root: string, label: string, createdAt: number }`. Backend assigns the UUID; the same path opened, closed, then reopened gets a fresh id. `fs.*` operations on paths outside their `workspaceId`'s root are rejected; the `picker: true` form of `fs.listDir` is the only OS-scoped escape hatch and is intended exclusively for the workspace picker UI.

**Workspace subscription model.** Opening a workspace is not the same as subscribing to its events; the client makes an explicit `workspace.subscribe` call (typically right after `open`/`activate`). The backend maintains a resident model per active workspace (file tree + git status + branch state) and replies with one of three modes:

| `mode`     | Meaning                                                                      | Follows up with                     |
|------------|------------------------------------------------------------------------------|-------------------------------------|
| `current`  | Client's `sinceVersion` matches the live version; nothing to send.           | nothing                             |
| `replay`   | Backend can replay missed events from its journal.                           | a burst of `workspace.*.delta`s     |
| `snapshot` | Gap is too large; backend resets the baseline.                               | one `workspace.decoration.snapshot` at `baseVersion` — client also invalidates all cached `fs.listDir` responses |

The `paths` parameter scopes the subscription to a subset of the tree. v0 backend accepts but does not yet honor `paths` (subscription is always whole-tree); the protocol shape supports per-path filtering from day one so a future large-repo optimization is not a breaking change. See CLAUDE.md "First principles" #5.

**Content-addressed pull RPCs.** `fs.readFile` accepts `ifEtag?` and may return `{ etag, notModified: true }` (client uses its cached content). The `etag` is an opaque server-issued string; v0 happens to format it as `${mtimeMs|0}-${size}` but clients MUST treat it as a blob and only compare it for equality. `git.diff` is keyed by `{ workspaceId, path, baseSha?, workingHash? }` — same key → same hunks, allowing client and backend to cache aggressively. An unchanged file returns `{ kind: "text", hunks: [] }` (in-band signal; there is no separate "unchanged" kind). Decoration status is **never** a pull RPC; it is push-only via `workspace.decoration.delta`. See CLAUDE.md "First principles" #3.

Notifications (backend → frontend, push-only). Every workspace-scoped event carries a monotonic `version` so the client can detect gaps and request resync:

| Method                          | Params                                                                                     |
|---------------------------------|--------------------------------------------------------------------------------------------|
| `terminal.data`                 | `{ sessionId, workspaceId, bytesBase64 }`                                                  |
| `terminal.exit`                 | `{ sessionId, workspaceId, exitCode }`                                                     |
| `terminal.detached`             | `{ sessionId, workspaceId }` — zellij client exited cleanly (typical `Ctrl-O d`) but the server session is still alive; chip is demoted to hydrated state and the next user write/resize/history will trigger a fresh `zellij attach`. `workspaceId` may be `null` if the workspace was closed mid-probe. |
| `workspace.closed`              | `{ id }` (server-initiated, e.g. on backend shutdown)                                      |
| `workspace.tree.delta`          | `{ workspaceId, added: path[], removed: path[], renamed: {from,to}[], version }` — **cache-invalidation signal only**; the client uses it to mark affected directories' `fs.listDir` caches stale and re-fetch on demand |
| `workspace.decoration.delta`    | `{ workspaceId, entries: {path, status: "M"\|"A"\|"D"\|"?"\|"U"\|null}[], version }` (status `null` = cleared; **file-level only**) |
| `workspace.decoration.snapshot` | `{ workspaceId, entries: {path, status}[], version }` — sent only as the result of a `subscribe` returning `mode:"snapshot"`; carries only non-clean files (typically <100 entries even on large repos) |
| `workspace.head.changed`        | `{ workspaceId, branch, headSha, ahead, behind, version }`                                 |
| `workspace.commit.added`        | `{ workspaceId, branch, sha, subject, version }` (affects ahead/behind on current branch)  |
| `terminal.web.data` | `{ instance, stream, version, data }` carries a base64 response chunk. |
| `terminal.web.closed` | `{ instance, stream, version }` closes that stream. |
| `notification.show`             | `{ notification: Notification }` — full payload, see §4.5                                  |
| `notification.readChanged`      | `{ ids: string[], readByDevice: string, ts: number }` — multi-device sync                  |
| `notification.deleted`          | `{ ids: string[] }`                                                                        |
| `notification.superseded`       | `{ oldId: string, newId: string }`                                                         |

Vague broadcasts (a `git.changed` that just says "something happened") are explicitly **not** in this surface — they would force every client to re-pull and defeat the point of a push. Each event tells the client exactly what changed; the client never needs a follow-up query to act on it. See CLAUDE.md "First principles" #2.

**The tree is never materialized on the client as one graph; it is lazy via `fs.listDir`.** The client holds (a) a forest of cached `fs.listDir` responses keyed by directory path and (b) a global decoration map per workspace. Tree shape comes from on-demand `listDir` calls; `workspace.tree.delta` is purely a cache-invalidation signal that tells the client which directories' cached entries are stale. No `tree.snapshot` event exists — on `mode:"snapshot"` resync, the client invalidates all `listDir` caches and re-fetches on next render, while the backend only needs to push the decoration snapshot. This keeps the protocol identical for tiny and monorepo-sized workspaces.

`fs.listDir` returns:

```ts
type TreeEntry = {
  name: string;             // entry name only, not a path
  kind: "file" | "dir" | "symlink";
  size?: number;            // bytes; files only
  symlinkTarget?: string;   // symlinks only; raw POSIX `readlink(2)` value —
                            // opaque, may be relative or absolute, may point
                            // outside the workspace; backend does NOT resolve
                            // it. Client decides what to do (treat as opaque,
                            // attempt scope-checked traversal, or display only).
};
// → { entries: TreeEntry[], version }
```

`listDir` does **not** carry git status (decoration is a separate channel — client looks up by path) and does **not** carry mtime (`fs.readFile` handles freshness via ETag). The returned `version` is the workspace-model version at the moment of listing, so the client can detect "the listDir result was already stale before I got it" races against concurrent `tree.delta` events.

**Decoration is file-level; directory roll-up is a client view concern.** The backend never emits a "directory has changes inside" status — git itself has no such concept, and mixing it into the protocol would make a single event carry both an authoritative file fact and a derived ancestor summary. The client maintains its own path-trie counter over the file-level statuses it has received and renders directory adornments (a badge with the descendant change count) from that. Consequences:

- Folders show one neutral "has changes" badge with a count (e.g. `5↑`), never a mixed M/A/?/U color.
- `.gitignore`-matched files are hidden from the tree by default (mirrors VSCode `Files: Exclude`) and do not contribute to roll-up. A Files-tab toggle ("Show ignored") makes them visible; even when shown, they do not contribute to roll-up.
- Untracked files (`?`) **do** contribute to roll-up — they are real working-tree changes the user wants visible at the folder level.
- The `.git` directory itself is always hidden.

**Event delivery contract.** The backend processes filesystem and `.git/` watcher events through a single drain loop with a small debounce window. Each drain emits a coherent burst of notifications in causal order: `workspace.head.changed` (if HEAD moved) → `workspace.tree.delta` (if entries changed) → `workspace.decoration.delta` (after one `git status --porcelain=v2 -z` diff against the in-memory baseline) → `workspace.commit.added` (one per new commit on the current branch). `.git/HEAD` writes bypass the debounce so branch switches feel instant.

Within a drain window:

- Repeat events for the same path coalesce. A file modified ten times produces one decoration entry; add+delete inside the window produces nothing.
- Watchers are configured to ignore `.git/`'s internal tree (except the handful of files the backend deliberately watches: `HEAD`, `index`, `refs/heads/*`, `MERGE_HEAD`, `FETCH_HEAD`, `packed-refs`) and `.gitignore`-matched paths, so noise from `npm install` / `node_modules` does not enter the queue at all.
- A single `decoration.delta` is unbounded in entry count. Bulk operations (a branch checkout touching 1000 files) emit one large delta, not chunks.
- Drains are serial; the next drain waits for the current one to finish.

When `.gitignore` itself changes, the backend rebuilds its matcher and triggers a full re-scan drain (equivalent to walking every tracked path through `git status` once); the client receives a larger-than-usual `decoration.delta` and applies it normally.

**Journal and resync.** The backend keeps a ring-buffered event journal per workspace, bounded by both event count and wall-clock age. `workspace.subscribe` returns `replay` when the client's `sinceVersion` lies within the journal, otherwise `snapshot`. Disconnects beyond the journal horizon resync via one `workspace.decoration.snapshot` (smaller than replaying hundreds of stale events on a real repo, since the snapshot carries only non-clean files) plus client-side invalidation of every `fs.listDir` cache. The exact debounce duration, journal size, and age cap are implementation parameters tunable in code; the contract — drain model, causal ordering, monotonic versioning, no rate-limit guarantee for clients — is what's locked here.

**Client obligations.**

- Apply events in version order. A gap (`receivedVersion != lastSeen + 1`) triggers `subscribe(sinceVersion: lastSeen)` to either replay or resnapshot.
- Treat any single delta as potentially large. Batch UI updates over a delta — do not `setState` per entry.
- Do not assume rate limits. The wire can deliver an arbitrary-size delta in one frame.

Output streaming (terminal `data`, workspace deltas) is **always** a
notification — never a polled request. Bytes are base64-encoded inside
JSON to keep the channel debuggable; a v1 binary side-channel can move
PTY traffic off JSON if profiling demands it.

Streams from **all active workspaces** are pushed at all times, even
for workspaces the client is not currently focused on. The client
buffers per-`sessionId` and renders the active workspace's terminals
on demand. Backend-side throttling of non-focused workspaces is a
performance optimization reserved for v1 if profiling shows it
matters; v0 keeps the protocol simple.

**Multi-client semantics — a workspace is a shared backend object, not a per-client view.** Several clients may subscribe to the same workspace simultaneously (phone + tablet, multiple browser tabs in the future). The backend treats them symmetrically:

- **Terminal streams are shared.** Each terminal session has one underlying PTY in the backend. Every connected client that has the workspace subscribed receives the same `terminal.data` notifications; any client can `terminal.write` and the bytes flow into the shared PTY. There is no concept of a "terminal owner" or "primary client" — the model is `tmux`-style multi-attach, not Mosh-style single-owner. Cursor position, scroll offset, soft-keyboard state, and `focusedTerminalId` are client-local.
- **`terminal.history` replay is per-connection.** A client joining mid-stream gets its own history payload on subscribe; the underlying scrollback lives on the backend.
- **Workspace events fan out to all subscribers.** `workspace.tree.delta` / `decoration.delta` / `head.changed` etc. go to every subscribed connection. Each subscriber tracks its own `lastSeenVersion` independently; the journal and snapshot logic in §4.5 work per-subscriber.
- **Notifications fan out to all clients** (§4.5); read state syncs via `deviceId` + `notification.readChanged`.
- **Workspace lifecycle is detached from any one client.** Closing a workspace requires `workspace.close({ id })` from a client; a client disconnect alone does NOT close the workspace or its terminals — non-focused clients can come back later. Backend GC of idle workspaces is a v1 concern.

### 4.2 Port discovery

`ports.list {}` returns `{ ports: number[] }` in ascending order, deduplicated
across address families. The backend reads the local TCP listener table
through procfs on Linux and system `lsof` on macOS. It includes sockets owned
by the backend user, bound to a supported loopback or wildcard address,
excluding the backend's own RPC port. Discovery opens no connections and
does not determine the application protocol. A listener can disappear before
the user opens it. A database or SSH port can appear here but will not work
in a browser.

This is an on-demand inventory, like listing external terminal sessions.
The client requests a snapshot on entry, return from the browser, foreground
resume and reconnect while the tab is visible. It retains the last snapshot
while offline and discards stale replies on a backend switch. There is no
background polling. Discovery failure leaves manual entry available.

### 4.3 Web traffic

`terminal.web.open { port, https?, sessionId? }` returns `{ instance }`.
Ports omits the session ID. Terminal supplies it and the backend checks that
the session exists on open and on each new stream. An authenticated connection
owns at most one preview and each preview owns up to 16 concurrent streams.
Opening a new preview releases the old one.

The phone listens on a random loopback address and ephemeral port.
`terminal.web.connect` forwards the initial HTTP request bytes for a stream.
The backend dials `127.0.0.1` or `::1`, with TLS for HTTPS. Local development
certificates are accepted on that hop. HTTP/1.1 traffic and WebSocket upgrades
share the workbench RPC connection. Raw TCP forwarding and arbitrary remote
hosts are outside the contract.

`terminal.web.write` continues the request. Response chunks and close events
carry monotonic per-stream versions. A gap closes that stream. The phone can
close a single stream with `terminal.web.close` or all streams with
`terminal.web.dispose`. Disconnect releases backend sockets. Reconnect opens
a new instance and preserves the phone origin. Leaving the browser releases
the listener and leaves the service and any PTY running. On Android 8 or
later, a renderer exit closes the preview streams and offers a retry in a
fresh WebView with a new loopback origin.

### 4.4 Compatibility

Both transports use the same handshake and method names. During the transition,
the backend returns an empty catalog and acknowledges the two subscription
requests sent by v0.4.16 clients at startup. It never discovers or runs their
former extensions. An older backend without `ports.list` may require a live
terminal for manual web preview. The app offers that path when possible.

### 4.5 Notification system

CLI tools, webhooks, agent completion hooks and the backend can publish
structured notifications. The backend persists them and pushes them over
the authenticated app connection. The Android foreground service can post
entries to the system tray.

**No third-party push provider.** FCM, ntfy, and UnifiedPush were considered and rejected for v0. The notification transport is the same RPC stream the app already holds open. Future addition of an external transport (FCM/UnifiedPush) is a backend-side adapter at the fan-out layer — wire schema and sender surface do not change.

**Sender API (HTTP).**

```
POST /notify        Authorization: Bearer <token>
Content-Type: application/json
Body: Notification (minus server-assigned fields)
→ 200 { id }
```

**Notification payload.**

```ts
type Notification = {
  id: string;                        // server-assigned uuid; clients echo it back
  source: string;                    // free-form, recommended "<kind>:<scope>"
                                     //   e.g. "claude-code:openvsmobile",
                                     //        "ci:nightly", "experiment:e0421"
  level: "info" | "success" | "warning" | "error";
  title: string;                     // ≤80 chars
  body?: string;                     // plain text, ≤16KB recommended
  fields?: { key: string; value: string }[];      // structured key/value pairs
  links?: { title: string; url: string }[];       // tap → external browser
  action?:                                         // tap on the notif itself
    | { kind: "open-url"; url: string }
    | { kind: "copy"; text: string }
    | { kind: "open-workspace"; workspaceId: string }
    | {
        kind: "open-terminal";
        sessionId?: string;         // app terminal id, when known
        backendId?: string;         // client-local backend id; absent means active backend
        externalSessionId?: string; // e.g. zellij session name; enough for adopt/reattach
      };
  spoken?: {                       // preferred accessible announcement text
    title?: string;
    body: string;
    detail?: string;
  };
  groupKey?: string;                 // consecutive notifs with same key collapse in UI
  supersedes?: string;               // id of an earlier notif this replaces
                                     //   (progress updates → final result)
  important?: boolean;               // pinned; never auto-deleted by TTL
  ttl?: number;                      // seconds; default 7 days; important wins
  timestamp: number;                 // unix epoch ms; server fills if omitted
};
```

**RPC surface (client-facing).**

| Method                        | Direction        | Purpose                                    |
|-------------------------------|------------------|--------------------------------------------|
| `notification.subscribe`      | client → backend | start receiving live `notification.*` push |
| `notification.unsubscribe`    | client → backend | stop receiving                             |
| `notification.list`           | client → backend | `{ since?, limit, source?, includeRead? }` → `{ items, cursor? }` |
| `notification.markRead`       | client → backend | `{ ids }` → broadcasts `notification.readChanged` |
| `notification.delete`         | client → backend | `{ ids }` → broadcasts `notification.deleted` |
| `notification.markImportant`  | client → backend | `{ id, important }` — pins / unpins from TTL GC |
| `notification.agentHookStatus` | client → backend | read-only Claude Code / Codex Stop-hook status check |
| `notification.installAgentHooks` | client → backend | idempotently install or repair Claude Code / Codex Stop hooks |

Push notifications already listed in §4.1: `notification.show`, `notification.readChanged`, `notification.deleted`, `notification.superseded`.

**Persistence (SQLite).** Backend uses `better-sqlite3` (synchronous, single-file db). Schema:

```sql
CREATE TABLE notifications (
  id            TEXT PRIMARY KEY,
  source        TEXT NOT NULL,
  level         TEXT NOT NULL,
  title         TEXT NOT NULL,
  body          TEXT,
  payload       TEXT,        -- JSON blob with fields, links, action and spoken
  group_key     TEXT,
  supersedes    TEXT,        -- id of notif this replaced (history pointer)
  superseded_by TEXT,        -- non-null = this notif was superseded (history entry)
  important     INTEGER DEFAULT 0,
  timestamp     INTEGER NOT NULL,
  ttl_until     INTEGER,
  read_by       TEXT,        -- JSON array of device ids
  created_at    INTEGER NOT NULL
);
CREATE INDEX idx_notifs_ts        ON notifications(timestamp DESC);
CREATE INDEX idx_notifs_source_ts ON notifications(source, timestamp DESC);
CREATE INDEX idx_notifs_group     ON notifications(group_key);
```

Garbage collection runs opportunistically — at most once per hour on `notification.list` calls, and once per 100 inserts. Backends with no client traffic and no inserts perform no sweep, which is fine since nothing is changing. Sweeps delete rows where `ttl_until < now AND important = 0 AND superseded_by IS NULL`. Important and superseding-chain history are preserved indefinitely.

**`groupKey` semantics:** the client groups consecutive notifications with the same `groupKey` into one collapsible card. Backend does not enforce; render hint only.

**`supersedes` semantics:** when a new notification arrives with `supersedes: <id>`, the backend writes `superseded_by` on the old row, persists the new row, and broadcasts `notification.superseded { oldId, newId }`. The new notification also fires `notification.show` as usual. Clients hide superseded entries from the main feed but can reveal them via "show history" on the superseding entry.

**Multi-device semantics.** Every client maintains a stable `deviceId` (UUID, persisted in SharedPreferences). `notification.markRead` writes the device id into the `read_by` JSON array; backend broadcasts `notification.readChanged` so other devices update their UI. Notifications fan out to **all** connected clients — there is no concept of a "primary" device.

**CLI tool (`mobile-notify`).** Single Node script, bundled in the backend tarball under `bin/`. Behavior:

- Local: reads `~/.config/openvsmobile-next/config.json` for port and token; POSTs to `http://127.0.0.1:<port>/notify`.
- Remote: `--server host:port --token $TOKEN`, or env `OPENVSMOBILE_SERVER` / `OPENVSMOBILE_TOKEN`.
- Args: `--source`, `--level`, `--title`, `--body`, `--field k=v` (repeatable), `--link title=url` (repeatable), `--action open-url:URL` or `copy:TEXT` or `open-workspace:ID` or `open-terminal:ID`, `--group-key`, `--supersedes`, `--important`, `--ttl`.
- `--from-json -` reads the full payload from stdin (for scripts that already have JSON ready).
- `--from-agent-hook` reads a Claude/Codex-style hook envelope from stdin and translates it; if only a zellij session name is known, the generated `open-terminal` action may carry `externalSessionId` without `sessionId` so the app can adopt/reattach lazily. `--from-claude-hook` remains a compatibility alias.
- Exit codes: 0 success, 2 args, 3 network, 4 auth, 5 server error.

**Agent Stop hooks.** The backend tarball also bundles a tiny hook bridge for
Claude Code / Codex. `install.sh` runs it after the backend has started and
`runtime.json` exists. It scans the user's global Claude Code / Codex configs,
adds an idempotent `Stop` hook when those configs are present, and posts through
`mobile-notify --from-agent-hook`. The older `--from-claude-hook` spelling is a
compatibility alias for existing installs. This is best-effort: malformed or
absent agent configs are logged to stderr and never fail backend installation.
Stop notifications include the last assistant message when the hook envelope or
transcript exposes it. When the hook runs inside a backend-managed zellij
session (`ovsm-*`), the notification action deep-links back to that terminal
session. The authenticated admin RPC `notification.agentHookStatus` runs the
same scanner in read-only mode so Settings can show status without touching the
user's agent config. `notification.installAgentHooks` re-runs the installer and
returns structured per-agent statuses so Settings can repair hooks after the
user installs or reconfigures Claude Code / Codex.

**Foreground service (Flutter / Android).** App starts a `flutter_foreground_task`-backed service on launch (gated by a Settings toggle, default on). The service holds the configured backend RPC stream, calls `notification.subscribe`, and on `notification.show` posts to the Android system tray via a channel chosen from the `level` field:

| level     | Android channel importance | Sound  |
|-----------|----------------------------|--------|
| `info`    | low                        | no     |
| `success` | low                        | no     |
| `warning` | default                    | default|
| `error`   | high                       | default|

The persistent foreground notification ("openvsmobile-next active") is low-importance, silent, and serves only as Android's required indicator that a foreground service is running. OEMs (Xiaomi/Huawei/Oppo) that aggressively kill background services require a battery-whitelist exception; the onboarding flow documents this — same trade-off as Telegram / K-9 Mail.

**UI placement (chrome).** A bell icon in the app bar, visible from every tab with an unread-count badge. Tap → full-screen notification center with:

- List sorted by `timestamp DESC`, grouped by `groupKey` when consecutive.
- Per-source filter pills along the top.
- Each item shows its source, level, title, expandable plain text body, links and relative timestamp.
- Long-press: mark read / delete / pin / mute source.
- Tap: execute `action` if present (open url, open workspace, open terminal, copy text); else expand inline.
- The notification center displays stored text, fields, links and supported actions. It ignores retired reply and widget metadata on older rows.

**Settings.** Per-source rules (mute, priority override, sound override), quiet hours, default TTL, foreground-service toggle.

**Auth and publish tokens.**

The backend has exactly two token *classes*:

| Class     | Scope                                                              | How issued                            |
|-----------|--------------------------------------------------------------------|---------------------------------------|
| `auth`    | Everything: frontend RPC stream, `/notify`, `/hook`, future endpoints | One per backend; in `config.json`  |
| `publish` | `/notify` and `/hook` only — never frontend RPC, never any read RPC | Many; minted from Settings UI         |

The single bearer in `config.json` is the `auth` token (existing behavior — unchanged). `publish` tokens are layered on top: they exist so URLs can be pasted into third-party systems (GitHub Actions, Grafana, Uptime Kuma, shortcuts) without handing those systems the keys to the whole backend.

**Why two classes, not N capabilities.** A single-user system doesn't need a permission lattice. The split that matters is "can send" vs "can read/control" — anything finer is overhead with no payoff. Sender tokens can't list, mark-read, or delete other people's notifications; they can only create.

**Publish token record (SQLite).** Stored in a new file `~/.config/openvsmobile-next/tokens.db` — separate from `notifications.db` because the lifetimes are unrelated (revoking a token must not touch notification history; sweeping notifications must not touch tokens).

```sql
CREATE TABLE publish_tokens (
  id             TEXT PRIMARY KEY,    -- short opaque id, surfaced in UI/logs
  secret_hash    TEXT NOT NULL,       -- sha256 of the secret; the secret itself is shown once at mint
  label          TEXT NOT NULL,       -- user-supplied human name, e.g. "github-actions-nightly"
  source_prefix  TEXT,                -- nullable; if set, publishes must have source = "<prefix>" or source starts with "<prefix>:"
  created_at     INTEGER NOT NULL,
  last_used_at   INTEGER,             -- updated opportunistically; not on every request
  revoked_at     INTEGER              -- non-null = revoked; rows kept for audit
);
CREATE INDEX idx_pub_tok_revoked ON publish_tokens(revoked_at);
```

The secret itself is never stored — `sha256(secret)` is. On mint the UI shows the secret once with a copy button and warns it cannot be retrieved later. Lost token → revoke and mint a new one. This is the same shape as GitHub PATs, npm tokens, Cloudflare API tokens.

**Wire forms.** A request authenticates via *either*:

- `Authorization: Bearer <secret>` — same shape as today's `/notify`. Used by CLI and direct integrations.
- Path segment `/hook/<token-id>.<secret>/...` — used by the permissive `/hook` endpoint (separate patch) so URLs are paste-friendly. The combined `<id>.<secret>` form keeps the wire single-segment while letting the backend look up by id without scanning every row.

Both forms accept either token class. Endpoints decide what they require:

| Endpoint     | Accepts                        | Notes                                                       |
|--------------|--------------------------------|-------------------------------------------------------------|
| Frontend RPC | `auth` only                    | WebSocket `/rpc` or Iroh stream; no read access via publish tokens. |
| `/notify`    | `auth` or `publish`            | Strict schema; backwards-compatible with today's senders.   |
| `/hook/...`  | `auth` or `publish`            | Permissive schema (separate patch). URL form available.     |

**Source-prefix enforcement.** When a `publish` token has a non-null `source_prefix`:

- The incoming notification's `source` must equal the prefix, or begin with `<prefix>:`.
- `claude-code` matches `claude-code` and `claude-code:openvsmobile`, but **not** `claude-code-rogue`. The `:` boundary prevents prefix-confusion attacks.
- Violation returns `403 { error: "source not permitted by token" }` and is logged with the token id.

`auth` tokens are not source-restricted.

**Revocation.** `revoked_at` is checked on every authenticated request via a small in-memory cache (1s TTL) over the active tokens. Revoke takes effect within 1s without restart. Revoked rows are kept for audit; a separate retention job (out of scope here) may prune them after N months.

**Rate limiting.** Per-token leaky bucket, defaults 60/min and 600/hour. Configurable per-token via Settings. Bucket state is in-memory only — survives single-process restarts as "burst reset", which is acceptable for this use. Excess requests return `429 { error: "rate limit" }` with `Retry-After`. `auth` tokens are unlimited.

**Last-used update.** Updated at most once per minute per token (debounced write) — avoids a write on every publish in the hot path. Surfaced in the Settings token list as a human-readable relative time ("3 minutes ago", "never used"), so users can identify tokens safe to revoke.

**RPC surface (admin, `auth` only).**

| Method                              | Purpose                                                                   |
|-------------------------------------|---------------------------------------------------------------------------|
| `auth.publishTokens.list`           | `{}` → `[{ id, label, sourcePrefix, createdAt, lastUsedAt, revokedAt }]`. Never returns secrets. |
| `auth.publishTokens.create`         | `{ label, sourcePrefix?, rateLimit? }` → `{ id, secret }`. Secret shown once. |
| `auth.publishTokens.revoke`         | `{ id }` → `{ ok }`. Idempotent.                                          |
| `auth.publishTokens.relabel`        | `{ id, label }` → `{ ok }`. For maintenance; does not invalidate the token. |

No "rotate" — that's just `create` + use new + `revoke` old, and conflating the steps invites partial-failure bugs.

**Settings UI.** A new "Webhook tokens" page under Settings:

- List of active tokens: label, source-prefix chip (or "any source"), rate-limit chip, last-used relative time, revoke button.
- "New token" button → modal: label (required), source prefix (optional, with a one-line explainer), rate limit (defaults shown). On submit, shows the secret + a "copy URL" helper that pre-builds a `Bearer` header snippet and a `/hook` URL template (the latter goes live when `/hook` lands).
- Revoked tokens collapsed under a "Revoked" expander, read-only.

**Out of scope for this patch (tracked separately):**

- The permissive `/hook/<source>` endpoint and its schema-coercion rules.
- The `ovs-notify` CLI's flags for selecting a publish token rather than the auth token.
- A "scope token to a single workspace" axis — likely unneeded; source-prefix already covers the practical cases.

**Permissive `/hook` endpoint.**

`/notify` is strict on purpose: schema validation prevents accidental garbage from reaching the inbox. But "strict JSON in a typed body" is hostile to the systems we most want to integrate with — Grafana, Uptime Kuma, GitHub Actions, iOS Shortcuts, IFTTT, monitoring scripts that just want to fire a curl. `/hook` is the paste-friendly entry point. It accepts looser bodies, then coerces into the same `Notification` shape and hands off to the same `hub.publish`.

**URL shape.**

```
POST /hook/<token-id>.<secret>/<source>           # path-segment auth, paste-friendly
POST /hook/<source>            Authorization: Bearer <secret>
GET  /hook/<token-id>.<secret>/<source>?title=...&body=...&level=...
```

- `<source>` in the URL is **authoritative**. If the body also contains `source`, return `400 { error: "source in body conflicts with URL" }`. Otherwise tokens with prefix `grafana-` could mint `claude-code` notifications via body shenanigans.
- `<source>` is URL-segment encoded; max 64 chars; restricted to `[A-Za-z0-9._:-]`. Reject otherwise with 400.
- `GET` is supported only via path-segment auth — the URL is the whole credential, that's the point. `GET` with `Authorization` header is allowed but pointless; not forbidden.
- `GET` requires `?title=` (since there's no body to derive from). `POST` requires either a `title` field or a non-empty body (first line, up to 80 chars, used as title).

**Body coercion by Content-Type.**

| Content-Type                          | Behavior                                                                                       |
|---------------------------------------|------------------------------------------------------------------------------------------------|
| `application/json`                    | Parse as partial `Notification`. Same fields as `/notify`. `source` must be absent (see above). |
| `application/x-www-form-urlencoded`   | Flat key=value → notification fields. Aliases applied (see below).                              |
| `text/plain` (or missing C-T)         | Whole body → `body` field. Title derived from first non-empty line (≤80 chars) unless query string supplies `title=`. Level defaults to `info`. |
| anything else                         | `415 { error: "unsupported content type" }`.                                                    |

**Field aliases** (applied to form and query-string inputs only; JSON path uses the canonical names from `/notify`):

| Canonical field    | Accepted aliases                                              |
|--------------------|---------------------------------------------------------------|
| `title`            | `title`, `subject`, `summary`                                 |
| `body`             | `body`, `message`, `text`, `description`                      |
| `level`            | `level`, `severity`, `priority` — values: `info`/`success`/`warning`/`error`, plus `low`→`info`, `high`→`warning`, `critical`→`error` |
| `groupKey`         | `groupKey`, `group_key`, `group`, `dedup`                     |
| `important`        | `important`, `pinned` — truthy values: `1`, `true`, `yes`     |
| `ttl`              | `ttl`, `ttl_seconds`                                          |
| `action`           | A bare `url=` alone is sugar for `action={kind:open-url,url:...}` |

Unknown keys are **silently dropped** (not 400). Webhook sources frequently splatter extra metadata we don't care about; rejecting noise would make integrations brittle.

**Idempotency.** Optional `Idempotency-Key` header (≤128 chars). The backend keeps a small map `key → notification.id` for 24h. A second request with the same key returns `200 { id }` with the original id and does **not** publish a second time. This is what makes retrying webhooks safe — Grafana, GitHub, and most monitoring tools retry on network errors.

Distinct from `groupKey` (which collapses display) and `supersedes` (which chains a progress thread). Idempotency = "I already sent this; do nothing." Implementations:

- v0: in-memory `Map<key, {id, expiresAt}>`. Resets on restart, which is acceptable — duplicates after a backend restart are rare and a single duplicate is far better than getting nothing.
- v1: persist in `tokens.db` if the burst-after-restart case proves real.

**Size and rate caps.**

- Body: 1 MiB hard cap (same as `/notify`).
- Query string: 8 KiB.
- Per-token rate limit: defined in the token model above; applies to both `/notify` and `/hook` summed.

**Response shape** — identical to `/notify`: `200 { id }`, `400 { error }`, `401`, `403 { error }`, `413 { error }`, `415 { error }`, `429 { error }` with `Retry-After`, `500 { error }`.

**Audit logging.** Every accepted hook request logs `{ token_id, source, content_type, bytes, level, idempotent_hit }` at info level — enough to debug a misbehaving sender without dumping bodies (which may contain user data).

**CORS.** Off. `/hook` is a server-to-server / agent-to-server endpoint; browser-originated POSTs are not a target. Browser-based senders (bookmarklets, web extensions) are deferred until there's demand and a clear story for token storage in that context.

**Named transformers (reserved, not implemented).** Many third-party systems can only emit their native shape (Grafana alertmanager JSON, Prometheus alerts, etc.). Rather than auto-detecting them — which couples us to other projects' schema churn — the URL convention `?transform=<name>` is reserved for opt-in adapters:

```
POST /hook/<token>/<source>?transform=grafana
```

A transformer is a backend-side pure function `(headers, rawBody) → Partial<Notification>`. None are implemented in this patch; the first one (likely `grafana`) lands in a separate patch on demand. Until then, users wire their own one-line shim in the source system's webhook template — most monitoring systems support templating.

**Out of scope for this patch:**

- Named transformers (`grafana`, `github`, `alertmanager`, …) — reserved, separately patched.
- CORS preflight handling — browsers aren't a target.
- HMAC body signing as an alternative to bearer tokens — useful if GitHub-style signature verification matters; not a v0 requirement.

## 5. Backend stack and deployment

- The backend uses Node.js and TypeScript.
- The Flutter client uses one RPC stream per backend with authentication,
  workspaces, terminals, web traffic, git and notifications all
  multiplexed). Iroh is the default remote transport; WebSocket at `/rpc`
  remains available for local/LAN compatibility and debugging.
- Where the backend runs:
  - **Primary target**: paired developer machine (laptop, workbuddy
    node, etc.). The phone is a thin client over network.
  - **Secondary target**: on-device under Termux (advanced users only).
- Pairing: QR code emits either `{ host, port, token }` for WebSocket or
  `{ irohTicket, irohEndpointId, alpn, token }` for Iroh. Flutter stores
  it. Token is rotatable. No multi-user / multi-tenant story in v0.

### 5.1 Session persistence (process-level state)

Backend state is **process-global**, not per-connection. A `Connection`
object is an authenticated subscriber to the shared registries; it does
not own them. Implications:

- **Workspaces survive client disconnects.** Closing the client transport does
  not implicitly close any workspace. Workspaces only end on explicit
  `workspace.close` or on backend process exit.
- **PTYs survive client disconnects.** Each terminal session is owned
  by its workspace, not its originating connection. When no client is
  attached, the PTY keeps running and its output accrues into a
  **per-session circular scrollback buffer** (default ~1 MB / ~8 000
  lines, configurable).
- **Reattach on reconnect.** After `auth.handshake`, the client calls
  `workspace.list` to see what's already running. For each session it
  cares about, it calls `terminal.history({ sessionId, maxBytes? })`
  to drain the scrollback, then subscribes to live `terminal.data`
  notifications. The history call returns
  `{ scrollbackBase64, bytesDropped }` so the client knows whether the
  buffer overflowed.
- **Multi-client by accident.** Two clients connecting concurrently
  see the same workspaces and terminals. PTY input from either client
  is serialized at the kernel; output streams to both. This is closer
  to VSCode Live Share than to "one user, one window" — a feature for
  "I left my phone open and now my laptop wants to follow along",
  not a bug.
- **Process restart is not persistence.** When the backend process
  itself dies, workspaces and PTYs go with it. Persisting full PTY
  state across process restarts is tmux-grade work and is **not** a
  v0 goal — users who need that run `tmux` inside our terminal.

### 5.2 Deployment / installation roadmap

The phone is a thin client; the backend lives on a paired machine.
Getting the backend onto that machine is the friction we're optimizing.

- **v0**: manual install via the repo (`git clone`, `pnpm install`,
  `pnpm run dev`). Acceptable for the author's own use; hostile to
  anyone else.
- **v0.5 — install one-liner.** Ship a static `install.sh` that:
  1. Detects platform via `uname -a` (`linux-x64`, `linux-arm64`,
     `macos-arm64`, `macos-x64`).
  2. Downloads the matching backend tarball from a hosted location
     (GitHub Releases is the obvious choice). The tarball bundles a
     compiled Node runtime (`bun build --compile` or `pkg`) plus the
     `node-pty` prebuilt for that platform.
  3. Unpacks to `~/.openvsmobile-next/`, writes a `config.json` with
     a generated token, optionally drops a systemd-user unit / launchd
     plist for autostart.
  4. Prints `host:port:token` (and a QR code form) for the user to
     paste into the Flutter app.
  Cost: a release pipeline that fans out per-platform tarballs, plus
  hosting. No SSH client on the phone, no Live-Share-grade tunnelling.
  This is the next major deployment step after the post-P1 hardening
  passes. See §8.
- **v1+ — full Remote-SSH-style bootstrap (deferred).** Embed an SSH
  client in the Flutter app, let the user enter `user@host`, app
  SSHes in, runs the install script if needed, opens an SSH local
  forward, and connects to the backend through the tunnel.
  Cost: real SSH client in Dart (`dartssh2`-class), platform-specific
  key storage, known_hosts management, port forwarding, and a
  permanent maintenance debt for the release pipeline. See §9 for the
  open question; this is not in v0 and not in v0.5.

## 6. Borrowed VSCode data formats (and what we don't borrow)

We are not consuming VSCode extensions as code, but VSCode normalized
several useful data formats. We can adopt them without coupling to the
runtime.

**Borrowed (data-only, no JS executed):**

- **TextMate grammars** for syntax highlighting.
- **JSON color themes** — directly loadable.
- **Snippets** — same JSON format VSCode uses.
- **Language configurations** — bracket pairs, comment markers, etc.

**Not borrowed:**

- The `vscode.*` API surface. We do not stub it, even partially.
- `extension.js` entry points and `.vsix` packaging.

## 7. What gets deleted, reshaped, or kept

Legacy code is not load-bearing for the new direction. The user has
authorized a full client rewrite. Items marked **reusable** are
convenience reuse, not constraints — anything that fights the new
shape should be rewritten, not retrofitted.

| Component                                 | Disposition          | Notes |
|-------------------------------------------|----------------------|-------|
| `openvscode-server/` submodule            | **Delete**           | Drop the fork; no in-tree extension to host. |
| `extensions/openvsmobile-bridge`          | **Delete**           | Subsumed by the new backend. |
| `server/internal/bridge`                  | **Delete**           | No bridge to forward to. |
| `server/internal/claude` (CLI wrapper)    | **Delete**           | Users launch claude via terminal. |
| `server/internal/github` (device-flow)    | Reusable (port to TS)| Device-flow auth is independent of the rest. Keep behavior, rewrite in Node. |
| `server/internal/terminal` (Go PTY)       | **Replace** with `node-pty` | Behavior reusable as a reference; code itself goes. |
| `server/` (Go entry, routing, WS)         | **Delete**           | Replaced by Node backend. |
| `app/` Flutter chat UI / session browser  | **Delete**           | Out of scope. |
| `app/` Flutter file viewer + terminal UI  | **Reusable**         | Components of the new core surface. |
| `app/` Flutter git status / diff views    | **Reusable** (trim)  | Keep read-only paths; write actions deferred. |
| `docs/claude-session-format.md`           | Archive              | No longer load-bearing. |
| `docs/terminal-vt-validation.md`          | Reusable             | Still relevant to the new terminal. |
| `docs/github-auth-backend.md`             | Reusable             | Update for Node port. |
| `decisions.md`                            | Rewrite              | Most entries assume the old architecture. |
| `CLAUDE.md`                               | Rewrite              | See §10. |
| `project-index.yaml`                      | Rewrite              | Requirements need to be re-derived for the new scope. |

## 8. Migration plan (sketch)

Phases, not deadlines. Each phase is small enough to be a single PR.

- **P0 — Doc ratification.** ✅ landed at `a4f9677`. Design doc
  committed; `CLAUDE.md` and `project-index.yaml` rewrite still
  deferred to a later doc-hygiene pass.
- **P1 — Node backend skeleton + Flutter core.** ✅ landed at
  `2d54792` (a single commit; backend and client co-developed). Auth,
  workspace-as-window registry, scoped `fs.*`, multi-PTY per
  workspace, WebSocket JSON-RPC, app-bar workspace switcher with
  step-by-step picker, Files tree + read-only viewer, Terminal tab
  chip strip backed by `xterm.dart`. Legacy `server/`, `app/`, and
  `openvscode-server/` are untouched.
- **P1.5 — Hardening pass.** Reviewer-flagged correctness items
  (symlink-safe `fs.*`, ID lifecycle nits) and WeChat-style network
  resilience (state machine, exponential backoff, `connectivity_plus`
  awareness, `AppLifecycleState.resumed` reconnect, `system.ping`
  heartbeat, request queueing during reconnect). Banner stays neutral
  until terminal failure.
- **P1.6 — Terminal session persistence.** Lift `WorkspaceRegistry`
  to process-global; add per-session circular scrollback buffer
  (~1 MB / 8 000 lines); add `terminal.history({sessionId, maxBytes?})`
  RPC; client replays history on reconnect/focus. After this lands,
  closing the app or losing the network no longer kills running
  `claude`/`tmux`/`vim` sessions on the backend. Multi-client view
  of the same registry falls out for free. See §5.1.
- **P1.7 — Install one-liner + release tarballs.** Compile a static
  Node binary per `(linux x64, linux arm64, macos arm64, macos x64)`
  including the `node-pty` native binding; host on GitHub Releases;
  ship `install.sh` that detects platform, downloads, unpacks to
  `~/.openvsmobile-next/`, writes config + token, prints
  `host:port:token` for the Flutter app. See §5.2. **No SSH from the
  phone in this phase**; the user runs the one-liner via their own
  terminal.
- **P2 — Flutter UX.** Files, Terminal, Ports and Settings share the same
  navigation shell. Validate small screens, reconnect and backend switches.
- **P6 — Demolition.** Delete `openvscode-server/`, `server/`,
  `extensions/openvsmobile-bridge`, and the legacy Flutter screens.
  Update build pipelines and CI.

## 9. Open questions and risks

- **PTY on Android.** Local PTY in Termux works; PTY *from the phone
  client connecting to a remote backend* is the primary path and just
  needs network. The Termux-on-device path is a stretch goal.
- **Web compatibility.** A loopback web service may rely on an exact
  origin or private launch path. Keep terminal link opening available for
  tools that require those paths. Never log private launch queries.
- **SSH-driven auto-bootstrap from the phone (Remote-SSH parity).**
  Deferred to v1+. Trigger to reopen: the install one-liner from
  §5.2 / P1.7 becomes a friction point users complain about (e.g.,
  onboarding new machines weekly, or shipping the app to non-devs).
  Open sub-questions when it does: SSH library on Dart for Android
  and iOS, secure key storage on the phone, known_hosts handling,
  jump-host / proxy-jump support, the binary-distribution maintenance
  matrix that goes with it. Not in v0, not in v0.5.
- **Cross-process-restart terminal persistence.** §5.1 calls out that
  P1.6 terminal persistence covers client disconnect, not backend
  restart. If users want `claude`/`tmux` to survive backend restarts,
  the answer for now is "run `tmux` yourself inside our terminal".
  Reopen if users push back; persisting full PTY state to disk is
  tmux-grade work and we don't want to build it speculatively.
