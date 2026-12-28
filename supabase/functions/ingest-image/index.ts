import jpeg from "npm:jpeg-js@0.4.4";
import { PNG } from "npm:pngjs@7.0.0";
import { Buffer } from "node:buffer";
import {
  assertOwnedStoragePath,
  buildCorsHeaders,
  enforceRateLimit,
  jsonError,
  jsonOk,
  parseJsonBody,
  requireUser,
} from "../_shared/http.ts";

const MAX_INPUT_BYTES = 10 * 1024 * 1024;
const MAX_OUTPUT_BYTES = 2 * 1024 * 1024;
const BLURHASH_CHARS =
  "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~";

interface RgbaImage {
  width: number;
  height: number;
  data: Uint8Array;
}

function detectMagicMime(bytes: Uint8Array): "jpeg" | "png" | "webp" | "heic" | null {
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "jpeg";
  }
  if (
    bytes.length >= 8 &&
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    return "png";
  }
  if (
    bytes.length >= 12 &&
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return "webp";
  }
  if (bytes.length >= 12 && bytes[4] === 0x66 && bytes[5] === 0x74 && bytes[6] === 0x79 && bytes[7] === 0x70) {
    const brand = String.fromCharCode(bytes[8], bytes[9], bytes[10], bytes[11]).toLowerCase();
    if (["heic", "heix", "hevc", "hevx", "mif1", "msf1"].includes(brand)) {
      return "heic";
    }
  }
  return null;
}

function decodeImage(bytes: Uint8Array, kind: "jpeg" | "png"): RgbaImage {
  if (kind === "jpeg") {
    const decoded = jpeg.decode(bytes, { useTArray: true, formatAsRGBA: true });
    return { width: decoded.width, height: decoded.height, data: decoded.data };
  }
  const decoded = PNG.sync.read(Buffer.from(bytes));
  return {
    width: decoded.width,
    height: decoded.height,
    data: new Uint8Array(decoded.data.buffer, decoded.data.byteOffset, decoded.data.byteLength),
  };
}

function resizeRgba(src: RgbaImage, targetW: number, targetH: number): RgbaImage {
  if (src.width === targetW && src.height === targetH) return src;
  const out = new Uint8Array(targetW * targetH * 4);
  const xRatio = src.width / targetW;
  const yRatio = src.height / targetH;

  for (let y = 0; y < targetH; y++) {
    const sy = Math.min(src.height - 1, y * yRatio);
    const y0 = Math.floor(sy);
    const y1 = Math.min(src.height - 1, y0 + 1);
    const fy = sy - y0;

    for (let x = 0; x < targetW; x++) {
      const sx = Math.min(src.width - 1, x * xRatio);
      const x0 = Math.floor(sx);
      const x1 = Math.min(src.width - 1, x0 + 1);
      const fx = sx - x0;

      const idx00 = (y0 * src.width + x0) * 4;
      const idx10 = (y0 * src.width + x1) * 4;
      const idx01 = (y1 * src.width + x0) * 4;
      const idx11 = (y1 * src.width + x1) * 4;
      const dstIdx = (y * targetW + x) * 4;

      for (let c = 0; c < 4; c++) {
        const top = src.data[idx00 + c] * (1 - fx) + src.data[idx10 + c] * fx;
        const bot = src.data[idx01 + c] * (1 - fx) + src.data[idx11 + c] * fx;
        out[dstIdx + c] = Math.round(top * (1 - fy) + bot * fy);
      }
    }
  }
  return { width: targetW, height: targetH, data: out };
}

function fitWithin(w: number, h: number, maxSide: number): { width: number; height: number } {
  if (Math.max(w, h) <= maxSide) return { width: w, height: h };
  if (w >= h) {
    return { width: maxSide, height: Math.max(1, Math.round((h * maxSide) / w)) };
  }
  return { width: Math.max(1, Math.round((w * maxSide) / h)), height: maxSide };
}

function encodeJpegClean(img: RgbaImage, quality: number): Uint8Array {
  // Re-encoding RGBA pixels produces a clean JFIF JPEG with zero EXIF/GPS/XMP/IPTC metadata
  const encoded = jpeg.encode({ data: img.data, width: img.width, height: img.height }, quality);
  return new Uint8Array(encoded.data.buffer, encoded.data.byteOffset, encoded.data.byteLength);
}

