-- Completes the account, publishing, moderation and platform operations that the first five migrations left open.
-- Forward only: nothing here drops or rewrites stored data.

create table kindredly.platform_config (
    key text primary key check (char_length(key) between 1 and 60),
    value jsonb not null,
    updated_at timestamptz not null default now()
);
alter table kindredly.platform_config enable row level security;
revoke all on kindredly.platform_config from public, anon, authenticated;
grant select, insert, update, delete on kindredly.platform_config to service_role;
insert into kindredly.platform_config(key,value) values
    ('push_enabled','false'),
    ('account_media_bytes','1000000000'),
    ('export_retention_days','7');

create table kindredly.account_actions (
    id uuid primary key default gen_random_uuid(),
    account uuid not null references kindredly.accounts(id),
    action text not null check (action in ('suspend','restore','remove content')),
    target_kind kindredly.target_kind, target uuid,
    reason text not null check (char_length(reason) between 1 and 500),
    created_at timestamptz not null default now()
);
create index account_actions_cursor on kindredly.account_actions(account,created_at desc);
alter table kindredly.account_actions enable row level security;
revoke all on kindredly.account_actions from public, anon, authenticated;
grant select, insert on kindredly.account_actions to service_role;

alter table kindredly.polls add column closed_notice_at timestamptz;
create index polls_closing on kindredly.polls(closes_at) where closed_notice_at is null and closes_at is not null;
create index posts_channel_time on kindredly.posts(channel,created_at desc,id desc) where deleted_at is null;
create index posts_personal_time on kindredly.posts(created_at desc,id desc) where channel is null and deleted_at is null;
create index messages_author_channel on kindredly.messages(channel,author,created_at desc) where channel is not null;
create index media_profile_lookup on kindredly.profile_media(media);
create index expression_media on kindredly.expressions(media);
create index rsvp_reminders on kindredly.rsvps(reminder_at) where reminded_at is null and reminder_at is not null;
create index posts_document on kindredly.posts(document);
create index messages_document on kindredly.messages(document);
create index post_revisions_document on kindredly.post_revisions(document);
create index posts_original on kindredly.posts(original) where original is not null;
create index ballots_lookup on kindredly.ballot_choices(post,block,option);
create index notifications_actor on kindredly.notifications(actor);
create index delivery_pending on kindredly.delivery(updated_at) where state='pending';

alter table kindredly.jobs drop constraint jobs_kind_check;
alter table kindredly.jobs add constraint jobs_kind_check check (kind in ('export','delete','media_cleanup','export_cleanup'));
create unique index export_cleanup_job on kindredly.jobs(subject) where kind='export_cleanup';

create function kindredly.setting(setting_key text)
returns jsonb language sql stable set search_path='' as $$
    select value from kindredly.platform_config where key=setting_key
$$;

-- Security fix. `enforcement` has its own `actor` column (the moderator). In an SQL function a column name wins over a
-- parameter name, so the first version compared the member with the moderator and never matched. Bans and timeouts had no
-- effect. The parameters are now qualified with the function name.
create or replace function kindredly.restricted(space uuid, actor uuid, restriction text)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.enforcement e where e.account=restricted.actor and e.community=restricted.space
        and e.kind=restricted.restriction and e.revoked_at is null and (e.ends_at is null or e.ends_at>statement_timestamp()))
$$;

-- An Apple identity is verified by Apple even when the person withholds an email address.
create or replace function kindredly.ensure_account(auth_user uuid)
returns uuid language plpgsql set search_path='' as $$
declare actor uuid;
begin
    actor := kindredly.account_for(auth_user);
    if actor is not null then return actor; end if;
    perform kindredly.assert_allowed(auth_user is not null and kindredly.verified_login(auth_user),'Verify your account first.');
    insert into kindredly.accounts(id,auth_id) values(auth_user, auth_user) on conflict(id) do nothing;
    actor := kindredly.account_for(auth_user);
    perform kindredly.assert_allowed(actor is not null,'This account is unavailable.');
    insert into kindredly.profiles(id) values(actor) on conflict do nothing;
    insert into kindredly.private_settings(account) values(actor) on conflict do nothing;
    insert into kindredly.preferences(account) values(actor) on conflict do nothing;
    insert into kindredly.presence(account) values(actor) on conflict do nothing;
    return actor;
end $$;

create function kindredly.verified_login(auth_user uuid)
returns boolean language sql stable security definer set search_path='' as $$
    select exists(select from auth.users u where u.id=auth_user and not u.is_anonymous
        and (u.banned_until is null or u.banned_until<now())
        and (u.email_confirmed_at is not null or exists(
            select from auth.identities i where i.user_id=u.id and i.provider='apple')))
$$;

create function kindredly.reserved_handle(candidate text)
returns boolean language sql immutable set search_path='' as $$
    select candidate=any(array['admin','administrator','kindredly','support','help','moderator','official','security',
        'system','root','staff','team','everyone','here','channel','deleted','null','undefined'])
$$;

create function kindredly.guard_handle()
returns trigger language plpgsql set search_path='' as $$
begin
    if kindredly.reserved_handle(new.handle) then
        raise exception using errcode='23505',message='This username is unavailable.';
    end if;
    if (select count(*) from kindredly.handles where account=new.account)>=10 then
        raise exception using errcode='42501',message='You have changed your username too many times.';
    end if;
    return new;
