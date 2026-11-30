import { DurableObject } from "cloudflare:workers";

// Relays opaque Noise frames between one machine (reattachd) and its devices.
// The relay never sees plaintext: it only knows the machine ID, when sockets
// connect, and how many bytes pass.
//
// Machine socket frames: [kind u8][connection u32 BE][payload].
// Device sockets carry bare Noise frames.

export interface Env {
  MACHINES: DurableObjectNamespace<Machine>;
}

const OPEN = 0;
const DATA = 1;
const CLOSE = 2;
const HEADER_LENGTH = 5;
const MAX_DEVICES = 8;
// reattachd sends a text ping every 30 seconds. Past this, its socket is
// treated as dead even if the runtime still reports it open.
const MACHINE_SILENCE_LIMIT_MS = 75_000;
const MACHINE_PATH = /^\/machines\/([A-Za-z0-9_-]{16,64})\/(connect|devices)$/;

export default {
  async fetch(request, env): Promise<Response> {
    const match = new URL(request.url).pathname.match(MACHINE_PATH);
    if (!match) return new Response("not found", { status: 404 });
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected a WebSocket", { status: 426 });
    }
    return env.MACHINES.getByName(match[1]).fetch(request);
  },
} satisfies ExportedHandler<Env>;

type Attachment = { role: "machine"; connectedAt: number } | { role: "device"; connection: number };

export class Machine extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    return new URL(request.url).pathname.endsWith("/connect")
      ? this.acceptMachine(request)
      : this.acceptDevice();
  }

  private async acceptMachine(request: Request): Promise<Response> {
    const token = request.headers.get("Authorization")?.match(/^Bearer (.{32,})$/)?.[1];
    if (!token) return new Response("unauthorized", { status: 401 });
    const digest = await sha256(token);
    const stored = await this.ctx.storage.get<string>("tokenDigest");
    if (stored === undefined) {
      await this.ctx.storage.put("tokenDigest", digest);
    } else if (stored !== digest) {
      return new Response("unauthorized", { status: 401 });
    }

    for (const socket of this.ctx.getWebSockets("machine")) socket.close(4000, "replaced");
    for (const socket of this.ctx.getWebSockets("device")) socket.close(1012, "machine reconnected");
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server, ["machine"]);
    server.serializeAttachment({ role: "machine", connectedAt: Date.now() } satisfies Attachment);
    return new Response(null, { status: 101, webSocket: client });
  }

  private acceptDevice(): Response {
    const machine = this.machine();
    if (!machine) return new Response("machine offline", { status: 503 });
    if (this.ctx.getWebSockets("device").length >= MAX_DEVICES) {
      return new Response("too many devices", { status: 429 });
    }
    const connection = crypto.getRandomValues(new Uint32Array(1))[0];
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server, ["device", `connection:${connection}`]);
    server.serializeAttachment({ role: "device", connection } satisfies Attachment);
    machine.send(frame(OPEN, connection));
    return new Response(null, { status: 101, webSocket: client });
  }

  private machine(): WebSocket | undefined {
    const socket = this.ctx.getWebSockets("machine").find((socket) => socket.readyState === WebSocket.OPEN);
    if (!socket) return undefined;
    const attachment = socket.deserializeAttachment() as Attachment;
    const connectedAt = attachment.role === "machine" ? attachment.connectedAt : 0;
    const lastHeard = this.ctx.getWebSocketAutoResponseTimestamp(socket)?.getTime() ?? connectedAt;
    if (Date.now() - lastHeard <= MACHINE_SILENCE_LIMIT_MS) return socket;
    socket.close(4001, "machine silent");
    for (const device of this.ctx.getWebSockets("device")) device.close(1012, "machine offline");
    return undefined;
  }

  async webSocketMessage(socket: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message === "string") {
      socket.close(1003, "binary frames only");
      return;
    }
    const attachment = socket.deserializeAttachment() as Attachment;
    if (attachment.role === "device") {
      const machine = this.machine();
      if (!machine) {
        socket.close(1011, "machine offline");
        return;
      }
      machine.send(frame(DATA, attachment.connection, message));
      return;
    }

    if (message.byteLength < HEADER_LENGTH) return;
    const view = new DataView(message);
    const kind = view.getUint8(0);
    const connection = view.getUint32(1);
    const device = this.ctx.getWebSockets(`connection:${connection}`)[0];
    if (!device) {
      if (kind !== CLOSE) socket.send(frame(CLOSE, connection));
      return;
    }
    if (kind === DATA) {
      device.send(message.slice(HEADER_LENGTH));
    } else if (kind === CLOSE) {
      device.close(1000, "closed by machine");
    }
  }

  async webSocketClose(socket: WebSocket, code: number, reason: string): Promise<void> {
    this.release(socket);
    try {
      socket.close(code, reason);
    } catch {}
  }

  async webSocketError(socket: WebSocket): Promise<void> {
    this.release(socket);
  }

  private release(socket: WebSocket): void {
    const attachment = socket.deserializeAttachment() as Attachment;
    if (attachment.role === "device") {
      this.machine()?.send(frame(CLOSE, attachment.connection));
    } else if (!this.ctx.getWebSockets("machine").some((other) => other !== socket && other.readyState === WebSocket.OPEN)) {
      for (const device of this.ctx.getWebSockets("device")) device.close(1012, "machine offline");
    }
  }
}

function frame(kind: number, connection: number, payload?: ArrayBuffer): Uint8Array {
  const bytes = new Uint8Array(HEADER_LENGTH + (payload?.byteLength ?? 0));
  bytes[0] = kind;
  new DataView(bytes.buffer).setUint32(1, connection);
  if (payload) bytes.set(new Uint8Array(payload), HEADER_LENGTH);
  return bytes;
}

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}