function encodeBase83(value: number, length: number): string {
  let result = "";
  for (let i = 1; i <= length; i++) {
    const digit = Math.floor(value / Math.pow(83, length - i)) % 83;
    result += BLURHASH_CHARS[digit];
  }
  return result;
}

function srgbToLinear(c: number): number {
  const v = c / 255;
  return v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}

function linearToSrgb(v: number): number {
  const clamped = Math.max(0, Math.min(1, v));
  if (clamped <= 0.0031308) return Math.round(clamped * 12.92 * 255 + 0.5);
  return Math.round((1.055 * Math.pow(clamped, 1 / 2.4) - 0.055) * 255 + 0.5);
}

function signPow(val: number, exp: number): number {
  return Math.sign(val) * Math.pow(Math.abs(val), exp);
}

function computeBlurHash(img: RgbaImage): string {
  const tiny = resizeRgba(img, 32, 32);
  const w = tiny.width;
  const h = tiny.height;
  const compX = 4;
  const compY = 3;
  const factors: Array<[number, number, number]> = [];

  for (let j = 0; j < compY; j++) {
    for (let i = 0; i < compX; i++) {
      let r = 0;
      let g = 0;
      let b = 0;
      const norm = i === 0 && j === 0 ? 1 : 2;
      for (let y = 0; y < h; y++) {
        for (let x = 0; x < w; x++) {
          const basis =
            norm *
            Math.cos((Math.PI * i * x) / w) *
            Math.cos((Math.PI * j * y) / h);
          const idx = (y * w + x) * 4;
          r += basis * srgbToLinear(tiny.data[idx]);
          g += basis * srgbToLinear(tiny.data[idx + 1]);
          b += basis * srgbToLinear(tiny.data[idx + 2]);
        }
      }
      const scale = 1 / (w * h);
      factors.push([r * scale, g * scale, b * scale]);
    }
  }

  const dc = factors[0];
  const ac = factors.slice(1);
  let hash = encodeBase83((compX - 1) + (compY - 1) * 9, 1);

  let maxAc = 0;
  for (const [r, g, b] of ac) {
    maxAc = Math.max(maxAc, Math.abs(r), Math.abs(g), Math.abs(b));
  }
  const quantMax = maxAc > 0 ? Math.max(0, Math.min(82, Math.floor(maxAc * 166 - 0.5))) : 0;
  const realMaxAc = (quantMax + 1) / 166;
  hash += encodeBase83(quantMax, 1);

  const dcInt =
    (linearToSrgb(dc[0]) << 16) +
    (linearToSrgb(dc[1]) << 8) +
    linearToSrgb(dc[2]);
  hash += encodeBase83(dcInt, 4);

  for (const [r, g, b] of ac) {
    const qr = Math.max(0, Math.min(18, Math.floor(signPow(r / realMaxAc, 0.5) * 9 + 9.5)));
    const qg = Math.max(0, Math.min(18, Math.floor(signPow(g / realMaxAc, 0.5) * 9 + 9.5)));
    const qb = Math.max(0, Math.min(18, Math.floor(signPow(b / realMaxAc, 0.5) * 9 + 9.5)));
    hash += encodeBase83(qr * 19 * 19 + qg * 19 + qb, 2);
  }
  return hash;
}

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

  const minLimit = await enforceRateLimit(req, serviceClient, `ingest_min:${user.id}`, 20, 60, requestId);
  if (minLimit) return minLimit;
  const dayLimit = await enforceRateLimit(req, serviceClient, `ingest_day:${user.id}`, 150, 86400, requestId);
  if (dayLimit) return dayLimit;

  const body = await parseJsonBody<{
    raw_image_path?: string;
    target_bucket?: string;
    target_id?: string;
  }>(req, requestId);
  if (body instanceof Response) return body;

  const rawPath = typeof body.raw_image_path === "string" ? body.raw_image_path.trim() : "";
  if (!assertOwnedStoragePath(rawPath, user.id)) {
    return jsonError(req, "FORBIDDEN", "Invalid raw_image_path.", 403, requestId, "raw_image_path");
  }

  const targetBucket = body.target_bucket === "avatars" ? "avatars" : "ticket-images";
  const targetId =
    typeof body.target_id === "string" && /^[0-9a-f-]{36}$/i.test(body.target_id.trim())
      ? body.target_id.trim()
      : crypto.randomUUID();

  const { data: blob, error: dlErr } = await serviceClient.storage
    .from("raw-captures")
    .download(rawPath);

  if (dlErr || !blob) {
    return jsonError(req, "NOT_FOUND", "Raw capture not found.", 404, requestId, "raw_image_path");
  }

  const inputBytes = new Uint8Array(await blob.arrayBuffer());
  if (inputBytes.byteLength > MAX_INPUT_BYTES) {
    return jsonError(req, "UPLOAD_TOO_LARGE", "Image exceeds 10 MB cap.", 413, requestId, "raw_image_path");
  }

  const magic = detectMagicMime(inputBytes);
  if (!magic || magic === "heic" || magic === "webp") {
    return jsonError(
      req,
      "UNSUPPORTED_MEDIA_TYPE",
      "Please provide a JPEG or PNG image (pre-converted on device).",
      415,
      requestId,
      "raw_image_path",
    );
  }

  let decoded: RgbaImage;
  try {
    decoded = decodeImage(inputBytes, magic);
  } catch {
    return jsonError(req, "UNSUPPORTED_MEDIA_TYPE", "Could not decode image bytes.", 415, requestId);
  }

  const fullDims = fitWithin(decoded.width, decoded.height, 1600);
  const fullImg = resizeRgba(decoded, fullDims.width, fullDims.height);

  let fullBytes = encodeJpegClean(fullImg, 82);
  if (fullBytes.byteLength > MAX_OUTPUT_BYTES) {
    fullBytes = encodeJpegClean(fullImg, 68);
  }
  if (fullBytes.byteLength > MAX_OUTPUT_BYTES) {
    return jsonError(req, "UPLOAD_TOO_LARGE", "Processed image exceeds 2 MB cap.", 413, requestId);
  }

  const aspect = Number((fullImg.width / fullImg.height).toFixed(4));
  const blurhash = computeBlurHash(fullImg);

  if (targetBucket === "avatars") {
    const avDims = fitWithin(fullImg.width, fullImg.height, 512);
    const avatarImg = resizeRgba(fullImg, avDims.width, avDims.height);
    const avatarBytes = encodeJpegClean(avatarImg, 82);
    const avatarPath = `${user.id}/avatar.jpg`;
    const { error: upErr } = await serviceClient.storage
      .from("avatars")
      .upload(avatarPath, avatarBytes, { contentType: "image/jpeg", upsert: true });

    if (upErr) {
      return jsonError(req, "INTERNAL_ERROR", "Failed to store avatar.", 500, requestId);
    }
    await serviceClient.storage.from("raw-captures").remove([rawPath]);
    return jsonOk(req, {
      ok: true,
      image_path: avatarPath,
      thumb_path: avatarPath,
      width: avatarImg.width,
      height: avatarImg.height,
      aspect,
      blurhash,
      request_id: requestId,
    });
  }

  const thumbDims = fitWithin(fullImg.width, fullImg.height, 480);
  const thumbImg = resizeRgba(fullImg, thumbDims.width, thumbDims.height);
  const thumbBytes = encodeJpegClean(thumbImg, 78);

  const imagePath = `${user.id}/${targetId}/full.jpg`;
  const thumbPath = `${user.id}/${targetId}/thumb.jpg`;

  const [upFull, upThumb] = await Promise.all([
    serviceClient.storage
      .from("ticket-images")
      .upload(imagePath, fullBytes, { contentType: "image/jpeg", upsert: true }),
    serviceClient.storage
      .from("ticket-images")
      .upload(thumbPath, thumbBytes, { contentType: "image/jpeg", upsert: true }),
  ]);

  if (upFull.error || upThumb.error) {
    return jsonError(req, "INTERNAL_ERROR", "Failed to store processed ticket images.", 500, requestId);
  }

  await serviceClient.storage.from("raw-captures").remove([rawPath]);

  return jsonOk(req, {
    ok: true,
    image_path: imagePath,
    thumb_path: thumbPath,
    width: fullImg.width,
    height: fullImg.height,
    aspect,
    blurhash,
    request_id: requestId,
  });
});
