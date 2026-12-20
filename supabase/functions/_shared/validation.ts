import { APIError } from "./http.ts";
import type { Json } from "./database.types.ts";

export type JSONRecord = { [key: string]: Json | undefined };

export function invalid(message: string): never { throw new APIError(422, "validation", message); }

export function record(value: unknown): JSONRecord {
  if (!value || typeof value !== "object" || Array.isArray(value)) invalid("Expected an object.");
  return value as JSONRecord;
}

export function array(value: unknown, maximum: number): Json[] {
  if (!Array.isArray(value) || value.length > maximum) invalid("A list exceeds its supported size.");
  return value as Json[];
}

export function string(value: unknown, maximum: number, minimum = 0): string {
  if (typeof value !== "string" || value.length > maximum || value.length < minimum || value.includes("\0")) {
    invalid("A text value is missing or exceeds its size limit.");
  }
  return value;
}

export function uuid(value: unknown): string {
  const id = string(value, 36, 36).toLowerCase();
  if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(id)) invalid("A resource identifier is invalid.");
  return id;
}

export function enumValue<T extends string>(value: unknown, allowed: readonly T[]): T {
  if (typeof value !== "string" || !allowed.includes(value as T)) invalid("An option is unsupported.");
  return value as T;
}

export function integer(value: unknown, min: number, max: number): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < min || value > max) invalid("A number is out of range.");
  return value;
}

export function boolean(value: unknown): boolean {
  if (typeof value !== "boolean") invalid("A boolean field is invalid.");
  return value;
}

export function timestamp(value: unknown): string {
  const input = string(value, 40, 10);
  if (!/^\d{4}-\d\d-\d\dT.*(?:Z|[+-]\d\d:\d\d)$/.test(input) || !Number.isFinite(Date.parse(input))) invalid("Invalid date.");
  return new Date(input).toISOString();
}

export function safeURL(value: unknown): string {
  const input = string(value, 2048, 1);
  let url: URL;
  try { url = new URL(input); } catch { invalid("Enter a complete web address."); }
  if (!["https:", "http:"].includes(url.protocol) || url.username || url.password || !url.hostname) {
    invalid("Only ordinary web links are supported.");
  }
  return url.href;
}
