import Foundation

extension KindredStore {
    func canOpen(_ conversation: Conversation) -> Bool {
        guard conversation.participants.contains(me) else { return false }
        if !conversation.isGroup && conversation.participants.contains(where: workspace.blocks.contains) { return false }
        return true
    }

    func canReadMessage(_ message: ChatMessage) -> Bool {
        guard !workspace.blocks.contains(message.author) else { return false }
        switch message.space {
        case let .direct(id):
            return workspace.conversation(id).map(canOpen) ?? false
        case let .channel(scope):
            guard let (community, channel) = channel(scope) else { return false }
            return !message.pendingApproval || message.author == me || community.allows(.moderate, user: me, channel: channel)
        }
    }

    func acceptsChat(_ id: UUID) -> Bool {
        guard let other = workspace.person(id), other.id != me, !workspace.blocks.contains(id) else { return false }
        switch other.contact {
        case .everyone: return true
        case .friends: return friends(with: id)
        case .nobody: return false
        }
    }

    func openChat(with people: Set<UUID>, title: String = "") throws -> UUID {
        let participants = people.union([me])
        guard (2...20).contains(participants.count) else { throw KindredError("Select up to 19 people to start a conversation.") }
        let group = participants.count > 2
        if !group, let existing = workspace.conversations.first(where: { !$0.isGroup && $0.participants == participants && canOpen($0) }) {
            return existing.id
        }
        guard people.allSatisfy(acceptsChat) else { throw KindredError("Someone here doesn’t accept new messages from you.") }
        if group && (title.cleaned.isEmpty || title.count > 60) { throw KindredError("Give your group a name up to 60 characters.") }
        let request = !group && people.contains(where: { !friends(with: $0) }) ? me : nil
        let conversation = Conversation(owner: me, participants: participants, title: title.cleaned, isGroup: group, requestedBy: request)
        try change { $0.conversations.append(conversation) }
        return conversation.id
    }

    func updateConversation(_ id: UUID, _ edit: (inout Conversation) throws -> Void) throws {
        try change { data in
            guard let index = data.conversations.firstIndex(where: { $0.id == id && canOpen($0) }) else {
                throw KindredError("You don’t have access to this conversation.")
            }
            try edit(&data.conversations[index])
        }
    }

    func answerConversation(_ id: UUID, accept: Bool) throws {
        try change { data in
            guard let index = data.conversations.firstIndex(where: { $0.id == id && canOpen($0) }),
                  let requester = data.conversations[index].requestedBy, requester != me else { return }
            if accept { data.conversations[index].requestedBy = nil }
            else {
                data.conversations.remove(at: index)
                data.messages.removeAll { $0.space == .direct(id) }
            }
        }
    }

    func manageGroup(_ id: UUID, name: String? = nil, avatar: String? = nil, add: UUID? = nil, remove: UUID? = nil) throws {
        try updateConversation(id) { chat in
            guard chat.owner == me, chat.isGroup else { throw KindredError("Only the group owner can make this change.") }
            if let name {
                guard (1...60).contains(name.cleaned.count) else { throw KindredError("Enter a group name up to 60 characters.") }
                chat.title = name.cleaned
            }
            if let avatar { chat.icon = avatar }
            if let add {
                guard chat.participants.count < 20, acceptsChat(add) else { throw KindredError("This person cannot be added.") }
                chat.participants.insert(add)
            }
            if let remove, remove != me { chat.participants.remove(remove) }
        }
    }

    func answerInvitation(_ invitation: GroupInvitation, accept: Bool) throws {
        guard let connected else { return }
        adopt { $0.groupInvitations?.removeAll { $0.id == invitation.id } }
        try connected.enqueue([RemoteOperation("group.respond", ["id": .id(invitation.id), "accept": .bool(accept)])])
    }

    func leaveChat(_ id: UUID) throws {
        try updateConversation(id) { chat in
            guard chat.isGroup else { throw KindredError("Archive a direct conversation from the inbox.") }
            chat.participants.remove(me)
            if chat.owner == me, let next = chat.participants.sorted(by: { $0.uuidString < $1.uuidString }).first {
                chat.owner = next
            }
        }
    }

    func saveChatDraft(_ draft: ChatDraft, space: ChatSpace) throws {
        switch space {
        case let .direct(id):
            guard let chat = workspace.conversation(id), canOpen(chat) else { return }
        case let .channel(scope):
            guard channel(scope) != nil else { return }
        }
        guard workspace.chatDrafts?[space.draftKey] != draft else { return }
        try change { data in
            var drafts = data.chatDrafts ?? [:]
            if draft.text.isEmpty && draft.attachments.isEmpty && draft.reply == nil {
                drafts.removeValue(forKey: space.draftKey)
            } else {
                drafts[space.draftKey] = draft
            }
            data.chatDrafts = drafts
        }
    }

