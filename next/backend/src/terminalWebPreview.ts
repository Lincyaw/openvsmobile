import { randomUUID } from "node:crypto";
import { createConnection, type Socket, type TcpNetConnectOpts } from "node:net";
import { connect as connectTls } from "node:tls";
import type { WebSocket } from "ws";
import { RPC_ERR, RpcError, sendNotification } from "./rpc.js";

const MAX_STREAMS = 16;
const MAX_CHUNK = 65536;
type Stream = { socket: Socket; version: number };

// One foreground browser per connection. Closing it never kills the PTY
// or the server that the user started there.
export class TerminalWebPreview {
  readonly instance = randomUUID();
  private readonly streams = new Map<string, Stream>();

  constructor(
    readonly sessionId: string | undefined,
    private readonly port: number,
    private readonly https: boolean,
  ) {
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
      throw new RpcError(RPC_ERR.invalidParams, "Invalid HTTP port");
    }
  }

  close() {
    for (const stream of this.streams.values()) stream.socket.destroy();
    this.streams.clear();
  }

  async channel(ws: WebSocket, action: string, id: string, data?: unknown) {
    if (ws.readyState !== ws.OPEN) {
      throw new RpcError(RPC_ERR.notReady, "Web service unavailable");
    }
    const streams = this.streams;
    if (!/^[a-z0-9-]{1,64}$/.test(id))
      throw new RpcError(RPC_ERR.invalidParams, "Invalid stream id");
    const existing = streams.get(id);
    if (action === "close") {
      existing?.socket.destroy();
      return;
    }
    if (action === "write") {
      if (
        !existing ||
        typeof data !== "string" ||
        data.length > 87384 ||
        existing.socket.writableLength > MAX_CHUNK * 4
      ) {
        throw new RpcError(RPC_ERR.invalidParams, "Invalid web stream write");
      }
      await new Promise<void>((resolve, reject) => {
        existing.socket.write(Buffer.from(data, "base64"), (err) => {
          if (err) reject(new RpcError(RPC_ERR.notReady, "Web stream closed"));
          else resolve();
        });
      });
      return;
    }
    if (action !== "connect" || existing || streams.size >= MAX_STREAMS) {
      throw new RpcError(RPC_ERR.invalidParams, "Cannot open web stream");
    }

    if (
      typeof data !== "string" ||
      data.length > 87384 ||
      !/^(GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS) \//.test(
        Buffer.from(data, "base64").subarray(0, 12).toString(),
      )
    ) {
      throw new RpcError(RPC_ERR.invalidParams, "Expected an HTTP request");
    }
    // Some dev servers bind localhost only on IPv6. Keep both candidates
    // local and avoid a dependency on the machine's DNS configuration.
    const loopback: TcpNetConnectOpts = {
      host: "localhost",
      port: this.port,
      autoSelectFamily: true,
      lookup: (_host, _opts, cb) => cb(null, [
        { address: "127.0.0.1", family: 4 },
        { address: "::1", family: 6 },
      ]),
    };
    // TLS must own the dial. Wrapping a pending TCP socket can leave TLS
    // attached to a discarded handle when Node retries on IPv6.
    const socket = this.https
      ? connectTls({
          ...loopback,
          servername: "localhost",
          ALPNProtocols: ["http/1.1"],
          // Accept development certificates only on the loopback hop.
          rejectUnauthorized: false,
        })
      : createConnection(loopback);
    const stream = { socket, version: 0 };
    streams.set(id, stream);
    const params = () => ({
      instance: this.instance,
      stream: id,
      version: ++stream.version,
    });
    socket.on("error", () => socket.destroy());
    socket.write(Buffer.from(data, "base64"));
    socket.on("close", () => {
      if (streams.delete(id)) {
        sendNotification(ws, "terminal.web.closed", params());
      }
    });
    // Bound queued bytes to one write per stream, including on Iroh.
    socket.on("data", (chunk: Buffer) => {
      socket.pause();
      if (ws.readyState !== ws.OPEN) {
        socket.destroy();
        return;
      }
      ws.send(
        JSON.stringify({
          jsonrpc: "2.0",
          method: "terminal.web.data",
          params: { ...params(), data: chunk.toString("base64") },
        }),
        (error) => {
          if (error) socket.destroy();
          else socket.resume();
        },
      );
    });
  }
}
