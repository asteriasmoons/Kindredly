-- Reads for connected clients: accurate totals, index-friendly feeds, poll tallies, directories and insights.

create function kindredly.profile_detail(subject uuid,actor uuid)
returns jsonb language sql stable set search_path='' as $$
    select case when kindredly.profile_full(actor,subject) then jsonb_build_object(
      'sections',coalesce((select jsonb_agg(jsonb_build_object('id',id,'title',title,'body',body) order by position)
          from kindredly.profile_sections where account=subject),'[]'))
      || case when v.show_relationships or actor=subject then jsonb_build_object(
      'followerCount',(select count(*) from kindredly.contacts c join kindredly.accounts a on a.id=c.source and a.status='active'
          where c.destination=subject and c.kind='follow' and c.accepted),
      'followingCount',(select count(*) from kindredly.contacts c join kindredly.accounts a on a.id=c.destination and a.status='active'
          where c.source=subject and c.kind='follow' and c.accepted),
      'friendCount',(select count(*) from kindredly.contacts c where c.kind='friend' and c.accepted and subject in (c.source,c.destination)
          and kindredly.active(case when c.source=subject then c.destination else c.source end))) else '{}'::jsonb end
    else '{}'::jsonb end
    from kindredly.private_settings v where v.account=subject
$$;

create function kindredly.post_summary(post_id uuid)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object(
      'commentCount',(select count(*) from kindredly.comments where post=post_id and deleted_at is null),
      'reactionCount',(select count(*) from kindredly.reactions where post=post_id))
$$;

create function kindredly.member_json(space uuid,subject uuid,actor uuid,reviewer boolean)
returns jsonb language sql stable set search_path='' as $$
    select jsonb_build_object('id',m.account,'joined',m.joined_at,
        'roles',coalesce((select jsonb_agg(role) from kindredly.role_assignments a where a.community=space and a.account=m.account),'[]'),
        'acceptedRules',coalesce((select max(version) from kindredly.rule_acceptances r where r.community=space and r.account=m.account),0),
        'banned',kindredly.restricted(space,m.account,'ban'),'timeoutUntil',case when reviewer or m.account=actor then (
          select max(ends_at) from kindredly.enforcement x where x.community=space and x.account=m.account
            and x.kind='timeout' and x.revoked_at is null and x.ends_at>now()) end)
    from kindredly.members m where m.community=space and m.account=subject
$$;

create function kindredly.member_count(space uuid)
returns bigint language sql stable set search_path='' as $$
    select count(*) from kindredly.members m where m.community=space and not exists(
        select from kindredly.enforcement e where e.community=space and e.account=m.account and e.kind='ban' and e.revoked_at is null)
$$;

create function kindredly.community_summary(space uuid,actor uuid,compact boolean)
returns jsonb language plpgsql stable set search_path='' as $$
declare view_access boolean:=kindredly.permits(space,actor,'View channel');
begin
    return jsonb_build_object('memberCount',kindredly.member_count(space),'partial',compact,
      'unreadChannels',case when view_access then coalesce((select jsonb_agg(c.id) from kindredly.channels c
        left join kindredly.channel_preferences p on p.channel=c.id and p.account=actor
        join kindredly.members m on m.community=space and m.account=actor
        where c.community=space and c.deleted_at is null and kindredly.channel_access(c.id,actor)
          and (exists(select from kindredly.posts x where x.channel=c.id and x.deleted_at is null and x.approval='approved'
                 and x.author<>actor and x.created_at>coalesce(p.last_read,m.joined_at))
            or exists(select from kindredly.messages x where x.channel=c.id and x.deleted_at is null and x.approval='approved'
                 and x.author<>actor and x.created_at>coalesce(p.last_read,m.joined_at)))),'[]') else '[]' end);
end $$;

create function kindredly.unread_count(chat uuid,reader uuid)
returns bigint language sql stable set search_path='' as $$
    select count(*) from (select from kindredly.messages m join kindredly.participants p on p.conversation=chat and p.account=reader
      where m.conversation=chat and m.author<>reader and m.deleted_at is null and m.created_at>coalesce(p.read_at,'-infinity')
        and not kindredly.blocked(reader,m.author) limit 100) unread
