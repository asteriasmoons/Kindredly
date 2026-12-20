import { type AppleKey, settings } from "./env.ts";

const encode = (value: Uint8Array | string) =>
  btoa(typeof value === "string" ? value : String.fromCharCode(...value)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");

/** Signs a short-lived ES256 token with an Apple .p8 key. */
export async function appleToken(key: AppleKey, claims: Record<string, string | number>): Promise<string> {
  const der = Uint8Array.from(atob(key.privateKey.replaceAll(/-----[^-]+-----|\s/g, "")), (character) => character.charCodeAt(0));
  const signer = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const now = Math.floor(Date.now() / 1000);
  const content = `${encode(JSON.stringify({ alg: "ES256", kid: key.keyID }))}.${encode(JSON.stringify({ iss: key.teamID, iat: now, ...claims }))}`;
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, signer, new TextEncoder().encode(content));
  return `${content}.${encode(new Uint8Array(signature))}`;
}

/**
 * Revokes Sign in with Apple access when an account is deleted. Apple requires a fresh authorization code from the device.
 * Returns "unconfigured" until the Sign in with Apple key is stored as Edge Function secrets.
 */
export async function revokeApple(code: string): Promise<"revoked" | "unconfigured" | "failed"> {
  const key = settings.signInKey();
  if (!key) return "unconfigured";
  const client = settings.appID();
  const secret = await appleToken(key, {
    sub: client, aud: "https://appleid.apple.com", exp: Math.floor(Date.now() / 1000) + 300,
  });
  const post = (path: string, fields: Record<string, string>) =>
    fetch(`https://appleid.apple.com/auth/${path}`, {
      method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, signal: AbortSignal.timeout(8000),
      body: new URLSearchParams({ client_id: client, client_secret: secret, ...fields }),
    });
  const exchange = await post("token", { grant_type: "authorization_code", code });
  if (!exchange.ok) return "failed";
  const tokens = await exchange.json() as { refresh_token?: string; access_token?: string };
  const token = tokens.refresh_token ?? tokens.access_token;
  if (!token) return "failed";
  const revoked = await post("revoke", { token, token_type_hint: tokens.refresh_token ? "refresh_token" : "access_token" });
  return revoked.ok ? "revoked" : "failed";
}
