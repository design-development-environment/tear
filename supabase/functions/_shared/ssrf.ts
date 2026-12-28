export class SsrfBlockedError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "SsrfBlockedError";
  }
}

function parseIpv4(ip: string): number[] | null {
  const parts = ip.split(".");
  if (parts.length !== 4) return null;
  const nums: number[] = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) return null;
    const n = Number(part);
    if (n < 0 || n > 255) return null;
    nums.push(n);
  }
  return nums;
}

export function isBlockedIp(rawIp: string): boolean {
  const ip = rawIp.trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (!ip) return true;

  const v4 = parseIpv4(ip);
  if (v4) {
    const [a, b] = v4;
    if (a === 0) return true; // 0.0.0.0/8
    if (a === 10) return true; // 10.0.0.0/8
    if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 CGNAT
    if (a === 127) return true; // 127.0.0.0/8 loopback
    if (a === 169 && b === 254) return true; // 169.254.0.0/16 link-local & cloud metadata
    if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12
    if (a === 192 && b === 0 && v4[2] === 0) return true; // 192.0.0.0/24
    if (a === 192 && b === 0 && v4[2] === 2) return true; // 192.0.2.0/24
    if (a === 192 && b === 168) return true; // 192.168.0.0/16
    if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15
    if (a === 198 && b === 51 && v4[2] === 100) return true; // TEST-NET-2
    if (a === 203 && b === 0 && v4[2] === 113) return true; // TEST-NET-3
    if (a >= 224) return true; // multicast + reserved
    return false;
  }

  // IPv6 checks
  if (ip === "::" || ip === "::1") return true;
  if (ip.startsWith("fe8") || ip.startsWith("fe9") || ip.startsWith("fea") || ip.startsWith("feb")) {
    return true; // fe80::/10 link-local
  }
  if (ip.startsWith("fc") || ip.startsWith("fd")) return true; // fc00::/7 ULA
  if (ip.startsWith("ff")) return true; // multicast
  if (ip.startsWith("::ffff:")) {
    const mappedV4 = ip.slice(7);
    if (parseIpv4(mappedV4)) return isBlockedIp(mappedV4);
    return true;
  }
  return false;
}

export async function assertSafeHttpUrl(rawUrl: string): Promise<URL> {
  let url: URL;
  try {
    url = new URL(rawUrl.trim());
  } catch {
    throw new SsrfBlockedError("Invalid URL.");
  }

  if (url.protocol !== "https:" && url.protocol !== "http:") {
    throw new SsrfBlockedError("Only http and https URLs are allowed.");
  }
  if (url.username || url.password) {
    throw new SsrfBlockedError("Credentials in URL are not allowed.");
  }

  const host = url.hostname.toLowerCase();
  if (
    !host ||
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal") ||
    host === "metadata.google.internal"
  ) {
    throw new SsrfBlockedError("Private or internal host is not allowed.");
  }

  // Reject integer / hex IP encodings like http://2130706433 or http://0x7f000001
  if (/^\d+$/.test(host) || /^0x[0-9a-f]+$/i.test(host)) {
    throw new SsrfBlockedError("Numeric host format is not allowed.");
  }

  // Direct IP literal check
  const bareHost = host.replace(/^\[|\]$/g, "");
  if (parseIpv4(bareHost) || bareHost.includes(":")) {
    if (isBlockedIp(bareHost)) {
      throw new SsrfBlockedError("IP address is in a blocked range.");
    }
    return url;
  }

  // DNS lookup guard against private-IP resolution / DNS rebinding
  const resolved: string[] = [];
  for (const recordType of ["A", "AAAA"] as const) {
    try {
      const records = await Deno.resolveDns(host, recordType);
      for (const r of records) resolved.push(r);
    } catch {
      // Ignore missing A or AAAA if the other exists
    }
  }

  if (resolved.length === 0) {
    throw new SsrfBlockedError("Hostname could not be resolved.");
  }
  for (const ip of resolved) {
    if (isBlockedIp(ip)) {
      throw new SsrfBlockedError("Hostname resolves to a private or reserved address.");
    }
  }

  return url;
}

