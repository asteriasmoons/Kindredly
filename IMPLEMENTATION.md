# Kindredly implementation handoff

Kindredly is a connected social network built on Supabase, with the original local preview kept alongside it. The source is complete for every in-scope feature below. The database, both Edge Functions, and the scheduler are live as of 19 December 2026. A finished Xcode build is not confirmed yet.

**Start with [Setup and Deployment](supabase/docs/Setup%20and%20Deployment.md).**

| Document | Covers |
|---|---|
| [Setup and Deployment](supabase/docs/Setup%20and%20Deployment.md) | Deploying, dashboard settings, Apple, push, local testing |
| [Backend Reference](supabase/docs/Backend%20Reference.md) | Architecture, database, permissions, API, realtime, storage, offline, jobs, CloudKit, limits |
| [Problems Found and Fixed](supabase/docs/Problems%20Found%20and%20Fixed.md) | Each problem, its cause, the fix, and what was and wasn’t checked |

## How the app opens

- **Continue with Apple** or **Continue with email** opens a Kindredly account. Data comes from the server, with a saved copy for offline use. If the server can’t be reached, the app says so and never shows sample data in its place.
- **Open local preview** opens the sample workspace on the device. It needs no connection and never sends anything.

## Feature inventory

**Implemented** means the source is written. Server behavior was tested against a local Supabase, and screens were type-checked only. The server side of every connected feature is **deployed**, so it isn’t repeated in each row. The last column lists anything else a feature needs.

| # | Feature | Implemented | Also needs |
|---|---|---|---|
| 01 | Registration and authentication | Sign in with Apple, email sign-up, confirmation, reset, sessions, several accounts | Auth settings, SMTP for public email |
| 02 | Onboarding | Profile setup with a live username check | — |
| 03 | Personal profiles | Profile, avatar, banner, links, interests, up to six sections, totals | — |
| 04 | Friends | Requests, acceptance, removal, crossed requests | — |
| 05 | Followers and following | Public follows and approval for private profiles | — |
| 06 | Presence and activity | Online, away, do not disturb, invisible, and who may see it | — |
| 07 | Home feed | Home and Friends feeds, newest or most reactions, paging | — |
| 08 | Explore | Posts, people, communities, trending topics | — |
| 09 | Profile posts | Posts, media, and reposts by audience | — |
| 10 | Rich post editor | Block editor with undo, preview, and synced drafts | — |
| 11 | Text and formatting blocks | All text blocks, checked again on the server | — |
| 12 | Expressive content blocks | Callouts, toggles, icons, emoji, quotes, code | — |
| 13 | Media and attachments | Private uploads with progress and type checks | — |
| 14 | Mentions and hashtags | Server-side mentions, notifications, topic pages | — |
| 15 | Polls | One vote per account, closing times, hidden results | — |
| 16 | Reactions | Posts, replies, and messages, with community emoji | — |
| 17 | Comments and threaded replies | Threads, edits, deletion, locking | — |
| 18 | Reposts and quote posts | Keep the original’s audience | — |
| 19 | Bookmarks and collections | Private and synced | — |
| 20 | Search | Posts, people, communities, topics, channels | — |
| 21 | Direct messages | Send, reply, edit, delete, read state, typing | — |
| 22 | Group messages | Invitations, ownership, leaving | — |
| 23 | Inbox and message requests | Requests, archive, mute, unread counts | — |
| 24 | Community creation and identity | Create and edit, unique names per owner | — |
| 25 | Community discovery and joining | Public, approval, and invitation only | — |
| 26 | Categories and channel navigation | Order, unread markers | — |
| 27 | Text channels | Live messages, pins, slow mode | — |
| 28 | Forum channels | Topics, search, locking | — |
| 29 | Feed channels | Posts with paging | — |
| 30 | Gallery channels | Image and video posts, albums | — |
| 31 | Announcement channels | Restricted publishing, subscriber notifications | — |
| 32 | Resource channels | Searchable entries with earlier versions | — |
| 33 | Poll channels | Poll-only publishing | — |
| 34 | Event channels and calendar | Responses, reminders, time zones, cancellation | — |
| 35 | Showcase channels | Titled showcase posts | — |
| 36 | Voice channels | Permission checks and broker endpoint | **LiveKit project and broker. No audio works today** |
| 37 | Stage channels | Permission checks and broker endpoint | **LiveKit project and broker. No audio works today** |
| 38 | Roles and permissions | Roles, overrides, protection against self-promotion | — |
| 39 | Member directory | Search, role filter, paging | — |
| 40 | Rules and verification | Versioned rules that need new acceptance | — |
| 41 | Invitations | Expiry, exact use limits, revocation | — |
| 42 | Custom emojis and stickers | Uploads and permissions | — |
| 43 | Community appearance | Icon, banner, palette | — |
| 44 | Community insights | Daily totals, hidden below three members | — |
| 45 | Moderation dashboard | Reports, pending content, join requests | — |
| 46 | Reporting | Private reports, operator tools for personal content | — |
| 47 | Warnings timeouts and bans | Enforced on every read, write, file, and signal | — |
| 48 | Filters slow mode and approvals | Keywords, slow mode, approval queue | — |
| 49 | Audit logs | Permanent record of moderator actions | — |
| 50 | Privacy and audiences | Enforced by the database everywhere | — |
| 51 | Blocking and muting | Blocking works both ways, muting stays private | — |
| 52 | Notifications | Live in-app activity and preferences | APNs key, then turn push on |
| 53 | Appearance and accessibility | Synced preferences, existing native support | — |
| 54 | Account settings and data | Sessions, export, deletion, password | Apple key to revoke Apple access on deletion |
| 55 | Realtime and offline synchronization | Live updates and an offline queue | — |
| 56 | Media storage and delivery | Private buckets, signed links, cleanup | Malware scanning needs an outside service |
| 57 | Bots and integrations (future) | Data contracts only, as the spec asks | Future scope |

