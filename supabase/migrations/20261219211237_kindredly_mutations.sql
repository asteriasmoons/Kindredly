create function kindredly.strings(value jsonb)
returns text[] language sql immutable set search_path='' as $$
  select coalesce(array_agg(item),'{}') from jsonb_array_elements_text(coalesce(value,'[]')) items(item)
$$;

create function kindredly.media_reference(actor uuid,asset uuid,space uuid default null)
returns uuid language plpgsql stable set search_path='' as $$
begin
    if asset is null then return null; end if;
    perform kindredly.assert_allowed(exists(select from kindredly.media m where m.id=asset and m.state='ready' and
       (m.owner=actor or (space is not null and exists(select from kindredly.expressions where community=space and media=asset)))),
       'This attachment is not available to publish.');
    return asset;
end $$;

create function kindredly.save_document(actor uuid,document jsonb,analysis jsonb,space uuid)
returns uuid language plpgsql set search_path='' as $$
declare doc uuid; piece jsonb; current_media uuid;
begin
    perform kindredly.assert_allowed(document->>'schemaVersion'='1' and jsonb_typeof(document->'blocks')='array'
        and jsonb_typeof(analysis->'media')='array','Invalid rich document.');
    insert into kindredly.documents(owner,schema_version,blocks,body_text)
    values(actor,1,document->'blocks',analysis->>'text') returning id into doc;
    for piece in select value from jsonb_array_elements(analysis->'media') loop
        current_media:=kindredly.media_reference(actor,(piece->>'id')::uuid,space);
        perform kindredly.assert_allowed(exists(select from kindredly.media m where m.id=current_media and
            case piece->>'type'
              when 'image' then m.mime like 'image/%'
              when 'gallery' then m.mime like 'image/%'
              when 'video' then m.mime like 'video/%'
              else m.mime in ('application/pdf','text/plain') end),'The attachment type does not match the block.');
        insert into kindredly.document_media(document,asset,block,position,caption,alt_text)
        values(doc,current_media,(piece->>'block')::uuid,(piece->>'position')::integer,piece->>'caption',piece->>'altText');
    end loop;
    return doc;
end $$;

create function kindredly.apply_identity(actor uuid,op text,data jsonb)
returns boolean language plpgsql set search_path='' as $$
<<identity_mutation>>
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
        delete from kindredly.contacts where (source,destination) in ((identity_mutation.actor,subject_id),(subject_id,identity_mutation.actor));
        delete from kindredly.notifications where (recipient,kindredly.notifications.actor) in ((identity_mutation.actor,subject_id),(subject_id,identity_mutation.actor));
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

create function kindredly.filter_content(room uuid,actor uuid,body text)
returns void language plpgsql stable set search_path='' as $$
begin
    if room is null or kindredly.channel_access(room,actor,'Moderate') then return; end if;
    perform kindredly.assert_allowed(not exists(select from kindredly.channels ch join kindredly.communities c on c.id=ch.community
      cross join lateral unnest(c.keywords) term where ch.id=room and length(term)>0 and position(lower(term) in lower(body))>0),
      'A community filter prevented this submission.');
end $$;

create function kindredly.apply_publishing(actor uuid,op text,data jsonb)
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
    select community into context from kindredly.reports where id=id_value and status='Open' for update;
    perform kindredly.assert_allowed(found and kindredly.permits(context,actor,'Moderate') and data->>'status' in ('Resolved','Dismissed'),
      'This case is unavailable.');
    update kindredly.reports set status=data->>'status',resolved_at=now() where id=id_value;
    insert into kindredly.audit(community,actor,action,target) values(context,actor,'Resolved report',id_value);
else return false;
end case;
return true;
end $$;

create function kindredly.apply_chat(actor uuid,op text,data jsonb)
returns boolean language plpgsql set search_path='' as $$
declare key uuid:=(data->>'id')::uuid; chat_id uuid; channel_id uuid; other uuid; participants_list uuid[];
    ch kindredly.channels; chat kindredly.conversations; message kindredly.messages; doc uuid; pending kindredly.approval_state;
    message_text text; reply_id uuid; next_owner uuid;
