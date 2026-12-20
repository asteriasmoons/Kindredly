# Problems found and fixed

## Why the app wasn’t a social network yet

**Before:** Codex had applied a database schema and five migrations to the live project, plus three shared TypeScript files. There were no Edge Functions, so nothing could call the database. The app stored everything in a private CloudKit zone, and no two people could ever see each other’s content.

**Change:** The remaining database work, both Edge Functions, a connected layer in the app, and every screen that needed live data. CloudKit became a read-only import.

**Why this way:** Codex’s design was sound (private schema, server-side rules, repeatable operations), so I completed it. The app’s existing `Workspace` model stayed, which kept your screens, navigation, and preview intact.

**Expected behavior:** After deployment, people can register, find each other, post, message, and run communities across accounts and devices.

## Bugs in the first five migrations

The four later migrations fix these, and they are live as of 19 December 2026. No accounts existed before then, so nobody was affected.

| Problem | Cause | Fix | Expected behavior |
|---|---|---|---|
| **Bans and timeouts did nothing** | `restricted()` had a parameter called `actor`, and the table has a column with the same name. In an SQL function the column wins, so it compared the member with the moderator | Parameters are written with the function’s name | A banned member loses access at once, and a timed-out member cannot post until it ends |
| Blocking someone always failed | A block label that PostgreSQL cannot resolve | Corrected the name | Blocking hides both people from each other and removes their connection |
| Moderators could not close reports | An ambiguous `status` name | Named the table’s column explicitly | Cases can be resolved or dismissed |
| Reading any screen failed | An ambiguous `actor` name | Rewrote the read function, with faster feeds and proper paging | Screens load |
| People who hide their email with Apple could not register | Registration required a confirmed email address | Accepts a verified Apple identity | Apple sign-in works with or without an email |

A test now checks every SQL function for a parameter that shares a name with a column, so the first bug cannot return unnoticed.

## Bugs in my own work, found by testing

| Problem | Cause | Fix |
|---|---|---|
| Any edit could be refused once other communities existed | A visitor’s copy of a community lists the owner’s roles but not the role definitions. The app read that as a role change and sent it along with the real edit | Only roles present in the copy are compared. Tests now confirm after each step that unchanged data produces nothing to send |
| An open chat could stop updating | During a reconnection, a late “closed” message for the old connection could close the new one, and the Supabase library does not rejoin after that | The app rejoins for as long as the screen is open |
| A screen could show slightly old content | A refresh was skipped if another was already running | A second refresh now follows the first |
| A short server interruption showed an error | Reads were tried once | Reads are tried a second time before showing an error |
| A post opened right after writing it could disappear | The server did not know about it yet and answered “not found” | Items still waiting to be sent are kept |

## Xcode build errors

| | |
|---|---|
| **Errors** | `AudioChannelView.swift:55`: “Extra trailing closure passed in call” and “Cannot infer type of closure parameter 'result'” |
| **Cause** | WebKit has two versions of `callAsyncJavaScript`. The one with a completion closure labels its last argument `in:`, and the `async` one labels it `contentWorld:`. The original audio code used the `async` label with a closure, so Swift chose the version that takes no closure. The second error follows from the first |
| **Why it was missed** | The Linux check used a stand-in for WebKit that had the same wrong label |
| **Fix** | `contentWorld: .page` became `in: .page`. This keeps the closure, so audio commands stay simple calls and behave as intended. The stand-in now matches WebKit’s source, reproduces both errors on the old line, and passes on the new one |
| **Expected behavior** | The file compiles. Voice and stage channels look the same and still say live audio isn’t configured |

## What was checked

| Check | Result |
|---|---|
| All nine migrations on an empty database | Applied |
| Strict TypeScript check of both functions | Passed |
| Backend tests with several accounts against a full local Supabase | 45 of 45 steps passed |
| The app’s own data layer against the same server: sign-up, posts with all 15 block types, files, offline use, messages, communities, bans, live updates, a second device, export, deletion | 81 checks. 11 runs in a row passed, then 3 more after the last code change |
| Every Swift file type-checked on Linux | Passed, using stand-ins for SwiftUI and other Apple frameworks |

## What was not checked

- **I have not seen a finished Xcode build or the app running.** Xcode has opened the project and fetched Supabase 2.55.9. The stand-ins catch wrong names and types, but not layout, Apple’s exact requirements, or behavior on a device.
- Sign in with Apple, Apple access revocation, push delivery, and reading a real iCloud workspace.
- Using the live project with real accounts. The database, functions, and scheduler are in place there, but no one has signed up yet.
- Live audio. No provider is configured.

In one run, the second device failed to sign in while a leftover copy of the tests was running at the same time. I could not reproduce it. Reads are now tried twice, which covers a brief server interruption, but I can’t confirm that was the cause.
