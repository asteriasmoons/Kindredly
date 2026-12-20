import Foundation
import UniformTypeIdentifiers

extension KindredStore {
    func profileVisible(_ id: UUID) -> Bool {
        if id == me { return true }
        guard let person = workspace.person(id), !workspace.blocks.contains(id) else { return false }
        return person.visibility == .everyone || friends(with: id) || follows(id)
    }

    func follows(_ id: UUID) -> Bool {
        workspace.edges.contains { $0.kind == .follow && $0.from == me && $0.to == id && $0.accepted }
    }

    func friendship(_ id: UUID) -> SocialEdge? {
        workspace.edges.first { $0.kind == .friend && (($0.from == me && $0.to == id) || ($0.from == id && $0.to == me)) }
    }

    func friends(with id: UUID) -> Bool { friendship(id)?.accepted == true }

    func visiblePresence(_ id: UUID) -> Presence? {
        guard let person = workspace.person(id), profileVisible(id), person.showPresence,
              person.presence != .invisible,
              id == me || Date().timeIntervalSince(person.lastActive) < 300 else { return nil }
        return person.presence
    }

    /// Saves a profile. A connected account claims its username on the server first, because only the server knows every account.
    func submitProfile(_ person: Person, complete: Bool = false) async -> Bool {
        guard connected != nil else { return perform { try saveProfile(person, complete: complete) } }
        do {
            var value = person
            (value.name, value.handle) = try validProfile(person)
            var operations = [try WorkspaceChanges.profileSave(value, complete: complete)]
            if value.sections ?? [] != profile.sections ?? [] { operations.append(try WorkspaceChanges.profileSections(value.sections ?? [])) }
            guard await submit(operations) else { return false }
            adopt { data in
                if let index = data.people.firstIndex(where: { $0.id == data.account }) { data.people[index] = value }
                if complete {
                    data.onboardingComplete = true
                    data.onboardingDraft = nil
                }
            }
            return true
        } catch {
            present(error)
            return false
        }
    }

    private func validProfile(_ person: Person) throws -> (name: String, handle: String) {
        let handle = person.handle.cleaned.lowercased()
        let name = person.name.cleaned
        guard person.id == me, (2...40).contains(name.count),
              handle.wholeMatch(of: /[a-z0-9_]{3,24}/) != nil else {
            throw KindredError("Use a display name of 2–40 characters and a handle of 3–24 letters, numbers, or underscores.")
        }
        return (name, handle)
    }

    func saveProfile(_ person: Person, complete: Bool = false) throws {
        let (name, handle) = try validProfile(person)
        guard !workspace.people.contains(where: { $0.id != me && $0.handle == handle }) else {
            throw KindredError("That handle is already taken in this workspace.")
        }
        try change { data in
            guard let index = data.people.firstIndex(where: { $0.id == data.account }) else { return }
            var value = person
            value.name = name
            value.handle = handle
            value.lastActive = Date()
            data.people[index] = value
            if complete {
                data.onboardingComplete = true
                data.onboardingDraft = nil
            }
        }
    }

    func toggleFollow(_ id: UUID) throws {
        guard id != me, let person = workspace.person(id), !workspace.blocks.contains(id) else {
            throw KindredError("This profile is unavailable.")
        }
        try change { data in
            if let index = data.edges.firstIndex(where: { $0.kind == .follow && $0.from == me && $0.to == id }) {
                data.edges.remove(at: index)
            } else {
                let edge = SocialEdge(id: UUID(), from: me, to: id, kind: .follow, accepted: person.visibility == .everyone)
                data.edges.append(edge)
                data.addActivity(for: id, actor: me, .social, edge.accepted ? "followed you" : "requested to follow you", target: Target(.person, me))
            }
        }
    }

    func requestFriend(_ id: UUID) throws {
        guard id != me, workspace.person(id) != nil, !workspace.blocks.contains(id) else {
            throw KindredError("This profile is unavailable.")
        }
        if let edge = friendship(id) {
            if !edge.accepted && edge.to == me { try answer(edge, accept: true) }
            return
        }
        try change { data in
            data.edges.append(SocialEdge(id: UUID(), from: me, to: id, kind: .friend, accepted: false))
            data.addActivity(for: id, actor: me, .social, "sent you a friend request", target: Target(.person, me))
        }
    }

