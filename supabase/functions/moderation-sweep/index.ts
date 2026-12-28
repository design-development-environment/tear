import {
  buildCorsHeaders,
  getServiceClient,
  jsonError,
  jsonOk,
  requireServiceRole,
} from "../_shared/http.ts";

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: buildCorsHeaders(req) });
  }
  if (req.method !== "POST") {
    return jsonError(req, "VALIDATION_ERROR", "Method must be POST.", 405, crypto.randomUUID());
  }

  const requestId = crypto.randomUUID();
  const denied = await requireServiceRole(req, requestId);
  if (denied) return denied;

  const serviceClient = getServiceClient();
  const cutoff48h = new Date(Date.now() - 48 * 3600 * 1000).toISOString();
  const cutoff24hMs = Date.now() - 24 * 3600 * 1000;

  // 1. Clean expired rate_limits rows (>48h)
  const { error: rlErr } = await serviceClient
    .from("rate_limits")
    .delete()
    .lt("window_start", cutoff48h);

  // 2. Purge orphan raw-captures older than 24h
  let purgedCaptures = 0;
  const { data: folders } = await serviceClient.storage
    .from("raw-captures")
    .list("", { limit: 1000 });

  for (const folder of folders ?? []) {
    if (folder.id !== null) continue;
    const { data: files } = await serviceClient.storage
      .from("raw-captures")
      .list(folder.name, { limit: 1000 });
    const stalePaths: string[] = [];
    for (const file of files ?? []) {
      const ts = file.created_at ? new Date(file.created_at).getTime() : 0;
      if (ts > 0 && ts < cutoff24hMs) {
        stalePaths.push(`${folder.name}/${file.name}`);
      }
    }
    if (stalePaths.length > 0) {
      await serviceClient.storage.from("raw-captures").remove(stalePaths);
      purgedCaptures += stalePaths.length;
    }
  }

  // 3. Enforce auto-hide threshold (>=3 distinct reporters) on any open/reviewing reports
  const { data: openReports } = await serviceClient
    .from("reports")
    .select("target_type, target_id, reporter_id")
    .in("status", ["open", "reviewing"]);

  const counts = new Map<string, Set<string>>();
  for (const row of openReports ?? []) {
    const key = `${row.target_type}:${row.target_id}`;
    if (!counts.has(key)) counts.set(key, new Set());
    counts.get(key)!.add(String(row.reporter_id));
  }

  let autoHiddenTargets = 0;
  for (const [key, reporters] of counts.entries()) {
    if (reporters.size < 3) continue;
    const [targetType, targetId] = key.split(":");
    await serviceClient
      .from("reports")
      .update({ auto_hidden: true })
      .eq("target_type", targetType)
      .eq("target_id", targetId)
      .in("status", ["open", "reviewing"]);

    if (targetType === "post") {
      await serviceClient.from("posts").update({ is_hidden_by_mod: true }).eq("id", targetId);
    } else if (targetType === "comment") {
      await serviceClient.from("post_comments").update({ is_hidden_by_mod: true }).eq("id", targetId);
    } else if (targetType === "plan") {
      await serviceClient.from("plans").update({ is_hidden_by_mod: true }).eq("id", targetId);
    } else if (targetType === "ticket") {
      await serviceClient.from("tickets").update({ is_hidden_by_mod: true }).eq("id", targetId);
      await serviceClient.from("posts").update({ is_hidden_by_mod: true }).eq("ticket_id", targetId);
    }
    autoHiddenTargets++;
  }

  return jsonOk(req, {
    ok: !rlErr,
    purged_raw_captures: purgedCaptures,
    auto_hidden_targets: autoHiddenTargets,
    request_id: requestId,
  });
});
