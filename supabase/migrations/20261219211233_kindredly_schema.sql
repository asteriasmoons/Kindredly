create schema kindredly;
revoke all on schema kindredly from public, anon, authenticated;
grant usage on schema kindredly to service_role;
alter default privileges in schema kindredly revoke execute on functions from public;
alter default privileges in schema kindredly grant select, insert, update, delete on tables to service_role;

create type kindredly.audience as enum ('Public','Followers','Friends','Only me');
create type kindredly.channel_kind as enum ('Text','Forum','Feed','Gallery','Announcements','Resources','Polls','Events','Showcase','Voice','Stage');
create type kindredly.permission as enum ('View channel','Publish','Publish announcements','Vote','Moderate','Manage community','Create invites','Join audio','Speak');
create type kindredly.target_kind as enum ('person','post','comment','conversation','message','community','channelMessage');
create type kindredly.notice_category as enum ('Social','Mentions','Messages','Communities','Events');
create type kindredly.approval_state as enum ('pending','approved','rejected');

create table kindredly.accounts (
    id uuid primary key,
    auth_id uuid unique references auth.users(id) on delete set null,
    status text not null default 'active' check (status in ('active','suspended','deleting','deleted')),
    created_at timestamptz not null default now(),
    deleted_at timestamptz,
    check (status <> 'active' or auth_id is not null)
);

create table kindredly.profiles (
    id uuid primary key references kindredly.accounts(id),
    name text not null default '' check (char_length(name) <= 40),
    bio text not null default '' check (char_length(bio) <= 500),
    interests text[] not null default '{}' check (cardinality(interests) <= 12),
    links text[] not null default '{}' check (cardinality(links) <= 8),
    avatar text not null default 'smile-2',
    palette text not null default 'Rose' check (palette in ('Rose','Lilac','Moss','Honey','Tide')),
    badges text[] not null default '{}',
    completed boolean not null default false,
    updated_at timestamptz not null default now()
);
create index profiles_name_idx on kindredly.profiles (lower(name), id);

create table kindredly.handles (
    handle text primary key check (handle ~ '^[a-z0-9_]{3,24}$'),
    account uuid not null references kindredly.accounts(id),
    current boolean not null default true,
    reserved_at timestamptz not null default now()
);
create unique index one_current_handle on kindredly.handles(account) where current;

create table kindredly.profile_sections (
    id uuid primary key default gen_random_uuid(),
    account uuid not null references kindredly.accounts(id),
    title text not null check (char_length(title) between 1 and 60),
    body text not null check (char_length(body) <= 2000),
    position integer not null check (position >= 0),
    unique(account, position) deferrable initially deferred
);
create table kindredly.private_settings (
    account uuid primary key references kindredly.accounts(id),
    visibility text not null default 'Everyone' check (visibility in ('Everyone','Approved followers')),
    contact text not null default 'Everyone' check (contact in ('Everyone','Friends only','No one')),
    default_audience kindredly.audience not null default 'Public',
    show_presence boolean not null default true,
    show_relationships boolean not null default true
);
create table kindredly.preferences (
    account uuid primary key references kindredly.accounts(id),
    appearance text not null default 'System' check (appearance in ('System','Light','Dark')),
    accent text not null default 'Rose' check (accent in ('Rose','Lilac','Moss','Honey','Tide')),
    chat_tint boolean not null default true,
    chronological boolean not null default true,
    hidden_suggestions jsonb not null default '[]' check (jsonb_typeof(hidden_suggestions)='array' and jsonb_array_length(hidden_suggestions)<=500)
);
create table kindredly.notification_preferences (
    account uuid references kindredly.accounts(id),
    category kindredly.notice_category,
    enabled boolean not null default true,
    primary key(account, category)
);
create table kindredly.presence (
    account uuid primary key references kindredly.accounts(id),
    state text not null default 'Online' check (state in ('Online','Away','Do not disturb','Invisible')),
    last_active timestamptz not null default now()
);
create table kindredly.devices (
    id uuid primary key,
    account uuid not null references kindredly.accounts(id),
    push_token text unique check (char_length(push_token) <= 256),
    platform text not null check (platform in ('ios','ipados')),
    updated_at timestamptz not null default now()
);
create table kindredly.contacts (
    id uuid primary key,
    source uuid not null references kindredly.accounts(id),
    destination uuid not null references kindredly.accounts(id),
    kind text not null check (kind in ('friend','follow')),
    accepted boolean not null default false,
    created_at timestamptz not null default now(),
    check (source <> destination)
);
create unique index directed_follows on kindredly.contacts(source,destination) where kind='follow';
create unique index symmetric_friends on kindredly.contacts(least(source,destination),greatest(source,destination)) where kind='friend';
create index contacts_inbound on kindredly.contacts(destination,kind,accepted,created_at desc);
create index contacts_outbound on kindredly.contacts(source,kind,accepted,created_at desc);

