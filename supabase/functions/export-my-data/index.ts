import {
  buildCorsHeaders,
  enforceRateLimit,
  jsonError,
  jsonOk,
  requireUser,
} from "../_shared/http.ts";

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

  const limited = await enforceRateLimit(req, serviceClient, `export_data:${user.id}`, 1, 3600, requestId);
  if (limited) return limited;

  const [profileRes, ticketsRes, collectionsRes, postsRes, plansRes, stampsRes, streakRes] =
    await Promise.all([
      serviceClient.from("profiles").select("*").eq("id", user.id).maybeSingle(),
      serviceClient.from("tickets").select("*").eq("owner_id", user.id).order("created_at", { ascending: false }),
      serviceClient.from("collections").select("*").eq("owner_id", user.id),
      serviceClient.from("posts").select("*").eq("author_id", user.id).order("created_at", { ascending: false }),
      serviceClient.from("plans").select("*").eq("creator_id", user.id).order("created_at", { ascending: false }),
      serviceClient.from("stamps").select("*").eq("user_id", user.id),
      serviceClient.from("streaks").select("*").eq("user_id", user.id).maybeSingle(),
    ]);

  return jsonOk(
    req,
    {
      ok: true,
      exported_at: new Date().toISOString(),
      data: {
        profile: profileRes.data ?? null,
        tickets: ticketsRes.data ?? [],
        collections: collectionsRes.data ?? [],
        posts: postsRes.data ?? [],
        plans: plansRes.data ?? [],
        stamps: stampsRes.data ?? [],
        streak: streakRes.data ?? null,
      },
      request_id: requestId,
    },
    200,
    { "Content-Disposition": 'attachment; filename="tear-export.json"' },
  );
});
