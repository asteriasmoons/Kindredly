import { admin, call } from "./database.ts";
import { APIError } from "./http.ts";

export interface Caller {
  user: string;
  session: string;
}

const identifier = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;

export function bearer(request: Request): string | undefined {
  return request.headers.get("authorization")?.match(/^Bearer ([A-Za-z0-9._~+/=-]{20,4096})$/i)?.[1];
}

/**
 * Verifies the access token's signature and expiry, then confirms that its session still exists.
 * The account identifier always comes from the verified token. Identifiers in the request body are never trusted.
 */
export async function authenticate(request: Request): Promise<Caller> {
  const token = bearer(request);
  if (!token) throw new APIError(401, "unauthenticated", "Sign in to continue.");
  const { data, error } = await admin().auth.getClaims(token);
  const claims = data?.claims;
  if (error || !claims || claims.role !== "authenticated" || claims.is_anonymous === true ||
    typeof claims.sub !== "string" || !identifier.test(claims.sub) ||
    typeof claims.session_id !== "string" || !identifier.test(claims.session_id)) {
    throw new APIError(401, "unauthenticated", "Your session expired. Sign in again.");
  }
  const caller = { user: claims.sub, session: claims.session_id };
  if (!await call("kindredly_session_active", { p_user: caller.user, p_session: caller.session })) {
    throw new APIError(401, "session_ended", "This session ended. Sign in again.");
  }
  return caller;
}

/** Compares secrets without revealing how many characters matched. */
export async function sameSecret(first: string, second: string): Promise<boolean> {
  const encode = (value: string) => crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  const [left, right] = (await Promise.all([encode(first), encode(second)])).map((digest) => new Uint8Array(digest));
  let difference = 0;
  for (let index = 0; index < left!.length; index++) difference |= left![index]! ^ right![index]!;
  return difference === 0;
}
