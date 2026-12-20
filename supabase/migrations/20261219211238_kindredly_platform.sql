insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values
    ('kindredly-media','kindredly-media',false,50000000,array[
      'image/jpeg','image/png','image/heic','image/heif','image/gif','image/webp','video/mp4','video/quicktime','application/pdf','text/plain']),
    ('kindredly-exports','kindredly-exports',false,50000000,array['application/json'])
on conflict(id) do nothing;

create function kindredly.storage_upload_allowed(object_path text)
returns boolean language sql stable security definer set search_path='' as $$
  select exists(select from kindredly.media m where m.path=object_path and m.owner=kindredly.account_for(auth.uid())
     and m.state='pending' and m.created_at>now()-interval '24 hours')
$$;
grant usage on schema kindredly to authenticated;
revoke execute on function kindredly.storage_upload_allowed(text) from public, anon;
grant execute on function kindredly.storage_upload_allowed(text) to authenticated;
create policy kindredly_media_upload on storage.objects for insert to authenticated
  with check(bucket_id='kindredly-media' and kindredly.storage_upload_allowed(name));

create function public.kindredly_media(p_user uuid,p_request jsonb)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid; key uuid; asset kindredly.media; action text; marked boolean;
begin
    actor:=kindredly.ensure_account(p_user); key:=(p_request->>'id')::uuid; action:=p_request->>'action';
    perform kindredly.rate(actor,'media-'||action,case when action='resolve' then 250 else 80 end,60);
    if action='reserve' then
      insert into kindredly.media(id,owner,path,filename,content_type,mime,bytes)
        values(key,actor,actor||'/'||key,p_request->>'filename',p_request->>'contentType',p_request->>'mime',(p_request->>'bytes')::bigint)
        on conflict(id) do nothing;
      select * into asset from kindredly.media where id=key and owner=actor;
      perform kindredly.assert_allowed(found and asset.mime=p_request->>'mime' and asset.bytes=(p_request->>'bytes')::bigint
        and asset.state in ('pending','ready'),'Media identifier is unavailable.');
    elsif action in ('inspect','finish','reject') then
      select * into asset from kindredly.media where id=key and owner=actor for update;
      perform kindredly.assert_allowed(found,'This upload is unavailable.');
      if action='finish' and asset.state='pending' then
        perform kindredly.assert_allowed(exists(select from storage.objects o
          where bucket_id='kindredly-media' and name=asset.path
           and (o.metadata->>'size')::bigint=asset.bytes and o.metadata->>'mimetype'=asset.mime),'Upload metadata did not match.');
        update kindredly.media set state='ready',ready_at=now() where id=key returning * into asset;
      elsif action='reject' and asset.state='pending' then
        update kindredly.media set state='removing' where id=key returning * into asset;
        insert into kindredly.jobs(account,kind,subject) values(actor,'media_cleanup',key) on conflict do nothing;
      end if;
    elsif action='resolve' then
      perform kindredly.assert_allowed(kindredly.media_access(key,actor),'This attachment is unavailable.');
      select * into asset from kindredly.media where id=key;
    else raise exception using errcode='K4220',message='Invalid media operation.';
    end if;
    return jsonb_build_object('path',asset.path,'state',asset.state,'mime',asset.mime,'bytes',asset.bytes,'id',asset.id);
end $$;

create function kindredly.realtime_access(topic_name text)
returns boolean language plpgsql stable security definer set search_path='' as $$
declare actor uuid; key uuid; kind text;
begin
  actor:=kindredly.account_for(auth.uid());
  if actor is null or topic_name !~ '^kindredly:(account|chat|channel):[0-9a-fA-F-]{36}$' then return false; end if;
  kind:=split_part(topic_name,':',2);
  begin key:=split_part(topic_name,':',3)::uuid; exception when invalid_text_representation then return false; end;
  return case kind when 'account' then key=actor when 'chat' then kindredly.chat_access(key,actor)
    when 'channel' then kindredly.channel_access(key,actor) else false end;
end $$;
revoke all on function kindredly.realtime_access(text) from public, anon;
grant execute on function kindredly.realtime_access(text) to authenticated;
create policy kindredly_private_broadcast on realtime.messages for select to authenticated using(
    extension='broadcast' and kindredly.realtime_access((select realtime.topic())));

