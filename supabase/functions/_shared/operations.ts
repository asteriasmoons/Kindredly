import type { Json } from "./database.types.ts";
import { inspectDocument } from "./documents.ts";
import { array, boolean, enumValue, integer, invalid, type JSONRecord, record, safeURL, string, timestamp, uuid } from "./validation.ts";

/**
 * Every mutation a client can request. Each reader returns only the fields the database operation accepts,
 * so unknown fields, client-supplied authorship, and client-supplied document analysis never reach PostgreSQL.
 */
type Reader = (data: JSONRecord) => JSONRecord;

const audiences = ["Public", "Followers", "Friends", "Only me"] as const;
const palettes = ["Rose", "Lilac", "Moss", "Honey", "Tide"] as const;
const permissions = ["View channel", "Publish", "Publish announcements", "Vote", "Moderate", "Manage community",
  "Create invites", "Join audio", "Speak"] as const;
const channelKinds = ["Text", "Forum", "Feed", "Gallery", "Announcements", "Resources", "Polls", "Events", "Showcase",
  "Voice", "Stage"] as const;
const targets = ["person", "post", "comment", "conversation", "message", "community", "channelMessage"] as const;
const notices = ["Social", "Mentions", "Messages", "Communities", "Events"] as const;

const maybe = <T>(value: Json | undefined, read: (value: unknown) => T): T | null => value == null ? null : read(value);
const ids = (value: unknown, maximum: number) => [...new Set(array(value ?? [], maximum).map(uuid))];
const texts = (value: unknown, count: number, length: number) => array(value ?? [], count).map((item) => string(item, length));
const asset = (value: unknown) => ({ id: uuid(record(value).id) });
const icon = (value: unknown) => {
  const name = string(value, 60, 1);
  if (!/^[A-Za-z0-9_-]+$/.test(name)) invalid("An icon name is unsupported.");
  return name;
};
const target = (value: unknown) => {
  const item = record(value);
  return { kind: enumValue(item.kind, targets), id: uuid(item.id) };
};
/** Copies an optional field only when the client sent it, because the database treats a present key as a change. */
function present(data: JSONRecord, fields: Record<string, (value: unknown) => Json>): JSONRecord {
  const result: JSONRecord = {};
  for (const [name, read] of Object.entries(fields)) if (data[name] !== undefined && data[name] !== null) result[name] = read(data[name]);
  return result;
}

function chatSpace(value: unknown): Json {
  const space = record(value);
  if (space.direct) return { direct: { _0: uuid(record(space.direct)._0) } };
  const channel = record(record(space.channel)._0);
  return { channel: { _0: { community: uuid(channel.community), channel: uuid(channel.channel) } } };
}

function category(value: unknown): Json {
  const item = record(value);
  return { id: uuid(item.id), name: string(item.name, 50, 1).trim() };
}

function channel(value: unknown): Json {
  const item = record(value);
  return {
    id: uuid(item.id), name: string(item.name, 48, 2), kind: enumValue(item.kind, channelKinds),
    category: maybe(item.category, uuid), topic: string(item.topic ?? "", 800),
    slowMode: integer(item.slowMode ?? 0, 0, 21_600), requiresApproval: boolean(item.requiresApproval ?? false),
    overrides: array(item.overrides ?? [], 100).map((entry) => {
      const rule = record(entry);
      const list = (input: unknown) => [...new Set(array(input ?? [], 9).map((name) => enumValue(name, permissions)))];
      return { role: uuid(rule.role), allow: list(rule.allow), deny: list(rule.deny) };
    }),
  };
}

const scoped = (extra: Reader): Reader => (data) => ({ id: uuid(data.id), ...extra(data) });
const recordOnly = scoped((data) => ({ record: uuid(data.record) }));
const identifierOnly: Reader = (data) => ({ id: uuid(data.id) });
const toggle = scoped((data) => ({ enabled: boolean(data.enabled) }));

