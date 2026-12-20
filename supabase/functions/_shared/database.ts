import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import type { Database, Json } from "./database.types.ts";
import { settings } from "./env.ts";
import { databaseError } from "./http.ts";

export type Admin = SupabaseClient<Database>;
type Functions = Database["public"]["Functions"];

let client: Admin | undefined;

/** The trusted client. It is created lazily and never returned to a caller outside the functions runtime. */
export function admin(): Admin {
  client ??= createClient<Database>(settings.url(), settings.secretKey(), {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
  return client;
}

/** Runs one transactional database function and converts its failure into a safe API error. */
export async function call<Name extends keyof Functions & string>(
  name: Name,
  parameters: Functions[Name]["Args"],
): Promise<Functions[Name]["Returns"]> {
  // deno-lint-ignore no-explicit-any
  const { data, error } = await (admin().rpc as any).call(admin(), name, parameters);
  if (error) throw databaseError(error);
  return data as Functions[Name]["Returns"];
}

export function object(value: Json | undefined): { [key: string]: Json | undefined } {
  return value && typeof value === "object" && !Array.isArray(value) ? value : {};
}