create function kindredly.emit(scope text,key uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
    if key is not null then perform realtime.send('{}'::jsonb,'changed','kindredly:'||scope||':'||key,true); end if;
end $$;

create function kindredly.broadcast_change()
returns trigger language plpgsql security definer set search_path='' as $$
declare row_json jsonb; field text;
begin
    row_json:=case when TG_OP='DELETE' then to_jsonb(old) else to_jsonb(new) end;
    for i in 0..TG_NARGS-1 loop
        field:=split_part(TG_ARGV[i],':',2);
        perform kindredly.emit(split_part(TG_ARGV[i],':',1),(row_json->>field)::uuid);
    end loop;
    return null;
end $$;
create trigger kindredly_notice_broadcast after insert or update on kindredly.notifications
  for each row execute function kindredly.broadcast_change('account:recipient');
create trigger kindredly_contact_broadcast after insert or update or delete on kindredly.contacts
  for each row execute function kindredly.broadcast_change('account:source','account:destination');
create trigger kindredly_chat_broadcast after insert or update or delete on kindredly.messages
  for each row execute function kindredly.broadcast_change('chat:conversation','channel:channel');
create trigger kindredly_participant_broadcast after insert or update or delete on kindredly.participants
  for each row execute function kindredly.broadcast_change('chat:conversation','account:account');
create trigger kindredly_group_invite_broadcast after insert or update or delete on kindredly.group_invites
  for each row execute function kindredly.broadcast_change('account:account');
create trigger kindredly_post_broadcast after insert or update or delete on kindredly.posts
  for each row execute function kindredly.broadcast_change('channel:channel','account:author');
create trigger kindredly_membership_broadcast after insert or update or delete on kindredly.members
  for each row execute function kindredly.broadcast_change('account:account');
create trigger kindredly_roles_broadcast after insert or update or delete on kindredly.role_assignments
  for each row execute function kindredly.broadcast_change('account:account');
create trigger kindredly_enforcement_broadcast after insert or update or delete on kindredly.enforcement
  for each row execute function kindredly.broadcast_change('account:account');
create trigger kindredly_channel_broadcast after insert or update or delete on kindredly.channels
  for each row execute function kindredly.broadcast_change('channel:id');
create trigger kindredly_space_broadcast after update on kindredly.communities
  for each row execute function kindredly.broadcast_change('account:owner');

create function kindredly.content_broadcast()
returns trigger language plpgsql security definer set search_path='' as $$
declare v jsonb; post_id uuid; post_row kindredly.posts; message_row kindredly.messages;
begin
    v:=case when TG_OP='DELETE' then to_jsonb(old) else to_jsonb(new) end;
    post_id:=(v->>'post')::uuid;
    if post_id is null and v->>'comment' is not null then
        select post into post_id from kindredly.comments where id=(v->>'comment')::uuid;
    end if;
    if post_id is not null then
        select * into post_row from kindredly.posts where id=post_id;
        perform kindredly.emit('channel',post_row.channel);
        perform kindredly.emit('account',post_row.author);
    end if;
    if v->>'message' is not null then
        select * into message_row from kindredly.messages where id=(v->>'message')::uuid;
        perform kindredly.emit('chat',message_row.conversation);
        perform kindredly.emit('channel',message_row.channel);
    end if;
    return null;
end $$;
create trigger kindredly_reaction_broadcast after insert or delete on kindredly.reactions for each row execute function kindredly.content_broadcast();
create trigger kindredly_comment_broadcast after insert or update on kindredly.comments for each row execute function kindredly.content_broadcast();
create trigger kindredly_ballot_broadcast after insert or delete on kindredly.ballots for each row execute function kindredly.content_broadcast();

create function public.kindredly_signal(p_user uuid,p_request jsonb)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid; key uuid; label text;
begin
    actor:=kindredly.ensure_account(p_user);
    key:=(p_request->>'id')::uuid; label:=p_request->>'scope';
    perform kindredly.rate(actor,'typing',40,60);
    perform kindredly.assert_allowed(
      (label='chat' and kindredly.chat_access(key,actor)) or (label='channel' and kindredly.channel_access(key,actor,'Publish')),
      'Typing is unavailable.');
    perform realtime.send(jsonb_build_object('actor',actor,'active',coalesce((p_request->>'active')::boolean,false)),
        'typing','kindredly:'||label||':'||key,true);
    return '{}'::jsonb;
end $$;

create function public.kindredly_audio(p_user uuid,p_channel uuid)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid; room kindredly.channels;
begin
    actor:=kindredly.ensure_account(p_user);
    select * into room from kindredly.channels where id=p_channel and kind in ('Voice','Stage') and deleted_at is null;
    perform kindredly.assert_allowed(found and kindredly.channel_access(room.id,actor,'Join audio'),'Audio access was denied.');
    return jsonb_build_object('identity',actor,'channel',room.id,'community',room.community,
      'kind',lower(room.kind::text),'connect',true,'speak',kindredly.channel_access(room.id,actor,'Speak'),
      'moderate',kindredly.channel_access(room.id,actor,'Moderate'));
end $$;

create function public.kindredly_handle(p_user uuid,p_handle text)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid;
begin
    actor:=kindredly.ensure_account(p_user);
    perform kindredly.rate(actor,'handles',60,60);
    return jsonb_build_object('available',p_handle ~ '^[a-z0-9_]{3,24}$' and not exists(
      select from kindredly.handles where handle=p_handle and account<>actor));
end $$;

create function public.kindredly_account_job(p_user uuid,p_kind text)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid; task kindredly.jobs;
begin
    actor:=kindredly.ensure_account(p_user);
    perform kindredly.assert_allowed(p_kind in ('status','export','delete'),'Invalid data request.');
    if p_kind='status' then
        select * into task from kindredly.jobs where account=actor and kind='export' order by created_at desc limit 1;
    else
        perform kindredly.rate(actor,'account-job',5,3600);
        insert into kindredly.jobs(account,kind) values(actor,p_kind) on conflict do nothing returning * into task;
        if task.id is null then select * into task from kindredly.jobs where account=actor and kind=p_kind
          and status in ('queued','running','retry') order by created_at desc limit 1; end if;
        if p_kind='delete' then update kindredly.accounts set status='deleting' where id=actor and status='active'; end if;
    end if;
    return jsonb_build_object('id',task.id,'status',task.status,'path',case
       when task.status='done' and task.kind='export' then actor||'/'||task.id||'.json' end);
end $$;

create function public.kindredly_claim_jobs(p_limit integer default 5)
returns jsonb language sql set search_path='' as $$
    with ready as (
      select id from kindredly.jobs where (status in ('queued','retry') and available_at<=now())
          or (status='running' and lease_until<=now())
        order by available_at,id limit least(greatest(p_limit,1),20) for update skip locked
    ), leased as (
      update kindredly.jobs j set status='running',attempts=j.attempts+1,lease=gen_random_uuid(),
          lease_until=now()+interval '8 minutes' from ready where ready.id=j.id returning j.*
    )
    select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'kind',l.kind,'account',l.account,
        'authID',a.auth_id,'subject',l.subject,'lease',l.lease,'attempts',l.attempts,
        'path',(select path from kindredly.media where id=l.subject))) ,'[]')
    from leased l left join kindredly.accounts a on a.id=l.account
