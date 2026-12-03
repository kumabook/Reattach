import { DurableObject } from "cloudflare:workers";
import { type AppStoreEnv, checkSubscription, requiresSubscription } from "./appstore";

// Relays opaque Noise frames between one machine (reattachd) and its devices.
// The relay never sees plaintext: it only knows the machine ID, when sockets
// connect, and how many bytes pass.
//
// Machine socket frames: [kind u8][connection u32 BE][payload].
// Device sockets carry bare Noise frames. Devices that cannot hold a WebSocket
// (watchOS) POST one Noise handshake message to /exchange instead; it reaches the
// machine as an EXCHANGE frame and the machine's single EXCHANGE reply is the response.

export interface Env extends AppStoreEnv {
  MACHINES: DurableObjectNamespace<Machine>;
  SUBSCRIPTIONS: DurableObjectNamespace<Subscription>;
}

const OPEN = 0;
const DATA = 1;
const CLOSE = 2;
const EXCHANGE = 3;
const MAX_EXCHANGE_LENGTH = 65535;
const EXCHANGE_TIMEOUT_MS = 20_000;
const HEADER_LENGTH = 5;
const MAX_DEVICES = 8;
// reattachd sends a text ping every 30 seconds. Past this, its socket is
// treated as dead even if the runtime still reports it open.
const MACHINE_SILENCE_LIMIT_MS = 75_000;
const MACHINE_PATH = /^\/machines\/([A-Za-z0-9_-]{16,64})\/(connect|devices|exchange|subscription)$/;
const MAX_MACHINES_PER_SUBSCRIPTION = 8;
// How long an active subscription is trusted past its expiry before asking
// Apple again, which covers renewals and billing grace without a call per connect.
const RECHECK_INTERVAL_MS = 60 * 60 * 1000;

type StoredSubscription = { originalTransactionId: string; validUntil: number; checkedAt: number };

export default {
  async fetch(request, env): Promise<Response> {
    const match = new URL(request.url).pathname.match(MACHINE_PATH);
    if (!match) return new Response("not found", { status: 404 });
    if (match[2] === "subscription" || match[2] === "exchange") return env.MACHINES.getByName(match[1]).fetch(request);
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected a WebSocket", { status: 426 });
    }
    return env.MACHINES.getByName(match[1]).fetch(request);
  },
} satisfies ExportedHandler<Env>;

type Attachment = { role: "machine"; connectedAt: number } | { role: "device"; connection: number };

