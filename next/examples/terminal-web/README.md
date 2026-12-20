# Ports and terminal web previews

Use matching backend and Android app builds. In **Ports**, choose the backend
and select **HTTP** or **HTTPS** next to a listener. Use **Open port** to enter
a number manually. No workspace or terminal is required.

In **Terminal**, the globe in the toolbar also offers recent loopback links.
Use it for services that include a private launch path or query in the URL.
Leave full screen first if the toolbar is hidden.

## Try a local page

From a scratch directory containing an index.html file, run
`python3 -m http.server 8000 --bind 127.0.0.1`. In **Ports** choose **HTTP**
on the `8000` row. Back closes the preview. Ctrl+C in the shell
stops the server.

## Try DeepSeek Harness

Run `dsh web --no-open --host 127.0.0.1 --port 0` in the workbench terminal with [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) installed. Choose the matching row under **Links from this terminal**. Port zero asks DSH to choose a free port. Entering only the port omits the private launch query. Avoid sharing terminal captures that contain this link. Choose the workspace and model in Harness.

![DeepSeek Harness in a 390 by 844 Chromium viewport through the Dart relay](mobile-preview.png)

## Scope and lifecycle

- Ports reads the current backend user's TCP listeners on Linux and macOS. The list includes loopback and wildcard bindings and omits the backend RPC listener. A port may speak a different protocol or close before you open it. The list refreshes on entry, resume, reconnect and return from the browser.
- The terminal picker reads rendered output on demand. It keeps the last link per port and hides paths and queries in the menu.
- Each authenticated RPC connection owns one preview. A terminal link also identifies a live session. A service inside SSH or a container must be reachable on the backend host's loopback.
- The phone binds a temporary local browser origin. The existing RPC connection transports the page, HTTP assets and WebSocket upgrades. There is no extra public listener, native JavaScript bridge or SSH setup.
- For HTTPS the backend terminates TLS on the loopback hop and accepts unverified development certificates. The WebView uses a local HTTP origin. HTTP/1.1 and same-origin navigation are supported. Secure cookies, absolute URLs pointing back to the server's original address, strict host checks and cross-origin login redirects can fail. Only preview trusted development services. Use a private encrypted backend connection.
- On reconnect the app reopens the preview on the same local origin. Existing sockets close. The page can reconnect or the user can reload. Closing the page releases the listener and its streams. The server continues running in the terminal.

## RPC

`terminal.web.open` accepts a port, optional https flag and optional sessionId and returns an instance scoped to that connection. `terminal.web.connect` carries the first HTTP request bytes. Subsequent writes use `terminal.web.write`. Both send base64 chunks with an instance and stream id. The server pushes ordered `terminal.web.data` and `terminal.web.closed` events with per-stream versions. A gap ends the stream. `terminal.web.close` releases a stream and `terminal.web.dispose` releases the entire preview. A connection may hold up to sixteen simultaneous streams.
