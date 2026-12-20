# Kindredly backend reference

## Architecture

```
iOS app ── Supabase Auth ─────────────── sign-in, sessions, email
   │
   ├────── Edge Function `kindredly` ── validates input ── public.kindredly_* functions ── private `kindredly` schema
   ├────── Storage (signed uploads and downloads)
   └────── Realtime (private "something changed" signals)

pg_cron ── pg_net ── Edge Function `kindredly-worker` ── exports, deletions, file cleanup, push
```

- **The database decides everything.** Permissions, uniqueness, limits, and moderation run inside PostgreSQL transactions, so two requests at once cannot slip past a rule.
- **The Edge Function is the only way in for changes.** It checks the caller, the shape of the request, and rich documents, then calls one database function with the verified user ID. User IDs sent by the app are never trusted.
- **The app has one model.** Screens read the same `Workspace` in preview and connected mode. The connected layer turns local edits into server operations and merges server data back.

## Database organization

All 67 tables are in the private `kindredly` schema, which the Data API does not expose.

| Area | Tables |
|---|---|
| Accounts | `accounts`, `handles`, `profiles`, `profile_sections`, `profile_media`, `private_settings`, `preferences`, `notification_preferences`, `presence`, `devices` |
| Relationships | `contacts` (friends and follows), `blocks`, `mutes` |
| Publishing | `posts`, `documents`, `document_media`, `post_revisions`, `topics`, `post_topics`, `mentions`, `comments`, `reactions`, `polls`, `poll_options`, `ballots`, `ballot_choices`, `events`, `rsvps`, `bookmarks`, `collections`, `collection_posts`, `drafts` |
| Messaging | `conversations`, `participants`, `group_invites`, `messages`, `message_revisions` |
| Communities | `communities`, `community_appearance`, `community_preferences`, `community_metrics`, `categories`, `channels`, `channel_overrides`, `channel_preferences`, `members`, `roles`, `role_permissions`, `role_assignments`, `rules`, `rule_acceptances`, `invites`, `redemptions`, `join_requests`, `expressions` |
| Safety | `reports`, `enforcement`, `audit`, `account_actions` |
| Platform | `media`, `notifications`, `delivery`, `jobs`, `mutations`, `rate_windows`, `platform_config`, `integration_contracts` |

`accounts.id` is the stable identity that every other table refers to. `accounts.auth_id` links it to Supabase Auth. Posts and messages point to a `documents` row, so edits keep earlier versions. A post or message belongs either to a person’s own space or to one channel, and a channel belongs to one community.

## Authentication

- Sign in with Apple uses the native sheet, a hashed single-use nonce, and Supabase’s ID-token sign-in. Email uses a password with confirmation, resend, and reset links that return through `kindredly://auth-callback`.
- The first request from a verified login creates the Kindredly account. Apple accounts without a shared email are accepted because Apple has verified them.
- Tokens are stored in the Keychain, one slot per account, so several accounts can stay signed in.
- Every request also checks that its session still exists. Signing out a device in Settings stops it right away instead of when its token expires.

## Authorization

Access functions answer one question each, and every read, write, file, search result, notification, and live signal uses the same ones:

| Function | Decides |
|---|---|
| `active`, `blocked`, `restricted` | Account status, blocks in either direction, bans and timeouts |
| `profile_shell`, `profile_full` | Whether a name is visible, and whether the full profile is |
| `post_access`, `comment_access`, `message_access` | Audience, channel, approval, and deletion rules |
| `permits`, `channel_access` | Community and channel permissions |
| `chat_access`, `media_access`, `visible_notice` | Conversations, files, notifications |

**Channel permission order:** the owner can do everything. Anyone else must be a member, not banned, and have accepted the current rules. A timeout removes publishing, voting, connecting, and speaking. Then channel overrides apply, where a denial beats an allowance, and finally the role’s own permissions and the member defaults.

**Row-level security** is on for all 67 tables. Signed-in clients have read policies that use the functions above, and no client role can insert, update, or delete. Four internal tables deny clients outright. This protects the data even if the schema is exposed by mistake later.

## Edge Function `kindredly`

Every route is `POST` with `Authorization: Bearer <user token>` and a JSON body.

| Route | Body | Result |
|---|---|---|
| `read` | `section`, plus `id`, `query`, `topic`, `sort`, `since`, `before`, `cursorID`, `offset`, `limit`, `role`, `days`, `code` as needed | `workspace`, `cursor`, `results`, `topics`, and section extras |
| `mutate` | `id` (a UUID for this change), `operations` (1 to 100) | `{id, committed: true}` |
| `handle` | `handle` | `{available}` |
| `typing` | `scope` (`chat` or `channel`), `id`, `active` | Sends a short-lived signal |
| `media/reserve` | `id`, `filename`, `contentType`, `mime`, `bytes` | Upload path |
| `media/finish` | `id` | Checks the uploaded file and marks it ready |
| `media/resolve` | `id` | Signed download path, valid for 2 minutes |
| `account/sessions` | `action` (`list`, `revoke`, `revokeOthers`), `id` | Current sessions |
| `account/export` | `action` (`status`, `export`) | Job state, then a signed path valid for 5 minutes |
| `account/delete` | `confirm: "DELETE"`, optional `appleCode` | Deletion job |
| `audio/access` | `channel` | Current voice permissions |
| `audio/authorize` | `subject`, `community`, `channel`, authenticated with the broker’s own secret | Same, for the optional broker |

