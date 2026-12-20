import SwiftUI

struct CommunitySettingsScreen: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @State private var channelEdit: ChannelEditorRequest?
    @State private var categoryEdit = false
    @State private var categoryName = ""
    @State private var editingCategory: UUID?
    @State private var removingCategory: ChannelCategory?
    @State private var reorder = false
    @State private var erase = false
    @State private var transfer: Person?

    var body: some View {
        Form {
            if let community = store.workspace.community(id),
               community.allows(.manage, user: store.me) || community.allows(.invite, user: store.me) {
                if community.allows(.manage, user: store.me) {
                    Section("Community") {
                        NavigationLink("Identity, rules and appearance") { CommunityIdentityEditor(community: community) }
                        Toggle("Mute announcements", isOn: Binding(
                            get: { store.workspace.community(id)?.muted ?? false },
                            set: { value in store.perform { try store.updateCommunity(id, audit: "Changed notification preference") { $0.muted = value } } }
                        ))
                        if community.owner == store.me {
                            NavigationLink("Roles and permissions") { RoleList(id: id) }
                        }
                        NavigationLink("Emoji and stickers") { ExpressionsScreen(id: id) }
                        if community.allows(.moderate, user: store.me) {
                            NavigationLink("Insights") { CommunityInsights(id: id) }
                            NavigationLink("Audit history") { AuditScreen(id: id) }
                        }
                    }
                    Section("Categories") {
                        ForEach(community.categories) { category in
                            Button(category.name) { editingCategory = category.id; categoryName = category.name; categoryEdit = true }
                                .swipeActions {
                                    Button("Remove", role: .destructive) { removingCategory = category }
                                }
                        }.onMove { source, destination in
                            store.perform { try store.updateCommunity(id, audit: "Reordered categories") { $0.categories.move(fromOffsets: source, toOffset: destination) } }
                        }
                        Button("Add category") { editingCategory = nil; categoryName = ""; categoryEdit = true }
                    }
                    Section("Channels") {
                        ForEach(community.channels) { channel in
                            Button { channelEdit = ChannelEditorRequest(community: id, channel: channel.id) } label: {
                                AssetLabel(channel.name, channel.kind.icon)
                            }
                        }.onMove { source, destination in
                            store.perform { try store.updateCommunity(id, audit: "Reordered channels") { $0.channels.move(fromOffsets: source, toOffset: destination) } }
                        }
                        Button("Add channel") { channelEdit = ChannelEditorRequest(community: id, channel: nil) }
                    }
                }
                if community.allows(.invite, user: store.me) {
                    Section("Access") { NavigationLink("Invitations") { InviteScreen(id: id) } }
                }
                if community.owner == store.me {
                    Section("Ownership") {
                        Menu("Transfer ownership") {
                            ForEach(community.members.filter { !$0.banned && $0.id != store.me }) { member in
                                if let person = store.workspace.person(member.id), !store.workspace.blocks.contains(person.id) {
                                    Button(person.name) { transfer = person }
                                }
                            }
                        }.disabled(!community.members.contains { !$0.banned && $0.id != store.me })
                        Button("Delete community", role: .destructive) { erase = true }
                    }
                }
            } else { Text("Your role can’t manage this community.") }
        }
        .environment(\.editMode, .constant(reorder ? .active : .inactive))
        .navigationTitle("Community settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.workspace.community(id)?.allows(.manage, user: store.me) == true {
                ToolbarItem(placement: .primaryAction) { Button(reorder ? "Done" : "Reorder") { reorder.toggle() } }
            }
        }
        .sheet(item: $channelEdit) { ChannelEditor(request: $0) }
        .alert(editingCategory == nil ? "New category" : "Rename category", isPresented: $categoryEdit) {
            TextField("Name", text: $categoryName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { saveCategory() }
        }
        .confirmationDialog("Remove category?", isPresented: Binding(get: { removingCategory != nil }, set: { if !$0 { removingCategory = nil } })) {
            Button("Remove category", role: .destructive) {
                guard let removingCategory else { return }
                store.perform {
                    try store.updateCommunity(id, audit: "Removed category") { value in
                        value.categories.removeAll { $0.id == removingCategory.id }
                        for index in value.channels.indices where value.channels[index].category == removingCategory.id {
                            value.channels[index].category = nil
                        }
                    }
                }
            }
        } message: { Text("Channels in this category move into the main list.") }
        .confirmationDialog("Delete this community?", isPresented: $erase, titleVisibility: .visible) {
            Button("Delete permanently", role: .destructive) {
                if store.perform({ try store.deleteCommunity(id) }) { dismiss() }
            }
        } message: { Text("This removes its channels, posts, and messages from this workspace.") }
        .confirmationDialog("Transfer ownership?", isPresented: Binding(get: { transfer != nil }, set: { if !$0 { transfer = nil } })) {
            Button("Transfer ownership", role: .destructive) {
                guard let transfer else { return }
                store.perform {
                    try store.updateCommunity(id, audit: "Transferred ownership") {
                        guard $0.owner == store.me, let member = $0.member(transfer.id), member.acceptedRules == $0.ruleVersion else {
                            throw KindredError("This member is no longer eligible.")
                        }
                        $0.owner = member.id
                    }
                }
            }
        } message: { Text("The new owner receives full control of this community.") }
    }

    private func saveCategory() {
        store.perform {
            let name = categoryName.cleaned
            try store.updateCommunity(id, audit: editingCategory == nil ? "Added category" : "Renamed category") { value in
                guard (1...50).contains(name.count), !value.categories.contains(where: { $0.id != editingCategory && $0.name.searchKey == name.searchKey })
                else { throw KindredError("Use a distinct category name up to 50 characters.") }
                if let index = value.categories.firstIndex(where: { $0.id == editingCategory }) { value.categories[index].name = name }
                else { value.categories.append(ChannelCategory(name: name)) }
            }
        }
    }
}

