create function kindredly.assert_allowed(value boolean, reason text default 'Forbidden')
returns void language plpgsql immutable set search_path='' as $$
begin
    if value is distinct from true then raise exception using errcode='42501', message=reason; end if;
end $$;

create function kindredly.account_for(auth_user uuid)
returns uuid language sql stable set search_path='' as $$
    select id from kindredly.accounts where auth_id=auth_user and status='active'
$$;

create function kindredly.active(account_id uuid)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.accounts where id=account_id and status='active')
$$;

create function kindredly.ensure_account(auth_user uuid)
returns uuid language plpgsql set search_path='' as $$
declare actor uuid;
begin
    perform kindredly.assert_allowed(auth_user is not null and exists(select from auth.users u where u.id=auth_user
        and u.email_confirmed_at is not null and not u.is_anonymous), 'Verify your account first.');
    insert into kindredly.accounts(id,auth_id) values(auth_user, auth_user) on conflict(id) do nothing;
    actor := kindredly.account_for(auth_user);
    perform kindredly.assert_allowed(actor is not null,'This account is unavailable.');
    insert into kindredly.profiles(id) values(actor) on conflict do nothing;
    insert into kindredly.private_settings(account) values(actor) on conflict do nothing;
    insert into kindredly.preferences(account) values(actor) on conflict do nothing;
    insert into kindredly.presence(account) values(actor) on conflict do nothing;
    return actor;
end $$;

create function kindredly.blocked(a uuid,b uuid)
returns boolean language sql stable set search_path='' as $$
    select a<>b and exists(select from kindredly.blocks where (account=a and target=b) or (account=b and target=a))
$$;

create function kindredly.friends(a uuid,b uuid)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.contacts where kind='friend' and accepted
        and least(source,destination)=least(a,b) and greatest(source,destination)=greatest(a,b))
$$;

create function kindredly.follows(a uuid,b uuid)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.contacts where source=a and destination=b and kind='follow' and accepted)
$$;