**Read sections:** `bootstrap`, `home`, `friends`, `explore`, `topic`, `profile`, `post`, `bookmarks`, `search`, `people`, `communities`, `community`, `channel`, `members`, `moderation`, `insights`, `invite`, `chat`, `messageSearch`. Lists use a time-and-ID cursor, so new items never cause gaps or repeats. The ranked feed uses an offset over the last 30 days.

**Operations**

| Area | Names |
|---|---|
| Account | `profile.save`, `profile.sections`, `preferences.save`, `privacy.relationships`, `presence.touch`, `device.put`, `device.delete`, `notice.read` |
| People | `edge.put`, `edge.delete`, `block.set`, `mute.set` |
| Publishing | `post.put`, `post.state`, `post.delete`, `comment.put`, `comment.delete`, `reaction.put`, `reaction.delete`, `poll.vote`, `bookmark.set`, `collection.put`, `collection.delete`, `draft.put`, `draft.delete`, `event.respond`, `event.remind`, `report.put`, `report.resolve` |
| Messaging | `chat.put`, `chat.decline`, `group.respond`, `message.put`, `message.state`, `message.delete` |
| Communities | `channel.preference`, and `community.` followed by `create`, `delete`, `settings`, `transfer`, `join`, `leave`, `answer`, `mute`, `acceptRules`, `enforce`, `assign`, `rolePut`, `roleDelete`, `categoryPut`, `categoryDelete`, `channelPut`, `channelDelete`, `invitePut`, `inviteRevoke`, `expressionPut`, `expressionDelete` |

A batch succeeds or fails as a whole. Repeating the same ID and content returns the first result without applying it twice. Reusing an ID with different content is refused.

**Errors** look like `{"error": {"code": "conflict", "message": "…"}}`.

| Status | Meaning |
|---|---|
| 401 | Sign in again |
| 403, 404 | Not allowed, or not visible to this person |
| 409 | Username taken, or the item changed on another device |
| 415, 422 | Unsupported file, or invalid content |
| 429 | Too many requests |
| 503 | Temporary problem or a service that isn’t configured |

## Edge Function `kindredly-worker`

Only the scheduler can call it, with the secret stored in Vault. It claims jobs with a lease, so two workers never take the same one. A failed job is retried with growing delays, up to 8 attempts.

| Job | Result |
|---|---|
| `export` | JSON file of the person’s own data in the private exports bucket, removed after 7 days |
| `delete` | Removes private data, content, files, and the login. Communities and groups pass to the longest-standing member, or close if nobody is left |
| `media_cleanup` | Removes files that nothing has used for 7 days, and abandoned uploads |
| `export_cleanup` | Removes expired exports |

Push notifications go out from the same worker once they are enabled.

## Scheduled work

| Name | When | Does |
|---|---|---|
| `kindredly-maintenance` | Every minute | Event reminders, unused files, old rate-limit counters |
| `kindredly-job-dispatch` | Every minute | Calls the worker if jobs are waiting |
| `kindredly-close-out` | Every minute | Closes finished polls, refreshes ended timeouts, removes old change records (30 days) and notifications (180 days) |
| `kindredly-metrics` | Hourly at :07 | Daily community totals |

## Realtime

The app joins private channels named `kindredly:<account|chat|channel|community|post>:<id>`. The database checks access before anyone can join. The message says only that something changed, and the app then reads through the normal permission checks, so a signal can never leak content. Typing signals carry only an account ID and disappear after 6 seconds.

Presence uses a last-active time updated each minute while the app is open, instead of Realtime Presence. Realtime Presence would show everyone in a channel to everyone else, which would break Invisible and the presence setting.

The app rejoins a dropped channel for as long as a screen needs it, and refreshes after each reconnection because missed signals are not replayed.

## Storage

Both buckets are private: `kindredly-media` and `kindredly-exports`. A file can be up to 50 MB, and an account can hold 1 GB (`account_media_bytes` in `platform_config`). Accepted types are JPEG, PNG, HEIC, GIF, WebP, MP4, MOV, PDF, and plain text.

An upload must be reserved first, goes to a server-chosen path, and is unusable until the server has compared its first bytes with its declared type. Downloads need a fresh signed link, which is given only to people who can see the post, message, or profile that uses the file.

## Offline behavior

1. Each edit appears at once and is saved on the device together with the operation that will send it.
2. Operations go out in order. Losing the connection keeps them, including after the app is closed.
3. A resent operation has the same ID, so it is never applied twice.
4. If the server refuses one, the app undoes it and keeps the text in **Settings → Unsent changes** to retry, copy, or discard.
5. Refreshing never overwrites an edit that is still waiting.

Drafts sync between devices, and the most recent version wins. Posts and communities use revision numbers, so editing an outdated copy is refused instead of overwriting newer work.

## CloudKit

CloudKit is no longer part of the app’s normal operation. `LegacyCloudReader.swift` only reads, and only when someone opens **Settings → Copy from an earlier workspace**. It copies their own posts, 40 at a time, with the **Only me** audience. Nothing in iCloud is changed or deleted, and nothing is shared automatically. The iCloud entitlement stays for this reason.

## Limits to know about

- There is no operator dashboard. Reports outside communities are handled with SQL.
- Files are checked by type, not scanned for harmful content. Scanning needs an outside service.
- Link cards keep the address and the author’s label. The server does not fetch previews.
- The app shows the latest 80 notifications.
- Account deletion is permanent and has no grace period.
- Text search matches whole words in any language, without word-stem matching.