    func answer(_ edge: SocialEdge, accept: Bool) throws {
        try change { data in
            guard let index = data.edges.firstIndex(where: { $0.id == edge.id && $0.to == me && !$0.accepted }),
                  !data.blocks.contains(data.edges[index].from) else { throw KindredError("This request is no longer available.") }
            if accept {
                data.edges[index].accepted = true
                data.addActivity(for: edge.from, actor: me, .social, "accepted your request", target: Target(.person, me))
            } else {
                data.edges.remove(at: index)
            }
        }
    }

    func removeConnection(_ edge: SocialEdge) throws {
        try change { data in
            data.edges.removeAll { $0.id == edge.id && ($0.from == me || $0.to == me) }
        }
    }

    func setBlock(_ id: UUID, blocked: Bool) throws {
        guard id != me, workspace.person(id) != nil else { throw KindredError("This profile is unavailable.") }
        try change { data in
            if blocked {
                data.blocks.insert(id)
                data.edges.removeAll { ($0.from == me && $0.to == id) || ($0.from == id && $0.to == me) }
            } else {
                data.blocks.remove(id)
            }
        }
    }

    func setMute(_ id: UUID, muted: Bool) throws {
        try change { data in
            if muted { data.mutes.insert(id) } else { data.mutes.remove(id) }
        }
    }

    func channel(_ scope: PostScope) -> (Community, CommunityChannel)? {
        guard let community = workspace.community(scope.community),
              let channel = community.channels.first(where: { $0.id == scope.channel }),
              community.allows(.view, user: me, channel: channel) else { return nil }
        return (community, channel)
    }

    func canRead(_ post: Post) -> Bool {
        guard !post.deleted, workspace.person(post.author) != nil, !workspace.blocks.contains(post.author) else { return false }
        if let scope = post.scope {
            guard let (community, channel) = channel(scope) else { return false }
            return !post.pendingApproval || post.author == me || community.allows(.moderate, user: me, channel: channel)
        }
        if post.author == me { return true }
        guard profileVisible(post.author) else { return false }
        switch post.audience {
        case .everyone: return true
        case .followers: return follows(post.author)
        case .friends: return friends(with: post.author)
        case .onlyMe: return false
        }
    }

    func canSee(_ target: Target) -> Bool {
        switch target.kind {
        case .person:
            return workspace.person(target.id) != nil && !workspace.blocks.contains(target.id)
        case .post:
            return workspace.post(target.id).map(canRead) ?? false
        case .comment:
            return workspace.comments.contains { $0.id == target.id && !$0.deleted && !workspace.blocks.contains($0.author) && (workspace.post($0.post).map(canRead) ?? false) }
        case .conversation:
            return workspace.conversation(target.id).map(canOpen) ?? false
        case .community:
            return workspace.community(target.id).map { $0.isPublic || $0.member(me) != nil } ?? false
        case .message, .channelMessage:
            return workspace.messages.contains { $0.id == target.id && canReadMessage($0) && !$0.deleted }
        }
    }

    func saveDraft(_ draft: PostDraft, key: String) throws {
        try change { $0.drafts[key] = draft }
    }

    func deleteDraft(_ key: String) throws {
        try change { $0.drafts.removeValue(forKey: key) }
    }

