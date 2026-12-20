-- Community and discussion broadcast scopes, scheduled aggregation, and optional push delivery.

create or replace function kindredly.realtime_access(topic_name text)
returns boolean language plpgsql stable security definer set search_path='' as $$
declare actor uuid; key uuid; kind text;
begin
  actor:=kindredly.account_for((select auth.uid()));
  if actor is null or topic_name is null or topic_name !~ '^kindredly:(account|chat|channel|community|post):[0-9a-f-]{36}$' then return false; end if;
  kind:=split_part(topic_name,':',2);
  begin key:=split_part(topic_name,':',3)::uuid; exception when invalid_text_representation then return false; end;
  return coalesce(case kind when 'account' then key=actor when 'chat' then kindredly.chat_access(key,actor)
    when 'channel' then kindredly.channel_access(key,actor) when 'community' then kindredly.member(key,actor)
    when 'post' then kindredly.post_access(key,actor) end,false);
end $$;

create trigger kindredly_space_members after insert or delete on kindredly.members
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_channels after insert or update or delete on kindredly.channels
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_overrides after insert or update or delete on kindredly.channel_overrides
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_categories after insert or update or delete on kindredly.categories
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_roles after insert or update or delete on kindredly.roles
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_settings after update on kindredly.communities
  for each row execute function kindredly.broadcast_change('community:id');
create trigger kindredly_space_expressions after insert or delete on kindredly.expressions
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_requests after insert or delete on kindredly.join_requests
  for each row execute function kindredly.broadcast_change('community:community','account:account');
create trigger kindredly_space_enforcement after insert or update on kindredly.enforcement
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_space_reports after insert or update on kindredly.reports
  for each row execute function kindredly.broadcast_change('community:community');
create trigger kindredly_post_scope after update on kindredly.posts
  for each row execute function kindredly.broadcast_change('post:id');
create trigger kindredly_chat_scope after update on kindredly.conversations
  for each row execute function kindredly.broadcast_change('chat:id');
create trigger kindredly_block_scope after insert or delete on kindredly.blocks
  for each row execute function kindredly.broadcast_change('account:account','account:target');

create or replace function kindredly.content_broadcast()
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
        perform kindredly.emit('post',post_row.id);
    end if;
    if v->>'message' is not null then
        select * into message_row from kindredly.messages where id=(v->>'message')::uuid;
        perform kindredly.emit('chat',message_row.conversation);
        perform kindredly.emit('channel',message_row.channel);
    end if;
    return null;
end $$;

create function kindredly.aggregate_metrics(target_day date)
returns void language sql set search_path='' as $$
    insert into kindredly.community_metrics(community,day,members,authors,posts,messages)
    select c.id,target_day,kindredly.member_count(c.id),
      (select count(*) from (select p.author from kindredly.posts p join kindredly.channels ch on ch.id=p.channel
          where ch.community=c.id and p.created_at>=target_day and p.created_at<target_day+1 and p.deleted_at is null and p.approval='approved'
        union select m.author from kindredly.messages m join kindredly.channels ch on ch.id=m.channel
          where ch.community=c.id and m.created_at>=target_day and m.created_at<target_day+1 and m.deleted_at is null and m.approval='approved') people),
      (select count(*) from kindredly.posts p join kindredly.channels ch on ch.id=p.channel
          where ch.community=c.id and p.created_at>=target_day and p.created_at<target_day+1 and p.deleted_at is null and p.approval='approved'),
      (select count(*) from kindredly.messages m join kindredly.channels ch on ch.id=m.channel
          where ch.community=c.id and m.created_at>=target_day and m.created_at<target_day+1 and m.deleted_at is null and m.approval='approved')
    from kindredly.communities c where c.deleted_at is null
    on conflict(community,day) do update set members=excluded.members,authors=excluded.authors,posts=excluded.posts,messages=excluded.messages
$$;
select cron.schedule('kindredly-metrics','7 * * * *',
    $$select kindredly.aggregate_metrics((now() at time zone 'utc')::date), kindredly.aggregate_metrics((now() at time zone 'utc')::date-1)$$);

