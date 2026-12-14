# Terminal web preview

Use a matching backend and Android app build. In **Terminal**, start an HTTP or HTTPS server on the backend machine. Tap the globe in the terminal toolbar. Choose a recent loopback link or enter a port and set **Use HTTPS** if needed. Leave full screen first if the toolbar is hidden.

## Try a local page

From a scratch directory containing an index.html file, run
`python3 -m http.server 8000 --bind 127.0.0.1` and enter 8000 in the picker.
Back returns to the PTY. Ctrl+C in the terminal stops the server.

## Try DeepSeek Harness

Run `dsh web --no-open --host 127.0.0.1 --port 0` in the workbench terminal with [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) installed. Choose the matching row under **From terminal output**. Port zero asks DSH to choose a free port. Entering only the port omits the private launch query. Avoid sharing terminal captures that contain this link. Choose the workspace and model in Harness.

![DeepSeek Harness in a 390 by 844 Chromium viewport through the Dart relay](mobile-preview.png)

## Scope and lifecycle

- The picker reads rendered terminal text on demand. It recognizes HTTP and HTTPS URLs for localhost, 127.0.0.1 and 0.0.0.0. It keeps the last link per port and hides paths and queries in the menu. It does not enumerate listening services.
- Each authenticated RPC connection owns one preview for a live terminal. The preview connects to backend loopback only. A terminal inside SSH or a container needs a service reachable on the backend host. A terminal session identifies the backend, not ownership of a port.
- The phone binds a temporary local browser origin. The existing RPC connection transports the page, HTTP assets and WebSocket upgrades. There is no extra public listener, plugin manifest, native JavaScript bridge or SSH setup.
- For HTTPS the backend terminates TLS on the loopback hop and accepts unverified development certificates. The WebView uses a local HTTP origin. HTTP/1.1 and same-origin navigation are supported. Secure cookies, absolute URLs pointing back to the server's original address, strict host checks and cross-origin login redirects can fail. Only preview trusted development services. Use a private encrypted backend connection.
- On reconnect the app reopens the preview on the same local origin. Existing sockets close. The page can reconnect or the user can reload. Closing the page releases the listener and its streams. The server continues running in the terminal.

## RPC

`terminal.web.open` accepts a sessionId, port and optional https flag and returns an instance scoped to that connection. `terminal.web.connect` carries the first HTTP request bytes. Subsequent writes use `terminal.web.write`. Both send base64 chunks with an instance and stream id. The server pushes ordered `terminal.web.data` and `terminal.web.closed` events with per-stream versions. A gap ends the stream. `terminal.web.close` releases a stream and `terminal.web.dispose` releases the entire preview. A connection may hold up to sixteen simultaneous streams.