create function kindredly.profile_shell(actor uuid, subject uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.active(actor) and not kindredly.blocked(actor,subject) and
        (actor=subject or (kindredly.active(subject) and exists(select from kindredly.profiles where id=subject and completed)))
$$;

create function kindredly.profile_full(actor uuid, subject uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.profile_shell(actor,subject) and
      (actor=subject or exists(select from kindredly.private_settings where account=subject and visibility='Everyone')
        or kindredly.friends(actor,subject) or kindredly.follows(actor,subject))
$$;

create function kindredly.accepts_contact(actor uuid, subject uuid)
returns boolean language sql stable set search_path='' as $$
    select actor<>subject and kindredly.profile_shell(actor,subject) and exists(
        select from kindredly.private_settings where account=subject and
          (contact='Everyone' or (contact='Friends only' and kindredly.friends(actor,subject))))
$$;

create function kindredly.rule_version(space uuid)
returns integer language sql stable set search_path='' as $$
    select coalesce(max(version),0) from kindredly.rules where community=space
$$;

create function kindredly.restricted(space uuid, actor uuid, restriction text)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.enforcement where account=actor and community=space and kind=restriction
        and revoked_at is null and (ends_at is null or ends_at>statement_timestamp()))
$$;

create function kindredly.member(space uuid, actor uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.active(actor) and exists(select from kindredly.communities c
        join kindredly.members m on m.community=c.id and m.account=actor
        where c.id=space and c.deleted_at is null)
      and not kindredly.restricted(space,actor,'ban')
$$;

create function kindredly.permits(space uuid, actor uuid, action kindredly.permission, room uuid default null)
returns boolean language plpgsql stable set search_path='' as $$
declare owner_id uuid;
begin
    if not kindredly.member(space,actor) then return false; end if;
    if room is not null and not exists(select from kindredly.channels where id=room and community=space and deleted_at is null)
    then return false; end if;
    select owner into owner_id from kindredly.communities where id=space;
    if owner_id=actor then return true; end if;
    if not exists(select from kindredly.rule_acceptances
        where account=actor and community=space and version=kindredly.rule_version(space))
    then return false; end if;
    if action in ('Publish','Publish announcements','Vote','Join audio','Speak')
        and kindredly.restricted(space,actor,'timeout') then return false; end if;
    if room is not null and exists(select from kindredly.channel_overrides o
        join kindredly.role_assignments a on a.community=o.community and a.role=o.role and a.account=actor
        where o.channel=room and o.permission=action and not o.allowed)
    then return false; end if;
    if room is not null and exists(select from kindredly.channel_overrides o
        join kindredly.role_assignments a on a.community=o.community and a.role=o.role and a.account=actor
        where o.channel=room and o.permission=action and o.allowed)
    then return true; end if;
    return action in ('View channel','Publish','Vote','Join audio','Speak') or exists(
        select from kindredly.role_assignments a join kindredly.role_permissions p on p.role=a.role
        where a.community=space and a.account=actor and p.permission=action);
end $$;

create function kindredly.channel_access(channel_id uuid, actor uuid, action kindredly.permission default 'View channel')
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.channels c where id=channel_id and deleted_at is null
      and kindredly.permits(c.community,actor,'View channel',c.id)
      and (action='View channel' or kindredly.permits(c.community,actor,action,c.id)))
$$;

create function kindredly.mod_rank(space uuid, subject uuid)
returns integer language sql stable set search_path='' as $$
    select case when exists(select from kindredly.communities where id=space and owner=subject) then -1
        else coalesce((select min(position) from kindredly.role_assignments a
            join kindredly.roles r on r.id=a.role where a.account=subject and a.community=space),2147483647) end
$$;

create function kindredly.discover_space(actor uuid, space uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.active(actor) and exists(select from kindredly.communities c
      where id=space and deleted_at is null and not kindredly.blocked(actor,c.owner)
      and (c.public or kindredly.member(space,actor) or exists(
          select from kindredly.join_requests j where j.community=space and j.account=actor)))
$$;

create function kindredly.chat_access(chat uuid, actor uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.active(actor) and exists(select from kindredly.conversations c
       join kindredly.participants p on p.conversation=c.id and p.account=actor
       where c.id=chat and c.deleted_at is null
       and (c.is_group or (kindredly.active(case when c.direct_low=actor then c.direct_high else c.direct_low end)
          and not kindredly.blocked(c.direct_low,c.direct_high))))
$$;

create function kindredly.post_access(post_id uuid,actor uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.active(actor) and exists(select from kindredly.posts p where id=post_id and deleted_at is null
      and kindredly.active(p.author) and not kindredly.blocked(actor,p.author)
      and case when p.channel is not null then
          kindredly.channel_access(p.channel,actor) and
          (p.approval='approved' or p.author=actor or kindredly.channel_access(p.channel,actor,'Moderate'))
        else p.author=actor or (kindredly.profile_full(actor,p.author) and
          (p.audience='Public' or (p.audience='Followers' and kindredly.follows(actor,p.author))
            or (p.audience='Friends' and kindredly.friends(actor,p.author))))
        end)
$$;

create function kindredly.comment_access(comment_id uuid,actor uuid,include_deleted boolean default false)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.comments c where id=comment_id and (include_deleted or deleted_at is null)
        and not kindredly.blocked(actor,c.author) and kindredly.post_access(c.post,actor))
$$;

create function kindredly.message_access(message_id uuid,actor uuid,include_deleted boolean default false)
returns boolean language sql stable set search_path='' as $$
    select exists(select from kindredly.messages m where id=message_id and (include_deleted or deleted_at is null)
        and (m.deleted_at is not null or kindredly.active(m.author)) and not kindredly.blocked(actor,m.author)
        and case when m.conversation is not null then kindredly.chat_access(m.conversation,actor)
            else kindredly.channel_access(m.channel,actor) and
              (m.approval='approved' or m.author=actor or kindredly.channel_access(m.channel,actor,'Moderate')) end)
$$;

create function kindredly.target_access(actor uuid, kind kindredly.target_kind, target_id uuid)
returns boolean language sql stable set search_path='' as $$
    select case kind
      when 'person' then kindredly.profile_shell(actor,target_id)
      when 'post' then kindredly.post_access(target_id,actor)
      when 'comment' then kindredly.comment_access(target_id,actor)
      when 'conversation' then kindredly.chat_access(target_id,actor)
      when 'community' then kindredly.discover_space(actor,target_id)
      else kindredly.message_access(target_id,actor) end
$$;

create function kindredly.media_access(asset_id uuid,actor uuid)
returns boolean language sql stable set search_path='' as $$
    select kindredly.active(actor) and exists(select from kindredly.media a where a.id=asset_id and a.state='ready'
      and (a.owner=actor
        or exists(select from kindredly.profile_media pm where pm.media=a.id and kindredly.profile_full(actor,pm.account))
        or exists(select from kindredly.community_appearance ca where a.id in (ca.image,ca.banner) and kindredly.discover_space(actor,ca.community))
        or exists(select from kindredly.expressions e where e.media=a.id and kindredly.permits(e.community,actor,'View channel'))
        or exists(select from kindredly.document_media dm join kindredly.posts p on p.document=dm.document
                where dm.asset=a.id and kindredly.post_access(p.id,actor))
        or exists(select from kindredly.document_media dm join kindredly.messages m on m.document=dm.document
                where dm.asset=a.id and kindredly.message_access(m.id,actor))
        or exists(select from kindredly.document_media dm join kindredly.post_revisions r on r.document=dm.document
                join kindredly.posts p on p.id=r.post
                where dm.asset=a.id and kindredly.post_access(p.id,actor)
                and (p.author=actor or kindredly.channel_access(p.channel,actor,'Moderate')))
      ))
$$;

create function kindredly.rate(actor uuid, operation_name text, cap integer, bucket_seconds integer)
returns void language plpgsql set search_path='' as $$
declare hits integer;
begin
    insert into kindredly.rate_windows(account,operation,window_start,used)
    values(actor,operation_name,to_timestamp(floor(extract(epoch from clock_timestamp())/bucket_seconds)*bucket_seconds),1)
    on conflict(account,operation,window_start) do update set used=kindredly.rate_windows.used+1
    returning used into hits;
    if hits>cap then raise exception using errcode='K4290', message='Please wait before trying again.'; end if;
end $$;

create function kindredly.notice(
    recipient_id uuid, actor_id uuid, category_value kindredly.notice_category, action_value text,
    target_type kindredly.target_kind, target_id uuid, dedupe text
) returns void language plpgsql set search_path='' as $$
begin
    if recipient_id=actor_id or not kindredly.active(recipient_id)
       or (actor_id is not null and (kindredly.blocked(recipient_id,actor_id) or exists(
         select from kindredly.mutes where account=recipient_id and target=actor_id)))
       or exists(select from kindredly.notification_preferences where account=recipient_id
            and category=category_value and not enabled)
       or (target_id is not null and not kindredly.target_access(recipient_id,target_type,target_id))
    then return; end if;
    insert into kindredly.notifications(recipient,actor,category,action,target_kind,target,key)
    values(recipient_id,actor_id,category_value,action_value,target_type,target_id,dedupe)
    on conflict(recipient,key) do nothing;
end $$;

create function kindredly.visible_notice(n kindredly.notifications,actor uuid)
returns boolean language sql stable set search_path='' as $$
    select n.recipient=actor and kindredly.active(actor)
      and (n.actor is null or (kindredly.active(n.actor) and not kindredly.blocked(actor,n.actor)
             and not exists(select from kindredly.mutes where account=actor and target=n.actor)))
      and not exists(select from kindredly.notification_preferences np where np.account=actor and np.category=n.category and not np.enabled)
      and (n.target is null or kindredly.target_access(actor,n.target_kind,n.target))
$$;

revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on all functions in schema kindredly to service_role;
grant select on auth.users to service_role;