begin
case op
when 'chat.put' then
    select * into chat from kindredly.conversations where id=key and deleted_at is null for update;
    if not found then
        participants_list:=array(select distinct value::uuid from jsonb_array_elements_text(data->'participants'));
        perform kindredly.assert_allowed(actor=any(participants_list) and cardinality(participants_list) between 2 and 20
           and not exists(select from unnest(participants_list) a(person) where person<>actor and not kindredly.accepts_contact(actor,person)),
           'Someone cannot be added to this conversation.');
        perform kindredly.rate(actor,'conversation-create',20,3600);
        if (data->>'isGroup')::boolean then
            perform kindredly.assert_allowed(char_length(btrim(data->>'title')) between 1 and 60,'Give the group a name.');
            insert into kindredly.conversations(id,owner,is_group,title,icon) values(key,actor,true,btrim(data->>'title'),data->>'icon');
            insert into kindredly.participants(conversation,account) values(key,actor);
            for other in select unnest(participants_list) loop
              if other<>actor then
                insert into kindredly.group_invites(conversation,account,inviter) values(key,other,actor);
                perform kindredly.notice(other,actor,'Messages','invited you to a group conversation',null,null,'group:'||key||':'||other);
              end if;
            end loop;
        else
            perform kindredly.assert_allowed(cardinality(participants_list)=2,'Choose one other person.');
            select person into other from unnest(participants_list) a(person) where person<>actor;
            perform pg_advisory_xact_lock(hashtextextended('people:'||least(actor,other)::text||greatest(actor,other)::text,0));
            perform kindredly.assert_allowed(not kindredly.blocked(actor,other),'This account is unavailable.');
            if exists(select from kindredly.conversations where not is_group and deleted_at is null
               and direct_low=least(actor,other) and direct_high=greatest(actor,other)) then
                raise exception using errcode='K4090',message='This conversation already exists. Refresh Messages.';
            end if;
            insert into kindredly.conversations(id,owner,is_group,direct_low,direct_high,requested_by)
              values(key,actor,false,least(actor,other),greatest(actor,other),
                case when kindredly.friends(actor,other) then null else actor end);
            insert into kindredly.participants(conversation,account) values(key,actor),(key,other);
        end if;
    else
        perform kindredly.assert_allowed(kindredly.chat_access(key,actor),'This conversation is unavailable.');
        if data ? 'accept' then
            perform kindredly.assert_allowed(chat.requested_by is not null and chat.requested_by<>actor,'This request is unavailable.');
            update kindredly.conversations set requested_by=null where id=key;
        end if;
        if coalesce((data->>'leave')::boolean,false) then
            perform kindredly.assert_allowed(chat.is_group,'Archive a direct conversation.');
            delete from kindredly.participants where conversation=key and account=actor;
            if chat.owner=actor then
               select account into next_owner from kindredly.participants where conversation=key order by joined_at,account limit 1;
               if next_owner is not null then update kindredly.conversations set owner=next_owner where id=key;
               else update kindredly.conversations set deleted_at=now() where id=key; end if;
            end if;
            return true;
        end if;
        if data ?| array['title','icon','add','remove'] then
            perform kindredly.assert_allowed(chat.is_group and chat.owner=actor,'Only the group owner can manage the group.');
            update kindredly.conversations set title=coalesce(nullif(btrim(data->>'title'),''),title),
              icon=coalesce(data->>'icon',icon) where id=key;
            for other in select value::uuid from jsonb_array_elements_text(coalesce(data->'add','[]')) loop
                perform kindredly.assert_allowed(kindredly.accepts_contact(actor,other) and
                  (select count(*) from kindredly.participants where conversation=key)
                  +(select count(*) from kindredly.group_invites where conversation=key and expires_at>now())<20,
                  'This person cannot be invited.');
                insert into kindredly.group_invites(conversation,account,inviter) values(key,other,actor)
                  on conflict(conversation,account) do update set expires_at=now()+interval '7 days';
                perform kindredly.notice(other,actor,'Messages','invited you to a group conversation',null,null,'group:'||key||':'||other);
            end loop;
            for other in select value::uuid from jsonb_array_elements_text(coalesce(data->'remove','[]')) loop
                if other<>actor then
                    delete from kindredly.participants where conversation=key and account=other;
                    delete from kindredly.group_invites where conversation=key and account=other;
                end if;
            end loop;
        end if;
        update kindredly.participants set
           read_at=case when coalesce((data->>'read')::boolean,false) then now() else read_at end,
           archived_at=case when data ? 'archived' then case when (data->>'archived')::boolean then now() end else archived_at end,
           muted=coalesce((data->>'muted')::boolean,muted) where conversation=key and account=actor;
    end if;