private struct CommunityIdentityEditor: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var community: Community
    @State private var avatar: [BlockMedia] = []
    @State private var banner: [BlockMedia] = []
    @State private var keywords = ""
    @State private var initialized = false

    init(community: Community) {
        _community = State(initialValue: community)
    }

    var body: some View {
        Form {
            Section("Identity") {
                TextField("Name", text: $community.name)
                TextField("Description", text: $community.about, axis: .vertical).lineLimit(2...6)
                Picker("Icon", selection: $community.icon) {
                    ForEach(KindredDesign.spaceIcons, id: \.self) { AssetLabel($0, $0).tag($0) }
                }
                Picker("Accent", selection: $community.palette) {
                    ForEach(KindredPalette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                DisclosureGroup("Community image") { MediaInputs(kind: .image, items: $avatar) }
                DisclosureGroup("Community banner") { MediaInputs(kind: .image, items: $banner) }
            }
            Section("Access") {
                Toggle("Public community", isOn: $community.isPublic)
                Toggle("Review membership requests", isOn: $community.approvalRequired)
                Stepper("Capacity: \(community.capacity)", value: $community.capacity, in: 10...10_000, step: 10)
                TextField("Rules", text: $community.rules, axis: .vertical).lineLimit(3...10)
            }
            Section("Content filter") {
                TextField("Blocked phrases, separated by commas", text: $keywords, axis: .vertical)
            }
        }
        .navigationTitle("Community identity")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            avatar = [community.image].compactMap { $0 }
            banner = [community.banner].compactMap { $0 }
            keywords = community.keywords.joined(separator: ", ")
        }
    }

    private func save() {
        if store.perform({
            let name = community.name.cleaned
            guard (2...60).contains(name.count), community.about.count <= 800, community.rules.count <= 10_000,
                  !store.workspace.communities.contains(where: { $0.id != community.id && $0.owner == community.owner && $0.name.searchKey == name.searchKey })
            else { throw KindredError("Check the name and length of your description or rules.") }
            try store.updateCommunity(community.id, audit: "Updated settings") { value in
                value.name = name
                value.about = community.about.cleaned
                value.icon = community.icon
                value.palette = community.palette
                value.image = avatar.first
                value.banner = banner.first
                value.isPublic = community.isPublic
                value.approvalRequired = community.approvalRequired
                value.capacity = community.capacity
                if value.rules != community.rules.cleaned {
                    value.rules = community.rules.cleaned
                    value.ruleVersion += 1
                }
                value.keywords = Array(keywords.split(separator: ",").map { $0.cleaned.searchKey }.filter { !$0.isEmpty }.prefix(80))
            }
        }) { dismiss() }
    }
}

private struct ChannelEditorRequest: Identifiable {
    var id: UUID { channel ?? community }
    let community: UUID
    let channel: UUID?
}

