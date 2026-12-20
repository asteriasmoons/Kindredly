import { authenticate, bearer, type Caller, sameSecret } from "../_shared/auth.ts";
import { revokeApple } from "../_shared/apple.ts";
import { admin, call, object } from "../_shared/database.ts";
import type { Json } from "../_shared/database.types.ts";
import { settings } from "../_shared/env.ts";
import { APIError, errorResponse, readJSON, reply } from "../_shared/http.ts";
import { failure, log } from "../_shared/log.ts";
import { filename, matchesType, mediaBytes, mediaType } from "../_shared/media.ts";
import { readOperations } from "../_shared/operations.ts";
import { boolean, enumValue, integer, type JSONRecord, record, string, timestamp, uuid } from "../_shared/validation.ts";

const mediaBucket = "kindredly-media";
const exportBucket = "kindredly-exports";
const small = 16_000;

type Handler = (caller: Caller, body: JSONRecord) => Promise<Json>;
interface Route { limit: number; handle: Handler }

const route = (handle: Handler, limit = small): Route => ({ handle, limit });

/** Keeps only the documented read parameters. */
function readRequest(body: JSONRecord): Json {
  const request: JSONRecord = { section: string(body.section, 30, 3) };
  if (body.id != null) request.id = uuid(body.id);
  if (body.before != null) { timestamp(body.before); request.before = body.before; request.cursorID = uuid(body.cursorID); }
  if (body.since != null) request.since = timestamp(body.since);
  if (body.limit != null) request.limit = integer(body.limit, 1, 50);
  if (body.offset != null) request.offset = integer(body.offset, 0, 500);
  if (body.days != null) request.days = integer(body.days, 1, 90);
  if (body.query != null) request.query = string(body.query, 120);
  if (body.topic != null) request.topic = string(body.topic, 60, 1).normalize("NFKC").toLowerCase();
  if (body.code != null) request.code = string(body.code, 80, 1).toLowerCase();
  if (body.role != null) request.role = uuid(body.role);
  if (body.sort != null) request.sort = enumValue(body.sort, ["newest", "reactions"]);
  return request as Json;
}

async function inspectUpload(caller: Caller, id: string): Promise<Json> {
  const pending = object(await call("kindredly_media", { p_user: caller.user, p_request: { action: "inspect", id } }));
  if (pending.state === "ready") return { id, state: "ready" };
  if (pending.state !== "pending") throw new APIError(409, "changed", "Choose this file again.");
  const path = String(pending.path);
  const { data, error } = await admin().storage.from(mediaBucket).createSignedUrl(path, 60);
  if (error || !data) throw new APIError(409, "upload_missing", "The upload did not finish. Try again.");
  const response = await fetch(data.signedUrl, { headers: { Range: "bytes=0-4095" }, signal: AbortSignal.timeout(15_000) });
  if (!response.ok || !response.body) throw new APIError(409, "upload_missing", "The upload did not finish. Try again.");
  const reader = response.body.getReader();
  const head = new Uint8Array(4096);
  let count = 0;
  while (count < head.length) {
    const part = await reader.read();
    if (part.done) break;
    const slice = part.value.subarray(0, head.length - count);
    head.set(slice, count);
    count += slice.length;
  }
  await reader.cancel().catch(() => {});
  if (!matchesType(head.subarray(0, count), mediaType(pending.mime))) {
    await call("kindredly_media", { p_user: caller.user, p_request: { action: "reject", id } });
    throw new APIError(415, "unsupported_media", "This file's contents do not match its type.");
  }
  await call("kindredly_media", { p_user: caller.user, p_request: { action: "finish", id } });
  return { id, state: "ready" };
}

