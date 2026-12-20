import { type Any, admin, check, event, fails, newID, Person, png, post, sql, text, until, upload, url } from "./support.ts";

const suffix = crypto.randomUUID().slice(0, 6);
const name = (value: string) => `${value}_${suffix}`;
const config = { sanitizeResources: false, sanitizeOps: false };
const space = (chat: string) => ({ direct: { _0: chat } });
const room = (community: string, channel: string) => ({ channel: { _0: { community, channel } } });

let ana: Person, ben: Person, cal: Person, dee: Person;
Deno.test("accounts and profiles", config, async (t) => {
  [ana, ben, cal, dee] = await Promise.all(["ana", "ben", "cal", "dee"].map((item) => Person.create(name(item)))) as [Person, Person, Person, Person];
  await t.step("stable identity with no duplicates", async () => {
    const first = (await ana.read("bootstrap")).workspace;
    check(first.account === ana.id && first.onboardingComplete, "identity mismatch");
    check(sql(`select count(*) from kindredly.accounts where auth_id='${ana.id}'`) === "1", "duplicate account");
  });
  await t.step("usernames are unique and reserved", async () => {
    await fails(409, ana.profile({ handle: ben.handle }));
    await fails(409, ana.profile({ handle: "admin" }));
    check(!(await ana.api("handle", { handle: ben.handle })).available, "taken handle reported free");
    check((await ana.api("handle", { handle: name("free") })).available, "free handle reported taken");
  });
  await t.step("sections, preferences and relationships", async () => {
    await ana.mutate(["profile.sections", { sections: [{ id: newID(), title: "Now", body: "Reading" }] }], ["preferences.save", {
      appearance: "Dark", accent: "Moss", chatTint: false, chronological: true, defaultAudience: "Friends", disabledNotifications: ["Events"],
      hiddenSuggestions: [{ kind: "person", id: cal.id }],
    }]);
    const { workspace } = await ana.read("bootstrap");
    check(workspace.preferences.appearance === "Dark" && workspace.preferences.defaultAudience === "Friends", "preferences not saved");
    const seen = (await ben.read("profile", { id: ana.id })).workspace.people.find((p: Any) => p.id === ana.id);
    check(seen.sections[0].title === "Now" && seen.followerCount === 0, "sections missing");
  });
  await t.step("requests without a session are rejected", async () => {
    const response = await fetch(`${url}/functions/v1/kindredly/read`, { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" });
    check(response.status === 401, "anonymous request accepted");
    await response.body?.cancel();
  });
});

Deno.test("relationships", config, async (t) => {
  await t.step("friend request, crossed request and acceptance", async () => {
    const edge = newID();
    await ana.mutate(["edge.put", { id: edge, from: ana.id, to: ben.id, kind: "friend", accepted: true }]);
    check((await ben.read("bootstrap")).workspace.edges.some((e: Any) => e.id === edge && !e.accepted), "request missing or self-accepted");
    await fails(403, ana.mutate(["edge.put", { id: edge, from: ana.id, to: ben.id, kind: "friend", accepted: true }]));
    await ben.mutate(["edge.put", { id: newID(), from: ben.id, to: ana.id, kind: "friend", accepted: false }]);
    const edges = (await ana.read("bootstrap")).workspace.edges.filter((e: Any) => e.kind === "friend");
    check(edges.length === 1 && edges[0].accepted, "crossed requests did not become one friendship");
    check((await ana.read("bootstrap")).workspace.activities.some((a: Any) => a.action === "accepted your request"), "no acceptance notice");
  });
  await t.step("private follow requests", async () => {
    await cal.profile({ visibility: "Approved followers" });
    await ana.mutate(["edge.put", { id: newID(), from: ana.id, to: cal.id, kind: "follow", accepted: true }]);
    const request = (await cal.read("bootstrap")).workspace.edges.find((e: Any) => e.from === ana.id);
    check(request && !request.accepted, "private follow accepted itself");
    const hidden = (await ana.read("profile", { id: cal.id })).workspace.people.find((p: Any) => p.id === cal.id);
    check(hidden.bio === "" && hidden.followerCount === undefined, "private profile leaked");
    await cal.mutate(["edge.put", { id: request.id, from: ana.id, to: cal.id, kind: "follow", accepted: true }]);
    check((await ana.read("profile", { id: cal.id })).workspace.people.find((p: Any) => p.id === cal.id).bio === "Hello", "approved follower denied");
  });
  await t.step("self relationships and forged senders fail", async () => {
    await fails(403, ana.mutate(["edge.put", { id: newID(), from: ana.id, to: ana.id, kind: "follow", accepted: true }]));
    await fails(403, ana.mutate(["edge.put", { id: newID(), from: ben.id, to: dee.id, kind: "follow", accepted: true }]));
  });
  await t.step("blocking hides both sides and unblocking restores access", async () => {
    await ana.mutate(["edge.put", { id: newID(), from: ana.id, to: dee.id, kind: "follow", accepted: true }]);
    await dee.mutate(["block.set", { id: ana.id, enabled: true }]);
    const view = (await ana.read("profile", { id: dee.id })).workspace;
    check(!view.people.some((p: Any) => p.id === dee.id) && !view.edges.some((e: Any) => e.to === dee.id), "blocked account visible");
    await fails(403, ana.mutate(["edge.put", { id: newID(), from: ana.id, to: dee.id, kind: "friend", accepted: false }]));
    await dee.mutate(["block.set", { id: ana.id, enabled: false }]);
  });
  await t.step("muting stays private", async () => {
    await ana.mutate(["mute.set", { id: dee.id, enabled: true }]);
    check((await ana.read("bootstrap")).workspace.mutes.includes(dee.id), "mute not saved");
    check((await dee.read("bootstrap")).workspace.mutes.length === 0, "mute exposed");
    await ana.mutate(["mute.set", { id: dee.id, enabled: false }]);
  });
});

Deno.test("publishing", config, async (t) => {
  const original = post(`Morning tea with @${ben.handle} #Slow${suffix}`);
  await t.step("audiences are enforced everywhere", async () => {
    const friends = post("for friends", { audience: "Friends" }), mine = post("only me", { audience: "Only me" });
    await ana.mutate(["post.put", original], ["post.put", friends], ["post.put", mine]);
    const ids = async (p: Person, section: string, extra: Any = {}) => (await p.read(section, extra)).workspace.posts.map((x: Any) => x.id);
    check((await ids(ben, "home")).includes(friends.id), "friend cannot see friends post");
    check(!(await ids(dee, "profile", { id: ana.id })).includes(friends.id), "stranger sees friends post");
    check(!(await ids(ben, "home")).includes(mine.id), "only me leaked");
    check((await ids(dee, "topic", { topic: `slow${suffix}` })).includes(original.id), "topic feed missing post");
    check((await ids(dee, "search", { query: "morning tea" })).includes(original.id), "search missing post");
    check(!(await ids(dee, "search", { query: "only me" })).includes(mine.id), "search leaked private post");
    await fails(404, dee.read("post", { id: mine.id }));
    check((await ben.read("bootstrap")).workspace.activities.some((a: Any) => a.category === "Mentions"), "mention not delivered");
  });
  await t.step("authorship cannot be forged", async () => {
    const forged = post("forged");
    await ben.mutate(["post.put", { ...forged, author: ana.id, analysis: { text: "", media: [], polls: [] } }]);
    const saved = (await ben.read("post", { id: forged.id })).workspace.posts[0];
    check(saved.author === ben.id, "client chose the author");
    await fails(403, ben.mutate(["post.put", { ...original, document: text("hijack"), baseRevision: 1 }]));
    await fails(403, ben.mutate(["post.delete", { id: original.id }]));
  });
  await t.step("editing keeps revisions and detects conflicts", async () => {
    await ana.mutate(["post.put", { ...original, document: text("Evening tea"), baseRevision: 1 }]);
    await fails(409, ana.mutate(["post.put", { ...original, document: text("stale"), baseRevision: 1 }]));
    const mine = (await ana.read("post", { id: original.id })).workspace.posts[0];
    check(mine.revision === 2 && mine.revisions.length === 1 && mine.editedAt, "revision missing");
    check((await ben.read("post", { id: original.id })).workspace.posts[0].revisions.length === 0, "history exposed to a reader");
  });
  await t.step("comments, replies and reactions", async () => {
    const parent = newID(), child = newID(), reaction = newID();
    await ben.mutate(["comment.put", { id: parent, post: original.id, parent: null, text: "Lovely" }], ["reaction.put", { id: reaction, target: { kind: "post", id: original.id }, emoji: "💛" }]);
    await ana.mutate(["comment.put", { id: child, post: original.id, parent, text: "Thanks" }], ["reaction.put", { id: newID(), target: { kind: "comment", id: parent }, emoji: "💛" }]);
    await ben.mutate(["comment.delete", { id: parent }]);
    const view = (await dee.read("post", { id: original.id })).workspace;
    check(view.comments.length === 2 && view.comments.find((c: Any) => c.id === parent).deleted && view.comments.find((c: Any) => c.id === child).parent === parent, "thread context lost");
    check(view.posts[0].reactionCount === 1 && view.posts[0].commentCount === 1, "counts are wrong");
    await fails(403, dee.mutate(["comment.delete", { id: child }]));
    await fails(403, dee.mutate(["reaction.put", { id: newID(), target: { kind: "post", id: original.id }, emoji: "not-an-emoji" }]));
    await ben.mutate(["reaction.delete", { id: reaction }]);
    check((await dee.read("post", { id: original.id })).workspace.posts[0].reactionCount === 0, "reaction not removed");
  });
  await t.step("quotes and reposts keep the original's visibility", async () => {
    const repost = { ...post(""), original: original.id, document: { schemaVersion: 1, blocks: [] } };
    await ben.mutate(["post.put", repost]);
    await fails(403, ben.mutate(["post.put", { ...repost, id: newID() }]));
    await dee.mutate(["post.put", post("quoting", { original: original.id })]);
    const friendsOnly = (await ben.read("home")).workspace.posts.find((p: Any) => p.audience === "Friends");
    await fails(403, ben.mutate(["post.put", post("leak", { original: friendsOnly.id })]));
  });
  await t.step("polls count votes once and hide results until allowed", async () => {
    const block = newID(), yes = newID(), no = newID();
    const poll = post("Vote", { document: text("Vote", [{ id: block, kind: "poll", payload: { poll: { _0: { question: "Tea?", options: [{ id: yes, text: "Yes" }, { id: no, text: "No" }], multipleChoice: false, results: "After voting", closesAt: null } } } }]) });
    await ana.mutate(["post.put", poll]);
    await ben.mutate(["poll.vote", { id: newID(), post: poll.id, block, options: [yes] }]);
    check((await dee.read("post", { id: poll.id })).workspace.pollTallies.length === 0, "results visible before voting");
    const tally = (await ben.read("post", { id: poll.id })).workspace;
    check(tally.pollTallies[0].voters === 1 && tally.pollTallies[0].counts[tally.pollTallies[0].counts.indexOf(yes) + 1] === 1, "tally is wrong");
    check(tally.ballots.every((b: Any) => b.user === ben.id), "another person's ballot was exposed");
    await fails(409, ben.mutate(["poll.vote", { id: newID(), post: poll.id, block, options: [no] }]));
    await fails(403, dee.mutate(["poll.vote", { id: newID(), post: poll.id, block, options: [yes, no] }]));
  });
  await t.step("bookmarks, collections and drafts", async () => {
    const collection = newID();
    await dee.mutate(["bookmark.set", { id: original.id, enabled: true }], ["collection.put", { id: collection, name: "Later", position: 0, posts: [original.id] }],
      ["draft.put", { key: "personal", value: { id: newID(), title: "Draft", updatedAt: new Date().toISOString() } }], ["draft.put", { key: `chat/direct-${newID()}`, value: { text: "hi" } }]);
    const page = await dee.read("bootstrap"), view = page.workspace;
    check(view.saved[0] === original.id && view.collections[0].posts[0] === original.id, "bookmark missing");
    check(page.drafts.personal.title === "Draft" && Object.keys(page.chatDrafts).length === 1, "draft missing");
    check((await dee.read("bookmarks")).workspace.posts.length === 1, "bookmarks feed is empty");
    await dee.mutate(["bookmark.set", { id: original.id, enabled: false }], ["collection.delete", { id: collection }], ["draft.delete", { key: "personal" }]);
    check((await dee.read("bootstrap")).workspace.saved.length === 0, "bookmark not removed");
  });
  await t.step("cursor pagination has no gaps or repeats", async () => {
    const posts = Array.from({ length: 12 }, (_, index) => post(`page ${index}`));
    for (const item of posts) await cal.mutate(["post.put", item]);
    const seen: string[] = [];
    let cursor: Any = {};
    for (let index = 0; index < 5; index++) {
      const page = await cal.read("profile", { id: cal.id, limit: 5, ...cursor });
      seen.push(...page.results.posts);
      if (!page.cursor) break;
      cursor = page.cursor;
    }
    check(seen.length === 12 && new Set(seen).size === 12, `pagination returned ${seen.length}`);
    check((await ana.read("home", { sort: "reactions", limit: 5 })).results.posts.length > 0, "ranked feed is empty");
  });
  await t.step("repeating a mutation is harmless", async () => {
    const item = post("once"), id = newID(), body = { id, operations: [{ op: "post.put", data: item }] };
    await ana.api("mutate", body);
    await ana.api("mutate", body);
    await fails(409, ana.api("mutate", { id, operations: [{ op: "post.delete", data: { id: item.id } }] }));
  });
  await t.step("invalid documents are refused", async () => {
    await fails(422, ana.mutate(["post.put", post("x", { document: { schemaVersion: 2, blocks: [] } })]));
    await fails(422, ana.mutate(["post.put", post("x", { document: { schemaVersion: 1, blocks: [{ id: newID(), kind: "script", payload: {} }] } })]));
    await fails(422, ana.mutate(["post.put", post("x", { document: text("x", [{ id: newID(), kind: "link", payload: { link: { _0: "javascript:alert(1)", label: "" } } }]) })]));
    await fails(422, ana.mutate(["drop.everything", {}]));
  });
});

Deno.test("media", config, async (t) => {
  await t.step("private attachments follow their post", async () => {
    const photo = await upload(ana, png);
    const block = { id: newID(), kind: "image", payload: { media: { _0: [photo] } } };
    const item = post("photo", { audience: "Friends", document: text("photo", [block]) });
    await ana.mutate(["post.put", item]);
    const resolved = await ben.api("media/resolve", { id: photo.id });
    const bytes = new Uint8Array(await (await fetch(url + resolved.path)).arrayBuffer());
    check(bytes.length === png.length, "download mismatch");
    await fails(403, dee.api("media/resolve", { id: photo.id }));
    check((await dee.client.storage.from("kindredly-media").download(photo.path)).error, "storage policy leaked a file");
    await fails(403, dee.mutate(["post.put", post("steal", { document: text("x", [{ ...block, id: newID() }]) })]));
    await ana.mutate(["post.delete", { id: item.id }]);
    await fails(403, ben.api("media/resolve", { id: photo.id }));
  });
  await t.step("contents must match the declared type", async () => {
    await fails(415, upload(ana, new TextEncoder().encode("<script>not a png</script>")));
    await fails(415, ana.api("media/reserve", { id: newID(), filename: "x.html", contentType: "public.html", mime: "text/html", bytes: 10 }));
  });
  await t.step("uploads need a reservation", async () => {
    const result = await ben.client.storage.from("kindredly-media").upload(`${ben.id}/${newID()}`, new Blob([png]), { contentType: "image/png" });
    check(result.error, "unreserved upload accepted");
  });
});

Deno.test("messaging", config, async (t) => {
  const chat = newID();
  await t.step("message requests", async () => {
    await dee.mutate(["chat.put", { id: chat, participants: [dee.id, ana.id], isGroup: false, title: "", icon: "heartlovechat" }],
      ["message.put", { id: newID(), space: space(chat), document: text("hello"), reply: null }]);
    await fails(403, dee.mutate(["message.put", { id: newID(), space: space(chat), document: text("again"), reply: null }]));
    await fails(403, ana.mutate(["message.put", { id: newID(), space: space(chat), document: text("early"), reply: null }]));
    const inbox = (await ana.read("bootstrap")).workspace.conversations.find((c: Any) => c.id === chat);
    check(inbox.requestedBy === dee.id && inbox.unreadCount === 1, "request missing");
    await ana.mutate(["chat.put", { id: chat, accept: true }]);
  });
  await t.step("send, reply, edit, read and delete", async () => {
    const first = newID(), answer = newID();
    await ana.mutate(["message.put", { id: first, space: space(chat), document: text("hi back"), reply: null }]);
    await dee.mutate(["message.put", { id: answer, space: space(chat), document: text("great"), reply: first }], ["chat.put", { id: chat, read: true }]);
    let view = (await ana.read("chat", { id: chat })).workspace;
    check(view.messages.length === 3 && view.messages.find((m: Any) => m.id === answer).reply === first, "messages missing");
    check(view.conversations[0].readAt.includes(dee.id), "read receipt missing");
    await ana.mutate(["message.put", { id: first, space: space(chat), document: text("hi there"), reply: null, baseEditedAt: null }]);
    const edited = (await ana.read("chat", { id: chat })).workspace.messages.find((m: Any) => m.id === first);
    await ana.mutate(["message.put", { id: first, space: space(chat), document: text("hi friend"), reply: null, baseEditedAt: edited.editedAt }]);
    await fails(409, ana.mutate(["message.put", { id: first, space: space(chat), document: text("stale"), reply: null, baseEditedAt: edited.editedAt }]));
    await fails(403, dee.mutate(["message.delete", { id: first }]));
    await ana.mutate(["message.delete", { id: first }]);
    view = (await dee.read("chat", { id: chat })).workspace;
    check(view.messages.find((m: Any) => m.id === first).document.blocks.length === 0, "deleted text still readable");
    check((await dee.read("messageSearch", { id: chat, query: "great" })).workspace.messages.length === 1, "message search failed");
    await fails(404, ben.read("chat", { id: chat }));
  });
  await t.step("groups use invitations", async () => {
    const group = newID();
    await ana.mutate(["chat.put", { id: group, participants: [ana.id, ben.id, dee.id], isGroup: true, title: "Trip", icon: "flower" }]);
    const invites = (await ben.read("bootstrap")).workspace.groupInvitations;
    check(invites.length === 1 && invites[0].title === "Trip", "group invitation missing");
    await fails(404, ben.read("chat", { id: group }));
    await ben.mutate(["group.respond", { id: group, accept: true }]);
    await dee.mutate(["group.respond", { id: group, accept: false }]);
    await ben.mutate(["message.put", { id: newID(), space: space(group), document: text("packed"), reply: null }]);
    await fails(403, ben.mutate(["chat.put", { id: group, title: "Mine now" }]));
    await ana.mutate(["chat.put", { id: group, muted: true, archived: true }], ["chat.put", { id: group, leave: true }]);
    const view = (await ben.read("chat", { id: group })).workspace.conversations[0];
    check(view.owner === ben.id && view.participants.length === 1, "ownership did not pass on");
    await fails(404, ana.read("chat", { id: group }));
  });
  await t.step("contact preferences and blocks stop new chats", async () => {
    await cal.profile({ visibility: "Approved followers", contact: "No one" });
    await fails(403, dee.mutate(["chat.put", { id: newID(), participants: [dee.id, cal.id], isGroup: false }]));
    await ana.mutate(["block.set", { id: dee.id, enabled: true }]);
    await fails(403, dee.mutate(["message.put", { id: newID(), space: space(chat), document: text("still there?"), reply: null }]));
    await ana.mutate(["block.set", { id: dee.id, enabled: false }]);
  });
});

const club = newID(), shelf = newID();
const channels = Object.fromEntries(["Text", "Forum", "Feed", "Gallery", "Announcements", "Resources", "Polls", "Events", "Showcase", "Voice", "Stage"].map((kind) => [kind, newID()])) as Record<string, string>;
const inRoom = (kind: string) => ({ community: club, channel: channels[kind] });
Deno.test("communities", config, async (t) => {
  const settings = { id: club, name: `Club ${suffix}`, about: "Readers", icon: "flower", palette: "Moss", isPublic: true, approvalRequired: false, capacity: 100, rules: "Be kind", keywords: ["forbidden"], image: null, banner: null };
  await t.step("create, discover and join", async () => {
    await ana.mutate(["community.create", { ...settings, categories: [{ id: shelf, name: "Start" }],
      channels: Object.entries(channels).map(([kind, id]) => ({ id, name: kind.toLowerCase(), kind, category: shelf, topic: "", slowMode: 0, requiresApproval: false, overrides: [] })) }]);
    await ana.mutate(["community.settings", { ...settings, revision: 1 }]);
    const seen = (await ben.read("communities", { query: settings.name })).workspace.communities[0];
    check(seen.id === club && seen.memberCount === 1 && seen.channels.length === 0 && seen.keywords.length === 0, "discovery exposed internals");
    await fails(404, ben.read("channel", { id: channels.Text }));
    await fails(403, ben.mutate(["community.join", { id: club, version: 99 }]));
    for (const person of [ben, cal, dee]) await person.mutate(["community.join", { id: club, version: 1 }]);
    check((await ben.read("community", { id: club })).workspace.communities[0].channels.length === 11, "member cannot see channels");
  });
  await t.step("every content channel type accepts valid content", async () => {
    const photo = await upload(ben, png);
    const block = newID(), options = [{ id: newID(), text: "A" }, { id: newID(), text: "B" }];
    const pollBlock = { id: block, kind: "poll", payload: { poll: { _0: { question: "Next?", options, multipleChoice: true, results: "Always", closesAt: new Date(Date.now() + 2000).toISOString() } } } };
    const event = post("Meet", { title: "Meetup", scope: inRoom("Events"), eventStart: new Date(Date.now() + 86_400_000).toISOString(), eventZone: "America/Chicago" });
    await ben.mutate(
      ["post.put", post("topic", { title: "Topic", scope: inRoom("Forum"), tags: ["help"] })], ["post.put", post("feed", { scope: inRoom("Feed") })],
      ["post.put", post("guide", { title: "Guide", scope: inRoom("Resources") })], ["post.put", post("made", { title: "Made", scope: inRoom("Showcase") })],
      ["post.put", post("pic", { scope: inRoom("Gallery"), document: text("pic", [{ id: newID(), kind: "gallery", payload: { media: { _0: [photo] } } }]) })],
      ["post.put", post("poll", { scope: inRoom("Polls"), document: text("poll", [pollBlock]) })], ["post.put", event],
      ["message.put", { id: newID(), space: room(club, channels.Text!), document: text("hello room"), reply: null }]);
    for (const kind of ["Forum", "Feed", "Resources", "Showcase", "Gallery", "Polls", "Events"]) {
      check((await cal.read("channel", { id: channels[kind] })).workspace.posts.length === 1, `${kind} content missing`);
    }
    check((await cal.read("channel", { id: channels.Text })).workspace.messages.length === 1, "text message missing");
    await cal.mutate(["event.respond", { id: event.id, status: "Going" }], ["event.remind", { id: event.id }]);
    check((await cal.read("channel", { id: channels.Events })).workspace.eventResponses[0].status === "Going", "RSVP missing");
    check((await cal.api("media/resolve", { id: photo.id })).path, "member cannot open channel media");
    await fails(403, ben.mutate(["post.put", post("x", { scope: inRoom("Forum") })]));
    await fails(403, ben.mutate(["post.put", post("x", { title: "x", scope: inRoom("Gallery") })]));
    await fails(403, ben.mutate(["post.put", post("x", { title: "x", scope: inRoom("Announcements") })]));
    await fails(403, ben.mutate(["post.put", post("a forbidden word", { scope: inRoom("Feed") })]));
    await fails(403, ben.mutate(["post.put", post("x", { scope: inRoom("Voice") })]));
    check((await cal.read("search", { query: "guide", id: channels.Resources })).workspace.posts.length === 1, "channel search failed");
  });
  await t.step("unread, subscriptions and announcements", async () => {
    let view = (await dee.read("community", { id: club })).workspace.communities[0];
    check(view.unreadChannels.includes(channels.Text), "unread channel missing");
    await dee.mutate(["channel.preference", { id: channels.Text, read: true }], ["channel.preference", { id: channels.Announcements, subscribed: true }]);
    view = (await dee.read("community", { id: club })).workspace.communities[0];
    check(!view.unreadChannels.includes(channels.Text) && view.subscriptions.includes(channels.Announcements), "read state not saved");
    await ana.mutate(["post.put", post("news", { title: "News", scope: inRoom("Announcements") })]);
    check((await dee.read("bootstrap")).workspace.activities.some((a: Any) => a.action === "published an announcement"), "announcement notice missing");
  });
  const steward = newID(), quiet = newID();
  await t.step("roles, overrides and escalation", async () => {
    await fails(403, ben.mutate(["community.rolePut", { id: club, position: 0, value: { id: newID(), name: "Me", permissions: ["Manage community"] } }]));
    await ana.mutate(["community.rolePut", { id: club, position: 0, value: { id: steward, name: "Steward", permissions: ["Moderate", "Create invites", "Publish announcements"] } }],
      ["community.rolePut", { id: club, position: 1, value: { id: quiet, name: "Quiet", permissions: [] } }],
      ["community.assign", { id: club, account: ben.id, roles: [steward] }], ["community.assign", { id: club, account: dee.id, roles: [quiet] }],
      ["community.channelPut", { id: club, position: 2, value: { id: channels.Feed, name: "feed", kind: "Feed", category: shelf, topic: "", slowMode: 0, requiresApproval: false, overrides: [{ role: quiet, allow: [], deny: ["View channel"] }] } }]);
    await fails(404, dee.read("channel", { id: channels.Feed }));
    check(!(await dee.read("community", { id: club })).workspace.communities[0].channels.some((c: Any) => c.id === channels.Feed), "hidden channel listed");
    check(!(await dee.read("search", { query: "feed" })).workspace.posts.some((p: Any) => p.scope?.channel === channels.Feed), "search ignored an override");
    await fails(403, ben.mutate(["community.assign", { id: club, account: ben.id, roles: [steward, quiet] }]));
    await fails(403, ben.mutate(["community.settings", { ...settings, revision: 1 }]));
    await fails(403, ben.mutate(["community.enforce", { id: club, account: ana.id, action: "Ban", reason: "coup", minutes: 60 }]));
    await ben.mutate(["post.put", post("official", { title: "Official", scope: inRoom("Announcements") })]);
  });
  await t.step("reports, approvals, timeouts and bans", async () => {
    const message = (await cal.read("channel", { id: channels.Text })).workspace.messages[0];
    const report = newID();
    await cal.mutate(["report.put", { id: report, target: { kind: "channelMessage", id: message.id }, reason: "Spam", notes: "please check" }]);
    await fails(409, cal.mutate(["report.put", { id: newID(), target: { kind: "channelMessage", id: message.id }, reason: "Spam", notes: "" }]));
    await fails(403, cal.read("moderation", { id: club }));
    const queue = (await ben.read("moderation", { id: club })).workspace;
    check(queue.reports.some((r: Any) => r.id === report) && queue.messages.some((m: Any) => m.id === message.id), "case context missing");
    await ben.mutate(["report.resolve", { id: report, status: "Resolved" }]);
    await fails(403, ben.mutate(["report.resolve", { id: report, status: "Dismissed" }]));

    await ana.mutate(["community.channelPut", { id: club, position: 1, value: { id: channels.Forum, name: "forum", kind: "Forum", category: shelf, topic: "", slowMode: 0, requiresApproval: true, overrides: [] } }]);
    const waiting = post("needs review", { title: "Review", scope: inRoom("Forum") });
    await cal.mutate(["post.put", waiting]);
    await fails(404, dee.read("post", { id: waiting.id }));
    check((await ben.read("moderation", { id: club })).workspace.posts.some((p: Any) => p.id === waiting.id && p.pendingApproval), "approval queue empty");
    await ben.mutate(["post.state", { id: waiting.id, approve: true, pinned: true, locked: true }]);
    check((await dee.read("post", { id: waiting.id })).workspace.posts[0].pinned, "approved post hidden");
    await fails(403, dee.mutate(["comment.put", { id: newID(), post: waiting.id, parent: null, text: "locked?" }]));

    await ana.mutate(["community.channelPut", { id: club, position: 0, value: { id: channels.Text, name: "text", kind: "Text", category: shelf, topic: "", slowMode: 300, requiresApproval: false, overrides: [] } }]);
    await cal.mutate(["message.put", { id: newID(), space: room(club, channels.Text!), document: text("one"), reply: null }]);
    await fails(403, cal.mutate(["message.put", { id: newID(), space: room(club, channels.Text!), document: text("two"), reply: null }]));

    await ben.mutate(["community.enforce", { id: club, account: dee.id, action: "Timeout", reason: "cool off", minutes: 5 }]);
    await fails(403, dee.mutate(["message.put", { id: newID(), space: room(club, channels.Text!), document: text("muted"), reply: null }]));
    sql(`update kindredly.enforcement set begins_at=now()-interval '1 hour', ends_at=now()-interval '1 second' where account='${dee.id}' and kind='timeout'`);
    await dee.mutate(["message.put", { id: newID(), space: room(club, channels.Text!), document: text("back"), reply: null }]);
    await ben.mutate(["community.enforce", { id: club, account: dee.id, action: "Ban", reason: "enough", minutes: 60 }]);
    await fails(404, dee.read("channel", { id: channels.Text }));
    await dee.mutate(["community.leave", { id: club }]).catch(() => {});
    await fails(403, dee.mutate(["community.join", { id: club, version: 1 }]));
    const history = (await ben.read("moderation", { id: club })).workspace.communities[0].audit;
    check(history.some((a: Any) => a.action === "community.enforce"), "audit entry missing");
    check(sql("select has_table_privilege('service_role','kindredly.audit','update')") === "f", "audit history is editable");
  });
  await t.step("rule changes require new acceptance", async () => {
    const revision = (await ana.read("community", { id: club })).workspace.communities[0].serverRevision;
    await ana.mutate(["community.settings", { ...settings, revision, rules: "Be very kind" }]);
    await fails(409, ana.mutate(["community.settings", { ...settings, revision }]));
    await fails(404, cal.read("channel", { id: channels.Text }));
    await cal.mutate(["community.acceptRules", { id: club, version: 2 }]);
    await cal.read("channel", { id: channels.Text });
    await ben.mutate(["community.acceptRules", { id: club, version: 2 }]);
  });
  await t.step("invitations allow exactly their limit", async () => {
    const hidden = newID(), invite = newID(), code = `${newID()}`;
    await ana.mutate(["community.create", { id: hidden, name: `Hidden ${suffix}`, about: "", icon: "flower", palette: "Rose", isPublic: false, approvalRequired: false, rules: "", categories: [], channels: [] }],
      ["community.invitePut", { id: hidden, value: { id: invite, code, expiresAt: new Date(Date.now() + 86_400_000).toISOString(), limit: 1 } }]);
    await fails(404, ben.read("community", { id: hidden }));
    check((await ben.read("invite", { code })).workspace.communities[0].id === hidden, "invitation preview failed");
    const results = await Promise.allSettled([ben, cal].map((p) => p.mutate(["community.join", { id: hidden, version: 1, code }])));
    check(results.filter((r) => r.status === "fulfilled").length === 1, "invitation limit was not enforced");
    await fails(404, dee.read("invite", { code }));
    await ana.mutate(["community.inviteRevoke", { id: hidden, record: invite }], ["community.delete", { id: hidden }]);
  });
  await t.step("membership requests, expressions, transfer and insights", async () => {
    const gated = newID();
    await ana.mutate(["community.create", { id: gated, name: `Gated ${suffix}`, about: "", icon: "flower", palette: "Rose", isPublic: true, approvalRequired: true, rules: "", categories: [], channels: [{ id: newID(), name: "chat", kind: "Text", topic: "" }] }]);
    await dee.mutate(["community.join", { id: gated, version: 1 }]);
    await ben.mutate(["community.join", { id: gated, version: 1 }]);
    const request = (await ana.read("moderation", { id: gated })).workspace.communities[0].joinRequests;
    check(request.includes(dee.id), "membership request missing");
    await ana.mutate(["community.answer", { id: gated, account: dee.id, approve: true }], ["community.answer", { id: gated, account: ben.id, approve: false }]);
    check((await ana.read("members", { id: gated })).memberPage.members.length === 2, "member directory is wrong");
    const emoji = await upload(ana, png), expression = newID();
    await ana.mutate(["community.expressionPut", { id: gated, value: { id: expression, name: "wave", kind: "Emoji", media: emoji } }]);
    check((await dee.api("media/resolve", { id: emoji.id })).path, "expression unavailable to a member");
    check((await ana.read("insights", { id: gated, days: 7 })).insights.available === false, "small community insights exposed");
    check((await ana.read("insights", { id: club, days: 30 })).insights.posts >= 7, "insights are wrong");
    await fails(403, cal.read("insights", { id: club }));
    await ana.mutate(["community.transfer", { id: gated, account: dee.id }]);
    await fails(403, ana.mutate(["community.delete", { id: gated }]));
    await ana.mutate(["community.leave", { id: gated }]);
    await fails(403, dee.mutate(["community.leave", { id: gated }]));
  });
  await t.step("categories and channels can be reordered and removed", async () => {
    const second = newID(), extra = newID();
    await ana.mutate(["community.categoryPut", { id: club, position: 1, value: { id: second, name: "More" } }]);
    await ana.mutate(["community.categoryPut", { id: club, position: 1, value: { id: shelf, name: "Start" } }], ["community.categoryPut", { id: club, position: 0, value: { id: second, name: "More" } }],
      ["community.channelPut", { id: club, position: 11, value: { id: extra, name: "extra", kind: "Text", category: second, topic: "" } }]);
    await ana.mutate(["community.categoryDelete", { id: club, record: second }], ["community.categoryPut", { id: club, position: 0, value: { id: shelf, name: "Start" } }], ["community.channelDelete", { id: club, record: extra }]);
    const view = (await ana.read("community", { id: club })).workspace.communities[0];
    check(view.categories.length === 1 && !view.channels.some((c: Any) => c.id === extra), "structure is wrong");
  });
  await t.step("audio access reflects permissions without simulating audio", async () => {
    const access = await cal.api("audio/access", { channel: channels.Stage });
    check(access.connect && access.kind === "stage" && access.speak && !access.moderate, "audio contract is wrong");
    await fails(403, dee.api("audio/access", { channel: channels.Voice }));
    const broker = await fetch(`${url}/functions/v1/kindredly/audio/authorize`, { method: "POST", headers: { Authorization: "Bearer wrong-token-wrong-token", "Content-Type": "application/json" }, body: "{}" });
    check([401, 503].includes(broker.status), "audio broker endpoint is open");
    await broker.body?.cancel();
  });
});

Deno.test("realtime", config, async () => {
  const chat = newID();
  await ben.mutate(["chat.put", { id: chat, participants: [ben.id, ana.id], isGroup: false }]);
  const allowed = await event(ana, `kindredly:chat:${chat}`, "changed");
  const typing = await event(ana, `kindredly:account:${ana.id}`, "changed");
  check(await allowed.ready === "SUBSCRIBED" && await typing.ready === "SUBSCRIBED", "participant could not subscribe");
  const denied = await event(cal, `kindredly:chat:${chat}`, "changed");
  check(await denied.ready !== "SUBSCRIBED", "outsider subscribed to a private chat");
  await ben.mutate(["message.put", { id: newID(), space: space(chat), document: text("ping"), reply: null }]);
  const timeout = new Promise<never>((_, reject) => setTimeout(() => reject(new Error("no realtime event")), 10_000));
  check(Object.keys(await Promise.race([allowed.got, timeout])).every((key) => key === "id"), "broadcast carried content");
  await Promise.race([typing.got, timeout]);
  await ana.api("typing", { scope: "chat", id: chat, active: true });
  await fails(403, cal.api("typing", { scope: "chat", id: chat, active: true }));
  for (const person of [ana, cal]) await person.client.removeAllChannels();
});

Deno.test("row-level security", config, async (t) => {
  const asUser = (id: string, query: string) => sql(`begin; set local role authenticated; select set_config('request.jwt.claims','{"sub":"${id}","role":"authenticated"}',true); ${query}; rollback`).split("\n").filter((line) => !["BEGIN", "SET", "ROLLBACK"].includes(line) && !line.startsWith("{")).join("\n");
  await t.step("every table has RLS and a policy", () => {
    check(sql("select count(*) from pg_tables where schemaname='kindredly' and not rowsecurity") === "0", "a table has no RLS");
    check(sql("select coalesce(string_agg(tablename,','),'') from pg_tables t where schemaname='kindredly' and not exists(select from pg_policies p where p.schemaname='kindredly' and p.tablename=t.tablename)") === "", "a table has no policy");
    check(sql("select count(*) from information_schema.role_table_grants where table_schema='kindredly' and grantee in ('anon','authenticated','PUBLIC') and privilege_type<>'SELECT'") === "0", "a client role can write");
    check(sql("select count(*) from information_schema.role_table_grants where table_schema='kindredly' and grantee='anon'") === "0", "anon has a grant");
  });
  await t.step("no SQL function hides a column behind a parameter name", () => {
    // `member_json` uses `actor` only outside the subquery that reads `enforcement`.
    const shadowed = sql(`with f as (select n.nspname||'.'||p.proname fn,p.prosrc,unnest(p.proargnames) arg from pg_proc p
      join pg_namespace n on n.oid=p.pronamespace join pg_language l on l.oid=p.prolang where l.lanname='sql' and (n.nspname='kindredly' or p.proname like 'kindredly%'))
      select coalesce(string_agg(distinct f.fn||'('||f.arg||')',','),'') from f join pg_class c on c.relnamespace='kindredly'::regnamespace and c.relkind='r'
      and f.prosrc ~ ('kindredly\\.'||c.relname||'\\M') join pg_attribute a on a.attrelid=c.oid and a.attname=f.arg and a.attnum>0
      where f.fn not in ('kindredly.member_json','kindredly.restricted')`);
    check(shadowed === "", `shadowed parameters: ${shadowed}`);
  });
  await t.step("direct queries return only permitted rows", () => {
    check(asUser(dee.id, "select count(*) from kindredly.posts where audience='Friends'") === "0", "RLS leaked a friends post");
    check(Number(asUser(ben.id, "select count(*) from kindredly.posts where audience='Friends'")) > 0, "RLS hid a permitted post");
    check(asUser(cal.id, `select count(*) from kindredly.messages m join kindredly.conversations c on c.id=m.conversation`) === "0", "RLS leaked messages");
    check(asUser(dee.id, "select count(*) from kindredly.drafts where account<>'" + dee.id + "'") === "0", "RLS leaked drafts");
    check(asUser(dee.id, `select count(*) from kindredly.channels where community='${club}'`) === "0", "banned member sees channels");
    check(asUser(cal.id, "select count(*) from kindredly.enforcement") === "0", "moderation records leaked");
    let denied = false;
    try { asUser(ana.id, "insert into kindredly.blocks(account,target) values(kindredly.me(),kindredly.me())"); } catch { denied = true; }
    check(denied, "a client role wrote directly");
  });
  await t.step("privileged functions are not callable by clients", async () => {
    for (const fn of ["kindredly_read", "kindredly_mutate", "kindredly_media"]) {
      const { error } = await ana.client.rpc(fn, fn === "kindredly_mutate" ? { p_user: ben.id, p_id: newID(), p_operations: [] } : { p_user: ben.id, p_request: {} });
      check(error, `${fn} is exposed`);
    }
    check((await ana.client.schema("kindredly" as Any).from("posts").select()).error, "the private schema is exposed");
  });
});

Deno.test("background work and account lifecycle", config, async (t) => {
  const token = "local-worker-token-" + crypto.randomUUID();
  sql(`delete from vault.secrets where name like 'kindredly_worker%'`);
  sql(`select vault.create_secret('${token}','kindredly_worker_token')`);
  const work = async () => {
    const response = await fetch(`${url}/functions/v1/kindredly-worker`, { method: "POST", headers: { "X-Kindredly-Worker": token } });
    check(response.status === 202, `worker returned ${response.status}`);
    await response.body?.cancel();
  };
  await t.step("polls close, reminders fire and metrics aggregate", async () => {
    sql("update kindredly.rsvps set reminder_at=now()-interval '1 second'; select kindredly.maintenance(); select kindredly.close_out(); select kindredly.aggregate_metrics((now() at time zone 'utc')::date)");
    check((await cal.read("bootstrap")).workspace.activities.some((a: Any) => a.action === "An event is starting soon"), "reminder missing");
    check((await ben.read("bootstrap")).workspace.activities.some((a: Any) => a.action === "Your poll closed"), "poll closing notice missing");
    check(Number(sql(`select posts from kindredly.community_metrics where community='${club}'`)) > 0, "metrics missing");
  });
  await t.step("sessions can be listed and revoked", async () => {
    const second = await fetch(`${url}/auth/v1/token?grant_type=password`, { method: "POST", headers: { apikey: "sb_publishable_ACJWlzQHlZjBrEguHvfOxg_3BJgxAaH", "Content-Type": "application/json" }, body: JSON.stringify({ email: cal.email, password: cal.password }) }).then((r) => r.json());
    const { sessions } = await cal.api("account/sessions", { action: "list" });
    check(sessions.length === 2 && sessions[0].current, "sessions missing");
    await cal.api("account/sessions", { action: "revoke", id: sessions[1].id });
    const stale = await fetch(`${url}/functions/v1/kindredly/read`, { method: "POST", headers: { Authorization: `Bearer ${second.access_token}`, "Content-Type": "application/json" }, body: JSON.stringify({ section: "bootstrap" }) });
    check(stale.status === 401, "a revoked session still works");
    await stale.body?.cancel();
  });
  await t.step("export contains only the owner's data", async () => {
    await ana.api("account/export", { action: "export" });
    await work();
    await until(async () => (await ana.api("account/export", { action: "status" })).status === "done", "export");
    const { path } = await ana.api("account/export", { action: "status" });
    const file = await (await fetch(url + path)).json();
    check(file.data.profile.id === ana.id && file.data.posts.length > 0 && file.data.posts.every((p: Any) => p.author === ana.id), "export is wrong");
    check(file.data.messages.every((m: Any) => m.author === ana.id), "export leaked another person's messages");
  });
  await t.step("deletion removes the login, private data and files", async () => {
    const avatar = await upload(ana, png);
    await ana.profile({ avatarMedia: avatar });
    await fails(422, ana.api("account/delete", {}));
    const result = await ana.api("account/delete", { confirm: "DELETE" });
    check(result.status === "queued" && result.apple === "not_provided", "deletion not queued");
    await fails(403, ana.read("bootstrap"));
    await until(async () => { await work(); return sql(`select status from kindredly.accounts where id='${ana.id}'`) === "deleted"
      && sql(`select count(*) from kindredly.media where owner='${ana.id}'`) === "0"; }, "account deletion", 40);
    check((await admin.auth.admin.getUserById(ana.id)).error, "login still exists");
    check((await admin.storage.from("kindredly-media").list(ana.id)).data?.length === 0, "files still exist");
    check((await admin.storage.from("kindredly-exports").list(ana.id)).data?.length === 0, "export still exists");
    check(sql(`select count(*) from kindredly.documents where owner='${ana.id}' and blocks<>'[]'`) === "0", "content still exists");
    const remaining = (await ben.read("community", { id: club })).workspace.communities[0];
    check(remaining.owner === ben.id, "community ownership did not pass to the next member");
    check((await Person.create(name("ana2"))).id !== ana.id, "identity reused");
  });
  await t.step("platform operators can suspend an account", async () => {
    sql(`select kindredly.platform_set_status('${dee.id}','suspended','test')`);
    await fails(401, dee.read("bootstrap"));
    sql(`delete from vault.secrets where name like 'kindredly_worker%'`);
  });
});
