/** Reads settings once per isolate. Values come only from the Edge Function environment, never from a request. */
function optional(name: string): string | undefined {
  const value = Deno.env.get(name)?.trim();
  return value ? value : undefined;
}

function required(name: string): string {
  const value = optional(name);
  if (!value) throw new Error(`Missing server setting ${name}`);
  return value;
}

/** Hosted projects expose named keys as JSON. Older projects and some local stacks still provide the single legacy variable. */
function secretKey(): string {
  const named = optional("SUPABASE_SECRET_KEYS");
  if (named) {
    const keys = JSON.parse(named) as Record<string, string>;
    const key = keys.default ?? Object.values(keys)[0];
    if (key) return key;
  }
  return required("SUPABASE_SERVICE_ROLE_KEY");
}

export interface AppleKey {
  teamID: string;
  keyID: string;
  privateKey: string;
}

function appleKey(prefix: string): AppleKey | undefined {
  const teamID = optional(`${prefix}_TEAM_ID`);
  const keyID = optional(`${prefix}_KEY_ID`);
  const privateKey = optional(`${prefix}_PRIVATE_KEY`);
  return teamID && keyID && privateKey ? { teamID, keyID, privateKey: privateKey.replaceAll("\\n", "\n") } : undefined;
}

export const settings = {
  url: () => required("SUPABASE_URL"),
  secretKey,
  appID: () => optional("KINDREDLY_APP_ID") ?? "im.lystaria.Kindredly",
  audioToken: () => optional("KINDREDLY_AUDIO_AUTHORIZATION_TOKEN"),
  signInKey: () => appleKey("APPLE"),
  pushKey: () => appleKey("APNS"),
  pushHost: () => optional("APNS_HOST") ?? "https://api.push.apple.com",
};
