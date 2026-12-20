# openvsmobile-next backend

Node / TypeScript backend for the mobile code workbench. One persistent
JSON-RPC stream carries the app protocol; the default transport is a
WebSocket at `/rpc`, and an optional Iroh bidirectional stream can expose
the same protocol for NAT-traversed remote access. Everything that streams
(terminal output, workspace deltas) is a notification, never a polled
request. See `docs/design/mobile-code-platform.md` §4.1 for the full wire
contract.

## Local development

```bash
pnpm install --frozen-lockfile
pnpm typecheck
pnpm test           # vitest, real git in temp dirs
pnpm dev            # tsx — picks up source edits live
```

`pnpm dev` writes a runtime file at
`~/.local/state/openvsmobile-next/runtime.json` (mode 0600) with the bound
port + bearer token. By default it also includes an
`iroh` object with `endpointId`, `ticket`, `alpn`, relay URL, direct
addresses, and the resolved `relay` settings. The smoke script reads the
WebSocket fields automatically. To use a self-hosted relay instead of
n0's public infrastructure, see [`docs/iroh-relay.md`](../../docs/iroh-relay.md).

## CLI client and private relay

For terminal access from another machine, build the CLI with `pnpm build`, then
run `./bin/ovsm --help`. Follow the [CLI quick start](../cli/README.md#quick-start)
to import backend pairing data, select a machine and attach to a session.

A relay provides network reachability; this backend owns PTYs and workspaces.
When using a private relay, configure this backend with the relay environment
settings and restart it, then re-import its updated `runtime.json` into the CLI
or re-pair the app. The [relay guide](../../docs/iroh-relay.md) covers native
systemd and Docker deployments, custom TLS/QAD ports, credentials, and applying
relay settings to an existing backend user service.

## Node version

`package.json` pins `engines.node >= 25`. The release tarball bundles its
own Node 25 runtime so end users are unaffected. For local development on
Node 24:

- Preferred: `nvm use 25` (or `corepack` equivalent).
- Quick escape: add `engine-strict=false` to `.npmrc` and re-run
  `pnpm install`. Everything currently compiles and runs on Node 24, but
  this is a workaround — fix the engine version when convenient.

## Wire surface

See `docs/design/mobile-code-platform.md` §4.1 for the canonical reference.
Quick map:

- `auth.handshake`, `system.ping`
- `workspace.list` / `open` / `activate` / `close` / `current`
- `workspace.findFiles` (fuzzy file-name search, gitignore-aware, scope-safe)
- `workspace.subscribe` / `unsubscribe` (per-workspace push registration)
- `fs.listDir` (returns `{ entries, version }`; `version === 0` in picker mode)
- `fs.readFile` (accepts `ifEtag`; returns `{ etag, content }` or `{ etag, notModified: true }`)
- `terminal.create` / `write` / `resize` / `dispose` / `list` / `history`
- `git.diff` / `git.log`

Push notifications, all carrying a monotonic per-workspace `version`:

- `terminal.data` / `terminal.exit`
- `workspace.closed`
- `workspace.tree.delta` / `decoration.delta` / `head.changed` / `commit.added`
- `workspace.decoration.snapshot` (only after `subscribe` → `mode:"snapshot"`)

## Ports

`ports.list` reads the backend account's loopback and wildcard TCP listeners
on Linux (procfs) and macOS (system lsof). The list excludes the RPC listener.
Discovery never contacts a service. `terminal.web.*` carries HTTP, HTTPS and
WebSocket upgrades for an explicitly selected local port. The Ports tab
opens previews without a PTY. Terminal links carry their session ID.
See [web previews](../examples/terminal-web/README.md).
