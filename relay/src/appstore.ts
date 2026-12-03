// Checks a Reattach Relay subscription with the App Store Server API. The
// response comes straight from Apple over TLS, so the signed transactions in it
// are decoded without verifying their certificate chain.

export interface AppStoreEnv {
  APPSTORE_ISSUER_ID?: string;
  APPSTORE_KEY_ID?: string;
  APPSTORE_PRIVATE_KEY?: string;
  BUNDLE_ID: string;
  RELAY_PRODUCT_ID: string;
  // Trusts the app's StoreKit-signed transaction without asking Apple. Only for
  // local runs against Xcode's StoreKit testing, which Apple's API never sees.
  STOREKIT_TESTING?: string;
}

export interface SubscriptionCheck {
  originalTransactionId: string;
  expiresAt: number;
  active: boolean;
}

const PRODUCTION = "https://api.storekit.itunes.apple.com";
const SANDBOX = "https://api.storekit-sandbox.itunes.apple.com";
// 1: active, 4: billing grace period.
const ENTITLED_STATUSES = new Set([1, 4]);

type TransactionPayload = {
  originalTransactionId: string;
  transactionId: string;
  productId: string;
  bundleId: string;
  expiresDate?: number;
  revocationDate?: number;
};

// A relay deployed without the App Store Server API key is someone's own relay:
// it serves every device without asking for the Reattach Anywhere subscription.
export function requiresSubscription(env: AppStoreEnv): boolean {
  return Boolean(env.APPSTORE_ISSUER_ID && env.APPSTORE_KEY_ID && env.APPSTORE_PRIVATE_KEY) || env.STOREKIT_TESTING === "1";
}

export async function checkSubscription(
  env: AppStoreEnv,
  transactionId: string,
  signedTransaction?: string,
): Promise<SubscriptionCheck | undefined> {
  if (env.STOREKIT_TESTING === "1") {
    if (!signedTransaction) return undefined;
    const payload = decodeJWS<TransactionPayload>(signedTransaction);
    if (payload.productId !== env.RELAY_PRODUCT_ID || payload.bundleId !== env.BUNDLE_ID) return undefined;
    const expiresAt = payload.expiresDate ?? 0;
    return {
      originalTransactionId: payload.originalTransactionId,
      expiresAt,
      active: !payload.revocationDate && expiresAt > Date.now(),
    };
  }

  const token = await apiToken(env);
  let response = await fetchStatuses(PRODUCTION, transactionId, token);
  if (response.status === 404) response = await fetchStatuses(SANDBOX, transactionId, token);
  if (response.status === 404 || response.status === 400) return undefined;
  if (!response.ok) throw new Error(`App Store Server API ${response.status}`);

  const body = (await response.json()) as {
    bundleId: string;
    data: { lastTransactions: { originalTransactionId: string; status: number; signedTransactionInfo: string }[] }[];
  };
  if (body.bundleId !== env.BUNDLE_ID) return undefined;
  for (const group of body.data) {
    for (const last of group.lastTransactions) {
      const payload = decodeJWS<TransactionPayload>(last.signedTransactionInfo);
      if (payload.productId !== env.RELAY_PRODUCT_ID) continue;
      return {
        originalTransactionId: last.originalTransactionId,
        expiresAt: payload.expiresDate ?? 0,
        active: ENTITLED_STATUSES.has(last.status),
      };
    }
  }
  return undefined;
}

function fetchStatuses(base: string, transactionId: string, token: string): Promise<Response> {
  return fetch(`${base}/inApps/v1/subscriptions/${encodeURIComponent(transactionId)}`, {
    headers: { Authorization: `Bearer ${token}` },
  });
}

async function apiToken(env: AppStoreEnv): Promise<string> {
  if (!env.APPSTORE_ISSUER_ID || !env.APPSTORE_KEY_ID || !env.APPSTORE_PRIVATE_KEY) {
    throw new Error("App Store Server API key is not configured");
  }
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: "ES256", kid: env.APPSTORE_KEY_ID, typ: "JWT" };
  const claims = { iss: env.APPSTORE_ISSUER_ID, iat: now, exp: now + 15 * 60, aud: "appstoreconnect-v1", bid: env.BUNDLE_ID };
  const input = `${base64url(JSON.stringify(header))}.${base64url(JSON.stringify(claims))}`;
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemBody(env.APPSTORE_PRIVATE_KEY),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(input));
  return `${input}.${base64url(new Uint8Array(signature))}`;
}

function decodeJWS<T>(jws: string): T {
  const payload = jws.split(".")[1];
  if (!payload) throw new Error("malformed JWS");
  return JSON.parse(new TextDecoder().decode(fromBase64url(payload))) as T;
}

function pemBody(pem: string): ArrayBuffer {
  const base64 = pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  return Uint8Array.from(atob(base64), (c) => c.charCodeAt(0)).buffer;
}

function base64url(data: string | Uint8Array): string {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function fromBase64url(text: string): Uint8Array {
  const base64 = text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4);
  return Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
}