$$;

create function public.kindredly_finish_job(p_id uuid,p_lease uuid,p_ok boolean)
returns void language plpgsql set search_path='' as $$
begin
  update kindredly.jobs set status=case when p_ok then 'done' when attempts>=8 then 'failed' else 'retry' end,
    available_at=now()+make_interval(secs=>least(86400,30*(2^least(attempts,11))::integer)),
    completed_at=case when p_ok or attempts>=8 then now() end,lease=null,lease_until=null
    where id=p_id and lease=p_lease and status='running';
end $$;

create function public.kindredly_export(p_id uuid,p_lease uuid)
returns jsonb language plpgsql set search_path='' as $$
declare account_id uuid;
begin
    select account into account_id from kindredly.jobs where id=p_id and lease=p_lease and kind='export' and lease_until>now();
    perform kindredly.assert_allowed(found and kindredly.active(account_id),'Export is unavailable.');
    return jsonb_build_object('profile',kindredly.profile_json(account_id,account_id),
      'settings',(select to_jsonb(x) from kindredly.private_settings x where account=account_id),
      'preferences',(select to_jsonb(x) from kindredly.preferences x where account=account_id),
      'relationships',(select coalesce(jsonb_agg(to_jsonb(x)),'[]') from kindredly.contacts x where account_id in (source,destination)),
      'posts',(select coalesce(jsonb_agg(kindredly.post_json(p.id,account_id,true)),'[]') from kindredly.posts p
        where author=account_id and kindredly.post_access(p.id,account_id)),
      'messages',(select coalesce(jsonb_agg(kindredly.message_json(m.id,account_id)),'[]') from kindredly.messages m
        where author=account_id and kindredly.message_access(m.id,account_id)),
      'comments',(select coalesce(jsonb_agg(to_jsonb(c)),'[]') from kindredly.comments c where author=account_id
        and kindredly.comment_access(c.id,account_id)),
      'drafts',(select coalesce(jsonb_agg(to_jsonb(x)),'[]') from kindredly.drafts x where account=account_id),
      'collections',(select coalesce(jsonb_agg(to_jsonb(x)),'[]') from kindredly.collections x where account=account_id),
      'saved',(select coalesce(jsonb_agg(post),'[]') from kindredly.bookmarks where account=account_id and kindredly.post_access(post,account_id)),
      'memberships',(select coalesce(jsonb_agg(to_jsonb(x)),'[]') from kindredly.members x where account=account_id),
      'blocked',(select coalesce(jsonb_agg(target),'[]') from kindredly.blocks where account=account_id),
      'muted',(select coalesce(jsonb_agg(target),'[]') from kindredly.mutes where account=account_id),
      'media',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'filename',filename,'contentType',content_type,'size',bytes)),'[]')
        from kindredly.media where owner=account_id and state='ready'));
