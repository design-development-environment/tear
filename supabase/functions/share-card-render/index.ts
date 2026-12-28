import {
  buildCorsHeaders,
  enforceRateLimit,
  getServiceClient,
  jsonError,
  jsonOk,
  parseJsonBody,
  requireUser,
} from "../_shared/http.ts";

function escapeHtml(raw: string): string {
  return raw
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function makeSlug(): string {
  return crypto.randomUUID().replace(/-/g, "").slice(0, 12);
}

function renderCardSvg(title: string, place: string, typeLabel: string, handle: string, barcode: string): string {
  const safeTitle = escapeHtml(title.slice(0, 60));
  const safePlace = escapeHtml(place.slice(0, 50));
  const safeType = escapeHtml(typeLabel.toUpperCase());
  const safeHandle = escapeHtml(`@${handle}`);
  const safeCode = escapeHtml(barcode);

  return `<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630">
  <rect width="1200" height="630" fill="#0D0E0B"/>
  <rect x="64" y="56" width="1072" height="518" rx="40" fill="#C8FF00"/>
  <circle cx="64" cy="315" r="28" fill="#0D0E0B"/>
  <circle cx="1136" cy="315" r="28" fill="#0D0E0B"/>
  <line x1="110" y1="315" x2="1090" y2="315" stroke="#0D0E0B" stroke-width="4" stroke-dasharray="14 14" opacity="0.35"/>
  <text x="120" y="132" font-family="system-ui, sans-serif" font-size="28" font-weight="800" fill="#0D0E0B" letter-spacing="3">${safeType} · TEAR</text>
  <text x="120" y="220" font-family="system-ui, sans-serif" font-size="56" font-weight="900" fill="#0D0E0B">${safeTitle}</text>
  <text x="120" y="278" font-family="system-ui, sans-serif" font-size="30" font-weight="600" fill="#0D0E0B" opacity="0.8">${safePlace}</text>
  <text x="120" y="420" font-family="ui-monospace, monospace" font-size="30" font-weight="700" fill="#0D0E0B">${safeCode}</text>
  <text x="120" y="490" font-family="system-ui, sans-serif" font-size="28" font-weight="700" fill="#0D0E0B">${safeHandle}</text>
</svg>`;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: buildCorsHeaders(req) });
  }

  const requestId = crypto.randomUUID();

  if (req.method === "GET") {
    const url = new URL(req.url);
    const slug = (url.searchParams.get("slug") ?? "").trim();
    const format = (url.searchParams.get("format") ?? "html").toLowerCase();
    if (!/^[a-zA-Z0-9_-]{6,32}$/.test(slug)) {
      return jsonError(req, "NOT_FOUND", "Share card not found.", 404, requestId);
    }

    const serviceClient = getServiceClient();
    const { data, error } = await serviceClient.rpc("resolve_share_card", { p_slug: slug });
    if (error || !data?.share_card) {
      return jsonError(req, "NOT_FOUND", "Share card not found.", 404, requestId);
    }

    const card = data.share_card as Record<string, unknown>;
    const author = (data.author_public ?? {}) as Record<string, unknown>;
    const snap = (card.snapshot_json ?? {}) as Record<string, unknown>;
    const title = String(snap.title ?? "Tear Ticket");
    const place = String(snap.place_name ?? snap.city ?? "");
    const typeLabel = String(snap.type ?? "ticket").replace(/_/g, " ");
    const handle = String(author.handle ?? "tear");
    const barcode = String(snap.barcode_code ?? "TR-TEAR");

    if (format === "json") {
      return jsonOk(req, { ok: true, share_card: card, author_public: author, request_id: requestId });
    }
    if (format === "svg") {
      return new Response(renderCardSvg(title, place, typeLabel, handle, barcode), {
        status: 200,
        headers: {
          ...buildCorsHeaders(req),
          "Content-Type": "image/svg+xml; charset=utf-8",
          "Cache-Control": "public, max-age=300",
        },
      });
    }

    const safeTitle = escapeHtml(title);
    const safeDesc = escapeHtml(
      [place, `Shared by @${handle} on Tear`].filter(Boolean).join(" — "),
    );
    const selfUrl = escapeHtml(req.url);
    const svgImgUrl = escapeHtml(`${url.origin}${url.pathname}?slug=${encodeURIComponent(slug)}&format=svg`);

    const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${safeTitle} — Tear</title>
  <meta property="og:title" content="${safeTitle}" />
  <meta property="og:description" content="${safeDesc}" />
  <meta property="og:type" content="website" />
  <meta property="og:url" content="${selfUrl}" />
  <meta property="og:image" content="${svgImgUrl}" />
  <meta name="twitter:card" content="summary_large_image" />
</head>
<body style="margin:0;background:#0D0E0B;color:#fff;font-family:system-ui,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center;padding:24px;">
  <main style="max-width:640px;width:100%;">${renderCardSvg(title, place, typeLabel, handle, barcode)}</main>
</body>
</html>`;

    return new Response(html, {
      status: 200,
      headers: {
        ...buildCorsHeaders(req),
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "public, max-age=300",
      },
    });
  }

  if (req.method !== "POST") {
    return jsonError(req, "VALIDATION_ERROR", "Method must be GET or POST.", 405, requestId);
  }

  const auth = await requireUser(req, requestId);
  if (auth instanceof Response) return auth;
  const { user, serviceClient } = auth;

  const limited = await enforceRateLimit(req, serviceClient, `share_card:${user.id}`, 20, 60, requestId);
  if (limited) return limited;

  const body = await parseJsonBody<{
    ticket_id?: string;
    post_id?: string;
    template_key?: string;
  }>(req, requestId);
  if (body instanceof Response) return body;

  const ticketId = typeof body.ticket_id === "string" ? body.ticket_id.trim() : "";
  if (!/^[0-9a-f-]{36}$/i.test(ticketId)) {
    return jsonError(req, "VALIDATION_ERROR", "Valid ticket_id is required.", 422, requestId, "ticket_id");
  }

  const { data: ticket } = await serviceClient
    .from("tickets")
    .select("*")
    .eq("id", ticketId)
    .eq("owner_id", user.id)
    .maybeSingle();

  if (!ticket || ticket.is_hidden_by_mod) {
    return jsonError(req, "NOT_FOUND", "Ticket not found.", 404, requestId, "ticket_id");
  }

  const snapshotJson = {
    type: ticket.type,
    title: ticket.title,
    subtitle: ticket.subtitle,
    place_name: ticket.place_name,
    city: ticket.city,
    event_date: ticket.event_date,
    tags: ticket.tags,
    barcode_code: ticket.barcode_code,
    torn_at: ticket.torn_at,
    torn_rating: ticket.torn_rating,
    torn_stamp_style: ticket.torn_stamp_style,
  };

  const publicSlug = makeSlug();
  const templateKey =
    typeof body.template_key === "string" && body.template_key.trim()
      ? body.template_key.trim().slice(0, 48)
      : "lime_stub";

  const { data: card, error: insertErr } = await serviceClient
    .from("share_cards")
    .insert({
      owner_id: user.id,
      ticket_id: ticket.id,
      post_id: typeof body.post_id === "string" && /^[0-9a-f-]{36}$/i.test(body.post_id) ? body.post_id : null,
      public_slug: publicSlug,
      template_key: templateKey,
      snapshot_json: snapshotJson,
    })
    .select("*")
    .single();

  if (insertErr || !card) {
    return jsonError(req, "INTERNAL_ERROR", "Failed to create share card.", 500, requestId);
  }

  return jsonOk(req, {
    ok: true,
    share_card: card,
    public_slug: publicSlug,
    request_id: requestId,
  }, 201);
});