when 'chat.decline' then
    select * into chat from kindredly.conversations where id=key for update;
    perform kindredly.assert_allowed(kindredly.chat_access(key,actor) and chat.requested_by is not null
      and chat.requested_by<>actor,'This request is unavailable.');
    update kindredly.conversations set deleted_at=now() where id=key;
when 'group.respond' then
    select * into chat from kindredly.conversations where id=key and deleted_at is null and is_group for update;
    perform kindredly.assert_allowed(found and exists(select from kindredly.group_invites where conversation=key
      and account=actor and expires_at>now() and not kindredly.blocked(actor,inviter)),'This invitation is unavailable.');
    if (data->>'accept')::boolean then
       perform kindredly.assert_allowed((select count(*) from kindredly.participants where conversation=key)<20,'This group is full.');
       insert into kindredly.participants(conversation,account) values(key,actor) on conflict do nothing;
    end if;
    delete from kindredly.group_invites where conversation=key and account=actor;
when 'channel.preference' then
    perform kindredly.assert_allowed(kindredly.channel_access(key,actor),'This channel is unavailable.');
    insert into kindredly.channel_preferences(channel,account,subscribed,last_read)
      values(key,actor,coalesce((data->>'subscribed')::boolean,false),case when (data->>'read')::boolean then now() end)
    on conflict(channel,account) do update set subscribed=coalesce((data->>'subscribed')::boolean,kindredly.channel_preferences.subscribed),
      last_read=coalesce(excluded.last_read,kindredly.channel_preferences.last_read);
