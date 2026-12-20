import { createClient, type SupabaseClient } from "@supabase/supabase-js";

/** These tests create and delete accounts. They refuse to run against anything except a local stack. */
export const url = Deno.env.get("SUPABASE_URL") ?? "http://127.0.0.1:54321";
if (!["127.0.0.1", "localhost"].includes(new URL(url).hostname)) throw new Error("Run these tests against the local stack only.");
function key(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Set ${name} from \`supabase status -o env\`. See supabase/docs/Setup and Deployment.md.`);
  return value;
}
const publishable = key("SUPABASE_PUBLISHABLE_KEY");
const secret = key("SUPABASE_SECRET_KEY");
const options = { auth: { persistSession: false, autoRefreshToken: false } };
export const admin = createClient(url, secret, options);
export const newID = () => crypto.randomUUID();

// deno-lint-ignore no-explicit-any
export type Any = any;

export function sql(query: string): string {
  const run = new Deno.Command("docker", {
    args: ["exec", "-i", "supabase_db_kindredly", "psql", "-U", "postgres", "-d", "postgres", "-At", "-v", "ON_ERROR_STOP=1", "-c", query],
  }).outputSync();
  if (!run.success) throw new Error(new TextDecoder().decode(run.stderr));
  return new TextDecoder().decode(run.stdout).trim();
}

export class Failure extends Error {
  constructor(readonly status: number, readonly code: string, message: string) { super(message); }
}

export class Person {
  constructor(readonly client: SupabaseClient, readonly id: string, readonly email: string, readonly password: string, readonly handle: string) {}

  static async create(handle: string, complete = true): Promise<Person> {
    const email = `${handle}-${crypto.randomUUID().slice(0, 8)}@example.com`;
    const password = `Test${crypto.randomUUID().slice(0, 12)}1`;
    const { data, error } = await admin.auth.admin.createUser({ email, password, email_confirm: true });
    if (error) throw error;
    const client = createClient(url, publishable, options);
    const signIn = await client.auth.signInWithPassword({ email, password });
    if (signIn.error) throw signIn.error;
    const person = new Person(client, data.user!.id, email, password, handle);
    if (complete) await person.profile();
    return person;
  }

  profile(extra: Any = {}) {
    return this.mutate(["profile.save", {
      name: this.handle.slice(0, 1).toUpperCase() + this.handle.slice(1), handle: this.handle, bio: "Hello", interests: ["books"], links: [],
      avatar: "smile-2", palette: "Rose", visibility: "Everyone", contact: "Everyone", presence: "Online", showPresence: true, complete: true, ...extra,
    }]);
  }

  async api(path: string, body: Any): Promise<Any> {
    const { data } = await this.client.auth.getSession();
    const response = await fetch(`${url}/functions/v1/kindredly/${path}`, {
      method: "POST", headers: { Authorization: `Bearer ${data.session?.access_token}`, apikey: publishable, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    const value = await response.json();
    if (!response.ok) throw new Failure(response.status, value.error?.code, value.error?.message);
    return value;
  }

  mutate(...operations: [string, Any][]) {
    return this.api("mutate", { id: newID(), operations: operations.map(([op, data]) => ({ op, data })) });
  }

  read(section: string, extra: Any = {}) { return this.api("read", { section, ...extra }); }
}

export async function fails(status: number, work: Promise<unknown>) {
  try { await work; }
  catch (error) {
    if (error instanceof Failure && error.status === status) return error;
    throw error;
  }
  throw new Error(`Expected HTTP ${status}, but the request succeeded.`);
}

export function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

export const text = (value: string, extra: Any[] = []) => ({
  schemaVersion: 1, blocks: [{ id: newID(), kind: "paragraph", payload: { text: { _0: value } } }, ...extra],
});
export const post = (value: string, extra: Any = {}) => ({ id: newID(), title: "", audience: "Public", scope: null, document: text(value), ...extra });

export const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="), (c) => c.charCodeAt(0));

export async function upload(person: Person, bytes: Uint8Array, mime = "image/png", contentType = "public.png", filename = "photo.png") {
  const id = newID();
  const reserved = await person.api("media/reserve", { id, filename, contentType, mime, bytes: bytes.length });
  const stored = await person.client.storage.from(reserved.bucket).upload(reserved.path, new Blob([bytes as BlobPart], { type: mime }), { contentType: mime });
  if (stored.error) throw stored.error;
  await person.api("media/finish", { id });
  return { id, filename, contentType, caption: "", altText: "", path: reserved.path };
}

export async function until(work: () => Promise<boolean> | boolean, message: string, seconds = 20) {
  const stop = Date.now() + seconds * 1000;
  while (Date.now() < stop) {
    if (await work()) return;
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(`Timed out: ${message}`);
}

export function event(person: Person, topic: string, name: string): Promise<{ ready: Promise<string>; got: Promise<Any> }> {
  return person.client.auth.getSession().then(async ({ data }) => {
    await person.client.realtime.setAuth(data.session!.access_token);
    const channel = person.client.channel(topic, { config: { private: true } });
    let resolveEvent: (value: Any) => void;
    const got = new Promise<Any>((resolve) => resolveEvent = resolve);
    channel.on("broadcast", { event: name }, (message) => resolveEvent(message.payload));
    const ready = new Promise<string>((resolve) => channel.subscribe((status) => { if (status !== "CLOSED") resolve(status); }));
    return { ready, got };
  });
}