const readers: Record<string, Reader> = {
  "profile.save": (data) => ({
    name: string(data.name, 40, 2).trim(), handle: string(data.handle, 24, 3).trim().toLowerCase(), bio: string(data.bio ?? "", 500),
    interests: texts(data.interests, 12, 60), links: array(data.links ?? [], 8).map(safeURL), avatar: icon(data.avatar ?? "smile-2"),
    palette: enumValue(data.palette ?? "Rose", palettes), visibility: enumValue(data.visibility ?? "Everyone", ["Everyone", "Approved followers"]),
    contact: enumValue(data.contact ?? "Everyone", ["Everyone", "Friends only", "No one"]),
    presence: enumValue(data.presence ?? "Online", ["Online", "Away", "Do not disturb", "Invisible"]),
    showPresence: boolean(data.showPresence ?? true), complete: boolean(data.complete ?? false),
    avatarMedia: maybe(data.avatarMedia, asset), bannerMedia: maybe(data.bannerMedia, asset),
  }),
  "profile.sections": (data) => ({
    sections: array(data.sections, 6).map((value) => {
      const item = record(value);
      return { id: uuid(item.id), title: string(item.title, 60, 1), body: string(item.body ?? "", 2000) };
    }),
  }),
  "preferences.save": (data) => ({
    appearance: enumValue(data.appearance, ["System", "Light", "Dark"]), accent: enumValue(data.accent, palettes),
    chatTint: boolean(data.chatTint), chronological: boolean(data.chronological),
    defaultAudience: enumValue(data.defaultAudience, audiences),
    disabledNotifications: array(data.disabledNotifications ?? [], 5).map((value) => enumValue(value, notices)),
    hiddenSuggestions: array(data.hiddenSuggestions ?? [], 500).map(target),
  }),
  "privacy.relationships": (data) => ({ visible: boolean(data.visible) }),
  "presence.touch": () => ({}),
  "device.put": (data) => ({
    id: uuid(data.id), platform: enumValue(data.platform, ["ios", "ipados"]),
    token: maybe(data.token, (value) => {
      const token = string(value, 256, 32).toLowerCase();
      if (!/^[a-f0-9]+$/.test(token)) invalid("The device token is invalid.");
      return token;
    }),
  }),
  "device.delete": identifierOnly,
  "edge.put": (data) => ({
    id: uuid(data.id), from: uuid(data.from), to: uuid(data.to), kind: enumValue(data.kind, ["friend", "follow"]),
    accepted: boolean(data.accepted ?? false),
  }),
  "edge.delete": identifierOnly,
  "block.set": toggle,
  "mute.set": toggle,
  "draft.put": (data) => {
    const value = record(data.value);
    if (new TextEncoder().encode(JSON.stringify(value)).length > 300_000) invalid("This draft is too large to sync.");
    return { key: string(data.key, 80, 1), value: value as Json };
  },
  "draft.delete": (data) => ({ key: string(data.key, 80, 1) }),
  "notice.read": (data) => ({ ids: ids(data.ids, 200) }),

  "post.put": (data) => {
    const scope = maybe(data.scope, (value) => {
      const item = record(value);
      return { community: uuid(item.community), channel: uuid(item.channel) };
    });
    return {
      id: uuid(data.id), title: string(data.title ?? "", 140), audience: enumValue(data.audience, audiences), scope,
      original: maybe(data.original, uuid), baseRevision: maybe(data.baseRevision, (value) => integer(value, 1, 1_000_000)),
      eventStart: maybe(data.eventStart, timestamp), eventZone: maybe(data.eventZone, (value) => string(value, 80, 1)),
      document: record(data.document) as Json, analysis: inspectDocument(data.document, data.tags),
    };
  },
  "post.state": scoped((data) => present(data, { pinned: boolean, locked: boolean, approve: boolean, cancelled: boolean })),
  "post.delete": identifierOnly,
  "comment.put": (data) => ({
    id: uuid(data.id), post: uuid(data.post), parent: maybe(data.parent, uuid), text: string(data.text, 4000, 1),
  }),
  "comment.delete": identifierOnly,
  "reaction.put": (data) => ({ id: uuid(data.id), target: target(data.target), emoji: string(data.emoji, 64, 1) }),
  "reaction.delete": identifierOnly,
  "poll.vote": (data) => ({ id: uuid(data.id), post: uuid(data.post), block: uuid(data.block), options: ids(data.options, 10) }),
  "bookmark.set": toggle,
  "collection.put": (data) => ({
    id: uuid(data.id), name: string(data.name, 50, 1).trim(), position: integer(data.position, 0, 10_000), posts: ids(data.posts, 1000),
  }),
  "collection.delete": identifierOnly,
  "event.respond": (data) => ({ id: uuid(data.id), status: enumValue(data.status, ["Going", "Interested", "Can't go"]) }),
  "event.remind": identifierOnly,
  "report.put": (data) => ({
    id: uuid(data.id), target: target(data.target), notes: string(data.notes ?? "", 2000),
    reason: enumValue(data.reason, ["Spam", "Harassment", "Privacy", "Safety", "Other"]),
  }),
  "report.resolve": (data) => ({ id: uuid(data.id), status: enumValue(data.status, ["Resolved", "Dismissed"]) }),

  "chat.put": (data) => ({
    id: uuid(data.id),
    ...present(data, {
      participants: (value) => ids(value, 20), isGroup: boolean, title: (value) => string(value, 60), icon,
      accept: boolean, leave: boolean, read: boolean, archived: boolean, muted: boolean,
      add: (value) => ids(value, 19), remove: (value) => ids(value, 19),
    }),
  }),
  "chat.decline": identifierOnly,
  "group.respond": scoped((data) => ({ accept: boolean(data.accept) })),
  "channel.preference": scoped((data) => present(data, { read: boolean, subscribed: boolean })),
  "message.put": (data) => ({
    id: uuid(data.id), space: chatSpace(data.space), reply: maybe(data.reply, uuid), baseEditedAt: maybe(data.baseEditedAt, exactTime),
    document: record(data.document) as Json, analysis: inspectDocument(data.document, []),
  }),
  "message.state": scoped((data) => present(data, { pinned: boolean, approve: boolean })),
  "message.delete": identifierOnly,

  "community.create": (data) => ({
    id: uuid(data.id), name: string(data.name, 60, 2).trim(), about: string(data.about ?? "", 800), icon: icon(data.icon ?? "flower"),
    palette: enumValue(data.palette ?? "Moss", palettes), isPublic: boolean(data.isPublic), approvalRequired: boolean(data.approvalRequired),
    rules: string(data.rules ?? "", 10_000), categories: array(data.categories ?? [], 50).map(category),
    channels: array(data.channels ?? [], 100).map(channel),
  }),
  "community.settings": scoped((data) => ({
    revision: integer(data.revision, 1, 1_000_000_000), name: string(data.name, 60, 2).trim(), about: string(data.about ?? "", 800),
    icon: icon(data.icon), palette: enumValue(data.palette, palettes), isPublic: boolean(data.isPublic),
    approvalRequired: boolean(data.approvalRequired), capacity: integer(data.capacity, 1, 10_000), rules: string(data.rules ?? "", 10_000),
    keywords: texts(data.keywords, 80, 100).filter((word) => word.trim()), image: maybe(data.image, asset), banner: maybe(data.banner, asset),
  })),
  "community.join": scoped((data) => ({
    version: integer(data.version, 1, 1_000_000), ...present(data, { code: (value) => string(value, 80, 24).toLowerCase() }),
  })),
  "community.acceptRules": scoped((data) => ({ version: integer(data.version, 1, 1_000_000) })),
  "community.leave": identifierOnly,
  "community.delete": identifierOnly,
  "community.answer": scoped((data) => ({ account: uuid(data.account), approve: boolean(data.approve) })),
  "community.mute": toggle,
  "community.transfer": scoped((data) => ({ account: uuid(data.account) })),
  "community.categoryPut": scoped((data) => ({ value: category(data.value), position: integer(data.position, 0, 1000) })),
  "community.categoryDelete": recordOnly,
  "community.channelPut": scoped((data) => ({ value: channel(data.value), position: integer(data.position, 0, 1000) })),
  "community.channelDelete": recordOnly,
  "community.rolePut": scoped((data) => {
    const role = record(data.value);
    return {
      position: integer(data.position, 0, 1000),
      value: {
        id: uuid(role.id), name: string(role.name, 40, 1).trim(),
        permissions: [...new Set(array(role.permissions ?? [], 9).map((name) => enumValue(name, permissions)))],
      },
    };
  }),
  "community.roleDelete": recordOnly,
  "community.assign": scoped((data) => ({ account: uuid(data.account), roles: ids(data.roles, 50) })),
  "community.invitePut": scoped((data) => {
    const invite = record(data.value);
    const code = string(invite.code, 80, 24).toLowerCase();
    if (!/^[a-z0-9-]+$/.test(code)) invalid("The invitation code is invalid.");
    return { value: { id: uuid(invite.id), code, expiresAt: timestamp(invite.expiresAt), limit: integer(invite.limit, 1, 100) } };
  }),
  "community.inviteRevoke": recordOnly,
  "community.expressionPut": scoped((data) => {
    const item = record(data.value);
    return {
      value: { id: uuid(item.id), name: string(item.name, 24, 2), kind: enumValue(item.kind, ["Emoji", "Sticker"]), media: asset(item.media) },
    };
  }),
  "community.expressionDelete": recordOnly,
  "community.enforce": scoped((data) => ({
    account: uuid(data.account), action: enumValue(data.action, ["Warn", "Timeout", "Ban", "Restore access"]),
    reason: string(data.reason, 500, 1), minutes: integer(data.minutes ?? 60, 1, 40_320),
  })),
};

/** Edit checks compare timestamps exactly, so this keeps the microseconds that JavaScript's Date would drop. */
function exactTime(value: unknown): string {
  timestamp(value);
  return value as string;
}

export function readOperations(value: unknown): Json {
  const operations = array(value, 100);
  if (!operations.length) invalid("Send at least one change.");
  return operations.map((entry) => {
    const operation = record(entry);
    const name = string(operation.op, 60, 3);
    const reader = Object.hasOwn(readers, name) ? readers[name] : undefined;
    if (!reader) invalid("This change is not supported. Update Kindredly and try again.");
    return { op: name, data: reader!(record(operation.data ?? {})) } as Json;
  });
}

export const operationNames = Object.keys(readers);
