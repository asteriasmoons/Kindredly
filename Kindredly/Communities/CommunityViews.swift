import SwiftUI
import UniformTypeIdentifiers

struct CommunitiesScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var query = ""
    @State private var search = ""
    @State private var create = false
    @State private var invite = false
    @State private var code = ""
    @State private var opened: CommunityEntry?

    var body: some View {
        PageContent {
            SearchField(prompt: "Find a community", text: $query)
            SectionHeading("Your communities")
            let spaces = store.workspace.communities.filter { query.isEmpty || "\($0.name) \($0.about)".searchKey.contains(query.searchKey) }
            let joined = spaces.filter { $0.member(store.me) != nil }
            if joined.isEmpty {
                KindredEmpty(title: "Find a place to belong", detail: "Create a community, browse public spaces, or open an invitation.", icon: "groupfill")
            }
            ForEach(joined) { CommunityRow(community: $0) }
            SectionHeading("Discover")
            let discover = spaces.filter { $0.isPublic && $0.member(store.me) == nil }
            SectionStatus(section: .communities(search))
            if discover.isEmpty && !store.awaiting(.communities(search)) { Text("No public communities to show.").font(.subheadline).foregroundStyle(.secondary) }
            ForEach(discover) { CommunityRow(community: $0) }
            LoadMore(section: .communities(search))
        }
        .connected(to: .communities(search))
        .refreshable { await store.sync(); await store.refresh(.communities(search)) }
        .task(id: query) {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            search = query.cleaned
        }
        .navigationTitle("Communities")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { create = true } label: { AssetLabel("Create community", "addwavy") }
                    Button { invite = true } label: { AssetLabel("Open invitation", "partyinvite") }
                } label: { AssetIcon("addwavy").frame(minWidth: 44, minHeight: 44) }.accessibilityLabel("Community actions")
            }
        }
        .sheet(isPresented: $create) { CommunityCreate { opened = CommunityEntry(id: $0, code: nil) } }
        .navigationDestination(item: $opened) { CommunityScreen(id: $0.id, inviteCode: $0.code) }
        .alert("Open invitation", isPresented: $invite) {
            TextField("Invitation link or code", text: $code).textInputAutocapitalization(.never)
            Button("Cancel", role: .cancel) {}
            Button("Open") {
                Task { if let entry = await store.openInvitation(CommunityEntry.inviteToken(code)) { opened = entry } }
            }
        }
    }
}

struct CommunityRow: View {
    @Environment(KindredStore.self) private var store
    let community: Community
    var showHide = false

    var body: some View {
        HStack(spacing: 8) {
            NavigationLink(value: KindredRoute.community(community.id)) {
                HStack(spacing: 12) {
                    KindredAvatar(name: community.name, icon: community.icon, palette: community.palette, media: community.image)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(community.name).font(.subheadline.weight(.semibold))
                        if !community.about.isEmpty { Text(community.about).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
                        Text(community.joinRequests[store.me] != nil ? "Request pending" : "\(community.memberTotal) members")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !showHide { AssetIcon("chevright", size: 14).foregroundStyle(.secondary) }
                }
            }.buttonStyle(.plain)
            if showHide {
                Menu {
                    Button("Hide suggestion") {
                        store.perform { try store.change { $0.preferences.hiddenSuggestions.insert(Target(.community, community.id)) } }
                    }
                } label: { AssetIcon("menumore", size: 17).frame(minWidth: 36, minHeight: 44) }.accessibilityLabel("Suggestion actions")
            }
        }.kindredCard(padding: 12)
    }
}

private struct CommunityCreate: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let complete: (UUID) -> Void
    @State private var name = ""
    @State private var about = ""
    @State private var rules = ""
    @State private var open = true
    @State private var approval = false
    @State private var palette = KindredPalette.lilac
    @State private var icon = "flower"

