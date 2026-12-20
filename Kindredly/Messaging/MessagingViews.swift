import SwiftUI
import UniformTypeIdentifiers

struct InboxScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var query = ""
    @State private var filter: InboxFilter = .inbox
    @State private var compose = false
    @State private var opened: UUID?

    enum InboxFilter: String, CaseIterable { case inbox = "Inbox", requests = "Requests", archived = "Archived" }

    private var chats: [Conversation] {
        store.workspace.conversations.filter { chat in
            guard store.canOpen(chat), query.cleaned.isEmpty || title(chat).searchKey.contains(query.searchKey) else { return false }
            let incoming = chat.requestedBy != nil && chat.requestedBy != store.me
            switch filter {
            case .inbox: return !incoming && !chat.archivedBy.contains(store.me)
            case .requests: return incoming
            case .archived: return !incoming && chat.archivedBy.contains(store.me)
            }
        }.sorted { (last($0)?.createdAt ?? $0.createdAt) > (last($1)?.createdAt ?? $1.createdAt) }
    }

    private func title(_ chat: Conversation) -> String { chat.displayName(in: store.workspace) }

    private func last(_ chat: Conversation) -> ChatMessage? {
        store.workspace.messages.last { $0.space == .direct(chat.id) && !$0.deleted && store.canReadMessage($0) }
    }

    var body: some View {
        PageContent {
            SearchField(prompt: "Find a conversation", text: $query)
            Picker("Inbox section", selection: $filter) {
                ForEach(InboxFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            SectionStatus(section: .bootstrap)
            let invitations = filter == .requests ? store.workspace.groupInvitations ?? [] : []
            ForEach(invitations) { invitation in groupInvitation(invitation) }
            if chats.isEmpty && invitations.isEmpty && !store.awaiting(.bootstrap) {
                KindredEmpty(title: filter == .requests ? "No message requests" : "No conversations here",
                             detail: "Start a conversation or check another inbox section.",
                             icon: "heartlovechat")
            }
            ForEach(chats) { chat in
                NavigationLink(value: KindredRoute.chat(chat.id)) { row(chat) }.buttonStyle(.plain)
                    .contextMenu {
                        Button(chat.mutedBy.contains(store.me) ? "Unmute" : "Mute") { toggle(chat, archive: false) }
                        if chat.requestedBy == nil {
                            Button(chat.archivedBy.contains(store.me) ? "Move to inbox" : "Archive") { toggle(chat, archive: true) }
                        }
                    }
            }
        }
        .navigationTitle("Messages")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                IconButton(title: "New conversation", icon: "editpencil") { compose = true }
            }
        }
        .refreshable { await store.sync() }
        .sheet(isPresented: $compose) { NewConversation { opened = $0 } }
        .navigationDestination(item: $opened) { ChatScreen(space: .direct($0)) }
    }

    private func groupInvitation(_ invitation: GroupInvitation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                KindredAvatar(name: invitation.title, icon: invitation.icon, palette: .lilac)
                VStack(alignment: .leading, spacing: 4) {
                    Text(invitation.title).font(.subheadline.weight(.semibold))
                    Text("\(store.workspace.person(invitation.inviter)?.name ?? "Someone") invited you to this group").font(.footnote).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Join") { store.perform { try store.answerInvitation(invitation, accept: true) } }.buttonStyle(.borderedProminent)
                Button("Decline") { store.perform { try store.answerInvitation(invitation, accept: false) } }.buttonStyle(.bordered)
            }
        }.kindredCard(padding: 12)
    }

    private func row(_ chat: Conversation) -> some View {
        let last = last(chat)
        let unread = store.workspace.messages.filter {
            $0.space == .direct(chat.id) && !$0.deleted && store.canReadMessage($0) && $0.author != store.me &&
                $0.createdAt > (chat.readAt[store.me] ?? .distantPast)
        }.count
        let count = max(unread, chat.unreadCount ?? 0)
        return HStack(spacing: 11) {
            if !chat.isGroup, let other = chat.participants.first(where: { $0 != store.me }).flatMap({ store.workspace.person($0) }) {
                KindredAvatar(other)
            } else {
                KindredAvatar(name: title(chat), icon: chat.icon, palette: .lilac)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(title(chat)).font(.subheadline.weight(.semibold))
                Text(last.map { $0.document.plainText.cleaned.isEmpty ? "Attachment" : $0.document.plainText } ?? "Start a conversation")
                    .lineLimit(1).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                if let last { Text(last.createdAt, style: .relative).font(.caption2).foregroundStyle(.secondary) }
                if count > 0 {
                    Text("\(count)").font(.caption2.weight(.bold)).padding(5)
                        .background(.tint.opacity(0.15), in: Capsule())
                        .accessibilityLabel("\(count) unread")
                }
            }
        }.kindredCard(padding: 12)
    }

    private func toggle(_ chat: Conversation, archive: Bool) {
        store.perform {
            try store.updateConversation(chat.id) { value in
                if archive {
                    if value.archivedBy.contains(store.me) { value.archivedBy.remove(store.me) } else { value.archivedBy.insert(store.me) }
                } else {
                    if value.mutedBy.contains(store.me) { value.mutedBy.remove(store.me) } else { value.mutedBy.insert(store.me) }
                }
            }
        }
    }
}

