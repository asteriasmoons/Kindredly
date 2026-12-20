import type { Json } from "./database.types.ts";
import { array, boolean, enumValue, integer, invalid, record, safeURL, string, timestamp, uuid } from "./validation.ts";

const payloads = {
  paragraph: "text", heading: "heading", bullets: "list", numbered: "list", checklist: "list",
  divider: "divider", code: "code", quote: "text", callout: "callout", toggle: "toggle",
  icon: "token", emoji: "token", image: "media", gallery: "media", video: "media", link: "link", file: "media", poll: "poll",
} as const;

const icons = ["sparkle", "heartfill", "starfill", "flower", "moonsparkle"];

export function inspectDocument(value: unknown, tags: unknown): Json {
  const document = record(value);
  if (document.schemaVersion !== 1) invalid("Unsupported document version.");
  const ids = new Set<string>();
  const text: string[] = [];
  const media: Json[] = [];
  const polls: Json[] = [];
  const links: Json[] = [];
  let hasContent = false;

  function addText(value: string) {
    text.push(value);
    if (value.trim()) hasContent = true;
  }

  function visit(blocks: unknown, depth: number) {
    if (depth > 4) invalid("Nested sections can be at most four levels deep.");
    for (const element of array(blocks, 150)) {
      const block = record(element);
      const id = uuid(block.id);
      if (ids.has(id) || ids.size >= 150) invalid("Blocks must have unique identifiers and stay within the document limit.");
      ids.add(id);
      const kind = enumValue(block.kind, Object.keys(payloads) as (keyof typeof payloads)[]);
      const shape = payloads[kind];
      const envelope = record(block.payload);
      if (Object.keys(envelope).length !== 1) invalid("A block contains unexpected payloads.");
      const payload = record(envelope[shape]);

      switch (shape) {
        case "text": addText(string(payload._0, 60_000)); break;
        case "heading": addText(string(payload._0, 1000)); integer(payload.level, 1, 6); break;
        case "code": addText(string(payload._0, 60_000)); string(payload.language, 80); break;
        case "callout": addText(string(payload._0, 10_000)); enumValue(payload.icon, icons); break;
        case "token":
          addText(kind === "icon" ? enumValue(payload._0, icons) : string(payload._0, 24, 1));
          break;
        case "toggle": addText(string(payload._0, 500)); visit(payload.children, depth + 1); break;
        case "list": {
          const rows = new Set<string>();
          for (const line of array(payload._0, 200)) {
            const row = record(line);
            const id = uuid(row.id);
            if (rows.has(id)) invalid("A list has duplicate item identifiers.");
            rows.add(id);
            addText(string(row.text, 4000));
            integer(row.depth, 0, 4);
            boolean(row.checked);
          }
          break;
        }
        case "media": {
          const items = array(payload._0, kind === "gallery" ? 12 : 1);
          items.forEach((item, position) => {
            const entry = record(item);
            const caption = string(entry.caption, 1000);
            const altText = string(entry.altText, 1000);
            string(entry.filename, 255, 1);
            string(entry.contentType, 120, 1);
            media.push({ id: uuid(entry.id), block: id, type: kind, position, caption, altText });
            if (media.length > 30) invalid("A document can include at most 30 media files.");
            addText(caption);
            addText(altText);
          });
          if (items.length) hasContent = true;
          break;
        }
        case "link":
          links.push({ block: id, url: safeURL(payload._0), label: string(payload.label, 400) });
          addText(safeURL(payload._0));
          addText(string(payload.label, 400));
          break;
        case "poll": {
          const poll = record(payload._0);
          const options = array(poll.options, 10).map(value => {
            const item = record(value);
            return { id: uuid(item.id), text: string(item.text, 120, 1).trim() };
          });
          if (options.length < 2 || options.some(option => !option.text) ||
            new Set(options.map(option => option.text.toLowerCase())).size !== options.length ||
            new Set(options.map(option => option.id)).size !== options.length) invalid("A poll needs distinct choices.");
          const question = string(poll.question, 300, 1).trim();
          if (!question) invalid("A poll needs a question.");
          polls.push({ id, question, options, multipleChoice: boolean(poll.multipleChoice),
            closesAt: poll.closesAt == null ? null : timestamp(poll.closesAt),
            results: enumValue(poll.results, ["Always", "After voting", "After closing"]) });
          addText(question);
          break;
        }
        case "divider": break;
      }
    }
  }

  visit(document.blocks, 0);
  const plaintext = text.join("\n");
  if (new TextEncoder().encode(plaintext).length > 160_000) invalid("This document is too large.");
  const mentions = [...new Set(Array.from(plaintext.matchAll(/(?<![\w@.])@([a-zA-Z0-9_]{3,24})\b/g), hit => hit[1]!.toLowerCase()))].slice(0, 30);
  const extracted = Array.from(plaintext.matchAll(/#([\p{L}\p{N}_]{1,60})/gu), hit => hit[1]!);
  const topics = [...array(tags ?? [], 12).map(tag => string(tag, 60).trim()), ...extracted]
    .map(tag => tag.normalize("NFKC").toLowerCase()).filter(tag => tag.length && tag.length <= 60);
  return { text: plaintext, media, polls, links, mentions, tags: [...new Set(topics)].slice(0, 30), hasContent };
}