    var body: some View {
        NavigationStack {
            Form {
                Section("Identity") {
                    TextField("Name", text: $name)
                    TextField("Description", text: $about, axis: .vertical).lineLimit(2...6)
                    Picker("Icon", selection: $icon) {
                        ForEach(KindredDesign.spaceIcons, id: \.self) { AssetLabel($0, $0).tag($0) }
                    }
                    Picker("Accent", selection: $palette) {
                        ForEach(KindredPalette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                Section("Entry") {
                    Toggle("Discoverable in public search", isOn: $open)
                    Toggle("Approve new members", isOn: $approval)
                    TextField("Community rules", text: $rules, axis: .vertical).lineLimit(3...8)
                }
            }
            .navigationTitle("New community")
            .toolbar {
                kindredClose { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        store.perform {
                            let id = try store.createCommunity(name, about: about, rules: rules, isPublic: open, approval: approval, icon: icon, palette: palette)
                            dismiss()
                            complete(id)
                        }
                    }.disabled(name.cleaned.count < 2)
                }
            }
        }
    }
}

struct CommunityScreen: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    var inviteCode: String?
    @State private var collapsed: Set<UUID> = []
    @State private var agreed = false
    @State private var leave = false
    @State private var reporting = false

    /// An invited visitor can preview a private community only through the invitation.
    private var section: RemoteSection {
        if let inviteCode, store.workspace.community(id)?.member(store.me) == nil { return .invite(inviteCode) }
        return .community(id)
    }

    var body: some View {
        Group {
            if let community = store.workspace.community(id),
               community.isPublic || community.member(store.me) != nil ||
               community.joinRequests[store.me] != nil || inviteCode.flatMap(store.communityForInvite)?.id == id {
                PageContent {
                    SectionStatus(section: section)
                    header(community)
                    if let member = community.member(store.me),
                       member.acceptedRules == community.ruleVersion || community.owner == store.me {
                        channels(community)
                    } else {
                        entry(community)
                    }
                }
                .tint(community.palette.tint)
                .navigationTitle(community.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { menu(community) }
                }
            } else {
                PageContent {
                    SectionStatus(section: section)
                    if !store.awaiting(section) {
                        KindredEmpty(title: "Community unavailable", detail: "You may need an invitation or a different membership.", icon: "groupfill")
                    }
                }
            }
        }
        .connected(to: section)
        .refreshable { await store.refresh(section) }
        .sheet(isPresented: $reporting) { ReportSheet(target: Target(.community, id)) }
        .confirmationDialog("Leave this community?", isPresented: $leave, titleVisibility: .visible) {
            Button("Leave community", role: .destructive) { store.perform { try store.leaveCommunity(id) } }
        }
    }

    private func header(_ community: Community) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            KindredBanner(palette: community.palette, icon: community.icon, media: community.banner)
            VStack(alignment: .leading, spacing: 8) {
                Text(community.name).font(.system(.title, design: .serif, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text(community.about).font(.subheadline).foregroundStyle(.secondary)
                if community.member(store.me) != nil {
                    NavigationLink(value: KindredRoute.members(id)) {
                        AssetLabel("\(community.memberTotal) members", "groupfill", size: 17)
                    }.font(.footnote.weight(.semibold))
                } else {
                    Text(community.isPublic ? "Public community" : "Invitation only").font(.footnote).foregroundStyle(.secondary)
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }.background(KindredDesign.paper, in: RoundedRectangle(cornerRadius: 20))
            .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private func entry(_ community: Community) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            SectionHeading(community.member(store.me) == nil ? "Before you join" : "Updated rules")
            if !community.rules.isEmpty {
                Text(community.rules).textSelection(.enabled)
                Toggle("I agree to these rules", isOn: $agreed)
            }
            if community.joinRequests[store.me] != nil {
                Text("Your membership request is pending.").font(.subheadline)
                Button("Withdraw request") { store.perform { try store.leaveCommunity(id) } }
            } else {
                Button(community.member(store.me) != nil ? "Accept rules" : community.approvalRequired ? "Request to join" : "Join community") {
                    store.perform {
                        if community.member(store.me) != nil { try store.reacceptRules(id, version: community.ruleVersion) }
                        else { try store.join(id, rules: community.ruleVersion, code: inviteCode) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!community.rules.isEmpty && !agreed)
            }
        }.kindredCard()
            .onChange(of: community.ruleVersion) { _, _ in agreed = false }
    }

    private func menu(_ community: Community) -> some View {
        Menu {
            if community.member(store.me) != nil {
                NavigationLink(value: KindredRoute.members(id)) { AssetLabel("Member directory", "groupfill") }
                if community.allows(.manage, user: store.me) || community.allows(.invite, user: store.me) {
                    NavigationLink(value: KindredRoute.communitySettings(id)) { AssetLabel("Community settings", "settings") }
                }
                if community.allows(.moderate, user: store.me) {
                    NavigationLink(value: KindredRoute.moderation(id)) { AssetLabel("Moderation", "starshield") }
                }
                if community.owner != store.me {
                    Button("Leave community", role: .destructive) { leave = true }
                }
            }
            if community.owner != store.me && store.canSee(Target(.community, id)) {
                Button("Report community") { reporting = true }
            }
        } label: { AssetIcon("menumore").frame(minWidth: 44, minHeight: 44) }.accessibilityLabel("Community actions")
    }

    @ViewBuilder
    private func channels(_ community: Community) -> some View {
        let visible = community.channels.filter { community.allows(.view, user: store.me, channel: $0) }
        if visible.isEmpty { KindredEmpty(title: "No available channels", detail: "Channels appear here when your role has access.", icon: "chathashtag") }
        let ungrouped = visible.filter { $0.category == nil }
        if !ungrouped.isEmpty {
            VStack(alignment: .leading, spacing: 0) { ForEach(ungrouped) { channelRow($0) } }.kindredCard(padding: 11)
        }
        ForEach(community.categories) { category in
            let listed = visible.filter { $0.category == category.id }
            if !listed.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        if collapsed.contains(category.id) { collapsed.remove(category.id) } else { collapsed.insert(category.id) }
                    } label: {
                        HStack {
                            Text(category.name).font(.subheadline.weight(.semibold))
                            Spacer()
                            AssetIcon(collapsed.contains(category.id) ? "chevright" : "chevdown", size: 13)
                        }.frame(minHeight: 38).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if !collapsed.contains(category.id) { ForEach(listed) { channelRow($0) } }
                }.kindredCard(padding: 11)
            }
        }
    }

    private func channelRow(_ channel: CommunityChannel) -> some View {
        let scope = PostScope(community: id, channel: channel.id)
        return NavigationLink(value: KindredRoute.channel(scope)) {
            HStack(spacing: 10) {
                AssetIcon(channel.kind.icon, size: 18).foregroundStyle(.tint)
                Text(channel.name).fontWeight(store.unread(scope) ? .semibold : .regular)
                Spacer()
                if store.unread(scope) { Circle().fill(.tint).frame(width: 7, height: 7).accessibilityLabel("Unread") }
            }.frame(minHeight: 41).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct ChannelScreen: View {
    @Environment(KindredStore.self) private var store
    let scope: PostScope
    @State private var composer: ComposerRequest?
    @State private var query = ""
    @State private var search = ""
    @State private var order = ChannelOrder.newest
    @State private var limit = 20
    @State private var pollFilter = PollFilter.all

    enum ChannelOrder: String, CaseIterable { case newest = "Newest", oldest = "Oldest", active = "Most discussed" }
    enum PollFilter: String, CaseIterable { case all = "All polls", open = "Open", closed = "Closed" }

    var body: some View {
        Group {
            if let (community, channel) = store.channel(scope) {
                Group {
                    switch channel.kind {
                    case .text: ChatScreen(space: .channel(scope), embedded: true)
                    case .voice, .stage: AudioChannelView(community: community, channel: channel)
                    default: entries(community, channel)
                    }
                }
                .tint(community.palette.tint)
                .navigationTitle(channel.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if channel.kind == .announcements {
                        ToolbarItem(placement: .primaryAction) {
                            IconButton(title: community.subscriptions.contains(channel.id) ? "Unsubscribe" : "Subscribe", icon: "bellfill") {
                                store.perform { try store.toggleSubscription(scope) }
                            }
                        }
                    }
                }
                .task { store.markRead(.channel(scope)) }
            } else {
                PageContent {
                    SectionStatus(section: .channel(scope.channel))
                    if !store.awaiting(.channel(scope.channel)) {
                        KindredEmpty(title: "Channel unavailable", detail: "You don’t currently have permission to view this channel.", icon: "lockwavy")
                    }
                }
            }
        }
        .sheet(item: $composer) { Composer(request: $0) }
        .connected(to: .channel(scope.channel))
    }

    private func entries(_ community: Community, _ channel: CommunityChannel) -> some View {
        PageContent {
            VStack(alignment: .leading, spacing: 8) {
                AssetLabel(channel.kind.rawValue, channel.kind.icon).font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                if !channel.topic.isEmpty { Text(channel.topic).font(.subheadline).foregroundStyle(.secondary) }
                if community.allows(channel.kind == .announcements ? .official : .publish, user: store.me, channel: channel) {
                    Button { composer = ComposerRequest(scope: scope) } label: {
                        AssetLabel(store.workspace.drafts["channel-\(scope.channel)"] == nil ? channel.kind.createTitle : "Continue draft", "editpencil")
                    }.buttonStyle(.borderedProminent)
                }
            }.kindredCard()
            if channel.kind == .polls {
                Picker("Polls", selection: $pollFilter) {
                    ForEach(PollFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
            }
            if [.forum, .resources, .gallery, .showcase].contains(channel.kind) {
                SearchField(prompt: channel.kind == .gallery ? "Find an album or caption" : "Search this channel", text: $query)
            }
            if [.forum, .feed, .resources].contains(channel.kind) {
                Picker("Sort", selection: $order) {
                    ForEach(ChannelOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu)
            }
            let posts = listed(channel)
            SectionStatus(section: .channel(scope.channel))
            if posts.isEmpty && store.awaiting(.channel(scope.channel)) {
                EmptyView()
            } else if posts.isEmpty {
                KindredEmpty(title: "Nothing in this channel yet", detail: "New \(channel.kind.rawValue.lowercased()) entries will appear here.", icon: channel.kind.icon)
            } else if channel.kind == .gallery {
                gallery(posts)
            } else if channel.kind == .events {
                events(posts)
            } else if channel.kind == .resources || channel.kind == .forum {
                ForEach(posts.prefix(limit)) { summary($0, channel: channel) }
            } else {
                ForEach(posts.prefix(limit)) { PostCard(post: $0) }
            }
            if posts.count > limit { Button("Show more") { limit += 20 } }
            else { LoadMore(section: .channel(scope.channel)) { limit += 50 } }
        }
        .refreshable { await store.refresh(.channel(scope.channel)) }
        .connected(to: search.isEmpty ? nil : .channelSearch(scope.channel, search))
        .task(id: query) {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            search = query.cleaned
        }
    }

    private func summary(_ post: Post, channel: CommunityChannel) -> some View {
        NavigationLink(value: KindredRoute.post(post.id)) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(post.title).font(.headline)
                    Spacer()
                    if post.pinned { AssetIcon("pin", size: 15) }
                    if post.locked { AssetIcon("lockwavy", size: 15) }
                    AssetIcon("chevright", size: 14).foregroundStyle(.secondary)
                }
                Text(post.document.plainText).font(.subheadline).lineLimit(2).foregroundStyle(.secondary)
                if !post.tags.isEmpty { Text(post.tags.joined(separator: " · ")).font(.caption).foregroundStyle(.tint) }
                if channel.kind == .resources && post.revision > 1 { Text("Revision \(post.revision)").font(.caption).foregroundStyle(.secondary) }
            }.kindredCard()
        }.buttonStyle(.plain)
    }

    private func gallery(_ posts: [Post]) -> some View {
        let albums = Dictionary(grouping: posts.prefix(limit)) { $0.tags.first ?? "Gallery" }
        return VStack(alignment: .leading, spacing: 15) {
            ForEach(albums.keys.sorted(), id: \.self) { key in
                SectionHeading(key)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 11)], spacing: 11) {
                    ForEach(albums[key] ?? []) { post in
                        NavigationLink(value: KindredRoute.post(post.id)) {
                            VStack(alignment: .leading, spacing: 8) {
                                if let item = post.document.attachments.first, UTType(item.contentType)?.conforms(to: .image) == true {
                                    KindredImage(item: item, compact: true).frame(height: 125).clipShape(RoundedRectangle(cornerRadius: 10))
                                } else {
                                    AssetIcon("docsmedia", size: 33).frame(maxWidth: .infinity, minHeight: 90)
                                }
                                if !post.title.isEmpty { Text(post.title).font(.footnote.weight(.semibold)).lineLimit(2) }
                            }.kindredCard(padding: 9)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func events(_ posts: [Post]) -> some View {
        let periods = Dictionary(grouping: posts.prefix(limit)) { post -> Date in
            let date = post.eventStart ?? post.createdAt
            return Calendar.current.dateInterval(of: .month, for: date)?.start ?? date
        }
        return VStack(alignment: .leading, spacing: 15) {
            ForEach(periods.keys.sorted(), id: \.self) { date in
                SectionHeading(date.formatted(.dateTime.month(.wide).year()))
                ForEach(periods[date] ?? []) { PostCard(post: $0) }
            }
        }
    }

    private func listed(_ channel: CommunityChannel) -> [Post] {
        let found = Set(search.isEmpty ? [] : store.connected?.state(.channelSearch(scope.channel, search)).results.posts ?? [])
        return store.workspace.posts.filter { post in
            guard post.scope == scope, store.canRead(post),
                  query.isEmpty || found.contains(post.id) || "\(post.title) \(post.tags.joined(separator: " ")) \(post.document.plainText)".searchKey.contains(query.searchKey) else { return false }
            if channel.kind == .polls && pollFilter != .all {
                let hasOpen = post.document.polls.contains {
                    if case let .poll(poll) = $0.payload { return poll.closesAt.map { $0 > Date() } ?? true }
                    return false
                }
                return pollFilter == .open ? hasOpen : !hasOpen
            }
            return true
        }.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            if channel.kind == .events { return (lhs.eventStart ?? lhs.createdAt) < (rhs.eventStart ?? rhs.createdAt) }
            if order == .active {
                let left = store.replyCount(lhs)
                let right = store.replyCount(rhs)
                if left != right { return left > right }
            }
            return order == .oldest ? lhs.createdAt < rhs.createdAt : lhs.createdAt > rhs.createdAt
        }
    }
}