create table kindredly.blocks (
    account uuid references kindredly.accounts(id), target uuid references kindredly.accounts(id),
    created_at timestamptz not null default now(), primary key(account,target), check(account<>target)
);
create index blocks_reverse on kindredly.blocks(target,account);
create table kindredly.mutes (
    account uuid references kindredly.accounts(id), target uuid references kindredly.accounts(id),
    created_at timestamptz not null default now(), primary key(account,target), check(account<>target)
);

create table kindredly.media (
    id uuid primary key,
    owner uuid not null references kindredly.accounts(id),
    path text not null unique,
    filename text not null check(char_length(filename) between 1 and 255),
    content_type text not null,
    mime text not null,
    bytes bigint not null check(bytes between 1 and 50000000),
    state text not null default 'pending' check (state in ('pending','ready','removing')),
    created_at timestamptz not null default now(),
    ready_at timestamptz,
    check(path = owner::text || '/' || id::text)
);
create index media_owner_state on kindredly.media(owner,state,created_at);
create table kindredly.profile_media (
    account uuid references kindredly.profiles(id),
    position text check (position in ('avatar','banner')),
    media uuid not null references kindredly.media(id),
    primary key(account,position)
);

create table kindredly.communities (
    id uuid primary key,
    owner uuid not null references kindredly.accounts(id),
    name text not null check (char_length(name) between 2 and 60),
    about text not null default '' check (char_length(about) <= 800),
    public boolean not null default true,
    requires_approval boolean not null default false,
    capacity integer not null default 10000 check (capacity between 1 and 10000),
    keywords text[] not null default '{}' check (cardinality(keywords) <= 80),
    created_at timestamptz not null default now(),
    revision integer not null default 1,
    deleted_at timestamptz
);
create unique index community_owner_name on kindredly.communities(owner,lower(name)) where deleted_at is null;
create index public_community_cursor on kindredly.communities(created_at desc,id desc) where public and deleted_at is null;
create table kindredly.community_appearance (
    community uuid primary key references kindredly.communities(id),
    icon text not null default 'flower',
    palette text not null default 'Moss' check (palette in ('Rose','Lilac','Moss','Honey','Tide')),
    image uuid references kindredly.media(id),
    banner uuid references kindredly.media(id)
);
create table kindredly.rules (
    community uuid references kindredly.communities(id),
    version integer check(version>0),
    body text not null check (char_length(body)<=10000),
    created_at timestamptz not null default now(),
    primary key(community,version)
);
create table kindredly.members (
    community uuid references kindredly.communities(id),
    account uuid references kindredly.accounts(id),
    joined_at timestamptz not null default now(),
    primary key(community,account)
);
create index memberships_by_account on kindredly.members(account,community);
create table kindredly.rule_acceptances (
    community uuid, account uuid, version integer,
    accepted_at timestamptz not null default now(),
    primary key(community,account,version),
    foreign key(community,account) references kindredly.members(community,account) on delete cascade,
    foreign key(community,version) references kindredly.rules(community,version)
);
create table kindredly.roles (
    id uuid primary key, community uuid not null references kindredly.communities(id),
    name text not null check (char_length(name) between 1 and 40),
    position integer not null check (position>=0),
    unique(community,id),
    unique(community,position) deferrable initially deferred
);
create unique index community_role_names on kindredly.roles(community,lower(name));
create table kindredly.role_permissions (
    role uuid references kindredly.roles(id) on delete cascade,
    permission kindredly.permission,
    primary key(role,permission)
);
create table kindredly.role_assignments (
    community uuid, account uuid, role uuid,
    foreign key(community,account) references kindredly.members(community,account) on delete cascade,
    foreign key(community,role) references kindredly.roles(community,id) on delete cascade,
    primary key(community,account,role)
);
create table kindredly.categories (
    id uuid primary key, community uuid not null references kindredly.communities(id),
    name text not null check (char_length(name) between 1 and 50), position integer not null check (position>=0),
    unique(community,id), unique(community,position) deferrable initially deferred
);
create table kindredly.channels (
    id uuid primary key,
    community uuid not null references kindredly.communities(id),
    category uuid,
    name text not null check(name ~ '^[a-z0-9_-]{2,48}$'),
    kind kindredly.channel_kind not null,
    topic text not null default '' check (char_length(topic)<=800),
    position integer not null check(position>=0),
    slow_mode integer not null default 0 check(slow_mode between 0 and 21600),
    requires_approval boolean not null default false,
    deleted_at timestamptz,
    unique(community,id),
    foreign key(community,category) references kindredly.categories(community,id)
);
create unique index channel_active_names on kindredly.channels(community,name) where deleted_at is null;
create index channel_list on kindredly.channels(community,position,id) where deleted_at is null;
create table kindredly.channel_overrides (
    community uuid, channel uuid, role uuid, permission kindredly.permission, allowed boolean not null,
    primary key(channel,role,permission),
    foreign key(community,channel) references kindredly.channels(community,id) on delete cascade,
    foreign key(community,role) references kindredly.roles(community,id) on delete cascade,
    check(permission not in ('Manage community','Moderate','Create invites'))
);
create table kindredly.channel_preferences (
    channel uuid references kindredly.channels(id),
    account uuid references kindredly.accounts(id),
    subscribed boolean not null default false,
    last_read timestamptz,
    primary key(channel,account)
);
create table kindredly.community_preferences (
    community uuid references kindredly.communities(id), account uuid references kindredly.accounts(id),
    muted boolean not null default false, primary key(community,account)
);
create table kindredly.invites (
    id uuid primary key, community uuid not null references kindredly.communities(id),
    creator uuid not null references kindredly.accounts(id),
    code text not null unique check(code ~ '^[a-z0-9-]{24,80}$'),
    expires_at timestamptz not null, max_uses integer not null check(max_uses between 1 and 100),
    revoked_at timestamptz, redeemed integer not null default 0 check(redeemed between 0 and max_uses),
    created_at timestamptz not null default now(), unique(community,id)
);
create table kindredly.join_requests (
    community uuid references kindredly.communities(id), account uuid references kindredly.accounts(id),
    version integer not null, invite uuid, created_at timestamptz not null default now(),
    primary key(community,account),
    foreign key(community,version) references kindredly.rules(community,version),
    foreign key(community,invite) references kindredly.invites(community,id)
);
create table kindredly.redemptions (
    invite uuid references kindredly.invites(id), account uuid references kindredly.accounts(id),
    redeemed_at timestamptz not null default now(), primary key(invite,account)
);
create table kindredly.expressions (
    id uuid primary key, community uuid not null references kindredly.communities(id),
    name text not null check(name ~ '^[a-z0-9_]{2,24}$'),
    kind text not null check(kind in ('Emoji','Sticker')),
    media uuid not null references kindredly.media(id),
    unique(community,name)
);
create table kindredly.enforcement (
    id uuid primary key default gen_random_uuid(), community uuid not null references kindredly.communities(id),
    account uuid not null references kindredly.accounts(id), actor uuid not null references kindredly.accounts(id),
    kind text not null check(kind in ('warning','timeout','ban')),
    reason text not null check(char_length(reason) between 1 and 500),
    begins_at timestamptz not null default now(),
    ends_at timestamptz, revoked_at timestamptz,
    check((kind='timeout')=(ends_at is not null))
);
create index enforcement_lookup on kindredly.enforcement(community,account,kind,ends_at) where revoked_at is null;
create table kindredly.audit (
    id uuid primary key default gen_random_uuid(), community uuid not null references kindredly.communities(id),
    actor uuid not null references kindredly.accounts(id), action text not null,
    target uuid, detail text not null default '', created_at timestamptz not null default now()
);
create index audit_cursor on kindredly.audit(community,created_at desc,id desc);
create table kindredly.community_metrics (
    community uuid references kindredly.communities(id), day date,
    members integer not null, authors integer not null, posts integer not null, messages integer not null,
    primary key(community,day)
);

