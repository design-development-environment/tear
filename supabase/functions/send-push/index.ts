import {
  buildCorsHeaders,
  getServiceClient,
  jsonError,
  jsonOk,
  parseJsonBody,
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

  const body = await parseJsonBody<{
    user_id?: string;
    title?: string;
    body?: string;
    data?: Record<string, unknown>;
  }>(req, requestId);
  if (body instanceof Response) return body;

  const userId = typeof body.user_id === "string" ? body.user_id.trim() : "";
  if (!/^[0-9a-f-]{36}$/i.test(userId)) {
    return jsonError(req, "VALIDATION_ERROR", "Valid user_id is required.", 422, requestId, "user_id");
  }

  const serviceClient = getServiceClient();
  const { data: tokens } = await serviceClient
    .from("device_push_tokens")
    .select("token, platform")
    .eq("user_id", userId);

  if (!tokens || tokens.length === 0) {
    return jsonOk(req, { ok: true, sent: 0, skipped: true, request_id: requestId });
  }

  const expoTokens = tokens
    .map((t) => String(t.token))
    .filter((t) => t.startsWith("ExponentPushToken[") || t.startsWith("ExpoPushToken["));

  if (expoTokens.length === 0) {
    return jsonOk(req, { ok: true, sent: 0, skipped: true, request_id: requestId });
  }

  const messages = expoTokens.map((to) => ({
    to,
    sound: "default",
    title: typeof body.title === "string" ? body.title.slice(0, 120) : "Tear",
    body: typeof body.body === "string" ? body.body.slice(0, 240) : "",
    data: body.data ?? {},
  }));

  const expoAccessToken = Deno.env.get("EXPO_PUSH_ACCESS_TOKEN")?.trim();
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "Accept": "application/json",
  };
  if (expoAccessToken) {
    headers["Authorization"] = `Bearer ${expoAccessToken}`;
  }

  const res = await fetch("https://exp.host/--/api/v2/push/send", {
    method: "POST",
    headers,
    body: JSON.stringify(messages),
  });

  return jsonOk(req, {
    ok: res.ok,
    sent: expoTokens.length,
    status: res.status,
    request_id: requestId,
  });
});
