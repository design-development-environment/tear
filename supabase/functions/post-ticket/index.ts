import {
  buildCorsHeaders,
  enforceRateLimit,
  jsonError,
  jsonOk,
  parseJsonBody,
  requireUser,
} from "../_shared/http.ts";
import { stripControlChars } from "../_shared/ticketSchema.ts";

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

  const minLimit = await enforceRateLimit(req, serviceClient, `post_min:${user.id}`, 15, 60, requestId);
  if (minLimit) return minLimit;
  const dayLimit = await enforceRateLimit(req, serviceClient, `post_day:${user.id}`, 50, 86400, requestId);
  if (dayLimit) return dayLimit;

  const body = await parseJsonBody<{
    ticket_id?: string;
    caption?: string;
    visibility?: string;
    include_address?: boolean;
  }>(req, requestId);
  if (body instanceof Response) return body;

  const ticketId = typeof body.ticket_id === "string" ? body.ticket_id.trim() : "";
  if (!/^[0-9a-f-]{36}$/i.test(ticketId)) {
    return jsonError(req, "VALIDATION_ERROR", "Valid ticket_id is required.", 422, requestId, "ticket_id");
  }

  const visibility = body.visibility === "followers" ? "followers" : "public";
  const caption =
    typeof body.caption === "string" ? stripControlChars(body.caption).slice(0, 500) : "";
  const includeAddress = body.include_address === true;

  const { data: ticket, error: ticketErr } = await serviceClient
    .from("tickets")
    .select("*")
    .eq("id", ticketId)
    .eq("owner_id", user.id)
    .maybeSingle();

  if (ticketErr || !ticket || ticket.is_hidden_by_mod) {
    return jsonError(req, "NOT_FOUND", "Ticket not found.", 404, requestId, "ticket_id");
  }

  const postId = crypto.randomUUID();
  let postImagePath: string | null = null;
  let postThumbPath: string | null = null;

  if (typeof ticket.image_path === "string" && ticket.image_path.startsWith(`${user.id}/`)) {
    const ext = ticket.image_path.endsWith(".webp") ? "webp" : "jpg";
    const { data: fullBlob } = await serviceClient.storage
      .from("ticket-images")
      .download(ticket.image_path);

    if (fullBlob) {
      const targetFull = `${user.id}/${postId}/full.${ext}`;
      const { error: upErr } = await serviceClient.storage
        .from("post-media")
        .upload(targetFull, fullBlob, {
          contentType: ext === "webp" ? "image/webp" : "image/jpeg",
          upsert: true,
        });
      if (!upErr) postImagePath = targetFull;
    }
  }

  if (typeof ticket.thumb_path === "string" && ticket.thumb_path.startsWith(`${user.id}/`)) {
    const ext = ticket.thumb_path.endsWith(".webp") ? "webp" : "jpg";
    const { data: thumbBlob } = await serviceClient.storage
      .from("ticket-images")
      .download(ticket.thumb_path);

    if (thumbBlob) {
      const targetThumb = `${user.id}/${postId}/thumb.${ext}`;
      const { error: upErr } = await serviceClient.storage
        .from("post-media")
        .upload(targetThumb, thumbBlob, {
          contentType: ext === "webp" ? "image/webp" : "image/jpeg",
          upsert: true,
        });
      if (!upErr) postThumbPath = targetThumb;
    }
  }

  // Strictly privacy-safe frozen snapshot (strips private_notes, raw refs, and optional address)
  const snapshotJson: Record<string, unknown> = {
    type: ticket.type,
    title: ticket.title,
    subtitle: ticket.subtitle,
    summary: ticket.summary,
    place_name: ticket.place_name,
    city: ticket.city,
    event_date: ticket.event_date,
    tags: ticket.tags,
    meta: ticket.meta,
    image_aspect: ticket.image_aspect,
    image_blurhash: ticket.image_blurhash,
    barcode_code: ticket.barcode_code,
    torn_at: ticket.torn_at,
    torn_rating: ticket.torn_rating,
    torn_stamp_style: ticket.torn_stamp_style,
  };
  if (includeAddress && ticket.address) {
    snapshotJson.address = ticket.address;
  }

  const { data: post, error: insertErr } = await serviceClient
    .from("posts")
    .insert({
      id: postId,
      author_id: user.id,
      ticket_id: ticket.id,
      caption,
      visibility,
      snapshot_json: snapshotJson,
      image_path: postImagePath,
      thumb_path: postThumbPath,
      is_torn_moment: ticket.status === "torn",
    })
    .select("*")
    .single();

  if (insertErr || !post) {
    return jsonError(req, "INTERNAL_ERROR", "Failed to publish ticket post.", 500, requestId);
  }

  return jsonOk(req, { ok: true, post, request_id: requestId }, 201);
});