const routes: Record<string, Route> = {
  read: route((caller, body) => call("kindredly_read", { p_user: caller.user, p_request: readRequest(body) })),

  mutate: route((caller, body) => call("kindredly_mutate", {
    p_user: caller.user, p_id: uuid(body.id), p_operations: readOperations(body.operations),
  }), 2_000_000),

  handle: route((caller, body) => call("kindredly_handle", {
    p_user: caller.user, p_handle: string(body.handle, 24).trim().toLowerCase(),
  })),

  typing: route((caller, body) => call("kindredly_signal", {
    p_user: caller.user,
    p_request: { scope: enumValue(body.scope, ["chat", "channel"]), id: uuid(body.id), active: boolean(body.active) },
  })),

  "media/reserve": route(async (caller, body) => {
    const reserved = object(await call("kindredly_media", {
      p_user: caller.user,
      p_request: {
        action: "reserve", id: uuid(body.id), filename: filename(body.filename), contentType: string(body.contentType, 120, 1),
        mime: mediaType(body.mime), bytes: mediaBytes(body.bytes),
      },
    }));
    return { id: reserved.id ?? null, state: reserved.state ?? null, bucket: mediaBucket, path: reserved.path ?? null, mime: reserved.mime ?? null };
  }),

  "media/finish": route((caller, body) => inspectUpload(caller, uuid(body.id))),

  "media/resolve": route(async (caller, body) => {
    const asset = object(await call("kindredly_media", { p_user: caller.user, p_request: { action: "resolve", id: uuid(body.id) } }));
    const { data, error } = await admin().storage.from(mediaBucket).createSignedUrl(String(asset.path), 120);
    if (error || !data) throw new APIError(404, "not_found", "This attachment is unavailable.");
    return { id: asset.id ?? null, path: relativeURL(data.signedUrl), mime: asset.mime ?? null, bytes: asset.bytes ?? null };
  }),

  "account/sessions": route((caller, body) => {
    const action = enumValue(body.action, ["list", "revoke", "revokeOthers"]);
    return call("kindredly_sessions", {
      p_user: caller.user, p_session: caller.session, p_request: action === "revoke" ? { action, id: uuid(body.id) } : { action },
    });
  }),

  "account/export": route(async (caller, body) => {
    const kind = enumValue(body.action ?? "status", ["status", "export"]);
    const job = object(await call("kindredly_account_job", { p_user: caller.user, p_kind: kind }));
    let path: string | null = null;
    if (typeof job.path === "string") {
      const { data } = await admin().storage.from(exportBucket).createSignedUrl(job.path, 300);
      path = data ? relativeURL(data.signedUrl) : null;
    }
    return { id: job.id ?? null, status: path === null && job.status === "done" ? "expired" : job.status ?? null, path };
  }),

  "account/delete": route(async (caller, body) => {
    if (body.confirm !== "DELETE") throw new APIError(422, "validation", "Confirm the deletion first.");
    let apple: string = "not_provided";
    if (body.appleCode != null) {
      try { apple = await revokeApple(string(body.appleCode, 2000, 10)); }
      catch (error) { apple = "failed"; failure("apple.revoke", error); }
    }
    const job = object(await call("kindredly_account_job", { p_user: caller.user, p_kind: "delete" }));
    log("account.delete", { apple });
    return { id: job.id ?? null, status: job.status ?? null, apple };
  }),

  "audio/access": route((caller, body) => call("kindredly_audio", { p_user: caller.user, p_channel: uuid(body.channel) })),
};

/** Signed URLs are returned relative to the project, because the internal and public hosts can differ. */
function relativeURL(signed: string): string {
  const url = new URL(signed);
  return url.pathname.replace(/^.*\/storage\/v1\//, "/storage/v1/") + url.search;
}

/** Server-to-server contract for the optional audio broker. It authenticates with its own secret, not a user session. */
async function audioAuthorization(request: Request): Promise<Response> {
  const expected = settings.audioToken();
  if (!expected) throw new APIError(503, "unconfigured", "Audio is not configured.");
  if (!await sameSecret(bearer(request) ?? "", expected)) throw new APIError(401, "unauthenticated", "Audio authorization was rejected.");
  const body = record(await readJSON(request, small));
  return reply(await call("kindredly_audio_subject", {
    p_subject: string(body.subject, 255, 1), p_community: uuid(body.community), p_channel: uuid(body.channel),
  }));
}

Deno.serve(async (request: Request): Promise<Response> => {
  try {
    const path = new URL(request.url).pathname.replace(/^(?:\/functions\/v1)?\/kindredly\/?/, "").replace(/\/$/, "");
    if (path === "audio/authorize") return await audioAuthorization(request);
    const match = Object.hasOwn(routes, path) ? routes[path] : undefined;
    if (!match) throw new APIError(404, "not_found", "This endpoint does not exist.");
    if (request.method !== "POST") throw new APIError(405, "method", "Use POST for this endpoint.");
    const caller = await authenticate(request);
    return reply(await match.handle(caller, record(await readJSON(request, match.limit))));
  } catch (error) {
    return errorResponse(error);
  }
});