create table kindredly.conversations (
    id uuid primary key, owner uuid not null references kindredly.accounts(id),
    is_group boolean not null, direct_low uuid references kindredly.accounts(id), direct_high uuid references kindredly.accounts(id),
    requested_by uuid references kindredly.accounts(id), title text not null default '' check(char_length(title)<=60),
    icon text not null default 'heartlovechat', created_at timestamptz not null default now(), last_activity timestamptz not null default now(),
    deleted_at timestamptz,
    check (case when is_group then direct_low is null and direct_high is null and requested_by is null
                else direct_low is not null and direct_high is not null and direct_low<direct_high end)
);
create unique index direct_pair on kindredly.conversations(direct_low,direct_high) where not is_group and deleted_at is null;
create table kindredly.participants (
    conversation uuid references kindredly.conversations(id), account uuid references kindredly.accounts(id),
    joined_at timestamptz not null default now(), archived_at timestamptz, muted boolean not null default false,
    read_at timestamptz, primary key(conversation,account)
);
create index participant_inbox on kindredly.participants(account,conversation);
create table kindredly.group_invites (
    conversation uuid references kindredly.conversations(id), account uuid references kindredly.accounts(id),
    inviter uuid not null references kindredly.accounts(id),
    expires_at timestamptz not null default now()+interval '7 days',
    primary key(conversation,account)
);

