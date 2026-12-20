import { APIError } from "./http.ts";
import { integer, invalid, string } from "./validation.ts";

const supported = [
  "image/jpeg", "image/png", "image/heic", "image/heif", "image/gif", "image/webp",
  "video/mp4", "video/quicktime", "application/pdf", "text/plain",
] as const;
export type MediaType = typeof supported[number];
export const maximumBytes = 50_000_000;

export function mediaType(value: unknown): MediaType {
  const type = string(value, 100, 3).toLowerCase();
  if (!supported.includes(type as MediaType)) {
    throw new APIError(415, "unsupported_media", "Use a JPEG, PNG, HEIC, GIF, WebP, MP4, MOV, PDF, or plain text file.");
  }
  return type as MediaType;
}

export function filename(value: unknown): string {
  // deno-lint-ignore no-control-regex
  const name = string(value, 255, 1).replaceAll(/[\u0000-\u001f\u007f/\\]/g, "_").trim();
  if (!name) invalid("Enter a file name.");
  return name;
}

export const mediaBytes = (value: unknown) => integer(value, 1, maximumBytes);

const ascii = (bytes: Uint8Array, start: number, length: number) => String.fromCharCode(...bytes.subarray(start, start + length));

/** Checks the stored file's leading bytes against its declared type, so a renamed file cannot pass as media. */
export function matchesType(bytes: Uint8Array, type: MediaType): boolean {
  const starts = (...signature: number[]) => signature.every((value, index) => bytes[index] === value);
  const brand = ascii(bytes, 4, 4) === "ftyp" ? ascii(bytes, 8, 4) : undefined;
  const heif = ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "heif"];
  switch (type) {
    case "image/jpeg": return starts(0xff, 0xd8, 0xff);
    case "image/png": return starts(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a);
    case "image/gif": return ["GIF87a", "GIF89a"].includes(ascii(bytes, 0, 6));
    case "image/webp": return ascii(bytes, 0, 4) === "RIFF" && ascii(bytes, 8, 4) === "WEBP";
    case "image/heic":
    case "image/heif": return brand !== undefined && heif.includes(brand);
    case "video/mp4": return brand !== undefined && !heif.includes(brand);
    case "video/quicktime": return brand === "qt  " || ["moov", "mdat", "wide", "free", "skip"].includes(ascii(bytes, 4, 4));
    case "application/pdf": return ascii(bytes, 0, 5) === "%PDF-";
    case "text/plain": {
      if (bytes.includes(0)) return false;
      try {
        new TextDecoder("utf-8", { fatal: true }).decode(bytes, { stream: true });
        return true;
      } catch { return false; }
    }
  }
}