export async function safeFetchHtml(
  rawUrl: string,
  maxRedirects = 2,
  maxBytes = 1_048_576,
  timeoutMs = 5000,
): Promise<{ finalUrl: string; html: string; contentType: string }> {
  let current = rawUrl;
  for (let hop = 0; hop <= maxRedirects; hop++) {
    const safeUrl = await assertSafeHttpUrl(current);
    const res = await fetch(safeUrl.toString(), {
      method: "GET",
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        "User-Agent": "TearLinkPreview/1.0 (+https://tear.app)",
        "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
      },
    });

    if (res.status >= 300 && res.status < 400) {
      const location = res.headers.get("location");
      await res.body?.cancel();
      if (!location || hop === maxRedirects) {
        throw new SsrfBlockedError("Too many redirects.");
      }
      current = new URL(location, safeUrl).toString();
      continue;
    }

    const contentType = res.headers.get("content-type") ?? "";
    const contentLength = Number(res.headers.get("content-length") ?? "0");
    if (contentLength > maxBytes) {
      await res.body?.cancel();
      throw new Error("Response exceeded 1 MB limit.");
    }

    const reader = res.body?.getReader();
    if (!reader) {
      return { finalUrl: safeUrl.toString(), html: "", contentType };
    }

    const chunks: Uint8Array[] = [];
    let total = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        total += value.byteLength;
        if (total > maxBytes) {
          await reader.cancel();
          break;
        }
        chunks.push(value);
      }
    }

    const merged = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) {
      merged.set(c, offset);
      offset += c.byteLength;
    }
    const html = new TextDecoder("utf-8", { fatal: false }).decode(merged);
    return { finalUrl: safeUrl.toString(), html, contentType };
  }

  throw new SsrfBlockedError("Too many redirects.");
}

function cleanSnippet(val: string | null | undefined, maxLen = 400): string | null {
  if (!val) return null;
  const decoded = val
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/[\u0000-\u001F\u007F]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  return decoded ? decoded.slice(0, maxLen) : null;
}

function matchMeta(html: string, attrValue: string): string | null {
  const escaped = attrValue.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const re1 = new RegExp(
    `<meta[^>]+(?:property|name)=["']${escaped}["'][^>]*content=["']([^"']*)["'][^>]*>`,
    "i",
  );
  const re2 = new RegExp(
    `<meta[^>]+content=["']([^"']*)["'][^>]*(?:property|name)=["']${escaped}["'][^>]*>`,
    "i",
  );
  return cleanSnippet(html.match(re1)?.[1] ?? html.match(re2)?.[1]);
}

export interface LinkPreviewMetadata {
  url: string;
  domain: string;
  title: string | null;
  description: string | null;
  image_url: string | null;
  site_name: string | null;
  json_ld_summary: string | null;
}

export function extractLinkMetadata(html: string, finalUrl: string): LinkPreviewMetadata {
  const parsed = new URL(finalUrl);
  const titleTag = cleanSnippet(html.match(/<title[^>]*>([\s\S]*?)<\/title>/i)?.[1], 180);
  const ogTitle = matchMeta(html, "og:title") ?? matchMeta(html, "twitter:title");
  const desc =
    matchMeta(html, "og:description") ??
    matchMeta(html, "twitter:description") ??
    matchMeta(html, "description");
  const rawImage = matchMeta(html, "og:image") ?? matchMeta(html, "twitter:image");
  let safeImage: string | null = null;
  if (rawImage) {
    try {
      const imgUrl = new URL(rawImage, finalUrl);
      if (imgUrl.protocol === "https:" || imgUrl.protocol === "http:") {
        safeImage = imgUrl.toString().slice(0, 1024);
      }
    } catch {
      safeImage = null;
    }
  }

  let jsonLdSummary: string | null = null;
  const ldMatch = html.match(/<script[^>]+type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/i);
  if (ldMatch?.[1]) {
    jsonLdSummary = cleanSnippet(ldMatch[1], 1200);
  }

  return {
    url: finalUrl,
    domain: parsed.hostname.replace(/^www\./, ""),
    title: ogTitle ?? titleTag,
    description: desc,
    image_url: safeImage,
    site_name: matchMeta(html, "og:site_name"),
    json_ld_summary: jsonLdSummary,
  };
}
