// Tear Edge Function: health
// Readiness probe returning { ok: true, version: "1", ai_mode: "live" | "mock" }

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  const requestId = crypto.randomUUID();
  const explicitMode = Deno.env.get("TEAR_AI_MODE");
  const hasNvidiaKey = Boolean(Deno.env.get("NVIDIA_API_KEY")?.trim());
  const aiMode =
    explicitMode === "mock"
      ? "mock"
      : explicitMode === "live" && hasNvidiaKey
        ? "live"
        : hasNvidiaKey
          ? "live"
          : "mock";

  return new Response(
    JSON.stringify({
      ok: true,
      version: "1",
      ai_mode: aiMode,
      request_id: requestId,
    }),
    {
      status: 200,
      headers: {
        ...corsHeaders,
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": "no-store",
      },
    },
  );
});
