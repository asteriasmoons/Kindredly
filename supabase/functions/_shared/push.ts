import { appleToken } from "./apple.ts";
import { call, object } from "./database.ts";
import type { Json } from "./database.types.ts";
import { settings } from "./env.ts";
import { failure, log } from "./log.ts";

let cached: { token: string; until: number } | undefined;

/**
 * Sends queued notifications through Apple Push Notification service.
 * Nothing is queued until `push_enabled` is true in kindredly.platform_config, and nothing is sent without an APNs key.
 */
export async function deliverPush(): Promise<number> {
  const key = settings.pushKey();
  if (!key) return 0;
  const batch = await call("kindredly_claim_push", { p_limit: 50 });
  const items = Array.isArray(batch) ? batch.map((item) => object(item as Json)) : [];
  if (!items.length) return 0;
  if (!cached || cached.until < Date.now()) cached = { token: await appleToken(key, {}), until: Date.now() + 2_400_000 };
  const authorization = `bearer ${cached.token}`;
  await Promise.all(items.map(async (item) => {
    let state = "retry";
    try {
      if (item.visible !== true || typeof item.token !== "string") state = "failed";
      else {
        const response = await fetch(`${settings.pushHost()}/3/device/${item.token}`, {
          method: "POST", signal: AbortSignal.timeout(8000),
          headers: {
            authorization, "apns-topic": settings.appID(), "apns-push-type": "alert", "apns-priority": "10",
            "apns-collapse-id": String(item.notification),
          },
          body: JSON.stringify({
            aps: { alert: { title: item.title, body: item.body }, sound: "default", badge: item.badge, "thread-id": item.target ?? "kindredly" },
            notification: item.notification, targetKind: item.targetKind, target: item.target,
          }),
        });
        const reason = response.ok ? undefined : (await response.json().catch(() => ({})) as { reason?: string }).reason;
        state = response.ok ? "delivered"
          : response.status === 410 || reason === "BadDeviceToken" ? "unregistered"
          : response.status === 429 || response.status >= 500 ? "retry" : "failed";
      }
    } catch (error) { failure("push.delivery", error); }
    await call("kindredly_finish_push", { p_notification: String(item.notification), p_device: String(item.device), p_state: state });
  }));
  log("push.batch", { size: items.length });
  return items.length;
}
