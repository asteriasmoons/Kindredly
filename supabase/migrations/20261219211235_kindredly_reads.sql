create function kindredly.uuid_map(doc jsonb)
returns jsonb language sql immutable set search_path='' as $$
    select coalesce(jsonb_agg(item.value order by pair.key,item.position),'[]')
    from jsonb_each(coalesce(doc,'{}')) pair
    cross join lateral (values (0,to_jsonb(pair.key)),(1,pair.value)) item(position,value)
$$;

create function kindredly.media_json(asset_id uuid)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('id',id,'filename',filename,'contentType',content_type,'caption','','altText','')
    from kindredly.media where id=asset_id and state='ready'
$$;

create function kindredly.profile_json(subject uuid,actor uuid)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('id',p.id,'name',p.name,'handle',coalesce(h.handle,''),
        'avatar',p.avatar,'palette',p.palette,'bio',case when access.full then p.bio else '' end,
        'interests',case when access.full then to_jsonb(p.interests) else '[]' end,
        'links',case when access.full then to_jsonb(p.links) else '[]' end,
        'badges',case when access.full then to_jsonb(p.badges) else '[]' end,
        'visibility',v.visibility,'contact',v.contact,
        'presence',case when access.presence then coalesce(s.state,'Invisible') else 'Invisible' end,
        'lastActive',case when access.presence then coalesce(s.last_active,'2001-01-01 UTC') else '2001-01-01 UTC' end,
        'showPresence',access.presence,
        'avatarMedia',case when access.full then kindredly.media_json((select media from kindredly.profile_media where account=p.id and position='avatar')) end,
        'bannerMedia',case when access.full then kindredly.media_json((select media from kindredly.profile_media where account=p.id and position='banner')) end)
    from kindredly.profiles p join kindredly.private_settings v on v.account=p.id
    left join kindredly.presence s on s.account=p.id
    left join kindredly.handles h on h.account=p.id and h.current
    cross join lateral (select kindredly.profile_full(actor,p.id) as full,
        case when actor=p.id then v.show_presence
            else kindredly.profile_full(actor,p.id) and v.show_presence and coalesce(s.state<>'Invisible' and s.last_active>now()-interval '3 minutes',false)
        end as presence) access
    where p.id=subject and (kindredly.profile_shell(actor,subject)
      or exists(select from kindredly.blocks where account=actor and target=subject))
$$;

create function kindredly.document_json(document_id uuid)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('schemaVersion',schema_version,'blocks',blocks) from kindredly.documents where id=document_id
$$;

create function kindredly.post_json(post_id uuid,actor uuid,include_history boolean)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('id',p.id,'author',p.author,'scope',case when c.id is not null then
      jsonb_build_object('channel',c.id,'community',c.community) end,
      'document',kindredly.document_json(p.document),'title',p.title,'audience',p.audience,
      'original',case when kindredly.post_access(p.original,actor) then p.original end,
      'tags',coalesce((select jsonb_agg(tag order by tag) from kindredly.post_topics where post=p.id),'[]'),
      'createdAt',p.created_at,'editedAt',p.edited_at,'revision',p.revision,
      'revisions',case when include_history and (p.author=actor or kindredly.channel_access(p.channel,actor,'Moderate'))
        then coalesce((select jsonb_agg(jsonb_build_object('id',r.revision,'title',r.title,'date',r.edited_at,
          'document',kindredly.document_json(r.document)) order by r.revision) from (
            select * from kindredly.post_revisions where post=p.id order by revision desc limit 25
          ) r),'[]') else '[]' end,
      'pinned',p.pinned,'locked',p.locked,'pendingApproval',p.approval='pending','deleted',false,
      'eventStart',e.starts_at,'eventZone',e.zone,'eventCancelled',coalesce(e.cancelled,false))
    from kindredly.posts p left join kindredly.channels c on c.id=p.channel
    left join kindredly.events e on e.post=p.id
    where p.id=post_id and kindredly.post_access(p.id,actor)
