/** Structured logs. Never pass message text, names, tokens, or email addresses. */
export function log(event: string, fields: Record<string, string | number | boolean | undefined> = {}) {
  console.log(JSON.stringify({ event, ...fields }));
}

export function failure(event: string, error: unknown, fields: Record<string, string | number | boolean | undefined> = {}) {
  const code = error && typeof error === "object" && "code" in error ? String(error.code) : undefined;
  console.error(JSON.stringify({ event, kind: error instanceof Error ? error.name : typeof error, code, ...fields }));
}
