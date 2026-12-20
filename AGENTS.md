# AGENTS.md

This file provides guidance to Codex when working with this repository.

## What this project is

A **mobile-native code workbench**. Flutter presents files, terminals, web previews and settings. Tools run independently on the paired backend and can expose a local web service or send a notification.

The canonical design lives at [`docs/design/mobile-code-platform.md`](docs/design/mobile-code-platform.md). When this file and the design doc disagree, **the design doc wins.**

Project-specific conventions for both code and review are at [`docs/conventions.md`](docs/conventions.md). Both human and agent reviewers apply that rulebook to anything under `next/`.

**Hard non-goals:**
- A mobile rendering of desktop VSCode.
- Running VSCode extension `.js` code or stubbing `vscode.*`. (We borrow VSCode's *data formats* — themes, grammars — not its runtime.)
- An on-device heavy editor. Editing is a non-goal for v0.
- A backend wrapper for agent CLIs. Users run Codex and Claude in their terminals.
- A native extension host or JavaScript bridge. Web previews display user-selected services over loopback.

## First principles

Read these before designing anything new. Every concrete rule under "Settled architectural decisions" is downstream of one of these. They are the *why*; the settled list is the *what*.

**Design for the long term, not the v0 surface.** v0 may implement only a slice, but the wire protocol shape must be the one we'd pick if we were building this at full scale. Getting the protocol wrong now means breaking every client later. Implementation can be lazy; the contract cannot be.

1. **Backend is the source of truth; client subscribes and renders.** No client-side polling for freshness. No "pull to refresh". If the user can perceive the UI is stale, the model is wrong — fix the push path, not the UI.

2. **Pushes are semantic, not "something changed."** A push tells the client *exactly* what changed (which paths, which branch, which version) so the client never needs a follow-up query to act on it. Vague broadcasts ("git.changed") are an anti-pattern — they force every client to re-pull and defeat the point of a push.

3. **Pull RPCs are content-addressed and cacheable.** Request-response methods (`git.diff`, `git.log`, `fs.readFile`) are keyed by content hash / commit sha / mtime+size so the client can cache aggressively and the backend can short-circuit recomputation.

4. **State carries a monotonic version; reconnect is a first-class path.** Every server-pushed event carries a `version`. On reconnect, the client asks `subscribe(sinceVersion: N)`; the backend either replays from a small journal or sends a fresh snapshot and resets the baseline. Disconnect never clears the UI — last-known state stays visible behind an "offline" indicator until resync.

5. **Per-resource subscription is in the protocol from day one.** Subscriptions carry a scope (paths, ids, …); pushes are filtered to subscribed scope. v0 may always subscribe-all, but the protocol must scale to 50k-file monorepos without a breaking redesign. Lazy / on-demand expansion is a server-side optimization layered over the same wire format, not a protocol change.

6. **Write operations stay in the terminal.** Git writes, deploys, installs and edits happen there. The backend observes the resulting changes and pushes them to the app.

7. **Multiple views are projections of one model, not separate pages.** Files / Changes / Search are filter predicates over the same tree, not independent screens. One workspace = one tree; tabs and toggles change *what's emphasized*, never *what exists*.

8. **Web previews stay local.** The phone opens services on backend loopback through the existing authenticated stream. Keep targets limited to local web ports and expose no native bridge.

## Architecture

```
next/
├── backend/   Node 25+ / TypeScript. JSON-RPC over WebSocket or Iroh.
└── app/       Flutter Android client with reconnect and web previews.
```

### Bottom navigation: 4 tabs (settled)

**Files / Terminal / Ports / Settings.**

- **Files** — directory tree + read-only viewer + git decorations (color + M/A/U/? badges) + tap-changed-file → diff. **No separate Git tab**; git is a view layer over Files.
- **Terminal** — local PTY in the Node backend. Multiple PTYs per workspace via header chips. Soft-keyboard companion bar (Esc/Tab/Ctrl-sticky/arrows/Home/End/PgUp/PgDn/Del).
- **Ports** — select the active backend, list its local listeners and open web services with HTTP or HTTPS. Manual port entry works without a PTY on current backends.
- **Settings** — backend management, pairing, SSH bootstrap, notifications, diagnostics and About.

### Core capabilities

1. **Workspaces** as UUID-keyed session contexts with recents and a directory picker in Files.
2. **File browser + git decorations + diff viewer.**
3. **Code viewer** with highlighting, search, text selection and copy.
4. **Terminal** with local PTY, ANSI rendering, soft-keyboard companion.
5. **Auth and pairing** via bearer tokens and QR codes.
6. **Web previews** from Ports or a full terminal link, scoped to the chosen backend.
7. **Notifications** from sender APIs and agent completion hooks, with terminal navigation.

### Backend ↔ frontend protocol (next/backend ↔ next/app)

Each connection begins with `auth.handshake`. Requests and pushes share the same authenticated WebSocket or Iroh stream.

- `auth.*` and `system.*` handle pairing, tokens and connection health.
- `workspace.*`, `fs.*` and `git.*` serve files and versioned workspace changes.
- `terminal.*` manages PTYs, history, external sessions and subscriptions.
- `ports.list` reads an on-demand snapshot of same-user TCP listeners on loopback or wildcard addresses. Never probe services to guess their protocol.
- `terminal.web.*` forwards HTTP, HTTPS and WebSocket upgrades. Session IDs are required for terminal-originated previews and omitted from Ports. Closing a browser must leave the process running.
- `notification.*` covers the feed, read state and agent hooks.

See [next/README.md](next/README.md) and [the design](docs/design/mobile-code-platform.md) §4 for the wire contract.

### Distribution

Backend ships as a self-contained platform tarball (portable Node + production node_modules + compiled JS + `launch.sh`) plus an `install.sh` that drops a per-user service (`systemd --user` on Linux, LaunchAgent on macOS) and emits one line of JSON (`{port, token, version, linger}`) on success.

Backend tarballs (Linux x64 + arm64, macOS x64 + arm64) and Android APKs (per-ABI + universal) are built and published together on `v*` tags by `.github/workflows/release.yml`. Native runners for backend match each target platform/arch; APK splits emerge from a single host build via `--split-per-abi`. The APK's `kBackendVersion` is substituted from the tag at build time so SSH bootstrap pulls the matching backend. APK signing degrades gracefully: with the four `ANDROID_*` secrets configured it's release-signed, without them it falls back to debug signing with a warning. See [`docs/release.md`](docs/release.md) for the full release workflow and keystore setup. The SSH-bootstrap flow in `next/app/lib/screens/ssh_bootstrap_screen.dart` streams `install.sh` over SSH stdin and parses the JSON line to populate settings.

## Settled architectural decisions (do not propose reverting)

- **No standalone Git tab.** Git is a view layer over Files.
- **No backend agent CLI wrapper.** Run the CLI in a terminal.
- **Terminal stays local PTY in the Node backend.** Kernel handles nested PTYs (tmux/zellij/`Codex` inside terminal) identically.
- **No extension runtime or native panels.** Ports and Terminal share the web preview transport.
- **No VSCode extension runtime.** No `vscode.*` shim. Themes/grammars/snippets borrowed as data formats only.
- **Settings is a top-level tab, not a More-tab sub-entry.** The current "More tab" is a transient layout artifact during migration.
- **Workspaces are UUID-keyed**, not path-keyed. Same path closed and re-opened gets a fresh id.
- **No raw filesystem path text input anywhere in the UI.** Workspace switcher uses recents list + step-by-step picker.

<!-- auto-harness:begin -->
## Project conventions

- Backend: Node ≥ 25 (bundled in release tarball), TypeScript strict, ESM. Package manager: pnpm.
- App: latest stable Flutter SDK, Android API target latest.
- Package management: `pnpm install --frozen-lockfile` (backend), `flutter pub get` (app).
- Formatting: `dart format` (app), Prettier-defaults are fine in backend.
- Validation gate (before committing): `cd next/app && flutter analyze && cd ../backend && pnpm typecheck` must pass.
- Language: discussion in Chinese, code/comments/docs in English.
- All code lives under `next/`. The legacy Go-server / OpenVSCode-fork / pre-`next` Flutter tree has been removed; if you need to reference past behavior, use `git log`.

## Active skills

- dev-loop — implement → test → vibe-verify → AI-review → measure → keep/discard
- north-star — quantifiable optimization targets with observation mechanisms
- long-horizon — autonomous decision-making with escalation ladder (L1-L5)

## North-star targets

1. **Build health** — both halves of `next/` build successfully.
   Measure: `cd next/backend && pnpm typecheck && cd ../app && flutter build apk --debug`
   (Release tarball build is CI's job — `pkg/build-tarball.sh` is not a local gate.)

2. **Test health** — 100% pass rate on what exists.
   Measure: `cd next/app && flutter test && cd ../backend && pnpm test`
   (Backend now has a vitest harness covering the workspace + git push
   surface and the unified-diff parser. The terminal / PTY persistence
   surface is still smoke-only; broaden coverage when that area sees
   changes.)

3. **Code health** — zero warnings from static analysis.
   Measure: `cd next/app && flutter analyze && cd ../backend && pnpm typecheck`

4. **Design alignment** — each feature under `next/` maps to §2 of `docs/design/mobile-code-platform.md` or is explicitly deferred.

Secondary tiebreaker: simpler code that maps cleanly to a design-doc section > clever abstractions that don't.
<!-- auto-harness:end -->
