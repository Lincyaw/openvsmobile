import { execFileSync } from "node:child_process";
import { createServer as createHttpsServer } from "node:https";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { createServer, type RequestListener } from "node:http";
import type { AddressInfo } from "node:net";
import { expect, it } from "vitest";
import { WebSocket, WebSocketServer } from "ws";
import { dispatch, type RpcContext } from "../src/rpc.js";

function developmentServer(handler: RequestListener) {
  const dir = mkdtempSync(join(tmpdir(), "terminal-https-"));
  try {
    execFileSync(
      "openssl",
      [
        "req",
        "-x509",
        "-newkey",
        "rsa:2048",
        "-nodes",
        "-days",
        "1",
        "-subj",
        "/CN=localhost",
        "-keyout",
        "key.pem",
        "-out",
        "cert.pem",
      ],
      { cwd: dir, stdio: "ignore" },
    );
    return createHttpsServer(
      {
        key: readFileSync(join(dir, "key.pem")),
        cert: readFileSync(join(dir, "cert.pem")),
      },
      handler,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

it.each([false, true])(
  "previews a terminal service, tracks ordering and preserves it (HTTPS %s)",
  async (https) => {
    const handler: RequestListener = (req, res) => {
      res.writeHead(200, { Connection: "close" });
      res.end("preview " + req.url);
    };
    const server = https ? developmentServer(handler) : createServer(handler);
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const port = (server.address() as AddressInfo).port;
    const wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
    await once(wss, "listening");
    const client = new WebSocket(
      "ws://127.0.0.1:" + (wss.address() as AddressInfo).port,
    );
    const [ws] = await once(wss, "connection");
    const ctx = {
      ws,
      subscriber: { ws },
      state: { findSession: (id: string) => (id === "t" ? {} : null) },
    } as unknown as RpcContext;
    const call = (name: string, params: object) =>
      dispatch(ctx, {
        method: "terminal.web." + name,
        params,
        id: 1,
        jsonrpc: "2.0",
      });
    try {
      await expect(
        call("open", { sessionId: "t", port: 65536 }),
      ).rejects.toThrow();
      await expect(
        call("open", { sessionId: "missing", port }),
      ).rejects.toThrow();
      const { instance } = (await call("open", {
        sessionId: "t",
        port,
        https,
      })) as {
        instance: string;
      };
      const data = Buffer.from(
        "GET /app HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
      ).toString("base64");
      await expect(
        call("connect", { instance: "old", stream: "a", data }),
      ).rejects.toThrow();
      const versions: number[] = [];
      let body = "";
      const finished = new Promise<void>((resolve) => {
        client.on("message", (raw) => {
          const { method, params } = JSON.parse(raw.toString());
          versions.push(params.version);
          if (method === "terminal.web.closed") resolve();
          else body += Buffer.from(params.data, "base64").toString();
        });
      });
      await call("connect", { instance, stream: "a", data });
      await finished;
      expect(body).toContain("preview /app");
      expect(versions).toEqual(versions.map((_, i) => i + 1));
      await call("dispose", { instance });
      await expect(
        call("connect", { instance, stream: "b", data }),
      ).rejects.toThrow();
      expect(server.listening).toBe(true);
    } finally {
      ctx.subscriber?.webPreview?.close();
      client.terminate();
      ws.terminate();
      wss.close();
      server.close();
    }
  },
);
