import { createClient, type SupabaseClient, type User } from "https://esm.sh/@supabase/supabase-js@2.49.1";

export function buildCorsHeaders(req: Request): Record<string, string> {
  const allowedRaw = Deno.env.get("ALLOWED_ORIGINS") ?? "";
  const allowed = allowedRaw
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  const origin = req.headers.get("Origin") ?? "";
  const allowOrigin =
    allowed.length === 0 ? "*" : allowed.includes(origin) ? origin : allowed[0];

  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Vary": "Origin",
  };
}

export function jsonOk(
  req: Request,
  data: unknown,
  status = 200,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      ...buildCorsHeaders(req),
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      ...extraHeaders,
    },
  });
}

export type ErrorCode =
  | "UNAUTHORIZED"
  | "FORBIDDEN"
  | "AI_DISCLOSURE_REQUIRED"
  | "BLOCKED_USER"
  | "NOT_FOUND"
  | "CONFLICT"
  | "UPLOAD_TOO_LARGE"
  | "UNSUPPORTED_MEDIA_TYPE"
  | "VALIDATION_ERROR"
  | "SSRF_BLOCKED"
  | "RATE_LIMITED"
  | "AI_UNAVAILABLE"
  | "INTERNAL_ERROR";

export function jsonError(
  req: Request,
  code: ErrorCode,
  message: string,
  status: number,
  requestId: string,
  field: string | null = null,
  retryAfterSeconds?: number,
): Response {
  const headers: Record<string, string> = {
    ...buildCorsHeaders(req),
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
  };
  if (typeof retryAfterSeconds === "number" && retryAfterSeconds > 0) {
    headers["Retry-After"] = String(Math.ceil(retryAfterSeconds));
  }
  return new Response(
    JSON.stringify({
      error: {
        code,
        message,
        field,
        ...(typeof retryAfterSeconds === "number"
          ? { retry_after_seconds: Math.ceil(retryAfterSeconds) }
          : {}),
        request_id: requestId,
      },
    }),
    { status, headers },
  );
}

export function getServiceClient(): SupabaseClient {
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!url || !key) {
    throw new Error("Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY");
  }
  return createClient(url, key, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

export async function requireUser(
  req: Request,
  requestId: string,
): Promise<{ user: User; serviceClient: SupabaseClient } | Response> {
  const authHeader = req.headers.get("Authorization") ?? "";
  const match = authHeader.match(/^Bearer\s+(.+)$/i);
  if (!match) {
    return jsonError(req, "UNAUTHORIZED", "Missing bearer token.", 401, requestId);
  }

  const serviceClient = getServiceClient();
  const { data, error } = await serviceClient.auth.getUser(match[1].trim());
  if (error || !data?.user) {
    return jsonError(req, "UNAUTHORIZED", "Invalid or expired session.", 401, requestId);
  }

  const { data: profile } = await serviceClient
    .from("profiles")
    .select("is_suspended")
    .eq("id", data.user.id)
    .maybeSingle();

  if (profile?.is_suspended) {
    return jsonError(req, "FORBIDDEN", "Account is suspended.", 403, requestId);
  }

  return { user: data.user, serviceClient };
}

export async function requireServiceRole(req: Request, requestId: string): Promise<Response | null> {
  const authHeader = req.headers.get("Authorization") ?? "";
  const match = authHeader.match(/^Bearer\s+(.+)$/i);
  const apiKeyHeader = (req.headers.get("apikey") ?? "").trim();
  const token = match ? match[1].trim() : apiKeyHeader;
  const expected = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

  if (!token) {
    return jsonError(req, "UNAUTHORIZED", "Service role authorization required.", 401, requestId);
  }

  if (expected && token.length === expected.length) {
    let diff = 0;
    for (let i = 0; i < expected.length; i++) {
      diff |= token.charCodeAt(i) ^ expected.charCodeAt(i);
    }
    if (diff === 0) return null;
  }

  // Fallback for Supabase new secret keys (sb_secret_...) or rotated service_role JWTs:
  // verify directly against Auth Admin API (anon/authenticated keys are rejected with 403).
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  if (url) {
    try {
      const probeClient = createClient(url, token, {
        auth: { persistSession: false, autoRefreshToken: false },
      });
      const { error } = await probeClient.auth.admin.listUsers({ page: 1, perPage: 1 });
      if (!error) return null;
    } catch {
      // fall through to 403
    }
  }

  return jsonError(req, "FORBIDDEN", "Forbidden.", 403, requestId);
}

export async function enforceRateLimit(
  req: Request,
  serviceClient: SupabaseClient,
  key: string,
  limit: number,
  windowSeconds: number,
  requestId: string,
): Promise<Response | null> {
  const { data, error } = await serviceClient.rpc("consume_rate_limit", {
    p_key: key,
    p_limit: limit,
    p_window_seconds: windowSeconds,
  });

  if (error || !data) {
    return jsonError(req, "INTERNAL_ERROR", "Rate limit check failed.", 500, requestId);
  }

  if (!data.allowed) {
    const resetMs = new Date(data.reset_at).getTime() - Date.now();
    const retryAfter = Math.max(1, Math.ceil(resetMs / 1000));
    return jsonError(
      req,
      "RATE_LIMITED",
      `Too many requests right now. Try again in ${retryAfter} seconds.`,
      429,
      requestId,
      null,
      retryAfter,
    );
  }

  return null;
}

export function assertOwnedStoragePath(path: string, userId: string): boolean {
  if (!path || path.length > 512) return false;
  if (/[\u0000-\u001F\u007F]/.test(path)) return false;
  if (path.includes("..") || path.includes("\\") || path.startsWith("/")) return false;
  return path.startsWith(`${userId}/`);
}

export async function parseJsonBody<T = Record<string, unknown>>(
  req: Request,
  requestId: string,
): Promise<T | Response> {
  try {
    const parsed = await req.json();
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return jsonError(req, "VALIDATION_ERROR", "Request body must be a JSON object.", 422, requestId);
    }
    return parsed as T;
  } catch {
    return jsonError(req, "VALIDATION_ERROR", "Invalid JSON body.", 422, requestId);
  }
}
