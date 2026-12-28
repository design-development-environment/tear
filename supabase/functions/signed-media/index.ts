import {
  buildCorsHeaders,
  enforceRateLimit,
  jsonError,
  jsonOk,
  parseJsonBody,
  requireUser,
} from "../_shared/http.ts";

const ALLOWED_BUCKETS = new Set(["ticket-images", "post-media", "share-cards"]);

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

  const limited = await enforceRateLimit(req, serviceClient, `signed_media:${user.id}`, 120, 60, requestId);
  if (limited) return limited;

  const body = await parseJsonBody<{
    items?: Array<{ bucket?: string; path?: string }>;
  }>(req, requestId);
  if (body instanceof Response) return body;

  const items = Array.isArray(body.items) ? body.items.slice(0, 50) : [];
  if (items.length === 0) {
    return jsonOk(req, { ok: true, urls: {}, expires_in: 3600, request_id: requestId });
  }

  const urls: Record<string, string | null> = {};

  for (const item of items) {
    const bucket = typeof item?.bucket === "string" ? item.bucket : "";
    const path = typeof item?.path === "string" ? item.path.trim() : "";
    if (
      !ALLOWED_BUCKETS.has(bucket) ||
      !path ||
      path.includes("..") ||
      !/^[0-9a-f-]{36}(?:\/[a-zA-Z0-9_.-]+)+$/.test(path)
    ) {
      continue;
    }
    const key = `${bucket}:${path}`;

    let authorized = path.startsWith(`${user.id}/`);
    if (!authorized && bucket === "post-media") {
      const { data: post } = await serviceClient
        .from("posts")
        .select("id")
        .or(`image_path.eq.${path},thumb_path.eq.${path}`)
        .limit(1)
        .maybeSingle();

      if (post?.id) {
        const { data: canView } = await serviceClient.rpc("can_view_post", {
          p_viewer: user.id,
          p_post_id: post.id,
        });
        authorized = Boolean(canView);
      }
    }

    if (!authorized) {
      urls[key] = null;
      continue;
    }

    const { data: signed, error: signErr } = await serviceClient.storage
      .from(bucket)
      .createSignedUrl(path, 3600);

    urls[key] = signErr || !signed?.signedUrl ? null : signed.signedUrl;
  }

  return jsonOk(req, { ok: true, urls, expires_in: 3600, request_id: requestId });
});