private struct ChannelEditor: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let request: ChannelEditorRequest
    @State private var value = CommunityChannel(name: "", kind: .text)
    @State private var removing = false

    var body: some View {
        NavigationStack {
            Form {
                if let community = store.workspace.community(request.community), community.allows(.manage, user: store.me) {
                    Section("Channel") {
                        TextField("Name", text: $value.name).textInputAutocapitalization(.never)
                        TextField("Description", text: $value.topic, axis: .vertical)
                        if request.channel == nil {
                            Picker("Type", selection: $value.kind) {
                                ForEach(ChannelKind.allCases) { AssetLabel($0.rawValue, $0.icon).tag($0) }
                            }
                        }
                        Picker("Category", selection: $value.category) {
                            Text("No category").tag(UUID?.none)
                            ForEach(community.categories) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                    Section("Safeguards") {
                        if value.kind == .text {
                            Picker("Slow mode", selection: $value.slowMode) {
                                ForEach([0, 5, 10, 30, 60, 300], id: \.self) { Text($0 == 0 ? "Off" : "\($0) seconds").tag($0) }
                            }
                        }
                        if value.kind != .voice && value.kind != .stage {
                            Toggle("Require content approval", isOn: $value.requiresApproval)
                        }
                    }
                    if community.owner == store.me && !community.roles.isEmpty {
                        Section("Role overrides") {
                            ForEach(community.roles) { role in
                                DisclosureGroup(role.name) {
                                    ForEach(CommunityPermission.allCases.filter { ![.manage, .invite, .moderate].contains($0) }, id: \.self) { permission in
                                        Picker(permission.rawValue, selection: override(role.id, permission)) {
                                            Text("Inherit").tag(0)
                                            Text("Allow").tag(1)
                                            Text("Deny").tag(2)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if request.channel != nil { Button("Delete channel", role: .destructive) { removing = true } }
                }
            }
            .navigationTitle(request.channel == nil ? "New channel" : "Edit channel")
            .toolbar {
                kindredClose { dismiss() }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            }
            .task {
                if let existing = store.workspace.community(request.community)?.channels.first(where: { $0.id == request.channel }) { value = existing }
            }
            .confirmationDialog("Delete this channel?", isPresented: $removing, titleVisibility: .visible) {
                Button("Delete channel", role: .destructive, action: remove)
            } message: { Text("This permanently removes its messages and posts from this workspace.") }
        }
    }

    private func override(_ role: UUID, _ permission: CommunityPermission) -> Binding<Int> {
        Binding(get: {
            guard let rule = value.overrides.first(where: { $0.role == role }) else { return 0 }
            return rule.deny.contains(permission) ? 2 : rule.allow.contains(permission) ? 1 : 0
        }, set: { choice in
            var rule = value.overrides.first(where: { $0.role == role }) ?? ChannelOverride(role: role)
            rule.allow.remove(permission)
            rule.deny.remove(permission)
            if choice == 1 { rule.allow.insert(permission) }
            if choice == 2 { rule.deny.insert(permission) }
            value.overrides.removeAll { $0.role == role }
            if !rule.allow.isEmpty || !rule.deny.isEmpty { value.overrides.append(rule) }
        })
    }

    private func save() {
        if store.perform({
            let name = value.name.cleaned.lowercased().replacingOccurrences(of: " ", with: "-")
            guard name.wholeMatch(of: /[a-z0-9_-]{2,48}/) != nil, value.topic.count <= 800
            else { throw KindredError("Choose a name of 2–48 letters, numbers, underscores, or hyphens.") }
            try store.updateCommunity(request.community, audit: request.channel == nil ? "Added channel" : "Updated channel") { community in
                guard !community.channels.contains(where: { $0.id != request.channel && $0.name == name }) else {
                    throw KindredError("This channel name is already taken.")
                }
                var channel = value
                channel.name = name
                if channel.category != nil && !community.categories.contains(where: { $0.id == channel.category }) { channel.category = nil }
                channel.overrides.removeAll { item in !community.roles.contains(where: { $0.id == item.role }) }
                if let id = request.channel {
                    guard let index = community.channels.firstIndex(where: { $0.id == id }) else { throw KindredError("The channel was removed.") }
                    if community.owner != store.me { channel.overrides = community.channels[index].overrides }
                    community.channels[index] = channel
                } else {
                    if community.owner != store.me { channel.overrides = [] }
                    community.channels.append(channel)
                }
            }
        }) { dismiss() }
    }

    private func remove() {
        guard let id = request.channel else { return }
        if store.perform({
            let scope = PostScope(community: request.community, channel: id)
            try store.change { data in
                guard let index = data.communities.firstIndex(where: { $0.id == request.community && $0.allows(.manage, user: store.me) })
                else { throw KindredError("You can’t remove this channel.") }
                data.communities[index].channels.removeAll { $0.id == id }
                data.communities[index].subscriptions.remove(id)
                data.communities[index].read.removeValue(forKey: id)
                data.communities[index].audit.append(CommunityAudit(actor: store.me, action: "Deleted channel", detail: id.uuidString))
                let posts = Set(data.posts.filter { $0.scope == scope }.map(\.id))
                let messages = Set(data.messages.filter { $0.space == .channel(scope) }.map(\.id))
                let comments = Set(data.comments.filter { posts.contains($0.post) }.map(\.id))
                data.reactions.removeAll { posts.contains($0.target.id) || messages.contains($0.target.id) || comments.contains($0.target.id) }
                data.posts.removeAll { posts.contains($0.id) }
                data.comments.removeAll { comments.contains($0.id) }
                data.messages.removeAll { messages.contains($0.id) }
                data.ballots.removeAll { posts.contains($0.post) }
                data.eventResponses.removeAll { posts.contains($0.post) }
                data.saved.subtract(posts)
                for index in data.collections.indices { data.collections[index].posts.removeAll(where: posts.contains) }
                data.drafts.removeValue(forKey: "channel-\(id)")
                data.chatDrafts?.removeValue(forKey: ChatSpace.channel(scope).draftKey)
            }
        }) { dismiss() }
    }
}

private struct RoleList: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    @State private var editor: CommunityRole?
    @State private var reorder = false

    var body: some View {
        List {
            Section {
                if let community = store.workspace.community(id), community.owner == store.me {
                    ForEach(community.roles) { role in
                        Button(role.name) { editor = role }
                    }.onMove { source, destination in
                        store.perform {
                            try store.updateCommunity(id, audit: "Reordered roles") { value in
                                guard value.owner == store.me else { throw KindredError("Only the owner can edit roles.") }
                                value.roles.move(fromOffsets: source, toOffset: destination)
                            }
                        }
                    }
                }
            } header: { Text("Highest precedence first") }
            Section("Default role") {
                Text("Members can view, post, vote, and participate in audio where their channel access permits.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .environment(\.editMode, .constant(reorder ? .active : .inactive))
        .navigationTitle("Roles and permissions")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(reorder ? "Done" : "Reorder") { reorder.toggle() }
                IconButton(title: "Add role", icon: "addwavy") { editor = CommunityRole(name: "", permissions: []) }
            }
        }
        .sheet(item: $editor) { RoleEdit(communityID: id, role: $0) }
    }
}

private struct RoleEdit: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let communityID: UUID
    @State var role: CommunityRole
    @State private var removing = false

    init(communityID: UUID, role: CommunityRole) {
        self.communityID = communityID
        _role = State(initialValue: role)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $role.name)
                Section("Permissions") {
                    ForEach(CommunityPermission.allCases, id: \.self) { permission in
                        Toggle(permission.rawValue, isOn: Binding(
                            get: { role.permissions.contains(permission) },
                            set: { if $0 { role.permissions.insert(permission) } else { role.permissions.remove(permission) } }
                        ))
                    }
                }
                if store.workspace.community(communityID)?.roles.contains(where: { $0.id == role.id }) == true {
                    Button("Delete role", role: .destructive) { removing = true }
                }
            }
            .navigationTitle("Role")
            .toolbar {
                kindredClose { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if update(delete: false) { dismiss() }
                    }.disabled(role.name.cleaned.isEmpty)
                }
            }
            .confirmationDialog("Delete this role?", isPresented: $removing) {
                Button("Delete role", role: .destructive) { if update(delete: true) { dismiss() } }
            }
        }
    }

    private func update(delete: Bool) -> Bool {
        store.perform {
            try store.updateCommunity(communityID, audit: delete ? "Removed role" : "Saved role") { community in
                guard community.owner == store.me else { throw KindredError("Only the owner can edit roles.") }
                if delete {
                    community.roles.removeAll { $0.id == role.id }
                    for index in community.members.indices { community.members[index].roles.remove(role.id) }
                    for index in community.channels.indices { community.channels[index].overrides.removeAll { $0.role == role.id } }
                } else {
                    let name = role.name.cleaned
                    guard (1...40).contains(name.count), !community.roles.contains(where: { $0.id != role.id && $0.name.searchKey == name.searchKey })
                    else { throw KindredError("Choose a distinct role name up to 40 characters.") }
                    var update = role
                    update.name = name
                    if let index = community.roles.firstIndex(where: { $0.id == role.id }) { community.roles[index] = update }
                    else { community.roles.append(update) }
                }
            }
        }
    }
}

private struct InviteScreen: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    @State private var days = 7
    @State private var uses = 10

    var body: some View {
        Form {
            if let community = store.workspace.community(id), community.allows(.invite, user: store.me) {
                Section("New invitation") {
                    Stepper("Expires in \(days) days", value: $days, in: 1...30)
                    Stepper("Use limit: \(uses)", value: $uses, in: 1...100)
                    Button("Create invitation") {
                        store.perform {
                            try store.updateCommunity(id, permission: .invite, audit: "Created invitation") {
                                $0.invites.append(CommunityInvite(expiresAt: Date().addingTimeInterval(Double(days * 86_400)), limit: uses))
                            }
                        }
                    }
                }
                Section("Invitations") {
                    ForEach(community.invites.reversed()) { invite in
                        VStack(alignment: .leading, spacing: 7) {
                            if invite.active, let url = URL(string: "kindredly://invite/\(invite.code)") {
                                ShareLink(item: url) { AssetLabel("Share invitation", "partyinvite") }
                                Text(invite.code).font(.caption).textSelection(.enabled)
                                Text("\(invite.redemptions.count)/\(invite.limit) used · \(invite.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Button("Revoke", role: .destructive) {
                                    store.perform {
                                        try store.updateCommunity(id, permission: .invite, audit: "Revoked invitation") {
                                            if let index = $0.invites.firstIndex(where: { $0.id == invite.id }) { $0.invites[index].revoked = true }
                                        }
                                    }
                                }.buttonStyle(.borderless)
                            } else { Text(invite.revoked ? "Revoked invitation" : "Expired or exhausted invitation").foregroundStyle(.secondary) }
                        }
                    }
                }
            } else { Text("Invitations are unavailable for your role.") }
        }
        .navigationTitle("Invitations")
    }
}

private struct ExpressionsScreen: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    @State private var kind = CommunityExpression.Kind.emoji
    @State private var name = ""
    @State private var media: [BlockMedia] = []

    var body: some View {
        Form {
            if let community = store.workspace.community(id), community.allows(.manage, user: store.me) {
                Section("New expression") {
                    Picker("Type", selection: $kind) {
                        ForEach(CommunityExpression.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    TextField("Name", text: $name).textInputAutocapitalization(.never)
                    MediaInputs(kind: .image, items: $media)
                    Button("Add", action: add).disabled(media.isEmpty || name.cleaned.isEmpty)
                }
                Section("Emoji and stickers") {
                    ForEach(community.expressions) { expression in
                        HStack {
                            KindredImage(item: expression.media).frame(width: 40, height: 40)
                            Text(expression.name)
                            Spacer()
                            Text(expression.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                        }.swipeActions {
                            Button("Remove", role: .destructive) {
                                store.perform {
                                    try store.updateCommunity(id, audit: "Removed custom expression") { $0.expressions.removeAll { $0.id == expression.id } }
                                }
                            }
                        }
                    }
                }
            }
        }.navigationTitle("Emoji and stickers")
    }

    private func add() {
        guard let image = media.first else { return }
        if store.perform({
            let key = name.cleaned.lowercased()
            guard key.wholeMatch(of: /[a-z0-9_]{2,24}/) != nil else { throw KindredError("Use a name of 2–24 letters, numbers, or underscores.") }
            try store.updateCommunity(id, audit: "Added custom expression") {
                guard !$0.expressions.contains(where: { $0.name == key }), $0.expressions.count < 100
                else { throw KindredError("That name is already used or the community reached its expression limit.") }
                $0.expressions.append(CommunityExpression(name: key, kind: kind, media: image))
            }
        }) { name = ""; media = [] }
    }
}

struct MemberDirectory: View {
    @Environment(KindredStore.self) private var store
    let communityID: UUID
    @State private var query = ""
    @State private var search = ""
    @State private var role: UUID?
    @State private var online = false
    @State private var enforcement: Person?
    @State private var editRole: Person?

    private var section: RemoteSection { .members(communityID, search, role: role) }

    var body: some View {
        PageContent {
            if let community = store.workspace.community(communityID), community.allows(.view, user: store.me) {
                SearchField(prompt: "Search members", text: $query)
                Picker("Role", selection: $role) {
                    Text("All roles").tag(UUID?.none)
                    ForEach(community.roles) { Text($0.name).tag(Optional($0.id)) }
                }
                Toggle("Show only active members", isOn: $online)
                ForEach(community.members.filter { member in
                    !member.banned && !store.workspace.blocks.contains(member.id) &&
                    (role.map(member.roles.contains) ?? true) &&
                    (!online || store.visiblePresence(member.id) != nil)
                }) { member in
                    if let person = store.workspace.person(member.id),
                       query.cleaned.isEmpty || "\(person.name) \(person.handle)".searchKey.contains(query.searchKey) {
                        HStack {
                            PersonRow(person: person)
                            if member.id == community.owner { Text("Owner").font(.caption).foregroundStyle(.secondary) }
                            else if community.allows(.moderate, user: store.me), member.id != store.me {
                                Menu {
                                    Button("Moderate member") { enforcement = person }
                                    if community.owner == store.me { Button("Assign roles") { editRole = person } }
                                } label: { AssetIcon("menumore", size: 17).frame(minWidth: 36, minHeight: 42) }.accessibilityLabel("Member actions")
                            }
                        }.kindredCard(padding: 10)
                    }
                }
                SectionStatus(section: section)
                LoadMore(section: section, title: "Show more members")
            } else { KindredEmpty(title: "Directory unavailable", detail: "You need access to the community to view its members.", icon: "groupfill") }
        }
        .navigationTitle("Members")
        .connected(to: section)
        .refreshable { await store.refresh(section) }
        .task(id: query) {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            search = query.cleaned
        }
        .sheet(item: $enforcement) { MemberEnforcement(community: communityID, person: $0) }
        .sheet(item: $editRole) { MemberRoles(community: communityID, person: $0) }
    }
}

struct MemberEnforcement: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let community: UUID
    let person: Person
    @State private var action = Enforcement.warn
    @State private var reason = ""
    @State private var minutes = 60
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            Form {
                Text(person.name).font(.headline)
                Picker("Action", selection: $action) {
                    ForEach(Enforcement.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if action == .timeout { Stepper("Minutes: \(minutes)", value: $minutes, in: 1...40_320) }
                TextField("Reason", text: $reason, axis: .vertical).lineLimit(2...6)
                Button("Review action") { confirm = true }.disabled(reason.cleaned.isEmpty)
            }
            .navigationTitle("Moderate member")
            .toolbar { kindredClose { dismiss() } }
            .confirmationDialog("\(action.rawValue) \(person.name)?", isPresented: $confirm, titleVisibility: .visible) {
                Button(action.rawValue, role: action == .ban ? .destructive : nil) {
                    if store.perform({ try store.enforce(action, against: person.id, in: community, reason: reason, minutes: minutes) }) { dismiss() }
                }
            }
        }
    }
}

private struct MemberRoles: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let community: UUID
    let person: Person

    var body: some View {
        NavigationStack {
            Form {
                if let space = store.workspace.community(community), space.owner == store.me, let member = space.member(person.id) {
                    ForEach(space.roles) { role in
                        Toggle(role.name, isOn: Binding(get: { member.roles.contains(role.id) }, set: { active in
                            store.perform {
                                try store.updateCommunity(community, audit: "Changed role assignment") { value in
                                    guard value.owner == store.me, value.roles.contains(where: { $0.id == role.id }),
                                          let index = value.members.firstIndex(where: { $0.id == person.id && !$0.banned && $0.id != value.owner })
                                    else { throw KindredError("This assignment is no longer available.") }
                                    if active { value.members[index].roles.insert(role.id) } else { value.members[index].roles.remove(role.id) }
                                }
                            }
                        }))
                    }
                }
            }
            .navigationTitle(person.name)
            .toolbar { kindredClose { dismiss() } }
        }
    }
}