create table kindredly.documents (
    id uuid primary key default gen_random_uuid(),
    owner uuid not null references kindredly.accounts(id),
    schema_version integer not null check(schema_version=1),
    blocks jsonb not null check(jsonb_typeof(blocks)='array' and jsonb_array_length(blocks)<=150 and octet_length(blocks::text)<=300000),
    body_text text not null check(octet_length(body_text)<=160000),
    created_at timestamptz not null default now()
);
create table kindredly.document_media (
    document uuid references kindredly.documents(id) on delete cascade,
    asset uuid references kindredly.media(id), block uuid, position integer not null check(position>=0),
    caption text not null default '' check(char_length(caption)<=1000),
    alt_text text not null default '' check(char_length(alt_text)<=1000),
    primary key(document,block,position)
);
create index media_document_lookup on kindredly.document_media(asset,document);
create table kindredly.posts (
    id uuid primary key, author uuid not null references kindredly.accounts(id),
    document uuid not null references kindredly.documents(id),
    channel uuid references kindredly.channels(id),
    audience kindredly.audience not null default 'Public',
    original uuid references kindredly.posts(id),
    title text not null default '' check(char_length(title)<=140),
    search tsvector not null,
    revision integer not null default 1 check(revision>=1),
    pinned boolean not null default false,
    locked boolean not null default false,
    approval kindredly.approval_state not null default 'approved',
    created_at timestamptz not null default now(), edited_at timestamptz, deleted_at timestamptz,
    check(id is distinct from original)
);
create index posts_author_cursor on kindredly.posts(author,created_at desc,id desc) where deleted_at is null;
create index posts_channel_cursor on kindredly.posts(channel,pinned desc,created_at desc,id desc) where deleted_at is null;
create index posts_public_cursor on kindredly.posts(created_at desc,id desc) where channel is null and audience='Public' and deleted_at is null;
create index posts_search on kindredly.posts using gin(search) where deleted_at is null;
create table kindredly.post_revisions (
    post uuid references kindredly.posts(id), revision integer, document uuid not null references kindredly.documents(id),
    title text not null, edited_at timestamptz not null default now(), primary key(post,revision)
);
create table kindredly.topics (tag text primary key check(char_length(tag) between 1 and 60));
create table kindredly.post_topics (post uuid references kindredly.posts(id) on delete cascade, tag text references kindredly.topics(tag), primary key(post,tag));
create index topic_posts on kindredly.post_topics(tag,post);
create table kindredly.mentions (post uuid references kindredly.posts(id), account uuid references kindredly.accounts(id), primary key(post,account));
create table kindredly.comments (
    id uuid primary key, post uuid not null references kindredly.posts(id), parent uuid,
    author uuid not null references kindredly.accounts(id),
    body text not null check(char_length(body)<=4000), created_at timestamptz not null default now(), edited_at timestamptz, deleted_at timestamptz,
    unique(post,id), foreign key(post,parent) references kindredly.comments(post,id),
    check(id is distinct from parent)
);
create index comments_thread on kindredly.comments(post,created_at,id);
create table kindredly.messages (
    id uuid primary key, conversation uuid references kindredly.conversations(id), channel uuid references kindredly.channels(id),
    author uuid not null references kindredly.accounts(id), document uuid not null references kindredly.documents(id),
    reply uuid references kindredly.messages(id), search tsvector not null,
    revision integer not null default 1 check(revision>=1), pinned boolean not null default false,
    approval kindredly.approval_state not null default 'approved',
    created_at timestamptz not null default now(), edited_at timestamptz, deleted_at timestamptz,
    check(num_nonnulls(conversation,channel)=1), check(id is distinct from reply)
);
create index conversation_messages on kindredly.messages(conversation,created_at desc,id desc);
create index channel_messages on kindredly.messages(channel,created_at desc,id desc);
create index message_search on kindredly.messages using gin(search) where deleted_at is null;
create table kindredly.message_revisions (
    message uuid references kindredly.messages(id), revision integer, document uuid not null references kindredly.documents(id),
    edited_at timestamptz not null default now(), primary key(message,revision)
);
create table kindredly.reactions (
    id uuid primary key, account uuid not null references kindredly.accounts(id),
    post uuid references kindredly.posts(id), comment uuid references kindredly.comments(id), message uuid references kindredly.messages(id),
    emoji text not null check(char_length(emoji) between 1 and 64),
    created_at timestamptz not null default now(),
    unique nulls not distinct(account,post,comment,message,emoji),
    check(num_nonnulls(post,comment,message)=1)
);
create index reaction_post on kindredly.reactions(post) where post is not null;
create index reaction_comment on kindredly.reactions(comment) where comment is not null;
create index reaction_message on kindredly.reactions(message) where message is not null;
create table kindredly.polls (
    post uuid references kindredly.posts(id), block uuid, question text not null check(char_length(question) between 1 and 300),
    multiple boolean not null, closes_at timestamptz,
    results text not null check (results in ('Always','After voting','After closing')),
    primary key(post,block)
);
create table kindredly.poll_options (
    post uuid, block uuid, option uuid, label text not null check(char_length(label) between 1 and 120),
    position integer not null check(position>=0), primary key(post,block,option),
    unique(post,block,position),
    foreign key(post,block) references kindredly.polls(post,block) on delete cascade
);
create table kindredly.ballots (
    id uuid not null unique, post uuid, block uuid, account uuid references kindredly.accounts(id),
    created_at timestamptz not null default now(), primary key(post,block,account),
    foreign key(post,block) references kindredly.polls(post,block) on delete cascade
);
create table kindredly.ballot_choices (
    post uuid, block uuid, account uuid, option uuid,
    primary key(post,block,account,option),
    foreign key(post,block,account) references kindredly.ballots(post,block,account) on delete cascade,
    foreign key(post,block,option) references kindredly.poll_options(post,block,option) on delete cascade
);