$$;

create function kindredly.message_json(message_id uuid,actor uuid)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('id',m.id,'author',m.author,
      'space',case when m.conversation is not null then jsonb_build_object('direct',jsonb_build_object('_0',m.conversation))
        else jsonb_build_object('channel',jsonb_build_object('_0',jsonb_build_object('community',c.community,'channel',c.id))) end,
      'document',case when m.deleted_at is null then kindredly.document_json(m.document)
        else jsonb_build_object('schemaVersion',1,'blocks','[]'::jsonb) end,
      'reply',case when kindredly.message_access(m.reply,actor) then m.reply end,'createdAt',m.created_at,'editedAt',m.edited_at,
      'deleted',m.deleted_at is not null,'pinned',m.pinned,'pendingApproval',m.approval='pending')
    from kindredly.messages m left join kindredly.channels c on c.id=m.channel
    where m.id=message_id and kindredly.message_access(m.id,actor,true)
$$;

create function kindredly.conversation_json(chat_id uuid,actor uuid)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('id',c.id,'owner',c.owner,'title',c.title,'icon',c.icon,'isGroup',c.is_group,'requestedBy',c.requested_by,
      'createdAt',c.created_at,'participants',coalesce((
        select jsonb_agg(account) from kindredly.participants p where conversation=c.id and not kindredly.blocked(actor,p.account)),'[]'),
      'archivedBy',coalesce((select jsonb_agg(account) from kindredly.participants
        where conversation=c.id and account=actor and archived_at is not null),'[]'),
      'mutedBy',coalesce((select jsonb_agg(account) from kindredly.participants
        where conversation=c.id and account=actor and muted),'[]'),
      'readAt',kindredly.uuid_map((select jsonb_object_agg(account,read_at) from kindredly.participants
        where conversation=c.id and read_at is not null and not kindredly.blocked(actor,account))))
    from kindredly.conversations c where c.id=chat_id and kindredly.chat_access(chat_id,actor)
$$;

create function kindredly.community_json(space uuid,actor uuid,detail boolean,invited boolean default false)
returns jsonb language plpgsql stable set search_path='' as $$
declare row_value kindredly.communities; look kindredly.community_appearance;
    member_access boolean; manager boolean; reviewer boolean; invites_access boolean;