$$;

create function kindredly.insights_json(space uuid,days integer)
returns jsonb language plpgsql stable set search_path='' as $$
declare since timestamptz:=now()-make_interval(days=>days); total bigint:=kindredly.member_count(space);
begin
    if total<3 then return jsonb_build_object('community',space,'days',days,'members',total,'available',false); end if;
    return (with rooms as (select id from kindredly.channels where community=space and deleted_at is null),
      written as (select id,author from kindredly.posts where channel in (select id from rooms) and created_at>=since
          and deleted_at is null and approval='approved'),
      spoken as (select author from kindredly.messages where channel in (select id from rooms) and created_at>=since
          and deleted_at is null and approval='approved'),
      answered as (select c.author from kindredly.comments c join kindredly.posts p on p.id=c.post
          where p.channel in (select id from rooms) and c.created_at>=since and c.deleted_at is null)
      select jsonb_build_object('community',space,'days',days,'available',true,'members',total,
        'newMembers',(select count(*) from kindredly.members where community=space and joined_at>=since),
        'contributors',(select count(*) from (select author from written union select author from spoken union select author from answered) people),
        'posts',(select count(*) from written),'messages',(select count(*) from spoken),'replies',(select count(*) from answered),
        'history',coalesce((select jsonb_agg(jsonb_build_object('day',day,'members',members,'posts',posts,'messages',messages) order by day)
          from kindredly.community_metrics where community=space and day>=since::date),'[]')));
end $$;

create or replace function public.kindredly_read(p_user uuid,p_request jsonb)
returns jsonb language plpgsql set search_path='' as $$
#variable_conflict use_variable
-- Several tables have an `actor` column. The directive above keeps `actor` meaning the signed-in account.
declare actor uuid; item uuid; feed text; query text; topic text; cursor_time timestamptz; cursor_id uuid; skip integer;
    count_limit integer; post_ids uuid[]:='{}'; message_ids uuid[]:='{}'; chat_ids uuid[]:='{}'; space_ids uuid[]:='{}';
    people_ids uuid[]:='{}'; comment_ids uuid[]:='{}'; member_ids uuid[]:='{}'; found_people uuid[]:='{}'; topic_names text[]:='{}';
    page jsonb; prefs jsonb; invite_code text; full_space uuid; invited boolean:=false; since_time timestamptz;
    rule text; ranked boolean:=false; reviewer boolean:=false; profile_edges boolean:=false; compact boolean:=false; full_page boolean:=false;
    extra jsonb:='{}'; needle text;