create table kindredly.events (
    post uuid primary key references kindredly.posts(id),
    starts_at timestamptz not null, zone text not null,
    cancelled boolean not null default false
);
create index upcoming_events on kindredly.events(starts_at,post) where not cancelled;
create table kindredly.rsvps (
    post uuid references kindredly.events(post), account uuid references kindredly.accounts(id),
    status text not null check(status in ('Going','Interested','Can''t go')),
    reminder_at timestamptz, reminded_at timestamptz, primary key(post,account)
);
create table kindredly.bookmarks (
    account uuid references kindredly.accounts(id), post uuid references kindredly.posts(id),
    created_at timestamptz not null default now(), primary key(account,post)
);
create table kindredly.collections (
    id uuid primary key, account uuid not null references kindredly.accounts(id),
    name text not null check(char_length(name) between 1 and 50), position integer not null check(position>=0),
    unique(account,id)
);
create unique index collection_names on kindredly.collections(account,lower(name));
create table kindredly.collection_posts (
    account uuid, collection uuid, post uuid, position integer not null check(position>=0),
    primary key(collection,post),
    foreign key(account,collection) references kindredly.collections(account,id) on delete cascade,
    foreign key(account,post) references kindredly.bookmarks(account,post) on delete cascade
);
create table kindredly.drafts (
    account uuid references kindredly.accounts(id), key text check(char_length(key) between 1 and 80),
    payload jsonb not null check(jsonb_typeof(payload)='object' and octet_length(payload::text)<=310000),
    updated_at timestamptz not null default now(), primary key(account,key)
);
create table kindredly.reports (
    id uuid primary key, reporter uuid not null references kindredly.accounts(id),
    target_kind kindredly.target_kind not null, target uuid not null,
    community uuid references kindredly.communities(id),
    reason text not null check(reason in ('Spam','Harassment','Privacy','Safety','Other')),
    notes text not null check(char_length(notes)<=2000),
    status text not null default 'Open' check(status in ('Open','Resolved','Dismissed')),
    created_at timestamptz not null default now(), resolved_at timestamptz
);
create unique index open_report on kindredly.reports(reporter,target_kind,target) where status='Open';
create index report_queue on kindredly.reports(community,status,created_at desc,id);
create table kindredly.notifications (
    id uuid primary key default gen_random_uuid(),
    recipient uuid not null references kindredly.accounts(id), actor uuid references kindredly.accounts(id),
    category kindredly.notice_category not null, action text not null,
    target_kind kindredly.target_kind, target uuid, key text not null,
    created_at timestamptz not null default now(), read_at timestamptz,
    unique(recipient,key), check((target_kind is null)=(target is null))
);
create index notification_cursor on kindredly.notifications(recipient,created_at desc,id desc);
create table kindredly.delivery (
    notification uuid references kindredly.notifications(id) on delete cascade, device uuid references kindredly.devices(id) on delete cascade,
    state text not null check(state in ('pending','delivered','failed')), attempts integer not null default 0,
    updated_at timestamptz not null default now(), primary key(notification,device)
);
create table kindredly.mutations (
    actor uuid references kindredly.accounts(id), id uuid, fingerprint text not null,
    response jsonb, created_at timestamptz not null default now(), primary key(actor,id)
);
create table kindredly.rate_windows (
    account uuid references kindredly.accounts(id), operation text, window_start timestamptz,
    used integer not null check(used>0), primary key(account,operation,window_start)
);
create table kindredly.jobs (
    id uuid primary key default gen_random_uuid(), account uuid references kindredly.accounts(id),
    kind text not null check(kind in ('export','delete','media_cleanup')),
    subject uuid, status text not null default 'queued' check(status in ('queued','running','done','retry','failed')),
    attempts integer not null default 0, available_at timestamptz not null default now(),
    lease uuid, lease_until timestamptz, created_at timestamptz not null default now(), completed_at timestamptz
);
create index job_ready on kindredly.jobs(available_at,id) where status in ('queued','retry','running');
create unique index active_account_job on kindredly.jobs(account,kind) where kind in ('export','delete') and status in ('queued','running','retry');
create unique index asset_cleanup_job on kindredly.jobs(subject) where kind='media_cleanup' and status in ('queued','running','retry');
create table kindredly.integration_contracts (
    id uuid primary key default gen_random_uuid(), community uuid not null references kindredly.communities(id),
    scopes text[] not null, revoked_at timestamptz
);

do $$
declare t record;
begin
    for t in select tablename from pg_tables where schemaname='kindredly' loop
        execute format('alter table kindredly.%I enable row level security',t.tablename);
        execute format('revoke all on kindredly.%I from public, anon, authenticated',t.tablename);
        execute format('grant select, insert, update, delete on kindredly.%I to service_role',t.tablename);
    end loop;
end $$;
revoke update, delete on kindredly.audit from service_role;
