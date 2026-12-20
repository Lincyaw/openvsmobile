import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { endianness } from "node:os";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

// procfs prints each 32-bit address word in host byte order. Match the
// two loopbacks used by TerminalWebPreview, including wildcard listeners.
const LITTLE_ENDIAN = endianness() === "LE";
const IPV4_LOOPBACK = LITTLE_ENDIAN ? "0100007F" : "7F000001";
const IPV4_MAPPED = LITTLE_ENDIAN
  ? "0000000000000000FFFF0000"
  : "00000000000000000000FFFF";
const LOCAL_ADDRESSES = new Set([
  "00000000",
  IPV4_LOOPBACK,
  "00000000000000000000000000000000",
  LITTLE_ENDIAN
    ? "00000000000000000000000001000000"
    : "00000000000000000000000000000001",
  IPV4_MAPPED + "00000000",
  IPV4_MAPPED + IPV4_LOOPBACK,
]);

async function linuxListeners(uid: string): Promise<number[]> {
  const tables = await Promise.all(
    ["/proc/net/tcp", "/proc/net/tcp6"].map(async (path) => {
      try {
        return await readFile(path, "utf8");
      } catch (error) {
        // A kernel without IPv6 support has no tcp6 table.
        if (
          path.endsWith("6") &&
          (error as NodeJS.ErrnoException).code === "ENOENT"
        ) {
          return "";
        }
        throw error;
      }
    }),
  );
  const ports: number[] = [];
  for (const table of tables) {
    for (const line of table.split("\n")) {
      const fields = line.trim().split(/\s+/, 8);
      if (fields[3] !== "0A" || fields[7] !== uid) continue;
      const [address, port] = fields[1].split(":");
      if (LOCAL_ADDRESSES.has(address)) ports.push(parseInt(port, 16));
    }
  }
  return ports;
}

async function darwinListeners(uid: string): Promise<number[]> {
  try {
    const { stdout } = await execFileAsync(
      "/usr/sbin/lsof",
      ["-nP", "-a", "-u", uid, "-iTCP", "-sTCP:LISTEN", "-Fn"],
      { timeout: 3000 },
    );
    const ports: number[] = [];
    for (const line of stdout.split("\n")) {
      const match =
        /^n(?:\*|127\.0\.0\.1|\[::1\]|\[::\]|0\.0\.0\.0):(\d+)$/.exec(line);
      if (match) ports.push(Number(match[1]));
    }
    return ports;
  } catch (error) {
    // lsof exits with status 1 and no output when no sockets match.
    const result = error as { code?: number; stdout?: string; stderr?: string };
    if (result.code === 1 && !result.stdout && !result.stderr) return [];
    throw error;
  }
}

// A point-in-time inventory for the authenticated user's machine. Opening
// the tab never sends a request to any service or guesses its protocol.
export async function listListeningPorts(): Promise<number[]> {
  if (!process.getuid) throw new Error("No user ID available");
  const uid = String(process.getuid());
  let ports: number[];
  if (process.platform === "linux") ports = await linuxListeners(uid);
  else if (process.platform === "darwin") ports = await darwinListeners(uid);
  else throw new Error("Unsupported platform");
  return [...new Set(ports)].sort((a, b) => a - b);
}