    @discardableResult
    func publish(_ draft: PostDraft, key: String, scope: PostScope?, original: UUID? = nil, editing: UUID? = nil) throws -> UUID {
        let title = draft.title.cleaned
        let audience = draft.audience
        let tags = Set(draft.tags.split(separator: ",").map { $0.cleaned.lowercased() }.filter { !$0.isEmpty })
        guard title.count <= 140, tags.count <= 12 else { throw KindredError("Use a shorter title or fewer tags.") }
        if draft.document.hasContent {
            try draft.document.validate()
        } else if original == nil, scope.flatMap({ channel($0)?.1.kind }) != .events {
            throw KindredError("Add some content before publishing.")
        }
        var pending = false
        var event = false
        var announcementSubscribers: [UUID] = []
        if let scope {
            guard let (community, channel) = channel(scope),
                  community.allows(channel.kind == .announcements ? .official : .publish, user: me, channel: channel)
            else { throw KindredError("You don’t have permission to publish here.") }
            let requiresTitle: Set<ChannelKind> = [.forum, .resources, .events, .showcase, .announcements]
            if requiresTitle.contains(channel.kind), title.isEmpty { throw KindredError("Add a title for this channel.") }
            if channel.kind == .polls, draft.document.polls.isEmpty { throw KindredError("Add a poll block.") }
            if channel.kind == .gallery, !draft.document.attachments.contains(where: {
                guard let type = UTType($0.contentType) else { return false }
                return type.conforms(to: .image) || type.conforms(to: .movie)
            }) { throw KindredError("Add an image or video.") }
            event = channel.kind == .events
            if event, draft.eventStart <= Date() { throw KindredError("Choose an event date in the future.") }
            try enforceFilter(in: community, channel: channel, text: title + " " + draft.document.plainText, isChat: false)
            pending = channel.requiresApproval && !community.allows(.moderate, user: me, channel: channel)
            if channel.kind == .announcements, community.subscriptions.contains(channel.id), !community.muted {
                announcementSubscribers = [me]
            }
        }
        if let original {
            guard let originalPost = workspace.post(original), canRead(originalPost),
                  originalPost.scope == scope, originalPost.author == me || originalPost.audience == .everyone || scope != nil
            else { throw KindredError("This audience does not permit reposting the original.") }
            if !draft.document.hasContent,
               let duplicate = workspace.posts.first(where: { !$0.deleted && $0.author == me && $0.original == original && !$0.document.hasContent }) {
                return duplicate.id
            }
        }
        let id = editing ?? draft.id
        try change { data in
            if let index = data.posts.firstIndex(where: { $0.id == id }) {
                if editing == nil { return }
                let before = data.posts[index]
                guard before.author == me, !before.deleted, before.scope == scope,
                      before.revision == draft.baseRevision else { throw KindredError("This post changed. Open the latest revision before editing again.") }
                data.posts[index].revisions.append(PostRevision(id: before.revision, title: before.title, document: before.document, date: before.editedAt ?? before.createdAt))
                data.posts[index].revision += 1
                data.posts[index].editedAt = Date()
                data.posts[index].title = title
                data.posts[index].document = draft.document
                data.posts[index].audience = audience
                data.posts[index].tags = tags.sorted()
                data.posts[index].pendingApproval = pending
                data.posts[index].eventStart = event ? draft.eventStart : nil
                data.posts[index].eventZone = event ? draft.timeZone : nil
                for old in before.document.polls {
                    let next = draft.document.polls.first(where: { $0.id == old.id })
                    if next?.payload != old.payload {
                        data.ballots.removeAll { $0.post == id && $0.block == old.id }
                    }
                }
            } else {
                guard editing == nil else { throw KindredError("This post was removed.") }
                data.posts.append(Post(id: id, author: me, scope: scope, title: title,
                                       document: draft.document, audience: audience, original: original,
                                       tags: tags.sorted(), pendingApproval: pending,
                                       eventStart: event ? draft.eventStart : nil, eventZone: event ? draft.timeZone : nil))
            }
            data.drafts.removeValue(forKey: key)
            guard !pending else { return }
            let mentions = Set(draft.document.plainText.kindredMentions)
            for person in data.people where person.id != me && mentions.contains(person.handle) {
                guard scope == nil, audience == .everyone, profile.visibility == .everyone,
                      person.visibility == .everyone, !data.blocks.contains(person.id) else { continue }
                data.addActivity(for: person.id, actor: me, .mentions, "mentioned you in a post", target: Target(.post, id))
            }
            for recipient in announcementSubscribers where editing == nil {
                data.addActivity(for: recipient, actor: nil, .communities, "New announcement", target: Target(.post, id))
            }
        }
        return id
    }

