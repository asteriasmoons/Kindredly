export class APIError extends Error {
  constructor(readonly status: number, readonly code: string, message: string) {
    super(message);
  }
}

export function reply(value: unknown, status = 200): Response {
  return Response.json(value, { status, headers: {
    "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
  } });
}

export function errorResponse(error: unknown): Response {
  if (error instanceof APIError) {
    return reply({ error: { code: error.code, message: error.message } }, error.status);
  }
  const trace = crypto.randomUUID();
  console.error("Unhandled Kindredly error", trace, error instanceof Error ? error.name : typeof error);
  return reply({ error: { code: "internal", message: "Kindredly could not complete the request.", trace } }, 500);
}

export function databaseError(error: { code?: string; message?: string }): APIError {
  const rules: Record<string, [number, string]> = {
    "42501": [403, "forbidden"], K4040: [404, "not_found"], K4090: [409, "conflict"],
    "23505": [409, "conflict"], K4220: [422, "validation"], "22P02": [422, "validation"],
    "23503": [409, "changed"], "23514": [422, "validation"], "22007": [422, "validation"],
    "22001": [422, "validation"], K4290: [429, "rate_limit"], "40001": [503, "retry"], "40P01": [503, "retry"],
  };
  const rule = error.code ? rules[error.code] : undefined;
  if (!rule) {
    console.error("Database request failed", error.code ?? "unknown");
    return new APIError(503, "backend_unavailable", "Kindredly could not reach its data service.");
  }
  const [status, code] = rule;
  const detail = error.code?.startsWith("K") || error.code === "42501" ? error.message : undefined;
  return new APIError(status, code, detail?.slice(0, 180) ??
    (status === 409 ? "This item already exists or changed. Refresh and try again." : "The request contains an invalid value."));
}

export async function readJSON(request: Request, limit = 2_000_000): Promise<unknown> {
  if (request.method !== "POST") throw new APIError(405, "method", "Use POST for this endpoint.");
  if (!request.headers.get("content-type")?.toLowerCase().startsWith("application/json")) {
    throw new APIError(415, "media_type", "Send an application/json request.");
  }
  const received = request.body?.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  const parts: string[] = [];
  let total = 0;
  if (!received) throw new APIError(400, "body_required", "A request body is required.");
  try {
    while (true) {
      const next = await received.read();
      if (next.done) break;
      total += next.value.byteLength;
      if (total > limit) {
        await received.cancel();
        throw new APIError(413, "size", "This request exceeds the size limit.");
      }
      parts.push(decoder.decode(next.value, { stream: true }));
    }
    parts.push(decoder.decode());
    return JSON.parse(parts.join(""));
  } catch (error) {
    if (error instanceof APIError) throw error;
    throw new APIError(400, "invalid_json", "The request body is invalid JSON.");
  } finally {
    received.releaseLock();
  }
}