end $$;
create trigger kindredly_handle_guard before insert on kindredly.handles
  for each row execute function kindredly.guard_handle();

create or replace function public.kindredly_handle(p_user uuid,p_handle text)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid;
begin
    actor:=kindredly.ensure_account(p_user);
    perform kindredly.rate(actor,'handles',60,60);
    return jsonb_build_object('available',p_handle ~ '^[a-z0-9_]{3,24}$' and not kindredly.reserved_handle(p_handle)
      and not exists(select from kindredly.handles where handle=p_handle and account<>actor));
end $$;

create function kindredly.guard_media_quota()
returns trigger language plpgsql set search_path='' as $$
begin
    if (select coalesce(sum(bytes),0) from kindredly.media where owner=new.owner and state<>'removing')+new.bytes
       > (kindredly.setting('account_media_bytes'))::text::bigint then
        raise exception using errcode='42501',message='You have reached your media storage limit.';
    end if;
    return new;
end $$;
create trigger kindredly_media_quota before insert on kindredly.media
  for each row execute function kindredly.guard_media_quota();

create function kindredly.apply_extension(actor uuid,op text,data jsonb)
returns boolean language plpgsql set search_path='' as $$
declare entry jsonb; ordinal integer;
begin
case op
when 'profile.sections' then
    perform kindredly.assert_allowed(jsonb_typeof(data->'sections')='array' and jsonb_array_length(data->'sections')<=6,
        'Add up to six profile sections.');
    delete from kindredly.profile_sections where account=actor;
    for entry,ordinal in select value,n-1 from jsonb_array_elements(data->'sections') with ordinality t(value,n) loop
        insert into kindredly.profile_sections(id,account,title,body,position)
        values((entry->>'id')::uuid,actor,btrim(entry->>'title'),coalesce(entry->>'body',''),ordinal);
    end loop;
    update kindredly.profiles set updated_at=now() where id=actor;
when 'privacy.relationships' then
    update kindredly.private_settings set show_relationships=(data->>'visible')::boolean where account=actor;
when 'device.put' then
    perform kindredly.assert_allowed((select count(*) from kindredly.devices where account=actor)<20 or exists(
        select from kindredly.devices where id=(data->>'id')::uuid and account=actor),'Too many registered devices.');
    -- A push token belongs to one installation, so signing in to another account moves it.
    delete from kindredly.devices where (push_token=data->>'token' or id=(data->>'id')::uuid) and account<>actor;
    delete from kindredly.devices where push_token=data->>'token' and id<>(data->>'id')::uuid;
    insert into kindredly.devices(id,account,push_token,platform) values((data->>'id')::uuid,actor,data->>'token',data->>'platform')
      on conflict(id) do update set push_token=coalesce(excluded.push_token,kindredly.devices.push_token),
        platform=excluded.platform,updated_at=now() where kindredly.devices.account=actor;
when 'device.delete' then
    delete from kindredly.devices where id=(data->>'id')::uuid and account=actor;
else return false;
end case;
return true;
end $$;

create or replace function public.kindredly_mutate(p_user uuid,p_id uuid,p_operations jsonb)
returns jsonb language plpgsql set search_path='' as $$
<<mutation_batch>>
declare actor uuid; request_hash text; existing kindredly.mutations; command jsonb; name text; input jsonb; output jsonb;
begin
    actor:=kindredly.ensure_account(p_user);
    perform kindredly.assert_allowed(jsonb_typeof(p_operations)='array' and jsonb_array_length(p_operations) between 1 and 100
      and octet_length(p_operations::text)<=2000000,'Invalid batch.');
    perform pg_advisory_xact_lock(hashtextextended('mutation-account:'||actor,0));
    request_hash:=encode(sha256(convert_to(p_operations::text,'UTF8')),'hex');
    select * into existing from kindredly.mutations m where m.id=p_id and m.actor=mutation_batch.actor;
    if found then
        if existing.fingerprint<>request_hash then raise exception using errcode='K4090',message='This mutation identifier was reused.'; end if;
        return existing.response;
    end if;
    perform kindredly.rate(actor,'mutate',180,60);
    for command in select value from jsonb_array_elements(p_operations) loop
       name:=command->>'op'; input:=command->'data';
       if not (kindredly.apply_identity(actor,name,input)
            or kindredly.apply_publishing(actor,name,input)
            or kindredly.apply_chat(actor,name,input)
            or kindredly.apply_community(actor,name,input)
            or kindredly.apply_extension(actor,name,input)) then
         raise exception using errcode='K4220',message='Unsupported operation.';
       end if;
    end loop;
    output:=jsonb_build_object('id',p_id,'committed',true);
    insert into kindredly.mutations(actor,id,fingerprint,response) values(actor,p_id,request_hash,output);
    return output;
end $$;

-- Replaces the identity operations. The first version named its parameter through a block label that PostgreSQL cannot
-- resolve, so every attempt to block an account failed. The only change is how that parameter is qualified.
create or replace function kindredly.apply_identity(actor uuid,op text,data jsonb)
returns boolean language plpgsql set search_path='' as $$
declare subject_id uuid; entity uuid; relation kindredly.contacts; edge_kind text; desired boolean; user_handle text;
  pref kindredly.notice_category; link text; media_id uuid;
