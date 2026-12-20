import { admin, call, object } from "../_shared/database.ts";
import type { Json } from "../_shared/database.types.ts";
import { APIError, errorResponse, reply } from "../_shared/http.ts";
import { failure, log } from "../_shared/log.ts";
import { deliverPush } from "../_shared/push.ts";

const mediaBucket = "kindredly-media";
const exportBucket = "kindredly-exports";

interface Job {
  id: string;
  kind: string;
  account: string;
  authID?: string;
  subject?: string;
  path?: string;
  lease: string;
}

async function remove(bucket: string, paths: string[]) {
  if (!paths.length) return;
  const { error } = await admin().storage.from(bucket).remove(paths);
  if (error) throw error;
}

async function exportAccount(job: Job) {
  const data = await call("kindredly_export", { p_id: job.id, p_lease: job.lease });
  const file = new Blob([JSON.stringify({ format: 1, createdAt: new Date().toISOString(), data })], { type: "application/json" });
  const { error } = await admin().storage.from(exportBucket).upload(`${job.account}/${job.id}.json`, file, {
    contentType: "application/json", upsert: true,
  });
  if (error) throw error;
}

async function deleteAccount(job: Job) {
  await call("kindredly_delete_data", { p_id: job.id, p_lease: job.lease });
  const { data, error } = await admin().storage.from(exportBucket).list(job.account, { limit: 1000 });
  if (error) throw error;
  await remove(exportBucket, data.map((item) => `${job.account}/${item.name}`));
  if (job.authID) {
    // Removing the login also ends every session. Uploaded files are cleared by their own cleanup jobs.
    const { error } = await admin().auth.admin.deleteUser(job.authID);
    if (error && error.status !== 404) throw error;
  }
}

async function run(job: Job) {
  switch (job.kind) {
    case "export": return await exportAccount(job);
    case "delete": return await deleteAccount(job);
    case "export_cleanup": return await remove(exportBucket, [`${job.account}/${job.subject}.json`]);
    case "media_cleanup":
      if (job.path) await remove(mediaBucket, [job.path]);
      return await call("kindredly_forget_media", { p_job: job.id, p_lease: job.lease });
    default: throw new Error("Unsupported job");
  }
}

async function drain() {
  // Stay inside the function's time limit. Anything left over is picked up by the next scheduled call.
  const stop = Date.now() + 50_000;
  while (Date.now() < stop) {
    const claimed = await call("kindredly_claim_jobs", { p_limit: 5 });
    const jobs = (Array.isArray(claimed) ? claimed : []).map((item) => object(item as Json) as unknown as Job);
    await Promise.all(jobs.map(async (job) => {
      let finished = true;
      try { await run(job); }
      catch (error) { finished = false; failure("job.failed", error, { job: job.id, kind: job.kind }); }
      await call("kindredly_finish_job", { p_id: job.id, p_lease: job.lease, p_ok: finished });
      if (finished) log("job.done", { job: job.id, kind: job.kind });
    }));
    const pushed = await deliverPush();
    if (!jobs.length && !pushed) return;
  }
}

declare const EdgeRuntime: { waitUntil(task: Promise<unknown>): void };

Deno.serve(async (request: Request): Promise<Response> => {
  try {
    if (request.method !== "POST") throw new APIError(405, "method", "Use POST for this endpoint.");
    const token = request.headers.get("x-kindredly-worker") ?? "";
    if (token.length < 32 || token.length > 200 || !await call("kindredly_worker_allowed", { p_token: token })) {
      throw new APIError(401, "unauthenticated", "Worker access was rejected.");
    }
    EdgeRuntime.waitUntil(drain().catch((error) => failure("worker.failed", error)));
    return reply({ accepted: true }, 202);
  } catch (error) {
    return errorResponse(error);
  }
});