export class Machine extends DurableObject<Env> {
  private exchanges = new Map<number, (reply: ArrayBuffer) => void>();

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const [, machineId, action] = new URL(request.url).pathname.match(MACHINE_PATH)!;
    if (action === "connect") return this.acceptMachine(request);
    if (action === "subscription") return this.updateSubscription(request, machineId);
    if (action === "exchange") return this.exchange(request);
    return this.acceptDevice();
  }

  private async updateSubscription(request: Request, machineId: string): Promise<Response> {
    if (request.method !== "POST" && request.method !== "DELETE") {
      return new Response("method not allowed", { status: 405 });
    }
    if (!requiresSubscription(this.env)) return json({}, 200);
    const body = (await request.json().catch(() => undefined)) as
      | { transaction_id?: string; signed_transaction?: string }
      | undefined;
    if (!body?.transaction_id) return json({ error: "transaction_id is required" }, 400);

    let check;
    try {
      check = await checkSubscription(this.env, body.transaction_id, body.signed_transaction);
    } catch (error) {
      console.error(error);
      return json({ error: "could not reach the App Store" }, 502);
    }
    if (!check) return json({ error: "no Reattach Relay subscription found" }, 402);

    const stored = await this.ctx.storage.get<StoredSubscription>("subscription");
    if (request.method === "DELETE") {
      if (stored?.originalTransactionId !== check.originalTransactionId) return json({ error: "not attached" }, 404);
      await this.env.SUBSCRIPTIONS.getByName(check.originalTransactionId).release(machineId);
      await this.ctx.storage.delete("subscription");
      return json({}, 200);
    }

    if (!check.active) return json({ error: "subscription is not active" }, 402);
    const claimed = await this.env.SUBSCRIPTIONS.getByName(check.originalTransactionId).claim(machineId);
    if (!claimed) {
      return json({ error: "subscription_limit", limit: MAX_MACHINES_PER_SUBSCRIPTION }, 409);
    }
    if (stored && stored.originalTransactionId !== check.originalTransactionId) {
      await this.env.SUBSCRIPTIONS.getByName(stored.originalTransactionId).release(machineId);
    }
    const now = Date.now();
    await this.ctx.storage.put("subscription", {
      originalTransactionId: check.originalTransactionId,
      validUntil: Math.max(check.expiresAt, now + RECHECK_INTERVAL_MS),
      checkedAt: now,
    } satisfies StoredSubscription);
    return json({ expires_at: check.expiresAt }, 200);
  }

  private async entitled(): Promise<boolean> {
    if (!requiresSubscription(this.env)) return true;
    const stored = await this.ctx.storage.get<StoredSubscription>("subscription");
    if (!stored) return false;
    const now = Date.now();
    if (stored.validUntil > now) return true;
    if (now - stored.checkedAt < RECHECK_INTERVAL_MS / 6) return false;
    try {
      const check = await checkSubscription(this.env, stored.originalTransactionId);
      const active = check?.active === true;
      await this.ctx.storage.put("subscription", {
        ...stored,
        validUntil: active ? Math.max(check.expiresAt, now + RECHECK_INTERVAL_MS) : 0,
        checkedAt: now,
      } satisfies StoredSubscription);
      return active;
    } catch (error) {
      console.error(error);
      return false;
    }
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

  private async acceptDevice(): Promise<Response> {
    if (!(await this.entitled())) return new Response("subscription required", { status: 402 });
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

  private async exchange(request: Request): Promise<Response> {
    if (request.method !== "POST") return new Response("method not allowed", { status: 405 });
    if (!(await this.entitled())) return new Response("subscription required", { status: 402 });
    const machine = this.machine();
    if (!machine) return new Response("machine offline", { status: 503 });
    const message = await request.arrayBuffer();
    if (message.byteLength === 0 || message.byteLength > MAX_EXCHANGE_LENGTH) {
      return new Response("invalid exchange", { status: 400 });
    }
    const connection = crypto.getRandomValues(new Uint32Array(1))[0];
    const reply = new Promise<ArrayBuffer | undefined>((resolve) => {
      this.exchanges.set(connection, resolve);
      setTimeout(() => resolve(undefined), EXCHANGE_TIMEOUT_MS);
    });
    machine.send(frame(EXCHANGE, connection, message));
    const body = await reply;
    this.exchanges.delete(connection);
    if (body === undefined) return new Response("machine did not answer", { status: 504 });
    if (body.byteLength === 0) return new Response("rejected", { status: 403 });
    return new Response(body, { status: 200, headers: { "Content-Type": "application/octet-stream" } });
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
    if (kind === EXCHANGE) {
      this.exchanges.get(connection)?.(message.slice(HEADER_LENGTH));
      return;
    }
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

// Which machines one subscription covers, keyed by its original transaction ID.
export class Subscription extends DurableObject<Env> {
  async claim(machineId: string): Promise<boolean> {
    const machines = (await this.ctx.storage.get<string[]>("machines")) ?? [];
    if (machines.includes(machineId)) return true;
    if (machines.length >= MAX_MACHINES_PER_SUBSCRIPTION) return false;
    await this.ctx.storage.put("machines", [...machines, machineId]);
    return true;
  }

  async release(machineId: string): Promise<void> {
    const machines = (await this.ctx.storage.get<string[]>("machines")) ?? [];
    await this.ctx.storage.put("machines", machines.filter((id) => id !== machineId));
  }
}

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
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
