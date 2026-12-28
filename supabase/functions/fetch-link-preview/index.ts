import {
  buildCorsHeaders,
  enforceRateLimit,
  jsonError,
  jsonOk,
  parseJsonBody,
  requireUser,
} from "../_shared/http.ts";
import { extractLinkMetadata, safeFetchHtml, SsrfBlockedError } from "../_shared/ssrf.ts";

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

  const limited = await enforceRateLimit(req, serviceClient, `link_preview:${user.id}`, 20, 60, requestId);
  if (limited) return limited;

  const body = await parseJsonBody<{ url?: string }>(req, requestId);
  if (body instanceof Response) return body;

  const rawUrl = typeof body.url === "string" ? body.url.trim() : "";
  if (!rawUrl || rawUrl.length > 2048) {
    return jsonError(req, "VALIDATION_ERROR", "Valid http/https URL is required.", 422, requestId, "url");
  }

  try {
    const { finalUrl, html } = await safeFetchHtml(rawUrl, 2, 1_048_576, 5000);
    const preview = extractLinkMetadata(html, finalUrl);
    return jsonOk(req, { ok: true, preview, request_id: requestId });
  } catch (err) {
    if (err instanceof SsrfBlockedError) {
      return jsonError(req, "SSRF_BLOCKED", err.message, 422, requestId, "url");
    }
    return jsonError(req, "VALIDATION_ERROR", "Could not fetch link preview.", 422, requestId, "url");
  }
});
