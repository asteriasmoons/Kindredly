# Kindredly setup and deployment

## Where things stand

| Part | State on 19 December 2026 |
|---|---|
| First five migrations (Codex) | Live on project `bjidtqoqoujvxqmqlrsj` |
| Four completion migrations | Live |
| Edge Functions `kindredly` and `kindredly-worker` | Live |
| Scheduler secrets | Set, and all four scheduled jobs are running |
| Sign-in | Apple and email are on, and email addresses must be confirmed. Redirect URLs, password rules, and SMTP can’t be read from outside the dashboard, so check those in step 4 |
| iOS app | Connected in source. Xcode has fetched Supabase 2.55.9. A finished build is not confirmed yet |

Steps 1 to 3 are done for this project. They stay here for reference and for setting up another project. The local preview works without any of them.

Do the steps in order. The functions depend on the new database functions, and the scheduler depends on the worker.

## 1. Apply the database migrations

The project is already linked on your Mac. From the `Kindredly` folder:

```sh
supabase --version
supabase db push --remote --dry-run
supabase db push --remote
```

`--remote` is needed in CLI version 3, where commands target the local database by default. CLI version 2 targets the linked project already, so leave the flag out there.

The dry run must list exactly these four files:

- `20261219220101_kindredly_completion.sql`
- `20261219220102_kindredly_connected_reads.sql`
- `20261219220103_kindredly_rls_policies.sql`
- `20261219220104_kindredly_realtime_jobs.sql`

They add tables, columns, indexes, policies, and functions. They do not delete or rewrite stored rows.

## 2. Deploy the Edge Functions

```sh
supabase functions deploy --use-api
```

This reads `supabase/config.toml`, which turns off the platform’s own token check for both functions. They authenticate every caller themselves: `kindredly` verifies the user’s token and that the session still exists, and `kindredly-worker` checks the scheduler’s secret.

Confirm that strangers are refused. Both commands should print `401`:

```sh
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://bjidtqoqoujvxqmqlrsj.supabase.co/functions/v1/kindredly/read
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://bjidtqoqoujvxqmqlrsj.supabase.co/functions/v1/kindredly-worker
```

## 3. Connect the scheduler to the worker

Run this once in the Supabase SQL editor. The token is generated inside the database and never displayed.

```sql
select vault.create_secret('https://bjidtqoqoujvxqmqlrsj.supabase.co/functions/v1/kindredly-worker','kindredly_worker_url');
select vault.create_secret(encode(extensions.gen_random_bytes(32),'hex'),'kindredly_worker_token');
```

Until this is done, exports, account deletions, and file cleanup wait in the queue. Nothing is lost.

## 4. Authentication settings

In the Supabase dashboard, under **Authentication**:

| Setting | Value |
|---|---|
| URL Configuration → Site URL | `kindredly://auth-callback` |
| URL Configuration → Redirect URLs | `kindredly://auth-callback` and `kindredly://auth-callback**` |
| Providers → Email | Enabled, with **Confirm email** on |
| Providers → Email → passwords | Minimum 10 characters, letters and digits, secure password change on |
| Providers → Apple | Enabled, **Client IDs** `im.lystaria.Kindredly`, allow users without an email |
| Anonymous sign-ins | Off |

Native Sign in with Apple needs only the app ID here. The Services ID and secret key on that page are for web sign-in.

**Email delivery.** Supabase’s built-in sender delivers only to members of your Supabase team and is tightly limited. Other people will not receive confirmation or reset emails until you add your own SMTP provider under **Authentication → Emails → SMTP Settings**. Supabase’s page: https://supabase.com/docs/guides/auth/auth-smtp

**Codes in emails.** Links work as they are. If you also want people to be able to type a code, add `{{ .Token }}` to the confirmation and reauthentication templates.

## 5. Build the app in Xcode

1. Open `Kindredly.xcodeproj`. Xcode fetches `supabase-swift` (2.55.9 or a later 2.x release).
2. If Xcode reports a package problem, remove the `supabase-swift` entry and add `https://github.com/supabase/supabase-swift.git` with **Up to Next Major 2.55.9**, then link the `Supabase` product to the Kindredly target.
3. Build and run. `Info.plist` already holds the project URL and publishable key, which are safe to ship.

**First check with two accounts:** create both, send a friend request from one and accept it on the other, post with the Friends audience, send a message while both are open, then block and unblock.

## 6. Optional services

Set these in **Edge Functions → Secrets**. `supabase/functions/.env.example` lists every name.

| Feature | What it needs | Without it |
|---|---|---|
| Revoking Apple access on account deletion | `APPLE_TEAM_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY` from a Sign in with Apple key | The account is still deleted, but Apple keeps listing the app until the person removes it. Apple expects apps to revoke it, so set this before App Store review |
| Push notifications | `APNS_TEAM_ID`, `APNS_KEY_ID`, `APNS_PRIVATE_KEY`, and `APNS_HOST` (`https://api.sandbox.push.apple.com` for development builds). Then run `update kindredly.platform_config set value='true' where key='push_enabled';` | Activity appears inside the app only |
| Voice and stage channels | A LiveKit project and the broker in `Services/Audio` | The channels say that live audio isn’t configured |

## Running it locally

```sh
supabase start
supabase functions serve      # leave running, and use a second terminal for the rest
eval "$(supabase status -o env | grep KEY= | sed 's/^/export SUPABASE_/')"
deno test -A --config supabase/tests/deno.json supabase/tests/integration.test.ts
```

The tests refuse to run against anything except a local address. Docker and Deno are required.

## Making changes later

Add a new file with `supabase migration new <name>`. Never edit a migration that has been applied. After a schema change, regenerate the types with `supabase gen types typescript --local --schema public,kindredly`.

## Moderating reports outside a community

Reports about profiles and personal posts have no community moderator, so you handle them in the SQL editor:

```sql
select * from kindredly.platform_reports where status='Open';
select kindredly.platform_remove('post','<post id>','Reason');
select kindredly.platform_set_status('<account id>','suspended','Reason');
select kindredly.platform_set_status('<account id>','active','Appeal accepted');
```

Each action is recorded in `kindredly.account_actions`. Suspending also ends the person’s sessions.