begin
    actor := kindredly.ensure_account(p_user);
    perform kindredly.rate(actor,'read',250,60);
    feed := coalesce(p_request->>'section','bootstrap');
    perform kindredly.assert_allowed(feed in ('bootstrap','home','friends','explore','topic','profile','channel','search','bookmarks','post',
        'moderation','chat','messageSearch','community','communities','invite','people','members','insights','activity'),'Unsupported section.');
    item := (p_request->>'id')::uuid;
    cursor_time := (p_request->>'before')::timestamptz;
    cursor_id := (p_request->>'cursorID')::uuid;
    since_time := (p_request->>'since')::timestamptz;
    skip := least(greatest(coalesce((p_request->>'offset')::integer,0),0),500);
    count_limit := least(greatest(coalesce((p_request->>'limit')::integer,30),1),50);
    query := nullif(left(btrim(coalesce(p_request->>'query','')),120),'');
    needle := lower(ltrim(coalesce(query,''),'@#'));
    topic := lower(left(p_request->>'topic',60));
    invite_code := nullif(lower(p_request->>'code'),'');

    if feed='invite' then
        perform kindredly.rate(actor,'invite-lookup',20,60);
        select i.community into item from kindredly.invites i join kindredly.communities c on c.id=i.community
        where i.code=invite_code and i.revoked_at is null and i.expires_at>now() and i.redeemed<i.max_uses
           and c.deleted_at is null and not kindredly.restricted(c.id,actor,'ban') and not kindredly.blocked(actor,c.owner);
        invited := found;
        if not invited then raise exception using errcode='K4040',message='This invitation is unavailable.'; end if;
    elsif feed='community' then
        if not kindredly.discover_space(actor,item) then raise exception using errcode='K4040',message='This community is unavailable.'; end if;
    elsif feed in ('moderation','insights') then
        perform kindredly.assert_allowed(kindredly.permits(item,actor,'Moderate'),'Your role does not have moderation access.');
        reviewer := true;
    elsif feed='members' then
        perform kindredly.assert_allowed(kindredly.permits(item,actor,'View channel'),'This directory is unavailable.');
        reviewer := kindredly.permits(item,actor,'Moderate');
    elsif feed='channel' then
        if not kindredly.channel_access(item,actor) then raise exception using errcode='K4040',message='This channel is unavailable.'; end if;
    elsif feed in ('chat','messageSearch') then
        if not (kindredly.chat_access(item,actor) or kindredly.channel_access(item,actor)) then
            raise exception using errcode='K4040',message='This conversation is unavailable.'; end if;
    end if;

    if feed='bootstrap' then
        compact := true;
        select coalesce(array_agg(id),'{}') into space_ids from (
           (select c.id from kindredly.members m join kindredly.communities c on c.id=m.community
              where m.account=actor and c.deleted_at is null order by m.joined_at desc limit 100)
           union (select j.community from kindredly.join_requests j where j.account=actor limit 50)
           union (select c.id from kindredly.communities c where c.public and c.deleted_at is null and kindredly.discover_space(actor,c.id)
              order by c.created_at desc,c.id desc limit 20)) page_spaces;
        select coalesce(array_agg(id),'{}') into chat_ids from (
           select c.id from kindredly.conversations c join kindredly.participants p on p.conversation=c.id and p.account=actor
           where kindredly.chat_access(c.id,actor) order by c.last_activity desc,c.id desc limit 60) page_chats;
        select coalesce(array_agg(m.id),'{}') into message_ids from unnest(chat_ids) chat(id)
           cross join lateral(select x.id from kindredly.messages x where x.conversation=chat.id and kindredly.message_access(x.id,actor)
             order by x.created_at desc,x.id desc limit 2) m;
    end if;

    -- Each feed keeps a plain predicate so PostgreSQL can walk the matching (created_at, id) index and stop at the limit.
    rule := case feed
        when 'bootstrap' then 'p.channel is null and (p.author=$1 or p.author in (select case when source=$1 then destination else source end from kindredly.contacts where accepted and (source=$1 or (destination=$1 and kind=''friend''))))'
        when 'home' then 'p.channel is null and (p.author=$1 or p.author in (select case when source=$1 then destination else source end from kindredly.contacts where accepted and (source=$1 or (destination=$1 and kind=''friend''))))'
        when 'friends' then 'p.channel is null and (p.author=$1 or p.author in (select case when source=$1 then destination else source end from kindredly.contacts where accepted and kind=''friend'' and $1 in (source,destination)))'
        when 'explore' then 'p.channel is null and p.audience=''Public'''
        when 'topic' then 'p.channel is null and p.audience=''Public'' and exists(select from kindredly.post_topics t where t.post=p.id and t.tag=$5)'
        when 'profile' then 'p.channel is null and p.author=$2'
        when 'channel' then 'p.channel=$2'
        when 'post' then 'p.id=$2'
        when 'bookmarks' then 'p.id in (select b.post from kindredly.bookmarks b where b.account=$1)'
        when 'moderation' then 'p.approval=''pending'' and p.channel in (select id from kindredly.channels where community=$2)'
        when 'search' then case when query is null then null when item is not null then
             'p.channel=$2 and (p.search @@ websearch_to_tsquery(''simple'',$6) or position($7 in lower(p.title))>0)'
             else '(p.search @@ websearch_to_tsquery(''simple'',$6) or (length($7)>2 and p.title ilike ''%''||replace(replace($7,''%'',''''),''_'','''')||''%''))' end
        end;
    if rule is not null then
        if feed not in ('profile','channel','post','bookmarks','moderation') then
            rule := rule||' and not exists(select from kindredly.mutes mu where mu.account=$1 and mu.target=p.author)';
        end if;
        ranked := feed in ('home','friends') and p_request->>'sort'='reactions';
        if ranked then
            execute 'select coalesce(array_agg(id order by score desc,created_at desc,id desc),''{}'') from (select p.id,p.created_at,
                (select count(*) from kindredly.reactions r where r.post=p.id) score from kindredly.posts p where p.deleted_at is null and '||rule||
                ' and p.created_at>now()-interval ''30 days'' and kindredly.post_access(p.id,$1) order by score desc,p.created_at desc,p.id desc limit $8 offset $9) found'
              into post_ids using actor,item,cursor_time,cursor_id,topic,query,needle,count_limit,skip;
        else
            execute 'select coalesce(array_agg(id order by created_at desc,id desc),''{}'') from (select p.id,p.created_at from kindredly.posts p
                where p.deleted_at is null and '||rule||case when feed='post' then '' else
                ' and ($3 is null or (p.created_at,p.id)<($3,$4)) and ($8 is null or p.created_at>=$8)' end||
                ' and kindredly.post_access(p.id,$1) order by p.created_at desc,p.id desc limit $9) found'
              into post_ids using actor,item,cursor_time,cursor_id,topic,query,needle,since_time,count_limit;
        end if;
        full_page := cardinality(post_ids)=count_limit and feed<>'post';
        if ranked and full_page then page := jsonb_build_object('offset',skip+count_limit);
        elsif full_page then
            select jsonb_build_object('before',p.created_at,'cursorID',p.id) into page from kindredly.posts p where p.id=any(post_ids)
              order by p.created_at,p.id limit 1;
        end if;
    end if;

    if feed='post' then
        if cardinality(post_ids)=0 then raise exception using errcode='K4040',message='This post is unavailable.'; end if;
        select coalesce(array_agg(id),'{}') into comment_ids from (
            select c.id from kindredly.comments c where c.post=item and kindredly.comment_access(c.id,actor,true)
            and (cursor_time is null or (c.created_at,c.id)<(cursor_time,cursor_id))
            order by c.created_at desc,c.id desc limit 100) comments;
        if cardinality(comment_ids)=100 then
            select jsonb_build_object('before',c.created_at,'cursorID',c.id) into page from kindredly.comments c where c.id=any(comment_ids)
              order by c.created_at,c.id limit 1;
        end if;
        -- Keep thread context when an older parent falls outside the page.
        select array(with recursive tree as (select c.id,c.parent,0 depth from kindredly.comments c where c.id=any(comment_ids)
            union select p.id,p.parent,t.depth+1 from tree t join kindredly.comments p on p.id=t.parent where t.depth<20)
            select distinct id from tree where kindredly.comment_access(id,actor,true)) into comment_ids;
    end if;

    if feed in ('channel','chat','moderation','messageSearch') then
        rule := case feed when 'channel' then 'm.channel=$2' when 'chat' then '(m.conversation=$2 or m.channel=$2)'
            when 'messageSearch' then case when query is null then 'false' else '(m.conversation=$2 or m.channel=$2) and m.deleted_at is null and m.search @@ websearch_to_tsquery(''simple'',$5)' end
            else 'm.approval=''pending'' and m.deleted_at is null and m.channel in (select id from kindredly.channels where community=$2)' end;
        execute 'select coalesce(array_agg(id order by created_at,id),''{}'') from (select m.id,m.created_at from kindredly.messages m where '||rule||
            ' and ($3 is null or (m.created_at,m.id)<($3,$4)) and kindredly.message_access(m.id,$1,true) order by m.created_at desc,m.id desc limit $6) found'
          into message_ids using actor,item,cursor_time,cursor_id,query,count_limit;
        if cardinality(message_ids)=count_limit and not (feed='channel' and cardinality(post_ids)>0) then
            select jsonb_build_object('before',m.created_at,'cursorID',m.id) into page from kindredly.messages m where m.id=any(message_ids)
              order by m.created_at,m.id limit 1;
        end if;
        if feed in ('channel','chat') and cursor_time is null then
            message_ids := message_ids||array(select m.id from kindredly.messages m where m.channel=item and m.pinned and m.deleted_at is null
                and not m.id=any(message_ids) and kindredly.message_access(m.id,actor) order by m.created_at desc limit 50);
        end if;
        message_ids := message_ids||array(select distinct r.id from kindredly.messages m join kindredly.messages r on r.id=m.reply
            where m.id=any(message_ids) and not r.id=any(message_ids) and kindredly.message_access(r.id,actor));
        if feed<>'moderation' and kindredly.chat_access(item,actor) then chat_ids:=array[item]; end if;
    end if;

    if feed='moderation' then
        full_space := item; space_ids := array[item];
        post_ids := post_ids||array(select distinct r.target from kindredly.reports r where r.community=item and r.target_kind='post'
            and not r.target=any(post_ids) and kindredly.post_access(r.target,actor) limit 100);
        message_ids := message_ids||array(select distinct r.target from kindredly.reports r where r.community=item and r.target_kind='channelMessage'
            and not r.target=any(message_ids) and kindredly.message_access(r.target,actor) limit 100);
        comment_ids := array(select distinct r.target from kindredly.reports r where r.community=item and r.target_kind='comment'
            and kindredly.comment_access(r.target,actor) limit 100);
        post_ids := post_ids||array(select distinct c.post from kindredly.comments c where c.id=any(comment_ids) and not c.post=any(post_ids));
    elsif feed in ('community','invite') then full_space := item; space_ids := array[item];
    elsif feed='channel' then select community into full_space from kindredly.channels where id=item; space_ids := array[full_space];
    elsif feed in ('members','insights') then space_ids := array[item]; compact := true;
    elsif feed='chat' and cardinality(chat_ids)=0 then select array_agg(community) into space_ids from kindredly.channels where id=item; compact := true;
    end if;

    if feed='communities' or (feed='search' and query is not null and item is null) then
        select coalesce(array_agg(id),'{}') into space_ids from (select c.id from kindredly.communities c
            where c.deleted_at is null and kindredly.discover_space(actor,c.id)
            and (query is null or position(needle in lower(c.name||' '||c.about))>0)
            and (feed='search' or cursor_time is null or (c.created_at,c.id)<(cursor_time,cursor_id))
            order by c.created_at desc,c.id desc limit count_limit) result_spaces;
        compact := true;
        if feed='communities' and cardinality(space_ids)=count_limit then
            select jsonb_build_object('before',c.created_at,'cursorID',c.id) into page from kindredly.communities c where c.id=any(space_ids)
              order by c.created_at,c.id limit 1;
        end if;
    end if;

    if feed in ('bootstrap','people') or (feed='search' and query is not null and item is null) then
        select coalesce(array_agg(id),'{}') into found_people from (select p.id from kindredly.profiles p
            join kindredly.handles h on h.account=p.id and h.current where p.completed and p.id<>actor and kindredly.profile_shell(actor,p.id)
              and (query is null or position(needle in lower(h.handle||' '||p.name))>0)
              and (feed<>'people' or cursor_time is null or (p.updated_at,p.id)<(cursor_time,cursor_id))
            order by p.updated_at desc,p.id desc limit count_limit) profiles;
        if feed='people' and cardinality(found_people)=count_limit then
            select jsonb_build_object('before',p.updated_at,'cursorID',p.id) into page from kindredly.profiles p where p.id=any(found_people)
              order by p.updated_at,p.id limit 1;
        end if;
    end if;

    if feed in ('bootstrap','explore','search') then
        select coalesce(array_agg(tag),'{}') into topic_names from (select t.tag from kindredly.post_topics t join kindredly.posts p on p.id=t.post
            where p.channel is null and p.audience='Public' and p.deleted_at is null and (query is null or position(needle in t.tag)>0)
              and (query is not null or p.created_at>now()-interval '30 days') and kindredly.post_access(p.id,actor)
            group by t.tag order by count(*) desc,t.tag limit 40) names;
    end if;

    if feed in ('community','members','channel','moderation') then
        select coalesce(array_agg(account),'{}') into member_ids from (select m.account from kindredly.members m
            join kindredly.profiles p on p.id=m.account left join kindredly.handles h on h.account=m.account and h.current
            where m.community=coalesce(full_space,item) and kindredly.permits(m.community,actor,'View channel')
              and kindredly.active(m.account) and not kindredly.blocked(actor,m.account)
              and (reviewer or not kindredly.restricted(m.community,m.account,'ban'))
              and (feed<>'members' or ((cursor_time is null or (m.joined_at,m.account)>(cursor_time,cursor_id))
                and (query is null or position(needle in lower(coalesce(h.handle,'')||' '||p.name))>0)
                and (p_request->>'role' is null or exists(select from kindredly.role_assignments a where a.community=m.community
                    and a.account=m.account and a.role=(p_request->>'role')::uuid))))
            order by (feed='moderation' and (kindredly.restricted(m.community,m.account,'ban') or kindredly.restricted(m.community,m.account,'timeout'))) desc,
              m.joined_at,m.account limit case when feed='members' then count_limit else 50 end) found;
        if feed='members' then
            if cardinality(member_ids)=count_limit then
                select jsonb_build_object('before',m.joined_at,'cursorID',m.account) into page from kindredly.members m
                  where m.community=item and m.account=any(member_ids) order by m.joined_at desc,m.account desc limit 1;
            end if;
        end if;
        extra := extra||jsonb_build_object('memberPage',jsonb_build_object('community',coalesce(full_space,item),'members',
            coalesce((select jsonb_agg(kindredly.member_json(coalesce(full_space,item),id,actor,reviewer)) from unnest(member_ids) ids(id)),'[]')));
    end if;
    if feed='insights' then
        extra := extra||jsonb_build_object('insights',kindredly.insights_json(item,least(greatest(coalesce((p_request->>'days')::integer,7),1),90)));
    end if;

    post_ids := post_ids||array(select distinct p.original from kindredly.posts p where p.id=any(post_ids) and p.original is not null
        and not p.original=any(post_ids) and kindredly.post_access(p.original,actor));
    if feed='profile' then
        profile_edges := item<>actor and kindredly.profile_full(actor,item)
            and exists(select from kindredly.private_settings where account=item and show_relationships);
    end if;

    select array(select distinct id from (
        select actor id union select item where feed='profile' union select unnest(found_people) union select unnest(member_ids)
        union select author from kindredly.posts where id=any(post_ids)
        union select author from kindredly.comments where id=any(comment_ids)
        union select author from kindredly.messages where id=any(message_ids)
        union select p.account from kindredly.participants p where p.conversation=any(chat_ids)
        union select c.owner from kindredly.communities c where c.id=any(space_ids)
        union select j.account from (select account from kindredly.join_requests where reviewer and community=item limit 100) j
        union select a.actor from (select x.actor from kindredly.audit x where feed='moderation' and x.community=item order by x.created_at desc limit 100) a
        union select x.account from (select target account from kindredly.blocks where account=actor
           union select target from kindredly.mutes where account=actor limit 250) x
        union select f.account from (select case when source=actor then destination else source end account
          from kindredly.contacts where source=actor or destination=actor order by created_at desc limit 300) f
        union select e.account from (select case when source=item then destination else source end account
          from kindredly.contacts where profile_edges and accepted and item in (source,destination) order by created_at desc limit 200) e
        union select g.inviter from kindredly.group_invites g where g.account=actor and g.expires_at>now()
        union select n.actor from (select n.* from kindredly.notifications n where n.recipient=actor and kindredly.visible_notice(n,actor)
          order by n.created_at desc limit 80) n
    ) ids where id is not null) into people_ids;

    select jsonb_build_object('appearance',p.appearance,'accent',p.accent,'defaultAudience',s.default_audience,
      'disabledNotifications',coalesce((select jsonb_agg(category) from kindredly.notification_preferences n where n.account=actor and not enabled),'[]'),
      'chatTint',p.chat_tint,'chronological',p.chronological,'hiddenSuggestions',p.hidden_suggestions,'showRelationships',s.show_relationships)
    into prefs from kindredly.preferences p join kindredly.private_settings s on s.account=p.account where p.account=actor;

    return extra||jsonb_build_object('cursor',page,
      'drafts',case when feed='bootstrap' then coalesce((select jsonb_object_agg(key,payload) from kindredly.drafts
        where account=actor and key not like 'chat/%'),'{}') else '{}' end,
      'chatDrafts',case when feed='bootstrap' then coalesce((select jsonb_object_agg(substr(key,6),payload) from kindredly.drafts
        where account=actor and key like 'chat/%'),'{}') else '{}' end,
      'topics',to_jsonb(topic_names),'results',jsonb_build_object(
        'posts',to_jsonb(post_ids),'people',to_jsonb(found_people),'communities',to_jsonb(space_ids)),'workspace',jsonb_build_object(
      'formatVersion',1,'account',actor,'onboardingComplete',(select completed from kindredly.profiles where id=actor),
      'people',coalesce((select jsonb_agg(person) from (
        select kindredly.profile_json(id,actor)||case when id=actor or (feed='profile' and id=item)
            then coalesce(kindredly.profile_detail(id,actor),'{}') else '{}' end person from unnest(people_ids) ids(id)) list where person is not null),'[]'),
      'edges',coalesce((select jsonb_agg(jsonb_build_object('id',id,'from',source,'to',destination,'kind',kind,'accepted',accepted,'createdAt',created_at))
        from ((select * from kindredly.contacts where (source=actor or destination=actor) and not kindredly.blocked(source,destination)
            order by created_at desc,id desc limit 500)
          union (select * from kindredly.contacts where profile_edges and accepted and item in (source,destination)
            and kindredly.profile_shell(actor,case when source=item then destination else source end)
            order by created_at desc,id desc limit 200)) links),'[]'),
      'blocks',coalesce((select jsonb_agg(target) from kindredly.blocks where account=actor),'[]'),
      'mutes',coalesce((select jsonb_agg(target) from kindredly.mutes where account=actor),'[]'),
      'posts',coalesce((select jsonb_agg(kindredly.post_json(id,actor,feed='post')||kindredly.post_summary(id) order by created_at desc,id desc)
        from kindredly.posts where id=any(post_ids)),'[]'),
      'comments',coalesce((select jsonb_agg(jsonb_build_object('id',id,'post',post,'parent',parent,'author',author,
        'text',case when deleted_at is null then body else '' end,'createdAt',created_at,'editedAt',edited_at,'deleted',deleted_at is not null)
        order by created_at,id) from kindredly.comments where id=any(comment_ids)),'[]'),
      'reactions',coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'user',r.account,'emoji',r.emoji,'target',
        jsonb_build_object('kind',case when r.post is not null then 'post' when r.comment is not null then 'comment'
          when m.channel is not null then 'channelMessage' else 'message' end,'id',coalesce(r.post,r.comment,r.message))))
        from (select * from kindredly.reactions x where (post=any(post_ids) or comment=any(comment_ids) or message=any(message_ids))
          and not kindredly.blocked(actor,x.account) and kindredly.active(x.account)
          order by (account=actor) desc,created_at desc,id desc limit 1200) r left join kindredly.messages m on m.id=r.message),'[]'),
      'ballots',coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'post',b.post,'block',b.block,'user',b.account,
        'options',coalesce((select jsonb_agg(option) from kindredly.ballot_choices c
          where c.post=b.post and c.block=b.block and c.account=b.account),'[]')))
        from kindredly.ballots b where b.post=any(post_ids) and b.account=actor),'[]'),
      'pollTallies',coalesce((select jsonb_agg(jsonb_build_object('post',p.post,'block',p.block,
          'voters',(select count(*) from kindredly.ballots b where b.post=p.post and b.block=p.block),
          'counts',kindredly.uuid_map((select jsonb_object_agg(o.option,(select count(*) from kindredly.ballot_choices c
            where c.post=p.post and c.block=p.block and c.option=o.option)) from kindredly.poll_options o where o.post=p.post and o.block=p.block))))
        from kindredly.polls p where p.post=any(post_ids) and (p.results='Always' or p.closes_at<=now() or
          (p.results='After voting' and exists(select from kindredly.ballots a where a.post=p.post and a.block=p.block and a.account=actor)))),'[]'),
      'saved',coalesce((select jsonb_agg(post) from kindredly.bookmarks where account=actor and kindredly.post_access(post,actor)),'[]'),
      'collections',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'posts',coalesce((
        select jsonb_agg(cp.post order by cp.position) from kindredly.collection_posts cp where cp.collection=c.id and kindredly.post_access(cp.post,actor)),'[]'))
        order by c.position,c.id) from kindredly.collections c where c.account=actor),'[]'),
      'drafts','{}'::jsonb,'chatDrafts','{}'::jsonb,
      'activities',coalesce((select jsonb_agg(jsonb_build_object('id',id,'user',recipient,'actor',n.actor,'category',category,'action',action,
        'target',case when target is not null then jsonb_build_object('kind',target_kind,'id',target) end,
        'createdAt',created_at,'read',read_at is not null) order by created_at desc,id desc)
        from (select n.* from kindredly.notifications n where n.recipient=actor and kindredly.visible_notice(n,actor)
          order by n.created_at desc,n.id desc limit 80) n),'[]'),
      'communities',coalesce((select jsonb_agg(value) from (select (kindredly.community_json(id,actor,
        id=full_space or kindredly.member(id,actor),invited)||kindredly.community_summary(id,actor,compact or id is distinct from full_space))
        -'members'||jsonb_build_object('members',coalesce((select jsonb_agg(kindredly.member_json(id,listed.account,actor,reviewer))
          from (select actor account union select c.owner from kindredly.communities c where c.id=ids.id
            union select unnest(member_ids) where ids.id=full_space) listed
          where kindredly.member_json(ids.id,listed.account,actor,reviewer) is not null),'[]')) value
        from unnest(space_ids) ids(id) where id is not null) list where value is not null),'[]'),
      'conversations',coalesce((select jsonb_agg(value) from (select kindredly.conversation_json(id,actor)
        ||jsonb_build_object('unreadCount',kindredly.unread_count(id,actor)) value from unnest(chat_ids) ids(id)) list where value is not null),'[]'),
      'messages',coalesce((select jsonb_agg(kindredly.message_json(id,actor) order by created_at,id) from kindredly.messages where id=any(message_ids)),'[]'),
      'reports',coalesce((select jsonb_agg(jsonb_build_object('id',id,'reporter',reporter,'community',community,'reason',reason,'notes',notes,
          'status',status,'createdAt',created_at,'target',jsonb_build_object('id',target,'kind',target_kind)))
        from (select * from kindredly.reports r where r.reporter=actor
          or (feed='moderation' and r.community=item) order by r.created_at desc limit 150) r),'[]'),
      'eventResponses',coalesce((select jsonb_agg(jsonb_build_object('post',post,'user',r.account,'status',r.status))
        from kindredly.rsvps r where r.account=actor and r.post=any(post_ids)),'[]'),
      'groupInvitations',coalesce((select jsonb_agg(jsonb_build_object('id',i.conversation,'title',c.title,'icon',c.icon,'inviter',i.inviter,'expiresAt',i.expires_at))
         from kindredly.group_invites i join kindredly.conversations c on c.id=i.conversation
         where i.account=actor and i.expires_at>now() and c.deleted_at is null and not kindredly.blocked(actor,i.inviter)),'[]'),
      'preferences',prefs));
end $$;

revoke all on function public.kindredly_read(uuid,jsonb) from public, anon, authenticated;
grant execute on function public.kindredly_read(uuid,jsonb) to service_role;
revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on function kindredly.storage_upload_allowed(text),kindredly.realtime_access(text) to authenticated;
grant execute on all functions in schema kindredly to service_role;
revoke execute on function kindredly.platform_set_status(uuid,text,text),kindredly.platform_remove(kindredly.target_kind,uuid,text),
  kindredly.end_sessions(uuid) from service_role;