begin
case op
when 'profile.save' then
    user_handle:=lower(btrim(data->>'handle'));
    perform kindredly.assert_allowed(user_handle ~ '^[a-z0-9_]{3,24}$'
        and char_length(btrim(data->>'name')) between 2 and 40,'Enter a valid display name and username.');
    foreach link in array kindredly.strings(data->'links') loop
       perform kindredly.assert_allowed(link ~ '^https?://[^@[:space:]]+(/[^[:space:]]*)?$','Invalid profile link.');
    end loop;
    if exists(select from kindredly.handles where handle=user_handle and account<>actor) then
      raise exception using errcode='23505',message='This username is unavailable.';
    end if;
    update kindredly.handles set current=false where account=actor and current and handle<>user_handle;
    insert into kindredly.handles(handle,account) values(user_handle,actor)
      on conflict(handle) do update set current=true where kindredly.handles.account=actor;
    perform kindredly.assert_allowed(found,'This username is unavailable.');
    update kindredly.profiles set name=btrim(data->>'name'),bio=coalesce(data->>'bio',''),
      interests=kindredly.strings(data->'interests'),links=kindredly.strings(data->'links'),
      avatar=coalesce(data->>'avatar','smile-2'),palette=coalesce(data->>'palette','Rose'),
      completed=completed or coalesce((data->>'complete')::boolean,false),updated_at=now() where id=actor;
    update kindredly.private_settings set visibility=coalesce(data->>'visibility',visibility),
      contact=coalesce(data->>'contact',contact),show_presence=coalesce((data->>'showPresence')::boolean,show_presence)
      where account=actor;
    update kindredly.presence set state=coalesce(data->>'presence',state),last_active=now() where account=actor;
    media_id:=kindredly.media_reference(actor,(data#>>'{avatarMedia,id}')::uuid);
    if media_id is null then delete from kindredly.profile_media where account=actor and position='avatar';
    else insert into kindredly.profile_media values(actor,'avatar',media_id)
      on conflict(account,position) do update set media=excluded.media; end if;
    media_id:=kindredly.media_reference(actor,(data#>>'{bannerMedia,id}')::uuid);
    if media_id is null then delete from kindredly.profile_media where account=actor and position='banner';
    else insert into kindredly.profile_media values(actor,'banner',media_id)
      on conflict(account,position) do update set media=excluded.media; end if;
when 'preferences.save' then
    update kindredly.preferences set appearance=data->>'appearance',accent=data->>'accent',chat_tint=(data->>'chatTint')::boolean,
      chronological=(data->>'chronological')::boolean,hidden_suggestions=coalesce(data->'hiddenSuggestions','[]') where account=actor;
    update kindredly.private_settings set default_audience=(data->>'defaultAudience')::kindredly.audience where account=actor;
    foreach pref in array enum_range(null::kindredly.notice_category) loop
      insert into kindredly.notification_preferences values(actor,pref,not (coalesce(data->'disabledNotifications','[]') ? pref::text))
        on conflict(account,category) do update set enabled=excluded.enabled;
    end loop;
when 'presence.touch' then
    update kindredly.presence set last_active=now() where account=actor and state<>'Invisible' and last_active<now()-interval '45 seconds';
when 'edge.put' then
    entity:=(data->>'id')::uuid; edge_kind:=data->>'kind'; desired:=coalesce((data->>'accepted')::boolean,false);
    select * into relation from kindredly.contacts where id=entity for update;
    if found then
        perform kindredly.assert_allowed(relation.destination=actor and not relation.accepted and desired
            and kindredly.profile_shell(actor,relation.source),'This request is unavailable.');
        update kindredly.contacts set accepted=true where id=entity;
        perform kindredly.notice(relation.source,actor,'Social','accepted your request','person',actor,'accepted:'||entity);
    else
        subject_id:=(data->>'to')::uuid;
        perform kindredly.assert_allowed((data->>'from')::uuid=actor and actor<>subject_id
            and kindredly.profile_shell(actor,subject_id),'This account is unavailable.');
        perform pg_advisory_xact_lock(hashtextextended('people:'||least(actor,subject_id)::text||greatest(actor,subject_id)::text,0));
        perform kindredly.assert_allowed(not kindredly.blocked(actor,subject_id),'This account is unavailable.');
        perform kindredly.rate(actor,'relationship-create',60,3600);
        if edge_kind='friend' then
          select * into relation from kindredly.contacts where kind='friend' and
             least(source,destination)=least(actor,subject_id) and greatest(source,destination)=greatest(actor,subject_id) for update;
          if found then
            if relation.destination=actor and not relation.accepted then
                update kindredly.contacts set accepted=true where id=relation.id;
                perform kindredly.notice(subject_id,actor,'Social','accepted your request','person',actor,'accepted:'||relation.id);
            end if;
          else
            insert into kindredly.contacts(id,source,destination,kind,accepted) values(entity,actor,subject_id,'friend',false);
            perform kindredly.notice(subject_id,actor,'Social','sent you a friend request','person',actor,'friend:'||entity);
          end if;
        elsif edge_kind='follow' then
          desired:=exists(select from kindredly.private_settings where account=subject_id and visibility='Everyone');
          insert into kindredly.contacts(id,source,destination,kind,accepted) values(entity,actor,subject_id,'follow',desired)
              on conflict(source,destination) where kind='follow' do nothing;
          if found then perform kindredly.notice(subject_id,actor,'Social',
              case when desired then 'followed you' else 'requested to follow you' end,'person',actor,'follow:'||entity); end if;
        else raise exception using errcode='K4220',message='Invalid relationship.';
        end if;
    end if;
when 'edge.delete' then
    delete from kindredly.contacts where id=(data->>'id')::uuid and actor in (source,destination);
when 'block.set' then
    subject_id:=(data->>'id')::uuid;
    perform kindredly.assert_allowed(subject_id<>actor and kindredly.active(subject_id),'This account is unavailable.');
    perform pg_advisory_xact_lock(hashtextextended('people:'||least(actor,subject_id)::text||greatest(actor,subject_id)::text,0));
    if (data->>'enabled')::boolean then
        insert into kindredly.blocks(account,target) values(actor,subject_id) on conflict do nothing;
        delete from kindredly.contacts where (source,destination) in ((apply_identity.actor,subject_id),(subject_id,apply_identity.actor));
        delete from kindredly.notifications where (recipient,kindredly.notifications.actor) in ((apply_identity.actor,subject_id),(subject_id,apply_identity.actor));
    else delete from kindredly.blocks where account=actor and kindredly.blocks.target=subject_id; end if;
when 'mute.set' then
    subject_id:=(data->>'id')::uuid;
    perform kindredly.assert_allowed(subject_id<>actor and kindredly.active(subject_id),'This account is unavailable.');
    if (data->>'enabled')::boolean then
        insert into kindredly.mutes(account,target) values(actor,subject_id) on conflict do nothing;
    else delete from kindredly.mutes where account=actor and kindredly.mutes.target=subject_id; end if;
when 'draft.put' then
    perform kindredly.assert_allowed((select count(*) from kindredly.drafts where account=actor)<100 or exists(
        select from kindredly.drafts where account=actor and key=data->>'key'),'Too many saved drafts.');
    insert into kindredly.drafts(account,key,payload) values(actor,data->>'key',data->'value')
       on conflict(account,key) do update set payload=excluded.payload,updated_at=now()
       where coalesce((excluded.payload->>'updatedAt')::timestamptz,now())>=coalesce((kindredly.drafts.payload->>'updatedAt')::timestamptz,'-infinity');
when 'draft.delete' then
    delete from kindredly.drafts where account=actor and key=data->>'key';
when 'notice.read' then
    update kindredly.notifications n set read_at=coalesce(n.read_at,now()) where n.recipient=actor
       and n.id in (select value::uuid from jsonb_array_elements_text(data->'ids')) and kindredly.visible_notice(n,actor);
else return false;
end case;
return true;
end $$;

-- Replaces the publishing operations. Resolving a report compared an ambiguous `status`, which PostgreSQL rejects when the
-- statement runs, so moderators could never close a case. The only change is the qualified column names in that statement.
create or replace function kindredly.apply_publishing(actor uuid,op text,data jsonb)
returns boolean language plpgsql set search_path='' as $$
declare id_value uuid:=(data->>'id')::uuid; old kindredly.posts; original_id uuid; room uuid; ch kindredly.channels;
    doc uuid; status kindredly.approval_state; headline text; text_body text; author_id uuid; target_id uuid;
    entry jsonb; choices uuid[]; ballot_row kindredly.polls; label text; tag text; block_id uuid; item jsonb;
    category kindredly.target_kind; context uuid; reaction_post uuid; reaction_comment uuid; reaction_message uuid;
    existing_poll kindredly.polls;
begin
case op
when 'post.put' then
    select * into old from kindredly.posts where id=id_value for update;
    room:=(data#>>'{scope,channel}')::uuid; original_id:=(data->>'original')::uuid;
    if old.id is not null then
        perform kindredly.assert_allowed(old.author=actor and old.deleted_at is null and old.channel is not distinct from room
           and old.original is not distinct from original_id,'This post cannot be edited.');
        if old.revision is distinct from (data->>'baseRevision')::integer then
           raise exception using errcode='K4090',message='This post changed on another device.';
        end if;
    end if;
    if room is not null then
        select * into ch from kindredly.channels where id=room and deleted_at is null;
        perform kindredly.assert_allowed(ch.community=(data#>>'{scope,community}')::uuid and ch.kind not in ('Text','Voice','Stage')
          and kindredly.channel_access(room,actor,case when ch.kind='Announcements' then
              'Publish announcements'::kindredly.permission else 'Publish'::kindredly.permission end),'Publishing is unavailable in this channel.');
    end if;
    if original_id is not null then
        perform kindredly.assert_allowed(kindredly.post_access(original_id,actor) and exists(select from kindredly.posts o
          where o.id=original_id and o.channel is not distinct from room and (o.author=actor or o.audience='Public' or room is not null)),
          'The original post cannot be shared to this audience.');
    end if;
    headline:=btrim(coalesce(data->>'title','')); text_body:=coalesce(data#>>'{analysis,text}','');
    perform kindredly.assert_allowed(
       (data#>>'{analysis,hasContent}')::boolean or original_id is not null or ch.kind='Events','Add content before publishing.');
    if ch.kind in ('Forum','Resources','Events','Showcase','Announcements') then
        perform kindredly.assert_allowed(length(headline)>0,'This channel requires a title.');
    end if;
    if ch.kind='Gallery' then
        perform kindredly.assert_allowed(exists(select from jsonb_array_elements(data#>'{analysis,media}') e
          where e->>'type' in ('image','gallery','video')),'Add an image or video.');
    end if;
    if ch.kind='Polls' then
        perform kindredly.assert_allowed(jsonb_array_length(data#>'{analysis,polls}')>0,'Add a poll first.');
    end if;
    perform kindredly.filter_content(room,actor,headline||' '||text_body);
    perform kindredly.rate(actor,'publishing',80,3600);
    doc:=kindredly.save_document(actor,data->'document',data->'analysis',ch.community);
    status:=case when ch.requires_approval and not kindredly.channel_access(room,actor,'Moderate') then 'pending' else 'approved' end;
    if old.id is null then
      if original_id is not null and not ((data#>>'{analysis,hasContent}')::boolean) then
        perform kindredly.assert_allowed(not exists(select from kindredly.posts p join kindredly.documents d on p.document=d.id
          where p.author=actor and p.original=original_id and p.deleted_at is null and d.body_text=''),'You already reposted this.');
      end if;
      insert into kindredly.posts(id,author,document,channel,audience,original,title,search,approval)
      values(id_value,actor,doc,room,(data->>'audience')::kindredly.audience,original_id,headline,
             to_tsvector('simple',headline||' '||text_body),status);
    else
      insert into kindredly.post_revisions values(old.id,old.revision,old.document,old.title,coalesce(old.edited_at,old.created_at));
      update kindredly.posts set document=doc,title=headline,audience=(data->>'audience')::kindredly.audience,
        search=to_tsvector('simple',headline||' '||text_body),approval=status,edited_at=now(),revision=revision+1 where id=id_value;
    end if;
    if ch.kind='Events' then
        perform kindredly.assert_allowed((data->>'eventStart')::timestamptz>now() and exists(select from pg_timezone_names where name=data->>'eventZone'),
          'Choose a valid future date and time zone.');
        insert into kindredly.events(post,starts_at,zone) values(id_value,(data->>'eventStart')::timestamptz,data->>'eventZone')
          on conflict(post) do update set starts_at=excluded.starts_at,zone=excluded.zone;
        update kindredly.rsvps set reminder_at=(data->>'eventStart')::timestamptz-interval '15 minutes',reminded_at=null
          where post=id_value and reminder_at is not null;
    end if;
    delete from kindredly.post_topics where post=id_value;
    foreach tag in array kindredly.strings(data#>'{analysis,tags}') loop
       insert into kindredly.topics values(tag) on conflict do nothing;
       insert into kindredly.post_topics values(id_value,tag) on conflict do nothing;
    end loop;
    delete from kindredly.polls p where p.post=id_value and not exists(select from jsonb_array_elements(data#>'{analysis,polls}') a
      where (a->>'id')::uuid=p.block);
    for entry in select value from jsonb_array_elements(data#>'{analysis,polls}') loop
       block_id:=(entry->>'id')::uuid;
       select * into existing_poll from kindredly.polls where post=id_value and block=block_id;
       if existing_poll.post is not null and (existing_poll.question<>entry->>'question' or existing_poll.multiple<>(entry->>'multipleChoice')::boolean
          or (select jsonb_agg(jsonb_build_object('id',o.option,'text',o.label) order by o.position) from kindredly.poll_options o
              where o.post=id_value and o.block=block_id) is distinct from entry->'options') then
          delete from kindredly.polls where post=id_value and block=block_id;
          existing_poll.post:=null;
       end if;
       insert into kindredly.polls values(id_value,block_id,entry->>'question',(entry->>'multipleChoice')::boolean,
           (entry->>'closesAt')::timestamptz,entry->>'results')
           on conflict(post,block) do update set closes_at=excluded.closes_at,results=excluded.results;
       if existing_poll.post is null then
           insert into kindredly.poll_options(post,block,option,label,position)
           select id_value,block_id,(v->>'id')::uuid,v->>'text',n-1 from jsonb_array_elements(entry->'options') with ordinality t(v,n);
       end if;
    end loop;
    delete from kindredly.mentions where post=id_value;
    for target_id in select h.account from kindredly.handles h where h.current and h.handle=any(kindredly.strings(data#>'{analysis,mentions}'))
      and kindredly.profile_full(actor,h.account) and kindredly.post_access(id_value,h.account) loop
        insert into kindredly.mentions values(id_value,target_id) on conflict do nothing;
        perform kindredly.notice(target_id,actor,'Mentions','mentioned you in a post','post',id_value,'mention:'||id_value);
    end loop;
    if ch.kind='Announcements' and old.id is null and status='approved' then
        for target_id in select p.account from kindredly.channel_preferences p where p.channel=room and p.subscribed and not exists(
          select from kindredly.community_preferences cp where cp.community=ch.community and cp.account=p.account and cp.muted)
        loop perform kindredly.notice(target_id,actor,'Communities','published an announcement','post',id_value,'announcement:'||id_value); end loop;
    end if;
when 'post.state','post.delete' then
    select * into old from kindredly.posts where id=id_value and deleted_at is null for update;
    perform kindredly.assert_allowed(found and kindredly.post_access(id_value,actor),'This post is unavailable.');
    if op='post.delete' then
        perform kindredly.assert_allowed(old.author=actor or kindredly.channel_access(old.channel,actor,'Moderate'),'You cannot delete this post.');
        update kindredly.posts set deleted_at=now(),locked=true where id=id_value;
    else
        if (data->>'cancelled')::boolean then
            perform kindredly.assert_allowed(old.author=actor or kindredly.channel_access(old.channel,actor,'Moderate'),'You cannot cancel this event.');
            update kindredly.events set cancelled=true where post=id_value;
        end if;
        if data ?| array['pinned','locked','approve'] then
            perform kindredly.assert_allowed(kindredly.channel_access(old.channel,actor,'Moderate'),'You cannot moderate this post.');
            update kindredly.posts set pinned=coalesce((data->>'pinned')::boolean,pinned),
              locked=coalesce((data->>'locked')::boolean,locked),
              approval=case when (data->>'approve')::boolean then 'approved'::kindredly.approval_state else approval end where id=id_value;
        end if;
    end if;
    if old.channel is not null then insert into kindredly.audit(community,actor,action,target)
      select community,actor,op,id_value from kindredly.channels where id=old.channel; end if;
when 'comment.put' then
    select * into old from kindredly.posts where id=(data->>'post')::uuid for update;
    perform kindredly.assert_allowed(found and kindredly.post_access(old.id,actor) and not old.locked and old.approval='approved'
        and (old.channel is null or kindredly.channel_access(old.channel,actor,'Publish')),'Replies are unavailable.');
    perform kindredly.filter_content(old.channel,actor,data->>'text');
    perform kindredly.assert_allowed(not exists(select from kindredly.channels where id=old.channel and requires_approval)
        or kindredly.channel_access(old.channel,actor,'Moderate'),'This channel requires approval for new content.');
    perform kindredly.assert_allowed(char_length(btrim(data->>'text')) between 1 and 4000,'Enter a reply.');
    target_id:=(data->>'parent')::uuid;
    if target_id is not null then
      perform kindredly.assert_allowed(kindredly.comment_access(target_id,actor,true) and
        exists(select from kindredly.comments where id=target_id and post=old.id),'The parent reply is unavailable.');
    end if;
    if exists(select from kindredly.comments where id=id_value) then
        update kindredly.comments set body=data->>'text',edited_at=now()
        where id=id_value and post=old.id and author=actor and deleted_at is null;
        perform kindredly.assert_allowed(found,'You cannot edit this reply.');
    else
        perform kindredly.rate(actor,'comments',150,3600);
        insert into kindredly.comments(id,post,parent,author,body) values(id_value,old.id,target_id,actor,data->>'text');
        perform kindredly.notice(old.author,actor,'Social','replied to your post','post',old.id,'comment:'||id_value);
        if target_id is not null then
          select author into author_id from kindredly.comments where id=target_id;
          perform kindredly.notice(author_id,actor,'Social','replied to your comment','post',old.id,'reply:'||id_value);
        end if;
    end if;
when 'comment.delete' then
    update kindredly.comments c set deleted_at=now(),body='' where c.id=id_value and c.deleted_at is null
       and kindredly.comment_access(c.id,actor) and (c.author=actor or exists(select from kindredly.posts p
          where p.id=c.post and kindredly.channel_access(p.channel,actor,'Moderate')));
    perform kindredly.assert_allowed(found,'You cannot delete this reply.');
when 'reaction.put','reaction.delete' then
    category:=(data#>>'{target,kind}')::kindredly.target_kind; target_id:=(data#>>'{target,id}')::uuid;
    label:=data->>'emoji';
    if op='reaction.delete' then
      delete from kindredly.reactions r where r.id=id_value and r.account=actor;
      return true;
    end if;
    perform kindredly.assert_allowed(kindredly.target_access(actor,category,target_id),'This item is unavailable.');
    if category='post' then select id,author,channel into reaction_post,author_id,room from kindredly.posts where id=target_id;
    elsif category='comment' then select c.id,c.author,p.channel into reaction_comment,author_id,room
       from kindredly.comments c join kindredly.posts p on p.id=c.post where c.id=target_id;
    elsif category in ('message','channelMessage') then select id,author,channel into reaction_message,author_id,room
       from kindredly.messages where id=target_id;
    else raise exception using errcode='K4220',message='Invalid reaction target.'; end if;
    if room is not null then perform kindredly.assert_allowed(kindredly.channel_access(room,actor,'Publish'),'You cannot react in this channel.'); end if;
    perform kindredly.assert_allowed(label in ('💛','✨','💖','🙌','😂','🌿','🥹','🔥') or exists(
      select from kindredly.expressions e join kindredly.channels c on c.community=e.community
        where c.id=room and e.kind='Emoji' and lower(label)='custom:'||e.id),'This reaction is unavailable.');
    insert into kindredly.reactions(id,account,post,comment,message,emoji)
      values(id_value,actor,reaction_post,reaction_comment,reaction_message,label)
      on conflict(account,post,comment,message,emoji) do nothing;
    if found and reaction_post is not null then perform kindredly.notice(author_id,actor,'Social','reacted to your post',
      'post',reaction_post,'reaction:'||actor||':'||reaction_post||':'||label); end if;
when 'poll.vote' then
    target_id:=(data->>'post')::uuid; block_id:=(data->>'block')::uuid;
    select * into old from kindredly.posts where id=target_id for update;
    select * into ballot_row from kindredly.polls where post=target_id and block=block_id for update;
    perform kindredly.assert_allowed(found and kindredly.post_access(target_id,actor) and old.approval='approved'
      and (old.channel is null or kindredly.channel_access(old.channel,actor,'Vote'))
      and (ballot_row.closes_at is null or ballot_row.closes_at>now()),'This poll is closed or unavailable.');
    choices:=array(select distinct value::uuid from jsonb_array_elements_text(data->'options'));
    perform kindredly.assert_allowed(cardinality(choices) between 1 and case when ballot_row.multiple then 10 else 1 end
      and not exists(select from unnest(choices) a(choice) where not exists(
           select from kindredly.poll_options where post=target_id and block=block_id and option=a.choice)),
      'Choose a valid option.');
    insert into kindredly.ballots(id,post,block,account) values(id_value,target_id,block_id,actor);
    insert into kindredly.ballot_choices select target_id,block_id,actor,choice from unnest(choices) a(choice);
when 'bookmark.set' then
    if (data->>'enabled')::boolean then
      perform kindredly.assert_allowed(kindredly.post_access(id_value,actor),'This post is unavailable.');
      insert into kindredly.bookmarks(account,post) values(actor,id_value) on conflict do nothing;
    else delete from kindredly.bookmarks where account=actor and post=id_value; end if;
when 'collection.put' then
    insert into kindredly.collections(id,account,name,position)
      values(id_value,actor,btrim(data->>'name'),(data->>'position')::integer)
      on conflict(id) do update set name=excluded.name,position=excluded.position where kindredly.collections.account=actor;
    perform kindredly.assert_allowed(found,'This collection is unavailable.');
    delete from kindredly.collection_posts where account=actor and collection=id_value;
    insert into kindredly.collection_posts(account,collection,post,position)
      select actor,id_value,value::uuid,n-1 from jsonb_array_elements_text(data->'posts') with ordinality t(value,n)
      where kindredly.post_access(value::uuid,actor) and exists(select from kindredly.bookmarks b where b.account=actor and b.post=value::uuid);
when 'collection.delete' then
    delete from kindredly.collections where id=id_value and account=actor;
when 'event.respond' then
    perform kindredly.assert_allowed(kindredly.post_access(id_value,actor) and exists(select from kindredly.events
      where post=id_value and not cancelled and starts_at>now()),'This event is unavailable.');
    insert into kindredly.rsvps(post,account,status) values(id_value,actor,data->>'status')
      on conflict(post,account) do update set status=excluded.status;
when 'event.remind' then
    perform kindredly.assert_allowed(kindredly.post_access(id_value,actor),'This event is unavailable.');
    insert into kindredly.rsvps(post,account,status,reminder_at)
      select post,actor,'Interested',greatest(now(),starts_at-interval '15 minutes') from kindredly.events where post=id_value and not cancelled and starts_at>now()
      on conflict(post,account) do update set reminder_at=excluded.reminder_at,reminded_at=null;
when 'report.put' then
    category:=(data#>>'{target,kind}')::kindredly.target_kind; target_id:=(data#>>'{target,id}')::uuid;
    perform kindredly.assert_allowed(kindredly.target_access(actor,category,target_id),'This report target is unavailable.');
    context:=case category when 'community' then target_id when 'post' then (select c.community from kindredly.posts p join kindredly.channels c on c.id=p.channel where p.id=target_id)
      when 'comment' then (select c.community from kindredly.comments cm join kindredly.posts p on p.id=cm.post join kindredly.channels c on c.id=p.channel where cm.id=target_id)
      when 'channelMessage' then (select c.community from kindredly.messages m join kindredly.channels c on c.id=m.channel where m.id=target_id) end;
    perform kindredly.rate(actor,'reports',20,3600);
    insert into kindredly.reports(id,reporter,target_kind,target,community,reason,notes) values(
      id_value,actor,category,target_id,context,data->>'reason',coalesce(data->>'notes',''));
when 'report.resolve' then
    select r.community into context from kindredly.reports r where r.id=id_value and r.status='Open' for update;
    perform kindredly.assert_allowed(found and kindredly.permits(context,actor,'Moderate') and data->>'status' in ('Resolved','Dismissed'),
      'This case is unavailable.');
    update kindredly.reports set status=data->>'status',resolved_at=now() where id=id_value;
    insert into kindredly.audit(community,actor,action,target) values(context,actor,'Resolved report',id_value);
else return false;
end case;
return true;
end $$;

-- Approved content tells its author, and an approved announcement reaches its subscribers.
create function kindredly.after_post_approval()
returns trigger language plpgsql set search_path='' as $$
declare room kindredly.channels; listener uuid;
begin
    select * into room from kindredly.channels where id=new.channel;
    perform kindredly.notice(new.author,null,'Communities','Your post was approved','post',new.id,'post-approved:'||new.id||':'||new.revision);
    if room.kind='Announcements' then
        for listener in select p.account from kindredly.channel_preferences p where p.channel=new.channel and p.subscribed
            and p.account<>new.author and not exists(select from kindredly.community_preferences c
                where c.community=room.community and c.account=p.account and c.muted)
        loop perform kindredly.notice(listener,new.author,'Communities','published an announcement','post',new.id,'announcement:'||new.id); end loop;
    end if;
    return null;
end $$;
create trigger kindredly_post_approved after update of approval on kindredly.posts
  for each row when (old.approval='pending' and new.approval='approved') execute function kindredly.after_post_approval();

create function public.kindredly_sessions(p_user uuid,p_session uuid,p_request jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid; action text:=p_request->>'action';
begin
    actor:=kindredly.ensure_account(p_user);
    perform kindredly.rate(actor,'sessions',30,60);
    if action='revoke' then
        delete from auth.sessions s where s.id=(p_request->>'id')::uuid and s.user_id=p_user and s.id is distinct from p_session;
        perform kindredly.assert_allowed(found,'This session already ended.');
    elsif action='revokeOthers' then
        delete from auth.sessions s where s.user_id=p_user and s.id is distinct from p_session;
    elsif action<>'list' then raise exception using errcode='K4220',message='Invalid session request.';
    end if;
    return jsonb_build_object('sessions',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'agent',coalesce(left(s.user_agent,200),''),
        'createdAt',s.created_at,'lastUsed',greatest(s.created_at,coalesce(s.updated_at,s.created_at)),'current',s.id=p_session)
        order by s.id is not distinct from p_session desc,s.updated_at desc nulls last) from auth.sessions s where s.user_id=p_user
        and (s.not_after is null or s.not_after>now())),'[]'));
end $$;

-- A signed-out or revoked session stops working immediately instead of when its access token expires.
create function public.kindredly_session_active(p_user uuid,p_session uuid)
returns boolean language sql stable security definer set search_path='' as $$
    select exists(select from auth.sessions s where s.id=p_session and s.user_id=p_user and (s.not_after is null or s.not_after>now()))
$$;

create function public.kindredly_audio_subject(p_subject text,p_community uuid,p_channel uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare login uuid; access jsonb;
begin
    select i.user_id into login from auth.identities i where i.provider='apple' and i.provider_id=p_subject;
    perform kindredly.assert_allowed(login is not null and kindredly.account_for(login) is not null,'Audio access was denied.');
    access:=public.kindredly_audio(login,p_channel);
    perform kindredly.assert_allowed((access->>'community')::uuid=p_community,'Audio access was denied.');
    return access || jsonb_build_object('name',(select coalesce(nullif(name,''),'Member') from kindredly.profiles where id=(access->>'identity')::uuid));
end $$;

-- Platform operators act on reports that belong to no community. Run these from the SQL editor.
create function kindredly.platform_set_status(subject uuid,next_status text,why text)
returns void language plpgsql set search_path='' as $$
begin
    perform kindredly.assert_allowed(next_status in ('active','suspended'),'Choose active or suspended.');
    update kindredly.accounts set status=next_status where id=subject and status in ('active','suspended');
    perform kindredly.assert_allowed(found,'This account cannot change status.');
    insert into kindredly.account_actions(account,action,reason) values(subject,case next_status when 'active' then 'restore' else 'suspend' end,why);
    if next_status='suspended' then perform kindredly.end_sessions(subject); end if;
end $$;

create function kindredly.end_sessions(subject uuid)
returns void language sql security definer set search_path='' as $$
    delete from auth.sessions s using kindredly.accounts a where a.id=subject and s.user_id=a.auth_id
$$;

create function kindredly.platform_remove(content kindredly.target_kind,content_id uuid,why text)
returns void language plpgsql set search_path='' as $$
declare owner_id uuid;
begin
    case content
    when 'post' then update kindredly.posts set deleted_at=now(),locked=true where id=content_id and deleted_at is null returning author into owner_id;
    when 'comment' then update kindredly.comments set deleted_at=now(),body='' where id=content_id and deleted_at is null returning author into owner_id;
    when 'message','channelMessage' then update kindredly.messages set deleted_at=now() where id=content_id and deleted_at is null returning author into owner_id;
    when 'community' then update kindredly.communities set deleted_at=now(),revision=revision+1 where id=content_id and deleted_at is null returning owner into owner_id;
    else raise exception using errcode='K4220',message='This content cannot be removed here.';
    end case;
    perform kindredly.assert_allowed(owner_id is not null,'This content is already unavailable.');
    insert into kindredly.account_actions(account,action,target_kind,target,reason) values(owner_id,'remove content',content,content_id,why);
    update kindredly.reports set status='Resolved',resolved_at=now() where target=content_id and status='Open';
end $$;

create view kindredly.platform_reports with (security_invoker=true) as
    select r.id,r.created_at,r.reason,r.notes,r.status,r.target_kind,r.target,r.reporter,h.handle as reporter_handle
    from kindredly.reports r left join kindredly.handles h on h.account=r.reporter and h.current
    where r.community is null order by r.created_at;
revoke all on kindredly.platform_reports from public, anon, authenticated;
grant select on kindredly.platform_reports to service_role;

revoke all on function public.kindredly_sessions(uuid,uuid,jsonb),public.kindredly_session_active(uuid,uuid),
  public.kindredly_audio_subject(text,uuid,uuid) from public, anon, authenticated;
grant execute on function public.kindredly_sessions(uuid,uuid,jsonb),public.kindredly_session_active(uuid,uuid),
  public.kindredly_audio_subject(text,uuid,uuid) to service_role;
revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on function kindredly.storage_upload_allowed(text),kindredly.realtime_access(text) to authenticated;
grant execute on all functions in schema kindredly to service_role;
revoke execute on function kindredly.platform_set_status(uuid,text,text),kindredly.platform_remove(kindredly.target_kind,uuid,text),
  kindredly.end_sessions(uuid) from service_role;