create function kindredly.close_out()
returns void language plpgsql security definer set search_path='' as $$
declare ended record;
begin
    for ended in select p.post,p.block,x.author,x.channel from kindredly.polls p join kindredly.posts x on x.id=p.post
      where p.closes_at<=now() and p.closed_notice_at is null limit 200 for update of p skip locked loop
        update kindredly.polls set closed_notice_at=now() where post=ended.post and block=ended.block;
        perform kindredly.notice(ended.author,null,'Social','Your poll closed','post',ended.post,'poll-closed:'||ended.post||':'||ended.block);
        perform kindredly.emit('post',ended.post);
        perform kindredly.emit('channel',ended.channel);
    end loop;
    -- Restrictions are evaluated against the clock on every request. This only tells open apps to refresh.
    for ended in select account,community from kindredly.enforcement where kind='timeout' and revoked_at is null
      and ends_at<=now() and ends_at>now()-interval '90 seconds' loop
        perform kindredly.emit('account',ended.account);
    end loop;
    delete from kindredly.mutations where created_at<now()-interval '30 days';
    delete from kindredly.notifications where created_at<now()-interval '180 days';
    update kindredly.invites set revoked_at=now() where revoked_at is null and expires_at<now()-interval '30 days';
    insert into kindredly.jobs(account,kind,subject) select j.account,'export_cleanup',j.id from kindredly.jobs j
      where j.kind='export' and j.status='done' and j.completed_at<now()-make_interval(days=>(kindredly.setting('export_retention_days'))::text::integer)
      on conflict do nothing;
end $$;
select cron.schedule('kindredly-close-out','* * * * *','select kindredly.close_out()');

create function kindredly.queue_push()
returns trigger language plpgsql security definer set search_path='' as $$
begin
    if kindredly.setting('push_enabled')='true'::jsonb then
        insert into kindredly.delivery(notification,device,state) select new.id,d.id,'pending' from kindredly.devices d
          where d.account=new.recipient and d.push_token is not null on conflict do nothing;
    end if;
    return null;
end $$;
create trigger kindredly_notice_push after insert on kindredly.notifications for each row execute function kindredly.queue_push();

create function public.kindredly_claim_push(p_limit integer default 50)
returns jsonb language sql set search_path='' as $$
    with ready as (select notification,device from kindredly.delivery where state='pending' and (attempts=0 or updated_at<now()-interval '1 minute')
        order by updated_at limit least(greatest(p_limit,1),100) for update skip locked),
    taken as (update kindredly.delivery d set attempts=d.attempts+1,updated_at=now() from ready
        where d.notification=ready.notification and d.device=ready.device returning d.*)
    select coalesce(jsonb_agg(jsonb_build_object('notification',t.notification,'device',t.device,'token',v.push_token,
        'title',coalesce(nullif(p.name,''),'Kindredly'),'body',n.action,'targetKind',n.target_kind,'target',n.target,
        'visible',kindredly.visible_notice(n,n.recipient),
        'badge',(select count(*) from kindredly.notifications u where u.recipient=n.recipient and u.read_at is null))),'[]')
    from taken t join kindredly.devices v on v.id=t.device join kindredly.notifications n on n.id=t.notification
    left join kindredly.profiles p on p.id=n.actor
$$;
create function public.kindredly_finish_push(p_notification uuid,p_device uuid,p_state text)
returns void language plpgsql set search_path='' as $$
begin
    if p_state='unregistered' then update kindredly.devices set push_token=null where id=p_device; end if;
    update kindredly.delivery set updated_at=now(),state=case when p_state='delivered' then 'delivered'
        when p_state='retry' and attempts<5 then 'pending' else 'failed' end where notification=p_notification and device=p_device;
end $$;

