import { z } from "https://esm.sh/zod@3.24.2";

export function stripControlChars(input: string): string {
  return input.replace(/[\u0000-\u001F\u007F]/g, " ").replace(/\s+/g, " ").trim();
}

function clampStr(max: number) {
  return z
    .string()
    .transform((s) => stripControlChars(s).slice(0, max))
    .pipe(z.string().max(max));
}

function optClampStr(max: number) {
  return z
    .union([clampStr(max), z.null(), z.undefined()])
    .transform((v) => (typeof v === "string" && v.length > 0 ? v : null));
}

const safeUrl = z
  .union([z.string(), z.null(), z.undefined()])
  .transform((v) => {
    if (typeof v !== "string") return null;
    const trimmed = v.trim();
    if (!trimmed) return null;
    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
      return parsed.toString().slice(0, 2048);
    } catch {
      return null;
    }
  });

const optIso = z
  .union([z.string(), z.null(), z.undefined()])
  .transform((v) => {
    if (typeof v !== "string" || !v.trim()) return null;
    const d = new Date(v.trim());
    return Number.isNaN(d.getTime()) ? null : d.toISOString();
  });

const strArray = (maxItems: number, maxItemLen: number) =>
  z
    .union([z.array(z.string()), z.null(), z.undefined()])
    .transform((arr) =>
      (arr ?? [])
        .map((s) => stripControlChars(s).slice(0, maxItemLen))
        .filter(Boolean)
        .slice(0, maxItems),
    );

export const ticketTypeEnum = z.enum([
  "film_show",
  "food_place",
  "event_gig",
  "product_book_link",
  "travel_stay",
  "activity_exp",
  "custom",
]);

export const ticketDraftSchema = z
  .object({
    type: ticketTypeEnum.catch("custom"),
    title: clampStr(140).refine((s) => s.length >= 1, "Title is required"),
    subtitle: optClampStr(140),
    summary: optClampStr(500),
    place_name: optClampStr(120),
    address: optClampStr(240),
    city: optClampStr(80),
    event_date: optIso,
    event_end_date: optIso,
    timezone: optClampStr(64),
    source_url: safeUrl,
    tags: z
      .union([z.array(z.string()), z.null(), z.undefined()])
      .transform((arr) => {
        const uniq = new Set<string>();
        for (const item of arr ?? []) {
          const clean = stripControlChars(item).toLowerCase().slice(0, 32);
          if (clean) uniq.add(clean);
          if (uniq.size >= 12) break;
        }
        return Array.from(uniq);
      }),
    meta: z
      .union([z.record(z.unknown()), z.null(), z.undefined()])
      .transform((raw) => sanitizeMeta(raw ?? {})),
  })
  .strip();

export const aiExtractionEnvelopeSchema = z
  .object({
    confidence: z.number().min(0).max(1).catch(0.75),
    draft: ticketDraftSchema,
    warnings: strArray(5, 160),
  })
  .strip();

function sanitizeMeta(raw: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(raw)) {
    const key = stripControlChars(k).slice(0, 48);
    if (!key) continue;
    if (typeof v === "string") {
      if (key.endsWith("_url")) {
        const parsed = safeUrl.safeParse(v);
        if (parsed.success && parsed.data) out[key] = parsed.data;
      } else {
        out[key] = stripControlChars(v).slice(0, 240);
      }
    } else if (typeof v === "number" && Number.isFinite(v)) {
      out[key] = v;
    } else if (typeof v === "boolean") {
      out[key] = v;
    } else if (Array.isArray(v)) {
      out[key] = v
        .filter((x): x is string => typeof x === "string")
        .map((x) => stripControlChars(x).slice(0, 80))
        .filter(Boolean)
        .slice(0, 12);
    } else if (v && typeof v === "object" && key === "custom_fields") {
      const cf: Record<string, string> = {};
      let count = 0;
      for (const [ck, cv] of Object.entries(v as Record<string, unknown>)) {
        if (count >= 10) break;
        if (typeof cv === "string") {
          cf[stripControlChars(ck).slice(0, 40)] = stripControlChars(cv).slice(0, 120);
          count++;
        }
      }
      out[key] = cf;
    }
    if (JSON.stringify(out).length > 7800) break;
  }
  return out;
}