end $$;

create function public.kindredly_delete_data(p_id uuid,p_lease uuid)
returns void language plpgsql set search_path='' as $$
declare account_id uuid; row_value record; replacement uuid; removed_doc uuid;
begin
    select account into account_id from kindredly.jobs where id=p_id and lease=p_lease and kind='delete' and lease_until>now() for update;
    perform kindredly.assert_allowed(found,'Deletion job is unavailable.');
    for row_value in select id from kindredly.communities where owner=account_id and deleted_at is null order by id for update loop
        select m.account into replacement from kindredly.members m where community=row_value.id and account<>account_id
          and kindredly.active(account) and not kindredly.restricted(row_value.id,account,'ban') order by joined_at,account limit 1;
        if replacement is null then update kindredly.communities set deleted_at=now() where id=row_value.id;
        else update kindredly.communities set owner=replacement,revision=revision+1 where id=row_value.id; end if;
    end loop;
    for row_value in select id,is_group from kindredly.conversations where account_id in (owner,direct_low,direct_high)
      and deleted_at is null order by id for update loop
        select p.account into replacement from kindredly.participants p where conversation=row_value.id and account<>account_id
           and kindredly.active(account) order by joined_at,account limit 1;
        if not row_value.is_group or replacement is null then update kindredly.conversations set deleted_at=now() where id=row_value.id;
        else update kindredly.conversations set owner=replacement where id=row_value.id; end if;
    end loop;
    insert into kindredly.documents(owner,schema_version,blocks,body_text) values(account_id,1,'[]','') returning id into removed_doc;
    update kindredly.posts set deleted_at=coalesce(deleted_at,now()),title='',document=removed_doc,search=''::tsvector where author=account_id;
    update kindredly.messages set deleted_at=coalesce(deleted_at,now()),document=removed_doc,search=''::tsvector where author=account_id;
    update kindredly.comments set deleted_at=coalesce(deleted_at,now()),body='' where author=account_id;
    delete from kindredly.post_revisions r using kindredly.posts p where r.post=p.id and p.author=account_id;
    delete from kindredly.message_revisions r using kindredly.messages m where r.message=m.id and m.author=account_id;
    delete from kindredly.document_media d using kindredly.documents x where x.id=d.document and x.owner=account_id;
    update kindredly.documents set blocks='[]',body_text='' where owner=account_id;
    delete from kindredly.contacts where account_id in (source,destination);
    delete from kindredly.blocks where account_id in (account,target);
    delete from kindredly.mutes where account_id in (account,target);
    delete from kindredly.members where account=account_id;
    delete from kindredly.join_requests where account=account_id;
    delete from kindredly.participants where account=account_id;
    delete from kindredly.group_invites where account_id in (account,inviter);
    delete from kindredly.channel_preferences where account=account_id;
    delete from kindredly.community_preferences where account=account_id;
    delete from kindredly.reactions where account=account_id;
    delete from kindredly.ballots where account=account_id;
    delete from kindredly.rsvps where account=account_id;
    delete from kindredly.drafts where account=account_id;
    delete from kindredly.collections where account=account_id;
    delete from kindredly.bookmarks where account=account_id;
    delete from kindredly.notifications n where account_id in (recipient,n.actor);
    delete from kindredly.devices where account=account_id;
    delete from kindredly.profile_sections where account=account_id;
    delete from kindredly.profile_media where account=account_id;
    delete from kindredly.notification_preferences where account=account_id;
    delete from kindredly.presence where account=account_id;
    delete from kindredly.preferences where account=account_id;
    delete from kindredly.private_settings where account=account_id;
    delete from kindredly.mutations where actor=account_id;
    delete from kindredly.rate_windows where account=account_id;
    update kindredly.invites set revoked_at=coalesce(revoked_at,now()) where creator=account_id;
    update kindredly.reports set notes='' where reporter=account_id;
    delete from kindredly.handles where account=account_id;
    update kindredly.profiles set name='',bio='',interests='{}',links='{}',badges='{}',completed=false where id=account_id;
    update kindredly.media set state='removing' where owner=account_id and state<>'removing';
    insert into kindredly.jobs(account,kind,subject)
      select account_id,'media_cleanup',id from kindredly.media where owner=account_id and state='removing'
      on conflict do nothing;
    update kindredly.accounts set status='deleted',deleted_at=coalesce(deleted_at,now()) where id=account_id;