## Files and purpose

| File | Purpose |
|---|---|
| `Kindredly/KindredlyApp.swift` | App entry point, Keychain-backed accounts, and push token registration |
| `Kindredly/ContentView.swift` | Welcome screen, adaptive navigation, and sign-in, invite, topic, and profile links |
| `Kindredly/Info.plist` | Supabase URL and publishable key, microphone text, link scheme, and optional audio origin |
| `Kindredly/Core/Models.swift` | Typed workspace, account, publishing, and relationship data |
| `Kindredly/Core/KindredStore.swift` | Preview and connected modes, sign-in, accounts, edits, export, and deletion |
| `Kindredly/Core/PreviewWorkspace.swift` | Isolated local data for interacting with the social and community flows |
| `Kindredly/Design/KindredDesign.swift` | Semantic colors, custom asset icons, avatars, covers, cards, and shared controls |
| `Kindredly/Account/ProfileViews.swift` | Onboarding, profile editor, profile sections, and connection requests |
| `Kindredly/Account/AccountViews.swift` | Settings, account, privacy, bookmarks, activity, export, and deletion |
| `Kindredly/Account/SignInViews.swift` | Email sign-in, confirmation, password, and signed-in devices |
| `Kindredly/Account/AppleAuthorization.swift` | Sign in with Apple button, nonce, and confirmation before deletion |
| `Kindredly/Connected/KindredAPI.swift` | Requests to the Edge Function and file transfers |
| `Kindredly/Connected/ConnectedSession.swift` | Loading, offline queue, live updates, and typing |
| `Kindredly/Connected/WorkspaceChanges.swift` | Turns a local edit into server operations |
| `Kindredly/Connected/WorkspaceMerge.swift` | Merges server data without losing unsent edits |
| `Kindredly/Connected/Wire.swift` | Shared data formats and the saved queue |
| `Kindredly/Connected/AccountVault.swift` | Accounts signed in on this device |
| `Kindredly/Connected/ConnectedViews.swift` | Loading, error, paging, unsent changes, and earlier-workspace screens |
| `Kindredly/Connected/MediaRules.swift`, `DeviceKind.swift` | Accepted file types and the device name |
| `Kindredly/Connected/LegacyImport.swift`, `LegacyCloudReader.swift` | Read-only copy from an earlier private workspace |
| `Kindredly/Publishing/BlockDocument.swift` | Versioned block schema, stable identities, payloads, and document validation |
| `Kindredly/Publishing/Composer.swift` | Drafts, rich block editing, formatting, attachments, and publishing sheets |
| `Kindredly/Publishing/BlockRenderer.swift` | Shared rich renderer, inline links, media views, and polls |
| `Kindredly/Social/SocialStore.swift` | Audience, relationship, publishing, reply, reaction, bookmark, and reporting rules |
| `Kindredly/Social/DiscoveryViews.swift` | Home, Explore, search, people results, and topic feeds |
| `Kindredly/Social/PostViews.swift` | Reusable post card, discussion, reports, revision history, and event actions |
| `Kindredly/Messaging/ChatModels.swift` | Conversation, chat scope, and message/draft types |
| `Kindredly/Messaging/ChatStore.swift` | Participant access, requests, persistent drafts, sending, and message mutations |
| `Kindredly/Messaging/MessagingViews.swift` | Inbox, composer, bubbles, requests, attachments, and group settings |
| `Kindredly/Communities/CommunityModels.swift` | Channel kinds, role decisions, community data, and future integration contracts |
| `Kindredly/Communities/CommunityStore.swift` | Scoped membership, channel access, moderation and invite state transitions |
| `Kindredly/Communities/CommunityViews.swift` | Creation and discovery, community navigation, and channel-specific content |
| `Kindredly/Communities/CommunityAdminViews.swift` | Identity, roles, overrides, channels, invitations, expressions, and member management |
| `Kindredly/Communities/ModerationViews.swift` | Report cases, queued content, join approvals, audit history, and insights |
| `Kindredly/Platform/WorkspaceFiles.swift` | Protected files on the device, the offline queue, and media checks |
| `Kindredly/Platform/AudioChannelView.swift` | Native audio controls, Apple token exchange, and origin-limited WebKit media adapter |
| `CloudKit/001-private-workspace.ckdb` | Schema of the earlier private workspace, kept for reference |
| `supabase/migrations/` | Database schema, rules, reads, policies, and jobs |
| `supabase/functions/kindredly/` | The app’s API |
| `supabase/functions/kindredly-worker/` | Exports, deletions, cleanup, and push |
| `supabase/functions/_shared/` | Validation, authentication, media checks, Apple, and push |
| `supabase/functions/.env.example` | Names of the optional secrets |
| `supabase/tests/` | Backend tests with several accounts |
| `supabase/config.toml` | Local settings and function options |
| `Services/Audio/package.json` | Broker runtime and provider SDK dependency declarations |
| `Services/Audio/server.mjs` | Apple token verification, short-lived room admission, provider grants, and stage moderation |
| `Services/Audio/room.html` | Same-origin room entry document |
| `Services/Audio/room.js` | LiveKit WebRTC connection, audio playback, and bridge to native controls |
| `Services/Audio/README.md` | Deployment and external authorization contract |
| `IMPLEMENTATION.md` | Feature inventory, setup, and outstanding integrations |

`Kindredly/Platform/PrivateCloud.swift` was removed because it synced the app through CloudKit. `LegacyCloudReader.swift` replaces it and only reads.

The Xcode project changed in one way: it now fetches and links `supabase-swift`. Signing, assets, entitlements, feature specifications, and the test targets are unchanged.