when 'message.put' then
    chat_id:=(data#>>'{space,direct,_0}')::uuid;
    channel_id:=(data#>>'{space,channel,_0,channel}')::uuid;
    perform kindredly.assert_allowed(num_nonnulls(chat_id,channel_id)=1,'Invalid conversation scope.');
    select * into message from kindredly.messages where id=key for update;
    if chat_id is not null then
        select * into chat from kindredly.conversations where id=chat_id for update;
        perform kindredly.assert_allowed(kindredly.chat_access(chat_id,actor) and (chat.requested_by is null or
           (chat.requested_by=actor and (message.id is not null or not exists(select from kindredly.messages where conversation=chat_id)))),
           'Accept the conversation request before sending messages.');
    else
        select * into ch from kindredly.channels where id=channel_id and deleted_at is null;
        perform kindredly.assert_allowed(ch.kind='Text' and kindredly.channel_access(channel_id,actor,'Publish'),'You cannot send to this channel.');
        if message.id is null and ch.slow_mode>0 and not kindredly.channel_access(channel_id,actor,'Moderate') then
            perform kindredly.assert_allowed(not exists(select from kindredly.messages where channel=channel_id and author=actor
                and created_at>now()-make_interval(secs=>ch.slow_mode)),'Slow mode is enabled.');
        end if;
    end if;
    if message.id is not null then
       perform kindredly.assert_allowed(message.author=actor and message.deleted_at is null
          and message.conversation is not distinct from chat_id and message.channel is not distinct from channel_id,'You cannot edit this message.');
       if message.edited_at is distinct from (data->>'baseEditedAt')::timestamptz then
          raise exception using errcode='K4090',message='This message changed on another device.';
       end if;
    end if;
    reply_id:=(data->>'reply')::uuid;
    if reply_id is not null then
        perform kindredly.assert_allowed(kindredly.message_access(reply_id,actor) and exists(select from kindredly.messages
          where id=reply_id and conversation is not distinct from chat_id and channel is not distinct from channel_id),
          'The reply target is unavailable.');
    end if;
    message_text:=data#>>'{analysis,text}';
    perform kindredly.assert_allowed(char_length(message_text)<=8000 and (data#>>'{analysis,hasContent}')::boolean,'Enter a message or attachment.');
    perform kindredly.filter_content(channel_id,actor,message_text);
    perform kindredly.rate(actor,'messages',160,60);
    doc:=kindredly.save_document(actor,data->'document',data->'analysis',ch.community);
    pending:=case when ch.requires_approval and not kindredly.channel_access(channel_id,actor,'Moderate') then 'pending' else 'approved' end;
    if message.id is null then
        insert into kindredly.messages(id,conversation,channel,author,document,reply,search,approval)
          values(key,chat_id,channel_id,actor,doc,reply_id,to_tsvector('simple',message_text),pending);
        if chat_id is not null then
            update kindredly.conversations set last_activity=now() where id=chat_id;
            update kindredly.participants set archived_at=null where conversation=chat_id and account<>actor;
            for other in select account from kindredly.participants where conversation=chat_id and account<>actor and not muted loop
               perform kindredly.notice(other,actor,'Messages',case when chat.requested_by is null then 'sent you a message'
                 else 'sent a message request' end,'conversation',chat_id,'message:'||key);
            end loop;
        end if;
    else
        insert into kindredly.message_revisions values(key,message.revision,message.document,coalesce(message.edited_at,message.created_at));
        update kindredly.messages set document=doc,search=to_tsvector('simple',message_text),approval=pending,
           revision=revision+1,edited_at=now() where id=key;
    end if;
when 'message.state','message.delete' then
    select * into message from kindredly.messages where id=key and deleted_at is null for update;
    perform kindredly.assert_allowed(found and kindredly.message_access(key,actor),'This message is unavailable.');
    if op='message.delete' then
        perform kindredly.assert_allowed(message.author=actor or kindredly.channel_access(message.channel,actor,'Moderate'),
          'You cannot delete this message.');
        update kindredly.messages set deleted_at=now() where id=key;
    else
        perform kindredly.assert_allowed(kindredly.channel_access(message.channel,actor,'Moderate'),'You cannot moderate this message.');
        update kindredly.messages set pinned=coalesce((data->>'pinned')::boolean,pinned),
          approval=case when (data->>'approve')::boolean then 'approved'::kindredly.approval_state else approval end where id=key;
    end if;
    if message.channel is not null then insert into kindredly.audit(community,actor,action,target)
        select community,actor,op,key from kindredly.channels where id=message.channel; end if;
else return false;
end case;
return true;
end $$;

create function kindredly.use_invite(invite_id uuid,account_id uuid,space uuid)
returns void language plpgsql set search_path='' as $$
begin
    if invite_id is null then return; end if;
    perform kindredly.assert_allowed(exists(select from kindredly.invites where id=invite_id and community=space
      and expires_at>now() and revoked_at is null and redeemed<max_uses for update),'This invitation expired or reached its limit.');
    insert into kindredly.redemptions values(invite_id,account_id,now()) on conflict do nothing;
    if found then update kindredly.invites set redeemed=redeemed+1 where id=invite_id; end if;
end $$;

create function kindredly.apply_community(actor uuid,op text,data jsonb)
returns boolean language plpgsql set search_path='' as $$
declare space uuid:=(data->>'id')::uuid; community_row kindredly.communities;
    entry jsonb; record_id uuid; other uuid; ordinal integer; ch kindredly.channels; rule integer;
    can_manage boolean; can_moderate boolean; current_join kindredly.join_requests; invite_id uuid;
    label text; target_role uuid; permission_value kindredly.permission; action_name text; wait_minutes integer; asset uuid;
begin
    if op not like 'community.%' then return false; end if;
    if op='community.create' then
        perform kindredly.rate(actor,'community-create',8,86400);
        insert into kindredly.communities(id,owner,name,about,public,requires_approval)
          values(space,actor,btrim(data->>'name'),data->>'about',(data->>'isPublic')::boolean,(data->>'approvalRequired')::boolean);
        insert into kindredly.community_appearance(community,icon,palette) values(space,data->>'icon',data->>'palette');
        insert into kindredly.rules values(space,1,coalesce(data->>'rules',''),now());
        insert into kindredly.members(community,account) values(space,actor);
        insert into kindredly.rule_acceptances(community,account,version) values(space,actor,1);
        for entry,ordinal in select value,n-1 from jsonb_array_elements(coalesce(data->'categories','[]')) with ordinality t(value,n) loop
          insert into kindredly.categories(id,community,name,position) values((entry->>'id')::uuid,space,entry->>'name',ordinal);
        end loop;
        for entry,ordinal in select value,n-1 from jsonb_array_elements(coalesce(data->'channels','[]')) with ordinality t(value,n) loop
          insert into kindredly.channels(id,community,category,name,kind,topic,position)
          values((entry->>'id')::uuid,space,(entry->>'category')::uuid,entry->>'name',(entry->>'kind')::kindredly.channel_kind,
              coalesce(entry->>'topic',''),ordinal);
        end loop;
        insert into kindredly.audit(community,actor,action) values(space,actor,'Created community');
        return true;
    end if;

    select * into community_row from kindredly.communities where id=space and deleted_at is null for update;
    perform kindredly.assert_allowed(found and not kindredly.blocked(actor,community_row.owner),'This community is unavailable.');
    can_manage:=kindredly.permits(space,actor,'Manage community');
    can_moderate:=kindredly.permits(space,actor,'Moderate');
    rule:=kindredly.rule_version(space);
    other:=(data->>'account')::uuid;
    case op
    when 'community.join' then
        perform kindredly.assert_allowed(not kindredly.restricted(space,actor,'ban') and (data->>'version')::integer=rule,
            'Your access is restricted or the rules changed.');
        if kindredly.member(space,actor) then return true; end if;
        if data ? 'code' then
            select i.id into invite_id from kindredly.invites i where i.community=space and i.code=lower(data->>'code')
               and i.expires_at>now() and i.revoked_at is null and i.redeemed<i.max_uses for update;
        end if;
        perform kindredly.assert_allowed(community_row.public or invite_id is not null,'A valid invitation is required.');
        perform kindredly.assert_allowed((select count(*) from kindredly.members m where m.community=space
          and not kindredly.restricted(space,m.account,'ban'))<community_row.capacity,'This community is full.');
        if community_row.requires_approval then
            insert into kindredly.join_requests(community,account,version,invite) values(space,actor,rule,invite_id)
              on conflict(community,account) do update set version=excluded.version,invite=excluded.invite;
            for other in select m.account from kindredly.members m where m.community=space and kindredly.permits(space,m.account,'Moderate') loop
              perform kindredly.notice(other,actor,'Communities','requested to join your community','community',space,'join:'||space||':'||actor||':'||rule);
            end loop;
        else
            perform kindredly.use_invite(invite_id,actor,space);
            insert into kindredly.members(community,account) values(space,actor) on conflict do nothing;
            insert into kindredly.rule_acceptances(community,account,version) values(space,actor,rule) on conflict do nothing;
        end if;
    when 'community.acceptRules' then
        perform kindredly.assert_allowed(kindredly.member(space,actor) and (data->>'version')::integer=rule,'Read the latest rules first.');
        insert into kindredly.rule_acceptances(community,account,version) values(space,actor,rule) on conflict do nothing;
    when 'community.leave' then
        perform kindredly.assert_allowed(community_row.owner<>actor,'Transfer ownership before leaving.');
        delete from kindredly.join_requests where community=space and account=actor;
        delete from kindredly.members where community=space and account=actor;
        delete from kindredly.channel_preferences p using kindredly.channels c where p.channel=c.id and c.community=space and p.account=actor;
    when 'community.answer' then
        perform kindredly.assert_allowed(can_moderate,'You cannot review membership.');
        select * into current_join from kindredly.join_requests where community=space and account=other for update;
        perform kindredly.assert_allowed(found,'This request was already handled.');
        if (data->>'approve')::boolean then
            perform kindredly.assert_allowed(current_join.version=rule and kindredly.active(other) and not kindredly.restricted(space,other,'ban')
              and (select count(*) from kindredly.members m where m.community=space and not kindredly.restricted(space,m.account,'ban'))<community_row.capacity
              and (community_row.public or current_join.invite is not null),'The request is no longer eligible.');
            perform kindredly.use_invite(current_join.invite,other,space);
            insert into kindredly.members(community,account) values(space,other) on conflict do nothing;
            insert into kindredly.rule_acceptances(community,account,version) values(space,other,rule) on conflict do nothing;
            perform kindredly.notice(other,actor,'Communities','approved your membership','community',space,'approved:'||space||':'||other||':'||rule);
        end if;
        delete from kindredly.join_requests where community=space and account=other;
    when 'community.settings' then
        perform kindredly.assert_allowed(can_manage,'Your role cannot edit settings.');
        if community_row.revision is distinct from (data->>'revision')::integer then
            raise exception using errcode='K4090',message='Community settings changed. Refresh before saving.';
        end if;
        update kindredly.communities set name=btrim(data->>'name'),about=coalesce(data->>'about',''),
          public=(data->>'isPublic')::boolean,requires_approval=(data->>'approvalRequired')::boolean,
          capacity=(data->>'capacity')::integer,keywords=kindredly.strings(data->'keywords'),
          revision=revision+1 where id=space;
        update kindredly.community_appearance set icon=data->>'icon',palette=data->>'palette',
          image=kindredly.media_reference(actor,(data#>>'{image,id}')::uuid),
          banner=kindredly.media_reference(actor,(data#>>'{banner,id}')::uuid) where community=space;
        if (select body from kindredly.rules where community=space and version=rule) is distinct from data->>'rules' then
            insert into kindredly.rules values(space,rule+1,coalesce(data->>'rules',''),now());
        end if;
    when 'community.mute' then
        perform kindredly.assert_allowed(kindredly.member(space,actor),'This community is unavailable.');
        insert into kindredly.community_preferences values(space,actor,(data->>'enabled')::boolean)
          on conflict(community,account) do update set muted=excluded.muted;
    when 'community.transfer' then
        perform kindredly.assert_allowed(community_row.owner=actor and other<>actor and kindredly.permits(space,other,'View channel'),
          'The new owner is no longer eligible.');
        update kindredly.communities set owner=other,revision=revision+1 where id=space;
    when 'community.delete' then
        perform kindredly.assert_allowed(community_row.owner=actor,'Only the owner can delete the community.');
        update kindredly.communities set deleted_at=now(),revision=revision+1 where id=space;
    when 'community.categoryPut' then
        perform kindredly.assert_allowed(can_manage,'Your role cannot edit categories.');
        record_id:=(data#>>'{value,id}')::uuid;
        insert into kindredly.categories(id,community,name,position) values(record_id,space,data#>>'{value,name}',(data->>'position')::integer)
          on conflict(id) do update set name=excluded.name,position=excluded.position where kindredly.categories.community=space;
        perform kindredly.assert_allowed(found,'Category unavailable.');
    when 'community.categoryDelete' then
        perform kindredly.assert_allowed(can_manage,'Your role cannot delete categories.');
        record_id:=(data->>'record')::uuid;
        update kindredly.channels set category=null where community=space and category=record_id;
        delete from kindredly.categories where community=space and id=record_id;
    when 'community.channelPut' then
        perform kindredly.assert_allowed(can_manage,'Your role cannot edit channels.');
        entry:=data->'value'; record_id:=(entry->>'id')::uuid;
        insert into kindredly.channels(id,community,category,name,kind,topic,position,slow_mode,requires_approval)
          values(record_id,space,(entry->>'category')::uuid,entry->>'name',(entry->>'kind')::kindredly.channel_kind,
            entry->>'topic',(data->>'position')::integer,(entry->>'slowMode')::integer,(entry->>'requiresApproval')::boolean)
          on conflict(id) do update set category=excluded.category,name=excluded.name,topic=excluded.topic,
            position=excluded.position,slow_mode=excluded.slow_mode,requires_approval=excluded.requires_approval
          where kindredly.channels.community=space and kindredly.channels.deleted_at is null;
        perform kindredly.assert_allowed(found,'Channel unavailable.');
        if community_row.owner=actor then
           delete from kindredly.channel_overrides where channel=record_id;
           for entry in select value from jsonb_array_elements(coalesce(data#>'{value,overrides}','[]')) loop
              target_role:=(entry->>'role')::uuid;
              foreach permission_value in array kindredly.strings(entry->'allow')::kindredly.permission[] loop
                insert into kindredly.channel_overrides values(space,record_id,target_role,permission_value,true);
              end loop;
              foreach permission_value in array kindredly.strings(entry->'deny')::kindredly.permission[] loop
                insert into kindredly.channel_overrides values(space,record_id,target_role,permission_value,false)
                  on conflict(channel,role,permission) do update set allowed=false;
              end loop;
           end loop;
        end if;
    when 'community.channelDelete' then
        perform kindredly.assert_allowed(can_manage,'Your role cannot remove this channel.');
        update kindredly.channels set deleted_at=now() where community=space and id=(data->>'record')::uuid;
    when 'community.rolePut','community.roleDelete','community.assign' then
        perform kindredly.assert_allowed(community_row.owner=actor,'Only the community owner can edit or assign roles.');
        if op='community.rolePut' then
          entry:=data->'value'; target_role:=(entry->>'id')::uuid;
          insert into kindredly.roles values(target_role,space,entry->>'name',(data->>'position')::integer)
            on conflict(id) do update set name=excluded.name,position=excluded.position where kindredly.roles.community=space;
          perform kindredly.assert_allowed(found,'Role unavailable.');
          delete from kindredly.role_permissions where role=target_role;
          insert into kindredly.role_permissions select target_role,p::kindredly.permission from unnest(kindredly.strings(entry->'permissions')) t(p);
        elsif op='community.roleDelete' then delete from kindredly.roles where community=space and id=(data->>'record')::uuid;
        else
          perform kindredly.assert_allowed(other<>actor and kindredly.member(space,other),'This member cannot be assigned roles.');
          delete from kindredly.role_assignments where community=space and account=other;
          insert into kindredly.role_assignments select space,other,value::uuid from jsonb_array_elements_text(data->'roles');
        end if;
    when 'community.invitePut','community.inviteRevoke' then
        perform kindredly.assert_allowed(kindredly.permits(space,actor,'Create invites'),'Your role cannot manage invitations.');
        if op='community.invitePut' then
          perform kindredly.rate(actor,'invite-create',50,3600);
          entry:=data->'value';
          perform kindredly.assert_allowed((entry->>'expiresAt')::timestamptz between now() and now()+interval '31 days','Invalid invite expiry.');
          insert into kindredly.invites(id,community,creator,code,expires_at,max_uses) values((entry->>'id')::uuid,space,actor,
             lower(entry->>'code'),(entry->>'expiresAt')::timestamptz,(entry->>'limit')::integer);
        else update kindredly.invites set revoked_at=coalesce(revoked_at,now()) where community=space and id=(data->>'record')::uuid;
        end if;
    when 'community.expressionPut','community.expressionDelete' then
        perform kindredly.assert_allowed(can_manage,'Your role cannot manage expressions.');
        if op='community.expressionPut' then
          entry:=data->'value'; asset:=kindredly.media_reference(actor,(entry#>>'{media,id}')::uuid);
          perform kindredly.assert_allowed(exists(select from kindredly.media where id=asset and mime like 'image/%' and bytes<=2000000),
             'Custom expressions must be an image up to 2 MB.');
          insert into kindredly.expressions values((entry->>'id')::uuid,space,entry->>'name',entry->>'kind',asset);
        else delete from kindredly.expressions where community=space and id=(data->>'record')::uuid;
        end if;
    when 'community.enforce' then
        perform kindredly.assert_allowed(can_moderate and actor<>other and kindredly.mod_rank(space,actor)<kindredly.mod_rank(space,other)
          and exists(select from kindredly.members where community=space and account=other),'You lack authority over this member.');
        action_name:=data->>'action'; label:=btrim(data->>'reason');
        perform kindredly.assert_allowed(action_name in ('Warn','Timeout','Ban','Restore access') and char_length(label) between 1 and 500,
          'Enter a reason for this action.');
        wait_minutes:=(data->>'minutes')::integer;
        if action_name='Restore access' then
          update kindredly.enforcement set revoked_at=now() where community=space and account=other and revoked_at is null and kind<>'warning';
        else
          if action_name='Timeout' then perform kindredly.assert_allowed(wait_minutes between 1 and 40320,'Invalid timeout.'); end if;
          insert into kindredly.enforcement(community,account,actor,kind,reason,ends_at) values(space,other,actor,
             case action_name when 'Warn' then 'warning' when 'Ban' then 'ban' else 'timeout' end,label,
             case when action_name='Timeout' then now()+make_interval(mins=>wait_minutes) end);
          if action_name='Ban' then delete from kindredly.role_assignments where community=space and account=other; end if;
        end if;
        perform kindredly.notice(other,null,'Communities','A moderation action was applied in '||community_row.name,null,null,
          'moderation:'||gen_random_uuid());
    else return false;
    end case;
    if op not in ('community.mute','community.acceptRules') then
        insert into kindredly.audit(community,actor,action,target,detail) values(space,actor,op,other,
          case when op='community.enforce' then label else '' end);
    end if;
    return true;
end $$;

create function public.kindredly_mutate(p_user uuid,p_id uuid,p_operations jsonb)
returns jsonb language plpgsql set search_path='' as $$
<<mutation_batch>>
declare actor uuid; request_hash text; existing kindredly.mutations; command jsonb; name text; input jsonb; output jsonb;
begin
    actor:=kindredly.ensure_account(p_user);
    perform kindredly.assert_allowed(jsonb_typeof(p_operations)='array' and jsonb_array_length(p_operations) between 1 and 100
      and octet_length(p_operations::text)<=2000000,'Invalid batch.');
    perform pg_advisory_xact_lock(hashtextextended('mutation-account:'||actor,0));
    request_hash:=encode(sha256(convert_to(p_operations::text,'UTF8')),'hex');
    select * into existing from kindredly.mutations where id=p_id and kindredly.mutations.actor=mutation_batch.actor;
    if found then
        if existing.fingerprint<>request_hash then raise exception using errcode='K4090',message='This mutation identifier was reused.'; end if;
        return existing.response;
    end if;
    perform kindredly.rate(actor,'mutate',180,60);
    for command in select value from jsonb_array_elements(p_operations) loop
       name:=command->>'op'; input:=command->'data';
       if not kindredly.apply_identity(actor,name,input) then
         if not kindredly.apply_publishing(actor,name,input) then
           if not kindredly.apply_chat(actor,name,input) then
             if not kindredly.apply_community(actor,name,input) then
               raise exception using errcode='K4220',message='Unsupported operation.';
             end if;
           end if;
         end if;
       end if;
    end loop;
    output:=jsonb_build_object('id',p_id,'committed',true);
    insert into kindredly.mutations(actor,id,fingerprint,response) values(actor,p_id,request_hash,output);
    return output;
end $$;

revoke all on function public.kindredly_mutate(uuid,uuid,jsonb) from public, anon, authenticated;
grant execute on function public.kindredly_mutate(uuid,uuid,jsonb) to service_role;
revoke all on all functions in schema kindredly from public, anon, authenticated;
grant execute on all functions in schema kindredly to service_role;