create or replace function kindredly.kick_worker()
returns void language plpgsql security definer set search_path='' as $$
declare worker_url text; worker_secret text;
begin
    if not exists(select from kindredly.jobs where (status in ('queued','retry') and available_at<=now())
      or (status='running' and lease_until<=now())) and not exists(select from kindredly.delivery where state='pending') then return; end if;
    select decrypted_secret into worker_url from vault.decrypted_secrets where name='kindredly_worker_url' limit 1;
    select decrypted_secret into worker_secret from vault.decrypted_secrets where name='kindredly_worker_token' limit 1;
    if worker_url is not null and worker_secret is not null then
       perform net.http_post(url:=worker_url,headers:=jsonb_build_object('Content-Type','application/json','X-Kindredly-Worker',worker_secret),
         body:='{}'::jsonb,timeout_milliseconds:=3000);
    end if;
end $$;

-- Exports and deletions start right away. The scheduled dispatch remains the retry path.
create function kindredly.start_job()
returns trigger language plpgsql security definer set search_path='' as $$
begin
    perform kindredly.kick_worker();
    return null;
end $$;
create trigger kindredly_job_started after insert on kindredly.jobs for each row
  when (new.kind in ('export','delete')) execute function kindredly.start_job();

-- The worker proves it was called by the scheduler by checking the same Vault secret, so no second copy is stored elsewhere.
create function public.kindredly_worker_allowed(p_token text)
returns boolean language sql stable security definer set search_path='' as $$
    select coalesce(length(p_token)>=32 and exists(select from vault.decrypted_secrets where name='kindredly_worker_token'
        and extensions.digest(decrypted_secret,'sha256')=extensions.digest(p_token,'sha256')),false)
$$;

create function public.kindredly_forget_media(p_job uuid,p_lease uuid)
returns void language plpgsql set search_path='' as $$
declare target_asset uuid;
begin
    select subject into target_asset from kindredly.jobs where id=p_job and lease=p_lease and kind='media_cleanup' and lease_until>now();
    perform kindredly.assert_allowed(found,'Cleanup job is unavailable.');
    if not exists(select from kindredly.media where id=target_asset and state='removing') then return; end if;
    delete from kindredly.document_media d where d.asset=target_asset;
    delete from kindredly.profile_media where media=target_asset;
    delete from kindredly.expressions where media=target_asset;
    update kindredly.community_appearance set image=null where image=target_asset;
    update kindredly.community_appearance set banner=null where banner=target_asset;
    delete from kindredly.media where id=target_asset;
end $$;

revoke all on function public.kindredly_claim_push(integer),public.kindredly_finish_push(uuid,uuid,text),
  public.kindredly_worker_allowed(text),public.kindredly_forget_media(uuid,uuid) from public, anon, authenticated;
grant execute on function public.kindredly_claim_push(integer),public.kindredly_finish_push(uuid,uuid,text),
  public.kindredly_worker_allowed(text),public.kindredly_forget_media(uuid,uuid) to service_role;

revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on all functions in schema kindredly to service_role;
revoke execute on function kindredly.platform_set_status(uuid,text,text),kindredly.platform_remove(kindredly.target_kind,uuid,text),
  kindredly.end_sessions(uuid) from service_role;
grant execute on function kindredly.storage_upload_allowed(text),kindredly.storage_read_allowed(text),kindredly.realtime_access(text),
  kindredly.me(),kindredly.rls_profile(uuid),kindredly.rls_shell(uuid),kindredly.rls_unblocked(uuid,uuid),kindredly.rls_media(uuid),
  kindredly.rls_space(uuid),kindredly.rls_permits(uuid,kindredly.permission),kindredly.rls_role(uuid),
  kindredly.rls_channel(uuid,kindredly.permission),kindredly.rls_chat(uuid),kindredly.rls_post(uuid),kindredly.rls_post_review(uuid),
  kindredly.rls_comment(uuid),kindredly.rls_message(uuid),kindredly.rls_message_review(uuid),kindredly.rls_document(uuid),
  kindredly.rls_presence(uuid),kindredly.rls_notice(uuid) to authenticated;
