import {
  buildCorsHeaders,
  enforceRateLimit,
  jsonError,
  jsonOk,
  parseJsonBody,
  requireUser,
} from "../_shared/http.ts";

const USER_BUCKETS = ["raw-captures", "ticket-images", "post-media", "avatars", "share-cards"];

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: buildCorsHeaders(req) });
  }
  if (req.method !== "POST") {
    return jsonError(req, "VALIDATION_ERROR", "Method must be POST.", 405, crypto.randomUUID());
  }

  const requestId = crypto.randomUUID();
  const auth = await requireUser(req, requestId);
  if (auth instanceof Response) return auth;
  const { user, serviceClient } = auth;

  const limited = await enforceRateLimit(req, serviceClient, `delete_acct:${user.id}`, 3, 3600, requestId);
  if (limited) return limited;

  const body = await parseJsonBody<{ confirm?: string }>(req, requestId);
  if (body instanceof Response) return body;

  if (body.confirm !== "DELETE") {
    return jsonError(
      req,
      "VALIDATION_ERROR",
      'Type "DELETE" to confirm permanent account deletion.',
      422,
      requestId,
      "confirm",
    );
  }

  // Paginated purge of every storage object under user.id/ across all 5 buckets
  for (const bucket of USER_BUCKETS) {
    const queue: string[] = [user.id];
    while (queue.length > 0) {
      const prefix = queue.shift()!;
      let offset = 0;
      while (true) {
        const { data: entries, error } = await serviceClient.storage
          .from(bucket)
          .list(prefix, { limit: 1000, offset });
        if (error || !entries || entries.length === 0) break;

        const filePaths: string[] = [];
        for (const entry of entries) {
          const fullPath = `${prefix}/${entry.name}`;
          if (entry.id === null) {
            queue.push(fullPath);
          } else {
            filePaths.push(fullPath);
          }
        }
        if (filePaths.length > 0) {
          await serviceClient.storage.from(bucket).remove(filePaths);
        }
        if (entries.length < 1000) break;
        offset += 1000;
      }
    }
  }

  // Anonymize immutable moderation audit actor references
  await serviceClient
    .from("moderation_actions")
    .update({ actor_id: null })
    .eq("actor_id", user.id);

  const { error: deleteErr } = await serviceClient.auth.admin.deleteUser(user.id);
  if (deleteErr) {
    return jsonError(req, "INTERNAL_ERROR", "Failed to delete user account.", 500, requestId);
  }

  return jsonOk(req, { ok: true, deleted: true, request_id: requestId });
});