    func removePost(_ post: Post) throws {
        guard canRead(post), post.author == me || (post.scope.flatMap { channel($0) }.map {
            $0.0.allows(.moderate, user: me, channel: $0.1)
        } ?? false) else { throw KindredError("You cannot remove this post.") }
        try change { data in
            guard let index = data.posts.firstIndex(where: { $0.id == post.id }) else { return }
            data.posts[index].deleted = true
            data.posts[index].title = ""
            data.posts[index].document = BlockDocument(blocks: [])
            data.posts[index].revisions = []
            data.drafts.removeValue(forKey: "edit-\(post.id)")
            data.reactions.removeAll { $0.target == Target(.post, post.id) }
            data.ballots.removeAll { $0.post == post.id }
            if let scope = post.scope, let community = data.communities.firstIndex(where: { $0.id == scope.community }) {
                data.communities[community].audit.append(CommunityAudit(actor: me, action: "Removed post", detail: post.id.uuidString))
            }
        }
    }

    func saveComment(post: Post, text raw: String, parent: UUID?, editing: UUID? = nil) throws {
        let text = raw.cleaned
        guard canRead(post), !post.locked, !post.pendingApproval, (1...4000).contains(text.count) else {
            throw KindredError("Replies are closed or the reply is empty or too long.")
        }
        if let scope = post.scope {
            guard let (community, channel) = channel(scope), community.allows(.publish, user: me, channel: channel) else {
                throw KindredError("You cannot reply here.")
            }
            try enforceFilter(in: community, channel: channel, text: text, isChat: false, requireReview: true)
        }
        try change { data in
            if let editing {
                guard let index = data.comments.firstIndex(where: { $0.id == editing && $0.author == me && !$0.deleted && $0.post == post.id })
                else { throw KindredError("This reply is unavailable.") }
                data.comments[index].text = text
                data.comments[index].editedAt = Date()
            } else {
                if let parent, !data.comments.contains(where: { $0.id == parent && $0.post == post.id && !data.blocks.contains($0.author) }) {
                    throw KindredError("The parent reply is unavailable.")
                }
                data.comments.append(Comment(post: post.id, parent: parent, author: me, text: text))
                if post.author != me {
                    data.addActivity(for: post.author, actor: me, .social, "replied to your post", target: Target(.post, post.id))
                }
            }
        }
    }

    func removeComment(_ comment: Comment) throws {
        try change { data in
            guard let index = data.comments.firstIndex(where: { $0.id == comment.id && $0.author == me }) else { return }
            data.comments[index].deleted = true
            data.comments[index].text = ""
        }
    }

    func reactions(_ target: Target) -> [Reaction] {
        guard canSee(target) else { return [] }
        return workspace.reactions.filter { $0.target == target && !workspace.blocks.contains($0.user) }
    }

    func react(_ target: Target, emoji: String) throws {
        guard canSee(target) else { throw KindredError("This item is unavailable.") }
        try change { data in
            if let index = data.reactions.firstIndex(where: { $0.target == target && $0.user == me && $0.emoji == emoji }) {
                data.reactions.remove(at: index)
            } else {
                data.reactions.append(Reaction(target: target, user: me, emoji: emoji))
            }
        }
    }

    func vote(post: Post, block: UUID, options: Set<UUID>) throws {
        guard let latest = workspace.post(post.id), canRead(latest), !latest.pendingApproval,
              let item = latest.document.polls.first(where: { $0.id == block }),
              case let .poll(poll) = item.payload, poll.closesAt.map({ $0 > Date() }) ?? true,
              !options.isEmpty, options.isSubset(of: Set(poll.options.map(\.id))),
              poll.multipleChoice || options.count == 1 else { throw KindredError("Voting is closed or the choices changed.") }
        if let scope = post.scope {
            guard let (community, channel) = channel(scope), community.allows(.vote, user: me, channel: channel)
            else { throw KindredError("You cannot vote in this channel.") }
        }
        try change { data in
            guard !data.ballots.contains(where: { $0.post == post.id && $0.block == block && $0.user == me })
            else { throw KindredError("You already voted in this poll.") }
            data.ballots.append(Ballot(post: post.id, block: block, user: me, options: options))
        }
    }