end $$;

create function kindredly.maintenance()
returns void language plpgsql security definer set search_path='' as $$
declare reminder record;
begin
    delete from kindredly.rate_windows where window_start<now()-interval '2 days';
    delete from kindredly.group_invites where expires_at<now()-interval '1 day';
    for reminder in select r.post,r.account from kindredly.rsvps r join kindredly.events e using(post)
      where r.reminder_at<=now() and r.reminded_at is null and r.status<>'Can''t go' and not e.cancelled and e.starts_at>now()
      limit 250 for update of r skip locked loop
        perform kindredly.notice(reminder.account,null,'Events','An event is starting soon','post',reminder.post,'reminder:'||reminder.post);
        update kindredly.rsvps set reminded_at=now() where post=reminder.post and account=reminder.account;
    end loop;
    with abandoned as (
      select m.id from kindredly.media m where m.created_at<now()-interval '7 days' and
        (m.state='pending' or (m.state='ready' and m.ready_at<now()-interval '7 days'
        and not exists(select from kindredly.document_media where asset=m.id)
        and not exists(select from kindredly.profile_media where media=m.id)
        and not exists(select from kindredly.community_appearance where m.id in(image,banner))
        and not exists(select from kindredly.expressions where media=m.id)
        and not exists(select from kindredly.drafts d where d.account=m.owner and lower(d.payload::text) like '%'||m.id||'%')))
      limit 250 for update skip locked
    ), marked as (update kindredly.media m set state='removing' from abandoned where m.id=abandoned.id returning m.id,m.owner)
    insert into kindredly.jobs(account,kind,subject) select owner,'media_cleanup',id from marked on conflict do nothing;
end $$;

create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
select cron.schedule('kindredly-maintenance','* * * * *','select kindredly.maintenance()');

create function kindredly.kick_worker()
returns void language plpgsql security definer set search_path='' as $$
declare worker_url text; worker_secret text;
begin
    if not exists(select from kindredly.jobs where (status in ('queued','retry') and available_at<=now())
      or (status='running' and lease_until<=now())) then return; end if;
    select decrypted_secret into worker_url from vault.decrypted_secrets where name='kindredly_worker_url' limit 1;
    select decrypted_secret into worker_secret from vault.decrypted_secrets where name='kindredly_worker_token' limit 1;
    if worker_url is not null and worker_secret is not null then
       perform net.http_post(url:=worker_url,headers:=jsonb_build_object('Content-Type','application/json','X-Kindredly-Worker',worker_secret),
         body:='{}'::jsonb,timeout_milliseconds:=3000);
    end if;
end $$;
select cron.schedule('kindredly-job-dispatch','* * * * *','select kindredly.kick_worker()');

revoke all on function public.kindredly_media(uuid,jsonb),public.kindredly_signal(uuid,jsonb),public.kindredly_audio(uuid,uuid),
 public.kindredly_handle(uuid,text),public.kindredly_account_job(uuid,text),public.kindredly_claim_jobs(integer),
 public.kindredly_finish_job(uuid,uuid,boolean),public.kindredly_export(uuid,uuid),public.kindredly_delete_data(uuid,uuid)
 from public, anon, authenticated;
grant execute on function public.kindredly_media(uuid,jsonb),public.kindredly_signal(uuid,jsonb),public.kindredly_audio(uuid,uuid),
 public.kindredly_handle(uuid,text),public.kindredly_account_job(uuid,text),public.kindredly_claim_jobs(integer),
 public.kindredly_finish_job(uuid,uuid,boolean),public.kindredly_export(uuid,uuid),public.kindredly_delete_data(uuid,uuid)
 to service_role;
revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on function kindredly.storage_upload_allowed(text),kindredly.realtime_access(text) to authenticated;
grant execute on all functions in schema kindredly to service_role;