    func saveMessage(_ document: BlockDocument, space: ChatSpace, id: UUID, reply: UUID?, editing: Bool = false) throws {
        try document.validate()
        guard document.plainText.count <= 8000 else { throw KindredError("This message is too long.") }
        var pending = false
        switch space {
        case let .direct(chatID):
            guard let chat = workspace.conversation(chatID), canOpen(chat) else { throw KindredError("This conversation is unavailable.") }
            if let requester = chat.requestedBy {
                guard requester == me, editing || !workspace.messages.contains(where: { $0.space == space })
                else { throw KindredError("Wait until the request is accepted before sending another message.") }
            }
        case let .channel(scope):
            guard let (community, channel) = channel(scope), channel.kind == .text,
                  community.allows(.publish, user: me, channel: channel) else { throw KindredError("You cannot send messages here.") }
            try enforceFilter(in: community, channel: channel, text: document.plainText, isChat: !editing)
            pending = channel.requiresApproval && !community.allows(.moderate, user: me, channel: channel)
        }
        if let reply, !workspace.messages.contains(where: { $0.id == reply && $0.space == space && canReadMessage($0) && !$0.deleted }) {
            throw KindredError("The original message is unavailable.")
        }
        try change { data in
            if let index = data.messages.firstIndex(where: { $0.id == id }) {
                guard editing, data.messages[index].space == space, data.messages[index].author == me, !data.messages[index].deleted else { return }
                data.messages[index].document = document
                data.messages[index].editedAt = Date()
                data.messages[index].pendingApproval = pending
            } else {
                guard !editing else { throw KindredError("This message was removed.") }
                data.messages.append(ChatMessage(id: id, space: space, author: me, document: document, reply: reply, pendingApproval: pending))
                data.chatDrafts?.removeValue(forKey: space.draftKey)
                if case let .direct(chatID) = space, let index = data.conversations.firstIndex(where: { $0.id == chatID }) {
                    let chat = data.conversations[index]
                    for member in chat.participants where member != me {
                        data.conversations[index].archivedBy.remove(member)
                        if !chat.mutedBy.contains(member) {
                            data.addActivity(for: member, actor: me, .messages, chat.requestedBy == nil ? "sent you a message" : "sent a message request", target: Target(.conversation, chatID))
                        }
                    }
                }
            }
        }
    }

    func removeMessage(_ message: ChatMessage) throws {
        guard canReadMessage(message), message.author == me || canModerate(message.space) else {
            throw KindredError("You cannot remove this message.")
        }
        try change { data in
            guard let index = data.messages.firstIndex(where: { $0.id == message.id }) else { return }
            data.messages[index].deleted = true
            data.messages[index].document = BlockDocument(blocks: [])
            data.reactions.removeAll { $0.target.id == message.id && [.message, .channelMessage].contains($0.target.kind) }
            if case let .channel(scope) = message.space,
               let community = data.communities.firstIndex(where: { $0.id == scope.community }) {
                data.communities[community].audit.append(CommunityAudit(actor: me, action: "Removed message", detail: message.id.uuidString))
            }
        }
    }

    func canModerate(_ space: ChatSpace) -> Bool {
        guard case let .channel(scope) = space, let (community, channel) = channel(scope) else { return false }
        return community.allows(.moderate, user: me, channel: channel)
    }

    func pinMessage(_ message: ChatMessage) throws {
        guard canReadMessage(message), canModerate(message.space) else { throw KindredError("You cannot pin messages here.") }
        try change { data in
            if let index = data.messages.firstIndex(where: { $0.id == message.id }) { data.messages[index].pinned.toggle() }
        }
    }

    func markRead(_ space: ChatSpace) {
        do {
            switch space {
            case let .direct(id):
                let unread = workspace.messages.contains {
                    $0.space == space && $0.author != me && $0.createdAt > (workspace.conversation(id)?.readAt[me] ?? .distantPast) && canReadMessage($0)
                } || workspace.conversation(id)?.unreadCount ?? 0 > 0
                if unread { try updateConversation(id) { $0.readAt[me] = Date(); $0.unreadCount = 0 } }
            case let .channel(scope): try markChannelRead(scope)
            }
        } catch { present(error) }
    }
}