    func bookmark(_ post: UUID, collection: UUID? = nil) throws {
        guard let value = workspace.post(post), canRead(value) else { throw KindredError("This post is unavailable.") }
        try change { data in
            if let collection {
                guard let index = data.collections.firstIndex(where: { $0.id == collection }) else { return }
                if data.collections[index].posts.contains(post) {
                    data.collections[index].posts.removeAll { $0 == post }
                } else {
                    data.collections[index].posts.append(post)
                    data.saved.insert(post)
                }
            } else if data.saved.contains(post) {
                data.saved.remove(post)
                for index in data.collections.indices { data.collections[index].posts.removeAll { $0 == post } }
            } else {
                data.saved.insert(post)
            }
        }
    }

    func report(_ target: Target, reason: ReportReason, notes: String) throws {
        guard canSee(target), notes.count <= 2000 else { throw KindredError("This item cannot be reported.") }
        var scope: UUID?
        switch target.kind {
        case .community: scope = target.id
        case .post: scope = workspace.post(target.id)?.scope?.community
        case .comment:
            if let post = workspace.comments.first(where: { $0.id == target.id })?.post {
                scope = workspace.post(post)?.scope?.community
            }
        case .message, .channelMessage:
            if let message = workspace.messages.first(where: { $0.id == target.id }), case let .channel(channel) = message.space {
                scope = channel.community
            }
        default: break
        }
        try change { data in
            guard !data.reports.contains(where: { $0.reporter == me && $0.target == target && $0.status == .open })
            else { throw KindredError("You already have an open report for this item.") }
            data.reports.append(SafetyReport(reporter: me, target: target, community: scope, reason: reason, notes: notes.cleaned))
        }
    }

    /// Vote totals for a poll. Nil means the server hasn't shared them with this account yet.
    func pollTotals(post: UUID, block: UUID) -> [UUID: Int]? {
        if connected != nil { return workspace.pollTallies?.first { $0.post == post && $0.block == block }?.counts }
        return workspace.ballots.filter { $0.post == post && $0.block == block && !workspace.blocks.contains($0.user) }
            .reduce(into: [:]) { totals, ballot in for option in ballot.options { totals[option, default: 0] += 1 } }
    }

    func reactionCount(_ post: Post) -> Int {
        let loaded = reactions(Target(.post, post.id)).count
        return connected == nil ? loaded : max(loaded, post.reactionCount ?? 0)
    }

    func replyCount(_ post: Post) -> Int {
        let loaded = workspace.comments.filter { $0.post == post.id && !$0.deleted && !workspace.blocks.contains($0.author) }.count
        return connected == nil ? loaded : max(loaded, post.commentCount ?? 0)
    }

    /// Adds the server reminder that appears in Notifications on every device.
    func remindOnServer(_ post: Post) {
        guard let connected else { return }
        perform { try connected.enqueue([RemoteOperation("event.remind", ["id": .id(post.id)])]) }
    }

    func cleanTag(_ value: String) -> String { value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "#")) }

    func respond(to post: Post, status: RSVPStatus) throws {
        guard canRead(post), !post.eventCancelled, let date = post.eventStart, date > Date() else {
            throw KindredError("This event is no longer accepting responses.")
        }
        try change { data in
            data.eventResponses.removeAll { $0.post == post.id && $0.user == me }
            data.eventResponses.append(EventResponse(post: post.id, user: me, status: status))
        }
    }
}

extension Workspace {
    mutating func addActivity(for recipient: UUID, actor: UUID?, _ category: NotificationCategory, _ action: String, target: Target?) {
        if recipient == account {
            guard !preferences.disabledNotifications.contains(category),
                  actor.map({ !blocks.contains($0) && !mutes.contains($0) }) ?? true else { return }
        }
        activities.append(ActivityItem(user: recipient, actor: actor, category: category, action: action, target: target))
    }
}