begin
    if not invited and not kindredly.discover_space(actor,space) then return null; end if;
    select * into row_value from kindredly.communities where id=space and deleted_at is null;
    if not found then return null; end if;
    select * into look from kindredly.community_appearance where community=space;
    member_access := kindredly.permits(space,actor,'View channel');
    manager := kindredly.permits(space,actor,'Manage community');
    reviewer := kindredly.permits(space,actor,'Moderate');
    invites_access := kindredly.permits(space,actor,'Create invites');
    return jsonb_build_object('id',space,'owner',row_value.owner,'name',row_value.name,'about',row_value.about,
      'icon',coalesce(look.icon,'flower'),'palette',coalesce(look.palette,'Moss'),
      'image',case when not invited then kindredly.media_json(look.image) end,
      'banner',case when not invited then kindredly.media_json(look.banner) end,
      'isPublic',row_value.public,'approvalRequired',row_value.requires_approval,
      'capacity',row_value.capacity,'created',row_value.created_at,'rules',coalesce((
        select body from kindredly.rules where community=space order by version desc limit 1),''),
      'ruleVersion',kindredly.rule_version(space),'serverRevision',row_value.revision,
      'muted',coalesce((select muted from kindredly.community_preferences where community=space and account=actor),false),
      'members',coalesce((select jsonb_agg(jsonb_build_object('id',m.account,'joined',m.joined_at,
        'roles',coalesce((select jsonb_agg(role) from kindredly.role_assignments a where a.community=space and a.account=m.account),'[]'),
        'acceptedRules',coalesce((select max(version) from kindredly.rule_acceptances r where r.community=space and r.account=m.account),0),
        'banned',kindredly.restricted(space,m.account,'ban'),'timeoutUntil',case when reviewer or m.account=actor then (
          select max(ends_at) from kindredly.enforcement x where x.community=space and x.account=m.account
            and x.kind='timeout' and x.revoked_at is null and x.ends_at>now()) end))
        from (select * from kindredly.members mm where mm.community=space
          and (mm.account=actor or (detail and member_access and not kindredly.blocked(actor,mm.account)
             and (reviewer or not kindredly.restricted(space,mm.account,'ban'))))
          order by (mm.account=actor) desc,mm.joined_at,mm.account limit 150) m),'[]'),
      'categories',case when detail and member_access then coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name)
        order by position,id) from kindredly.categories where community=space),'[]') else '[]' end,
      'channels',case when detail and member_access then coalesce((select jsonb_agg(jsonb_build_object(
        'id',c.id,'category',c.category,'name',c.name,'kind',c.kind,'topic',c.topic,'slowMode',c.slow_mode,
        'requiresApproval',c.requires_approval,
        'overrides',coalesce((select jsonb_agg(jsonb_build_object('role',o.role,'allow',o.grants,'deny',o.denials))
          from (select role,coalesce(jsonb_agg(permission) filter(where allowed),'[]') grants,
             coalesce(jsonb_agg(permission) filter(where not allowed),'[]') denials
           from kindredly.channel_overrides x where x.channel=c.id group by role) o),'[]'))
        order by c.position,c.id) from kindredly.channels c where c.community=space and c.deleted_at is null
         and (manager or kindredly.channel_access(c.id,actor))),'[]') else '[]' end,
      'roles',case when detail and member_access then coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'name',r.name,
        'permissions',coalesce((select jsonb_agg(permission) from kindredly.role_permissions p where p.role=r.id),'[]'))
        order by r.position) from kindredly.roles r where r.community=space),'[]') else '[]' end,
      'joinRequests',kindredly.uuid_map((select jsonb_object_agg(account,version) from kindredly.join_requests
        where community=space and (account=actor or (detail and reviewer)))),
      'joinRequestInvites',case when detail and reviewer then kindredly.uuid_map((select jsonb_object_agg(account,invite)
        from kindredly.join_requests where community=space and invite is not null)) else '[]' end,
      'keywords',case when manager then to_jsonb(row_value.keywords) else '[]' end,
      'expressions',case when detail and member_access then coalesce((select jsonb_agg(jsonb_build_object('id',id,
         'name',name,'kind',kind,'media',kindredly.media_json(media)) order by name)
        from kindredly.expressions where community=space),'[]') else '[]' end,
      'audit',case when detail and reviewer then coalesce((select jsonb_agg(jsonb_build_object('id',id,'actor',a.actor,
        'action',a.action,'detail',a.detail,'date',a.created_at) order by created_at desc,id desc)
        from (select * from kindredly.audit where community=space order by created_at desc,id desc limit 100) a),'[]') else '[]' end,
      'invites',case when detail and invites_access then coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'code',i.code,
        'expiresAt',i.expires_at,'limit',i.max_uses,'revoked',i.revoked_at is not null,'redemptions',coalesce(
        (select jsonb_agg(r.account) from kindredly.redemptions r where r.invite=i.id),'[]')) order by i.created_at desc)
        from (select * from kindredly.invites where community=space order by created_at desc limit 60) i),'[]') else '[]' end,
      'read',kindredly.uuid_map((select jsonb_object_agg(p.channel,p.last_read) from kindredly.channel_preferences p
        join kindredly.channels c on c.id=p.channel where c.community=space and p.account=actor and p.last_read is not null)),
      'subscriptions',coalesce((select jsonb_agg(p.channel) from kindredly.channel_preferences p
        join kindredly.channels c on c.id=p.channel where c.community=space and p.account=actor and p.subscribed),'[]'));
end $$;