private struct NewConversation: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let complete: (UUID) -> Void
    @State private var people: Set<UUID> = []
    @State private var name = ""
    @State private var query = ""
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List {
                if people.count > 1 { TextField("Group name", text: $name) }
                let candidates = store.workspace.people.filter {
                    store.acceptsChat($0.id) && (query.isEmpty || "\($0.name) \($0.handle)".searchKey.contains(query.searchKey))
                }
                if candidates.isEmpty { Text(store.awaiting(.people(search)) ? "Loading…" : "No matching people are available.").foregroundStyle(.secondary) }
                ForEach(candidates) { person in
                    Button {
                        if people.contains(person.id) { people.remove(person.id) } else { people.insert(person.id) }
                    } label: {
                        HStack {
                            KindredAvatar(person)
                            Text(person.name)
                            Spacer()
                            if people.contains(person.id) { AssetIcon("checkwavy", size: 18) }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(people.contains(person.id) ? .isSelected : [])
                }
            }
            .searchable(text: $query, prompt: "People")
            .connected(to: .people(search))
            .task(id: query) {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                search = query.cleaned
            }
            .navigationTitle("New conversation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                kindredClose { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        store.perform {
                            let id = try store.openChat(with: people, title: name)
                            dismiss()
                            complete(id)
                        }
                    }.disabled(people.isEmpty || (people.count > 1 && name.cleaned.isEmpty))
                }
            }
        }
    }
}

struct ChatScreen: View {
    @Environment(KindredStore.self) private var store
    let space: ChatSpace
    var embedded = false
    @State private var input = ""
    @State private var reply: ChatMessage?
    @State private var edit: ChatMessage?
    @State private var report: ChatMessage?
    @State private var deletion: ChatMessage?
    @State private var attachmentType: BlockKind?
    @State private var attachments: [BlockMedia] = []
    @State private var groupSettings = false
    @State private var leave = false
    @State private var pins = false
    @State private var limit = 50
    @State private var mutationID = UUID()
    @State private var loadedDraft = false
    @State private var draftBeforeEditing: ChatDraft?
    @FocusState private var composerFocused: Bool

    private var section: RemoteSection {
        switch space {
        case let .direct(id): return .chat(id)
        case let .channel(scope): return .channel(scope.channel)
        }
    }

    private var typingNames: String? {
        let now = Date()
        let people = (store.connected?.typing[space] ?? [:]).filter { $0.value > now }.keys.compactMap { store.workspace.person($0)?.name }.sorted()
        guard let first = people.first else { return nil }
        return people.count == 1 ? "\(first) is typing…" : "\(people.count) people are typing…"
    }

    private var chat: Conversation? {
        if case let .direct(id) = space, let value = store.workspace.conversation(id), store.canOpen(value) { return value }
        return nil
    }

    private var channel: (Community, CommunityChannel)? {
        if case let .channel(scope) = space { return store.channel(scope) }
        return nil
    }

    private var messages: [ChatMessage] {
        store.workspace.messages.filter { $0.space == space && store.canReadMessage($0) }.sorted { $0.createdAt < $1.createdAt }
    }

