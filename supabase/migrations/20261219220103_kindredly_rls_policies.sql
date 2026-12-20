-- Row-level security for every kindredly table.
-- Reads: an authenticated session sees exactly what the product rules allow, using the same access functions as the API.
-- Writes: no client role holds INSERT, UPDATE or DELETE on any table. Changes go through the Edge Function and its
-- transactional operations, which enforce validation, rate limits, moderation and idempotency.

create function kindredly.me()
returns uuid language sql stable security definer set search_path='' as $$ select kindredly.account_for((select auth.uid())) $$;

create function kindredly.rls_profile(subject uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.profile_full(kindredly.me(),subject),false) $$;
create function kindredly.rls_shell(subject uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.profile_shell(kindredly.me(),subject),false) $$;
create function kindredly.rls_unblocked(a uuid,b uuid) returns boolean language sql stable security definer set search_path=''
as $$ select not kindredly.blocked(a,b) $$;
create function kindredly.rls_media(asset uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.media_access(asset,kindredly.me()),false) $$;
create function kindredly.rls_space(space uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.discover_space(kindredly.me(),space),false) $$;
create function kindredly.rls_permits(space uuid,action kindredly.permission) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.permits(space,kindredly.me(),action),false) $$;
create function kindredly.rls_role(role_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select exists(select from kindredly.roles r where r.id=role_id and kindredly.permits(r.community,kindredly.me(),'View channel')) $$;
create function kindredly.rls_channel(room uuid,action kindredly.permission default 'View channel') returns boolean
language sql stable security definer set search_path='' as $$ select coalesce(kindredly.channel_access(room,kindredly.me(),action),false) $$;
create function kindredly.rls_chat(chat uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.chat_access(chat,kindredly.me()),false) $$;
create function kindredly.rls_post(post_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.post_access(post_id,kindredly.me()),false) $$;
create function kindredly.rls_post_review(post_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select exists(select from kindredly.posts p where p.id=post_id and kindredly.post_access(p.id,kindredly.me())
    and (p.author=kindredly.me() or kindredly.channel_access(p.channel,kindredly.me(),'Moderate'))) $$;
create function kindredly.rls_comment(comment_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.comment_access(comment_id,kindredly.me()),false) $$;
create function kindredly.rls_message(message_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select coalesce(kindredly.message_access(message_id,kindredly.me()),false) $$;
create function kindredly.rls_message_review(message_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select exists(select from kindredly.messages m where m.id=message_id and kindredly.message_access(m.id,kindredly.me())
    and (m.author=kindredly.me() or kindredly.channel_access(m.channel,kindredly.me(),'Moderate'))) $$;
create function kindredly.rls_document(doc uuid) returns boolean language sql stable security definer set search_path=''
as $$ select exists(select from kindredly.documents d where d.id=doc and d.owner=kindredly.me())
    or exists(select from kindredly.posts p where p.document=doc and kindredly.post_access(p.id,kindredly.me()))
    or exists(select from kindredly.messages m where m.document=doc and kindredly.message_access(m.id,kindredly.me()))
    or exists(select from kindredly.post_revisions r where r.document=doc and kindredly.rls_post_review(r.post)) $$;
create function kindredly.rls_presence(subject uuid) returns boolean language sql stable security definer set search_path=''
as $$ select subject=kindredly.me() or (kindredly.profile_full(kindredly.me(),subject)
    and exists(select from kindredly.private_settings where account=subject and show_presence)
    and exists(select from kindredly.presence where account=subject and state<>'Invisible')) $$;
create function kindredly.rls_notice(notice_id uuid) returns boolean language sql stable security definer set search_path=''
as $$ select exists(select from kindredly.notifications n where n.id=notice_id and kindredly.visible_notice(n,kindredly.me())) $$;

create policy read_own on kindredly.accounts for select to authenticated using(id=(select kindredly.me()));
create policy read_visible on kindredly.profiles for select to authenticated using(kindredly.rls_profile(id));
create policy read_current on kindredly.handles for select to authenticated using(current and kindredly.rls_shell(account));
create policy read_visible on kindredly.profile_sections for select to authenticated using(kindredly.rls_profile(account));
create policy read_visible on kindredly.profile_media for select to authenticated using(kindredly.rls_profile(account));
create policy read_visible on kindredly.presence for select to authenticated using(kindredly.rls_presence(account));
create policy read_visible on kindredly.media for select to authenticated using(kindredly.rls_media(id));
create policy read_own on kindredly.contacts for select to authenticated
  using((select kindredly.me()) in (source,destination) and kindredly.rls_unblocked(source,destination));

do $$
declare private_table text;
begin
    foreach private_table in array array['private_settings','preferences','notification_preferences','devices','blocks','mutes','bookmarks',
        'collections','collection_posts','drafts','ballots','ballot_choices','rsvps','channel_preferences','community_preferences','jobs'] loop
        execute format('create policy read_own on kindredly.%I for select to authenticated using(account=(select kindredly.me()))',private_table);
    end loop;
end $$;
create policy read_own on kindredly.mutations for select to authenticated using(actor=(select kindredly.me()));
create policy read_visible on kindredly.notifications for select to authenticated
  using(recipient=(select kindredly.me()) and kindredly.rls_notice(id));

create policy read_discoverable on kindredly.communities for select to authenticated using(kindredly.rls_space(id));
create policy read_discoverable on kindredly.community_appearance for select to authenticated using(kindredly.rls_space(community));
create policy read_discoverable on kindredly.rules for select to authenticated using(kindredly.rls_space(community));
create policy read_members on kindredly.members for select to authenticated using(account=(select kindredly.me())
  or (kindredly.rls_permits(community,'View channel') and kindredly.rls_unblocked((select kindredly.me()),account)));
create policy read_acceptance on kindredly.rule_acceptances for select to authenticated
  using(account=(select kindredly.me()) or kindredly.rls_permits(community,'Moderate'));
create policy read_members on kindredly.roles for select to authenticated using(kindredly.rls_permits(community,'View channel'));
create policy read_members on kindredly.role_permissions for select to authenticated using(kindredly.rls_role(role));
create policy read_members on kindredly.role_assignments for select to authenticated using(kindredly.rls_permits(community,'View channel'));
create policy read_members on kindredly.categories for select to authenticated using(kindredly.rls_permits(community,'View channel'));
create policy read_members on kindredly.expressions for select to authenticated using(kindredly.rls_permits(community,'View channel'));
create policy read_permitted on kindredly.channels for select to authenticated
  using(kindredly.rls_channel(id) or (deleted_at is null and kindredly.rls_permits(community,'Manage community')));
create policy read_managers on kindredly.channel_overrides for select to authenticated using(kindredly.rls_permits(community,'Manage community'));
create policy read_inviters on kindredly.invites for select to authenticated using(kindredly.rls_permits(community,'Create invites'));
create policy read_own on kindredly.redemptions for select to authenticated using(account=(select kindredly.me()));
create policy read_requests on kindredly.join_requests for select to authenticated
  using(account=(select kindredly.me()) or kindredly.rls_permits(community,'Moderate'));
create policy read_enforcement on kindredly.enforcement for select to authenticated
  using(account=(select kindredly.me()) or kindredly.rls_permits(community,'Moderate'));
create policy read_moderators on kindredly.audit for select to authenticated using(kindredly.rls_permits(community,'Moderate'));
create policy read_moderators on kindredly.community_metrics for select to authenticated using(kindredly.rls_permits(community,'Moderate'));
create policy read_managers on kindredly.integration_contracts for select to authenticated using(kindredly.rls_permits(community,'Manage community'));
create policy read_cases on kindredly.reports for select to authenticated using(reporter=(select kindredly.me())
  or (community is not null and kindredly.rls_permits(community,'Moderate')));

create policy read_participants on kindredly.conversations for select to authenticated using(kindredly.rls_chat(id));
create policy read_participants on kindredly.participants for select to authenticated using(kindredly.rls_chat(conversation));
create policy read_invited on kindredly.group_invites for select to authenticated using((select kindredly.me()) in (account,inviter));
create policy read_visible on kindredly.messages for select to authenticated using(kindredly.rls_message(id));
create policy read_review on kindredly.message_revisions for select to authenticated using(kindredly.rls_message_review(message));

create policy read_visible on kindredly.posts for select to authenticated using(kindredly.rls_post(id));
create policy read_review on kindredly.post_revisions for select to authenticated using(kindredly.rls_post_review(post));
create policy read_visible on kindredly.documents for select to authenticated using(kindredly.rls_document(id));
create policy read_visible on kindredly.document_media for select to authenticated using(kindredly.rls_document(document));
create policy read_visible on kindredly.post_topics for select to authenticated using(kindredly.rls_post(post));
create policy read_members on kindredly.topics for select to authenticated using((select kindredly.me()) is not null);
create policy read_visible on kindredly.mentions for select to authenticated using(kindredly.rls_post(post));
create policy read_visible on kindredly.comments for select to authenticated using(kindredly.rls_comment(id));
create policy read_visible on kindredly.reactions for select to authenticated using(kindredly.rls_unblocked((select kindredly.me()),account)
  and case when post is not null then kindredly.rls_post(post) when comment is not null then kindredly.rls_comment(comment) else kindredly.rls_message(message) end);
create policy read_visible on kindredly.polls for select to authenticated using(kindredly.rls_post(post));
create policy read_visible on kindredly.poll_options for select to authenticated using(kindredly.rls_post(post));
create policy read_visible on kindredly.events for select to authenticated using(kindredly.rls_post(post));

-- Server-only tables carry an explicit denial so an accidental future grant still exposes nothing.
do $$
declare internal text;
begin
    foreach internal in array array['delivery','rate_windows','platform_config','account_actions'] loop
        execute format('create policy server_only on kindredly.%I as restrictive for all to anon, authenticated using(false) with check(false)',internal);
    end loop;
end $$;

do $$
declare t record;
begin
    for t in select distinct tablename from pg_policies where schemaname='kindredly' and policyname<>'server_only' loop
        if t.tablename='communities' then
            grant select(id,owner,name,about,public,requires_approval,capacity,created_at,revision,deleted_at) on kindredly.communities to authenticated;
        else
            execute format('grant select on kindredly.%I to authenticated',t.tablename);
        end if;
        execute format('revoke insert, update, delete, truncate, references, trigger on kindredly.%I from anon, authenticated',t.tablename);
    end loop;
end $$;

-- Uploaded objects are readable only through the same media rules. Clients receive short-lived signed URLs from the API.
create function kindredly.storage_read_allowed(object_path text)
returns boolean language sql stable security definer set search_path='' as $$
  select exists(select from kindredly.media m where m.path=object_path
    and (kindredly.media_access(m.id,kindredly.me()) or (m.owner=kindredly.me() and m.state='pending')))
$$;
create policy kindredly_media_read on storage.objects for select to authenticated
  using(bucket_id='kindredly-media' and kindredly.storage_read_allowed(name));
create policy kindredly_export_read on storage.objects for select to authenticated
  using(bucket_id='kindredly-exports' and (storage.foldername(name))[1]=(select kindredly.me())::text);