create function public.kindredly_read(p_user uuid,p_request jsonb)
returns jsonb language plpgsql set search_path='' as $$
declare actor uuid; item uuid; feed text; query text; topic text; cursor_time timestamptz; cursor_id uuid;
    count_limit integer; post_ids uuid[]:='{}'; message_ids uuid[]:='{}'; chat_ids uuid[]:='{}'; space_ids uuid[]:='{}';
    people_ids uuid[]:='{}'; comment_ids uuid[]:='{}'; page jsonb; prefs jsonb; invite_code text;
    full_space uuid; invited boolean:=false;
begin
    actor := kindredly.ensure_account(p_user);
    perform kindredly.rate(actor,'read',250,60);
    feed := coalesce(p_request->>'section','bootstrap');
    item := (p_request->>'id')::uuid;
    cursor_time := (p_request->>'before')::timestamptz;
    cursor_id := (p_request->>'cursorID')::uuid;
    count_limit := least(greatest(coalesce((p_request->>'limit')::integer,30),1),50);
    query := nullif(left(btrim(coalesce(p_request->>'query','')),120),'');
    topic := lower(left(p_request->>'topic',60));
    invite_code := nullif(lower(p_request->>'code'),'');
    if feed='invite' then
        select i.community into item from kindredly.invites i join kindredly.communities c on c.id=i.community
        where i.code=invite_code and i.revoked_at is null and i.expires_at>now() and i.redeemed<i.max_uses
           and c.deleted_at is null and not kindredly.restricted(c.id,actor,'ban') and not kindredly.blocked(actor,c.owner);
        invited := found;
        if not invited then raise exception using errcode='K4040',message='This invitation is unavailable.'; end if;
    end if;

    if feed='bootstrap' then
        select coalesce(array_agg(id),'{}') into space_ids from (
           select c.id from kindredly.communities c where kindredly.discover_space(actor,c.id)
           order by kindredly.member(c.id,actor) desc, c.created_at desc,c.id desc limit 45) page_spaces;
        select coalesce(array_agg(id),'{}') into chat_ids from (
           select c.id from kindredly.conversations c join kindredly.participants p on p.conversation=c.id and p.account=actor
           where kindredly.chat_access(c.id,actor) order by c.last_activity desc,c.id desc limit 40) page_chats;
        select coalesce(array_agg(m.id),'{}') into message_ids from unnest(chat_ids) chat(id)
           cross join lateral(select x.id from kindredly.messages x where x.conversation=chat.id and kindredly.message_access(x.id,actor)
             order by x.created_at desc,x.id desc limit 2) m;
        select coalesce(array_agg(id),'{}') into post_ids from (
           (select p.id from kindredly.posts p where p.channel is null and kindredly.post_access(p.id,actor)
             and (p.author=actor or kindredly.friends(actor,p.author) or kindredly.follows(actor,p.author))
             and not exists(select from kindredly.mutes where account=actor and target=p.author) order by p.created_at desc,p.id desc limit 30)
           union
           (select p.id from kindredly.posts p where p.channel is null and p.audience='Public' and kindredly.post_access(p.id,actor)
             and not exists(select from kindredly.mutes where account=actor and target=p.author) order by p.created_at desc,p.id desc limit 30)) result_posts;
    elsif feed in ('home','friends','explore','topic','profile','channel','search','bookmarks','post','moderation') then
        select coalesce(array_agg(id order by pinned desc,created_at desc,id desc),'{}') into post_ids from (
           select p.id,p.created_at,p.pinned from kindredly.posts p where p.deleted_at is null and kindredly.post_access(p.id,actor)
           and case feed
              when 'home' then p.channel is null and (p.author=actor or kindredly.friends(actor,p.author) or kindredly.follows(actor,p.author))
              when 'friends' then p.channel is null and (p.author=actor or kindredly.friends(actor,p.author))
              when 'explore' then p.channel is null and p.audience='Public'
              when 'topic' then p.channel is null and p.audience='Public' and exists(select from kindredly.post_topics t where t.post=p.id and t.tag=topic)
              when 'profile' then p.channel is null and p.author=item
              when 'channel' then p.channel=item
              when 'post' then p.id=item
              when 'bookmarks' then exists(select from kindredly.bookmarks b where b.account=actor and b.post=p.id)
              when 'moderation' then p.approval='pending' and p.channel in (select id from kindredly.channels where community=item and kindredly.channel_access(id,actor,'Moderate'))
              else query is not null and (p.search @@ websearch_to_tsquery('simple',query)
                or position(lower(query) in lower(p.title))>0)
                and (item is null or p.channel=item)
           end
           and (feed not in ('home','friends','explore','topic','search') or not exists(
               select from kindredly.mutes where account=actor and target=p.author))
           and (cursor_time is null or (p.created_at,p.id)<(cursor_time,cursor_id))
           and ((p_request->>'since') is null or p.created_at>=(p_request->>'since')::timestamptz)
           order by p.created_at desc,p.id desc limit count_limit) result_posts;
        if feed='post' then
            select coalesce(array_agg(id),'{}') into comment_ids from (
                select c.id from kindredly.comments c where c.post=item and kindredly.comment_access(c.id,actor,true)
                and (cursor_time is null or (c.created_at,c.id)<(cursor_time,cursor_id))
                order by c.created_at desc,c.id desc limit 120) comments;
            select array(select distinct id from (select unnest(post_ids) id union
               select p.original from kindredly.posts p where p.id=any(post_ids) and kindredly.post_access(p.original,actor)) ids)
               into post_ids;
        end if;
    end if;

    if feed in ('channel','chat','moderation','messageSearch') then
        select coalesce(array_agg(id order by created_at,id),'{}') into message_ids from (
            select m.id,m.created_at from kindredly.messages m
            where case feed
              when 'channel' then m.channel=item
              when 'chat' then m.conversation=item
              when 'messageSearch' then m.conversation=item and query is not null and m.search @@ websearch_to_tsquery('simple',query)
              else m.channel in (select id from kindredly.channels where community=item and kindredly.channel_access(id,actor,'Moderate'))
                and m.approval='pending' end
            and kindredly.message_access(m.id,actor,true)
            and (cursor_time is null or (m.created_at,m.id)<(cursor_time,cursor_id))
            order by m.created_at desc,m.id desc limit count_limit) page_messages;
    end if;
    if feed in ('chat','messageSearch') and kindredly.chat_access(item,actor) then chat_ids:=array[item]; end if;
    if feed in ('community','moderation','invite') then full_space:=item; space_ids:=array[item]; end if;
    if feed='channel' then select community into full_space from kindredly.channels where id=item and kindredly.channel_access(id,actor); space_ids:=array[full_space]; end if;
    if feed in ('search','communities') and (query is not null or feed='communities') then
        select coalesce(array_agg(id),'{}') into space_ids from (select c.id from kindredly.communities c
            where kindredly.discover_space(actor,c.id) and (query is null or position(lower(query) in lower(c.name || ' ' || c.about))>0)
            and (cursor_time is null or (c.created_at,c.id)<(cursor_time,cursor_id))
            order by c.created_at desc,c.id desc limit count_limit) result_spaces;
    end if;

    select array(select distinct id from (
        select actor id union select item where feed='profile'
        union select author from kindredly.posts where id=any(post_ids)
        union select author from kindredly.comments where id=any(comment_ids)
        union select author from kindredly.messages where id=any(message_ids)
        union select p.account from kindredly.participants p where p.conversation=any(chat_ids)
        union select c.owner from kindredly.communities c where c.id=any(space_ids)
        union select mm.account from (select account from kindredly.members where community=full_space and kindredly.permits(full_space,actor,'View channel') limit 150) mm
        union select j.account from (select account from kindredly.join_requests where community=full_space and kindredly.permits(full_space,actor,'Moderate') limit 100) j
        union select x.account from (select target account from kindredly.blocks where account=actor
           union select target from kindredly.mutes where account=actor limit 250) x
        union select f.account from (select case when source=actor then destination else source end account
          from kindredly.contacts where source=actor or destination=actor order by created_at desc limit 300) f
        union select n.actor from (select n.* from kindredly.notifications n where kindredly.visible_notice(n,actor)
          order by n.created_at desc limit 80) n
        union select profiles.id from (select p.id from kindredly.profiles p join kindredly.handles h on h.account=p.id and h.current
          where feed in ('bootstrap','search','people') and kindredly.profile_shell(actor,p.id)
            and (query is null or position(lower(ltrim(query,'@')) in lower(h.handle || ' ' || p.name))>0)
          order by (p.id=actor) desc,p.updated_at desc,p.id desc limit count_limit) profiles
    ) ids where id is not null) into people_ids;

    select jsonb_build_object('appearance',p.appearance,'accent',p.accent,'defaultAudience',s.default_audience,
      'disabledNotifications',coalesce((select jsonb_agg(category) from kindredly.notification_preferences n where n.account=actor and not enabled),'[]'),
      'chatTint',p.chat_tint,'chronological',p.chronological,'hiddenSuggestions',p.hidden_suggestions)
    into prefs from kindredly.preferences p join kindredly.private_settings s on s.account=p.account where p.account=actor;
    if feed in ('chat','messageSearch') or (feed='channel' and cardinality(message_ids)>0) then
      select jsonb_build_object('before',m.created_at,'cursorID',m.id) into page from kindredly.messages m where m.id=any(message_ids)
        order by m.created_at,m.id limit 1;
    else
      select jsonb_build_object('before',p.created_at,'cursorID',p.id) into page from kindredly.posts p where p.id=any(post_ids)
        order by p.created_at,p.id limit 1;
    end if;
    return jsonb_build_object('cursor',page,'workspace',jsonb_build_object(
      'formatVersion',1,'account',actor,'onboardingComplete',(select completed from kindredly.profiles where id=actor),
      'people',coalesce((select jsonb_agg(person) from (
        select kindredly.profile_json(id,actor) person from unnest(people_ids) ids(id)) list where person is not null),'[]'),
      'edges',coalesce((select jsonb_agg(jsonb_build_object('id',id,'from',source,'to',destination,'kind',kind,'accepted',accepted,'createdAt',created_at))
        from (select * from kindredly.contacts where (source=actor or destination=actor) and not kindredly.blocked(source,destination)
            order by created_at desc,id desc limit 500) links),'[]'),
      'blocks',coalesce((select jsonb_agg(target) from kindredly.blocks where account=actor),'[]'),
      'mutes',coalesce((select jsonb_agg(target) from kindredly.mutes where account=actor),'[]'),
      'posts',coalesce((select jsonb_agg(kindredly.post_json(id,actor,feed='post') order by created_at desc,id desc)
        from kindredly.posts where id=any(post_ids)),'[]'),
      'comments',coalesce((select jsonb_agg(jsonb_build_object('id',id,'post',post,'parent',parent,'author',author,
        'text',case when deleted_at is null then body else '' end,'createdAt',created_at,'editedAt',edited_at,'deleted',deleted_at is not null)
        order by created_at,id) from kindredly.comments where id=any(comment_ids)),'[]'),
      'reactions',coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'user',r.account,'emoji',r.emoji,'target',
        jsonb_build_object('kind',case when r.post is not null then 'post' when r.comment is not null then 'comment'
          when m.channel is not null then 'channelMessage' else 'message' end,'id',coalesce(r.post,r.comment,r.message))))
        from (select * from kindredly.reactions x where (post=any(post_ids) or comment=any(comment_ids) or message=any(message_ids))
          and not kindredly.blocked(actor,x.account) and kindredly.active(x.account)
          and ((x.post is not null and kindredly.post_access(x.post,actor)) or (x.comment is not null and kindredly.comment_access(x.comment,actor))
             or (x.message is not null and kindredly.message_access(x.message,actor)))
          order by (account=actor) desc,created_at desc,id desc limit 1200) r left join kindredly.messages m on m.id=r.message),'[]'),
      'ballots',coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'post',b.post,'block',b.block,'user',b.account,
        'options',coalesce((select jsonb_agg(option) from kindredly.ballot_choices c
          where c.post=b.post and c.block=b.block and c.account=b.account),'[]')))
        from (select b.* from kindredly.ballots b join kindredly.polls p using(post,block) where b.post=any(post_ids)
          and not kindredly.blocked(actor,b.account) and (b.account=actor or p.results='Always' or p.closes_at<=now() or
             (p.results='After voting' and exists(select from kindredly.ballots a where a.post=b.post and a.block=b.block and a.account=actor)))
          order by (b.account=actor) desc,b.created_at desc limit 1500) b),'[]'),
      'saved',coalesce((select jsonb_agg(post) from kindredly.bookmarks where account=actor and kindredly.post_access(post,actor)),'[]'),
      'collections',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'posts',coalesce((
        select jsonb_agg(cp.post order by cp.position) from kindredly.collection_posts cp where cp.collection=c.id and kindredly.post_access(cp.post,actor)),'[]'))
        order by c.position,c.id) from kindredly.collections c where c.account=actor),'[]'),
      'drafts',case when feed='bootstrap' then coalesce((select jsonb_object_agg(key,payload) from kindredly.drafts
        where account=actor and key not like 'chat/%'),'{}') else '{}' end,
      'chatDrafts',case when feed='bootstrap' then coalesce((select jsonb_object_agg(substr(key,6),payload) from kindredly.drafts
        where account=actor and key like 'chat/%'),'{}') else '{}' end,
      'activities',coalesce((select jsonb_agg(jsonb_build_object('id',id,'user',recipient,'actor',n.actor,'category',category,'action',action,
        'target',case when target is not null then jsonb_build_object('kind',target_kind,'id',target) end,
        'createdAt',created_at,'read',read_at is not null) order by created_at desc,id desc)
        from (select n.* from kindredly.notifications n where kindredly.visible_notice(n,actor)
          order by n.created_at desc,n.id desc limit 80) n),'[]'),
      'communities',coalesce((select jsonb_agg(value) from (select kindredly.community_json(id,actor,
        id=full_space or (feed='bootstrap' and kindredly.member(id,actor)),invited) value from unnest(space_ids) ids(id)
        where id is not null) list where value is not null),'[]'),
      'conversations',coalesce((select jsonb_agg(kindredly.conversation_json(id,actor)) from unnest(chat_ids) ids(id)),'[]'),
      'messages',coalesce((select jsonb_agg(kindredly.message_json(id,actor) order by created_at,id) from kindredly.messages where id=any(message_ids)),'[]'),
      'reports',coalesce((select jsonb_agg(jsonb_build_object('id',id,'reporter',reporter,'community',community,'reason',reason,'notes',notes,
          'status',status,'createdAt',created_at,'target',jsonb_build_object('id',target,'kind',target_kind)))
        from (select * from kindredly.reports r where r.reporter=actor
          or (r.community=full_space and kindredly.permits(r.community,actor,'Moderate')) order by r.created_at desc limit 100) r),'[]'),
      'eventResponses',coalesce((select jsonb_agg(jsonb_build_object('post',post,'user',r.account,'status',r.status))
        from kindredly.rsvps r where r.account=actor and r.post=any(post_ids)),'[]'),
      'preferences',prefs),
      'groupInvitations',coalesce((select jsonb_agg(jsonb_build_object('id',i.conversation,'title',c.title,'inviter',i.inviter))
         from kindredly.group_invites i join kindredly.conversations c on c.id=i.conversation
         where i.account=actor and i.expires_at>now() and c.deleted_at is null and not kindredly.blocked(actor,i.inviter)),'[]'));
end $$;

revoke all on function public.kindredly_read(uuid,jsonb) from public, anon, authenticated;
grant execute on function public.kindredly_read(uuid,jsonb) to service_role;
revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on all functions in schema kindredly to service_role;