    private var unreadRequest: Bool {
        guard let requester = chat?.requestedBy else { return false }
        return requester != store.me
    }

    var body: some View {
        Group {
            if chat == nil && channel == nil {
                PageContent { SectionStatus(section: section); if !store.awaiting(section) { KindredEmpty(title: "Conversation unavailable", detail: "You don’t currently have access to this conversation.", icon: "lockwavy") } }
            } else {
                transcript.safeAreaInset(edge: .bottom, spacing: 0) { composeBar }
            }
        }
        .navigationTitle(chat?.displayName(in: store.workspace) ?? channel?.1.name ?? "Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .primaryAction) {
                    if let chat {
                        Menu {
                            Button(chat.mutedBy.contains(store.me) ? "Unmute conversation" : "Mute conversation") {
                                store.perform {
                                    try store.updateConversation(chat.id) {
                                        if $0.mutedBy.contains(store.me) { $0.mutedBy.remove(store.me) } else { $0.mutedBy.insert(store.me) }
                                    }
                                }
                            }
                            if chat.isGroup {
                                Button("Group details") { groupSettings = true }
                                Button("Leave group", role: .destructive) { leave = true }
                            }
                        } label: { AssetIcon("menumore").frame(minWidth: 44, minHeight: 44) }.accessibilityLabel("Conversation actions")
                    }
                }
            }
        }
        .task {
            guard !loadedDraft else { return }
            loadedDraft = true
            if let draft = store.workspace.chatDrafts?[space.draftKey] {
                mutationID = draft.id
                input = draft.text
                attachments = draft.attachments
                if let id = draft.reply { reply = messages.first(where: { $0.id == id && !$0.deleted }) }
            }
        }
        .task(id: messages.last?.id) { store.markRead(space) }
        .connected(to: section)
        .onChange(of: input) { _, text in if !text.isEmpty { store.connected?.sendTyping(in: space) } }
        .onChange(of: currentDraft) { _, draft in
            if loadedDraft && edit == nil { store.perform { try store.saveChatDraft(draft, space: space) } }
        }
        .sheet(item: $attachmentType) { kind in
            NavigationStack {
                Form { MediaInputs(kind: kind, items: $attachments) }
                    .navigationTitle("Attach \(kind.title.lowercased())")
                    .toolbar {
                        kindredClose { attachmentType = nil }
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { attachmentType = nil } }
                    }
            }
        }
        .sheet(item: $report) { ReportSheet(target: Target(chat == nil ? .channelMessage : .message, $0.id)) }
        .sheet(isPresented: $groupSettings) {
            if let chat { GroupDetails(id: chat.id) }
        }
        .confirmationDialog("Leave this group?", isPresented: $leave) {
            Button("Leave group", role: .destructive) {
                if let chat { store.perform { try store.leaveChat(chat.id) } }
            }
        }
        .confirmationDialog("Delete this message?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
            Button("Delete message", role: .destructive) {
                if let deletion { store.perform { try store.removeMessage(deletion) } }
                deletion = nil
            }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if channel != nil && messages.contains(where: { $0.pinned && !$0.deleted }) {
                        Button { pins.toggle() } label: { AssetLabel(pins ? "Show all messages" : "Pinned messages", "pin") }
                    }
                    if messages.count > limit && !pins {
                        Button("Load older messages") { limit += 50 }.padding(.vertical, 7)
                    } else if !pins {
                        LoadMore(section: section, title: "Load older messages") { limit += 50 }
                    }
                    SectionStatus(section: section)
                    let shown = pins ? messages.filter { $0.pinned && !$0.deleted } : Array(messages.suffix(limit))
                    if shown.isEmpty && !store.awaiting(section) {
                        KindredEmpty(title: "Start the conversation", detail: "Messages and attachments appear here.", icon: "chatlinesfill")
                    }
                    ForEach(shown) { message in bubble(message).id(message.id) }
                    Color.clear.frame(height: 1).id("latest-message")
                }
                .frame(maxWidth: KindredDesign.contentWidth)
                .frame(maxWidth: .infinity)
                .padding(15)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(store.workspace.preferences.chatTint ? KindredDesign.canvas : KindredDesign.paper)
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.last?.id) { _, _ in
                guard !pins else { return }
                proxy.scrollTo("latest-message", anchor: .bottom)
            }
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let outgoing = message.author == store.me
        let target = Target(chat == nil ? .channelMessage : .message, message.id)
        return HStack(alignment: .top, spacing: 8) {
            if outgoing { Spacer(minLength: 28) }
            if !outgoing, let author = store.workspace.person(message.author) {
                NavigationLink(value: KindredRoute.person(author.id)) { KindredAvatar(author) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(author.name)
            }
            VStack(alignment: .leading, spacing: 7) {
                if !outgoing { Text(store.workspace.person(message.author)?.name ?? "Member").font(.caption.weight(.semibold)) }
                if let id = message.reply, let original = messages.first(where: { $0.id == id && !$0.deleted }) {
                    Text(original.document.plainText).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                }
                if message.deleted { Text("Message removed").italic().foregroundStyle(.secondary) }
                else { BlockRenderer(document: message.document) }
                HStack {
                    if message.pinned { AssetIcon("pin", size: 12) }
                    if message.pendingApproval { Text("Awaiting approval") }
                    if message.editedAt != nil { Text("Edited") }
                    Text(message.createdAt, style: .time)
                    if outgoing, let chat, chat.participants.contains(where: { $0 != store.me && (chat.readAt[$0] ?? .distantPast) >= message.createdAt }) { Text("Read") }
                    let count = store.reactions(target).count
                    if count > 0 { Text("💛 \(count)") }
                }.font(.caption2).foregroundStyle(.secondary)
            }
            .padding(11)
            .frame(maxWidth: 500, alignment: .leading)
            .background(outgoing ? store.workspace.preferences.accent.tint.opacity(0.12) : KindredDesign.paper, in: RoundedRectangle(cornerRadius: 17))
            .contextMenu {
                if !message.deleted {
                    Button("Reply") { if edit != nil { finishEditing() }; reply = message; composerFocused = true }
                    Button("React 💛") { store.perform { try store.react(target, emoji: "💛") } }
                    if message.author == store.me {
                        Button("Edit") {
                            if edit == nil { draftBeforeEditing = currentDraft }
                            input = message.document.blocks.compactMap { block in
                                if case let .text(text) = block.payload { return text }
                                return nil
                            }.joined(separator: "\n")
                            attachments = message.document.attachments
                            reply = nil
                            edit = message
                            composerFocused = true
                        }
                    }
                    if store.canModerate(space) {
                        Button(message.pinned ? "Unpin" : "Pin") { store.perform { try store.pinMessage(message) } }
                    }
                    if message.author == store.me || store.canModerate(space) {
                        Button("Delete", role: .destructive) { deletion = message }
                    }
                    if message.author != store.me { Button("Report") { report = message } }
                }
            }
            if !outgoing { Spacer(minLength: 24) }
        }
    }

    @ViewBuilder
    private var composeBar: some View {
        if let chat, unreadRequest {
            VStack(alignment: .leading, spacing: 9) {
                Text("Accept this request to reply.").font(.footnote)
                HStack {
                    Button("Accept") { store.perform { try store.answerConversation(chat.id, accept: true) } }.buttonStyle(.borderedProminent)
                    Button("Decline", role: .destructive) { store.perform { try store.answerConversation(chat.id, accept: false) } }.buttonStyle(.bordered)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding().background(.bar)
        } else if chat?.requestedBy != nil && !messages.isEmpty && edit == nil {
            Text("Message request sent").font(.footnote).frame(maxWidth: .infinity).padding().background(.bar)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                if let typingNames { Text(typingNames).font(.caption).foregroundStyle(.secondary) }
                if let target = edit ?? reply {
                    HStack {
                        Text(edit != nil ? "Editing message" : "Replying to \(store.workspace.person(target.author)?.name ?? "a message")").font(.caption)
                        Spacer()
                        Button("Cancel") {
                            if edit != nil { finishEditing() }
                            else { reply = nil }
                        }.font(.caption)
                    }
                }
                if !attachments.isEmpty {
                    Text(attachments.map(\.filename).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 7) {
                    Menu {
                        Button("Photo") { attachmentType = .image }
                        Button("Video") { attachmentType = .video }
                        Button("File") { attachmentType = .file }
                        if let (community, _) = channel, !community.expressions.isEmpty {
                            Menu("Community stickers") {
                                ForEach(community.expressions) { expression in
                                    Button(expression.name) { attachments = [expression.media] }
                                }
                            }
                        }
                    } label: { AssetIcon("docsattachment", size: 18).frame(minWidth: 40, minHeight: 44) }
                        .accessibilityLabel("Attach media")
                    TextField("Message", text: $input, axis: .vertical)
                        .lineLimit(1...6).focused($composerFocused)
                    IconButton(title: edit == nil ? "Send message" : "Save message", icon: "sendbutton", action: send)
                        .disabled(input.cleaned.isEmpty && attachments.isEmpty)
                }
            }.padding(.horizontal, 13).padding(.vertical, 6).background(.bar)
        }
    }

    private var currentDraft: ChatDraft { ChatDraft(id: mutationID, text: input, attachments: attachments, reply: reply?.id) }

    private func finishEditing() {
        let saved = draftBeforeEditing
        edit = nil
        draftBeforeEditing = nil
        input = saved?.text ?? ""
        attachments = saved?.attachments ?? []
        reply = saved?.reply.flatMap { id in messages.first(where: { $0.id == id && !$0.deleted }) }
    }

    private func send() {
        var document = input.cleaned.isEmpty ? BlockDocument(blocks: []) : BlockDocument(text: input.cleaned)
        for item in attachments {
            let type = UTType(item.contentType)
            let kind: BlockKind = type?.conforms(to: .movie) == true ? .video : type?.conforms(to: .image) == true ? .image : .file
            var block = ContentBlock(kind)
            block.payload = .media([item])
            document.blocks.append(block)
        }
        if store.perform({ try store.saveMessage(document, space: space, id: edit?.id ?? mutationID, reply: reply?.id ?? edit?.reply, editing: edit != nil) }) {
            if edit != nil { finishEditing() }
            else {
                mutationID = UUID()
                reply = nil
                input = ""
                attachments = []
            }
        }
    }
}

private struct GroupDetails: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @State private var name = ""
    @State private var avatar = "heartlovechat"
    @State private var removing: Person?

    var body: some View {
        NavigationStack {
            Form {
                if let chat = store.workspace.conversation(id), store.canOpen(chat) {
                    if chat.owner == store.me {
                        Section("Identity") {
                            TextField("Name", text: $name)
                            Picker("Icon", selection: $avatar) {
                                ForEach(["heartlovechat"] + KindredDesign.spaceIcons, id: \.self) { AssetLabel($0, $0).tag($0) }
                            }
                            Button("Save group details") { store.perform { try store.manageGroup(id, name: name, avatar: avatar) } }
                        }
                    }
                    Section("Members") {
                        ForEach(store.workspace.people.filter { chat.participants.contains($0.id) && !store.workspace.blocks.contains($0.id) }) { person in
                            HStack {
                                KindredAvatar(person)
                                Text(person.name)
                                Spacer()
                                if person.id == chat.owner { Text("Owner").font(.caption).foregroundStyle(.secondary) }
                                else if chat.owner == store.me {
                                    Button("Remove", role: .destructive) { removing = person }.font(.caption).buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    if chat.owner == store.me {
                        Section(store.connected == nil ? "Add people" : "Invite people") {
                            ForEach(store.workspace.people.filter { !chat.participants.contains($0.id) && store.acceptsChat($0.id) }) { person in
                                Button(person.name) { store.perform { try store.manageGroup(id, add: person.id) } }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Group details")
            .toolbar { kindredClose { dismiss() } }
            .onAppear {
                if let chat = store.workspace.conversation(id) { name = chat.title; avatar = chat.icon }
            }
            .confirmationDialog("Remove this participant?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                Button("Remove", role: .destructive) {
                    if let removing { store.perform { try store.manageGroup(id, remove: removing.id) } }
                    removing = nil
                }
            }
        }
    }
}

private extension Conversation {
    func displayName(in workspace: Workspace) -> String {
        if !title.isEmpty { return title }
        return participants.first(where: { $0 != workspace.account }).flatMap { workspace.person($0)?.name } ?? "Conversation"
    }
}
