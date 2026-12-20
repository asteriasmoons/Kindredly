import Foundation

/// Translates a local edit into the operations that make the same change on the server.
///
/// Every feature already edits `Workspace` through `KindredStore.change`. Comparing the state before and after that edit
/// keeps one set of product rules in the app and lets the preview and connected modes share the same screens.
enum WorkspaceChanges {
    static func operations(from old: Workspace, to new: inout Workspace) throws -> [RemoteOperation] {
        let me = new.account
        var list: [RemoteOperation] = []
        try profile(old, new, me, &list)
        relationships(old, new, me, &list)
        try posts(old, new, me, &list)
        try discussion(old, new, me, &list)
        try saved(old, new, &list)
        try drafts(old, new, &list)
        try communities(old, &new, me, &list)
        try conversations(old, new, me, &list)
        try reports(old, new, me, &list)

        let unread = Set(old.activities.filter { !$0.read }.map(\.id))
        let read = new.activities.filter { $0.read && unread.contains($0.id) }.map(\.id)
        for start in stride(from: 0, to: read.count, by: 200) {
            list.append(RemoteOperation("notice.read", ["ids": .ids(read[start..<min(start + 200, read.count)])]))
        }
        // Only the server creates notifications and audit entries. Local copies of them belong to the preview.
        let known = Set(old.activities.map(\.id))
        new.activities.removeAll { !known.contains($0.id) }
        return list
    }

    static func profileSave(_ person: Person, complete: Bool) throws -> RemoteOperation {
        var fields: [String: JSONValue] = [
            "name": .string(person.name), "handle": .string(person.handle), "bio": .string(person.bio),
            "interests": .array(person.interests.map { .string($0) }), "links": .array(person.links.map { .string($0.absoluteString) }),
            "avatar": .string(person.avatar), "palette": .string(person.palette.rawValue),
            "visibility": .string(person.visibility.rawValue), "contact": .string(person.contact.rawValue),
            "presence": .string(person.presence.rawValue), "showPresence": .bool(person.showPresence), "complete": .bool(complete)
        ]
        fields["avatarMedia"] = try person.avatarMedia.map { try .encoding($0) } ?? .null
        fields["bannerMedia"] = try person.bannerMedia.map { try .encoding($0) } ?? .null
        return RemoteOperation("profile.save", fields)
    }

    static func profileSections(_ sections: [ProfileNote]) throws -> RemoteOperation {
        RemoteOperation("profile.sections", ["sections": try .encoding(sections)])
    }

    private static func profile(_ old: Workspace, _ new: Workspace, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        if var before = old.person(me), var after = new.person(me) {
            if before.sections ?? [] != after.sections ?? [] { list.append(try profileSections(after.sections ?? [])) }
            before.lastActive = after.lastActive
            before.sections = after.sections
            (after.followerCount, after.followingCount, after.friendCount) = (before.followerCount, before.followingCount, before.friendCount)
            if before != after || old.onboardingComplete != new.onboardingComplete {
                list.append(try profileSave(after, complete: new.onboardingComplete))
            }
        }
        if old.preferences.showRelationships != new.preferences.showRelationships, let visible = new.preferences.showRelationships {
            list.append(RemoteOperation("privacy.relationships", ["visible": .bool(visible)]))
        }
        var preferences = old.preferences
        preferences.showRelationships = new.preferences.showRelationships
        if try JSONValue.encoding(preferences).unordered != JSONValue.encoding(new.preferences).unordered,
           case let .object(fields) = try JSONValue.encoding(new.preferences) {
            list.append(RemoteOperation("preferences.save", fields))
        }
    }

    private static func relationships(_ old: Workspace, _ new: Workspace, _ me: UUID, _ list: inout [RemoteOperation]) {
        let before = Dictionary(old.edges.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let after = Set(new.edges.map(\.id))
        let blocked = new.blocks.subtracting(old.blocks)
        for edge in old.edges where !after.contains(edge.id) && !blocked.contains(edge.from) && !blocked.contains(edge.to) {
            list.append(RemoteOperation("edge.delete", ["id": .id(edge.id)]))
        }
        for edge in new.edges where before[edge.id].map({ !$0.accepted && edge.accepted }) ?? true {
            list.append(RemoteOperation("edge.put", [
                "id": .id(edge.id), "from": .id(edge.from), "to": .id(edge.to),
                "kind": .string(edge.kind.rawValue), "accepted": .bool(edge.accepted)
            ]))
        }
        func toggles(_ name: String, _ before: Set<UUID>, _ after: Set<UUID>) {
            for id in before.symmetricDifference(after) {
                list.append(RemoteOperation(name, ["id": .id(id), "enabled": .bool(after.contains(id))]))
            }
        }
        toggles("block.set", old.blocks, new.blocks)
        toggles("mute.set", old.mutes, new.mutes)
    }

    private static func posts(_ old: Workspace, _ new: Workspace, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        let before = Dictionary(old.posts.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for post in new.posts {
            guard let previous = before[post.id] else {
                if post.author == me { list.append(try content(post, base: nil)) }
                continue
            }
            if post.deleted {
                if !previous.deleted { list.append(RemoteOperation("post.delete", ["id": .id(post.id)])) }
                continue
            }
            if post.revision != previous.revision { list.append(try content(post, base: previous.revision)) }
            var state: [String: JSONValue] = [:]
            if post.pinned != previous.pinned { state["pinned"] = .bool(post.pinned) }
            if post.locked != previous.locked { state["locked"] = .bool(post.locked) }
            if previous.pendingApproval && !post.pendingApproval && post.revision == previous.revision { state["approve"] = .bool(true) }
            if post.eventCancelled && !previous.eventCancelled { state["cancelled"] = .bool(true) }
            if !state.isEmpty {
                state["id"] = .id(post.id)
                list.append(RemoteOperation("post.state", state))
            }
        }
        let responses = Dictionary(old.eventResponses.filter { $0.user == me }.map { ($0.post, $0.status) }, uniquingKeysWith: { $1 })
        for response in new.eventResponses where response.user == me && responses[response.post] != response.status {
            list.append(RemoteOperation("event.respond", ["id": .id(response.post), "status": .string(response.status.rawValue)]))
        }
    }

    private static func content(_ post: Post, base: Int?) throws -> RemoteOperation {
        RemoteOperation("post.put", [
            "id": .id(post.id), "title": .string(post.title), "audience": .string(post.audience.rawValue),
            "scope": post.scope.map { .object(["community": .id($0.community), "channel": .id($0.channel)]) } ?? .null,
            "original": .id(post.original), "tags": .array(post.tags.map { .string($0) }),
            "document": try .encoding(post.document), "baseRevision": base.map { .integer($0) } ?? .null,
            "eventStart": try post.eventStart.map { try .encoding($0) } ?? .null,
            "eventZone": post.eventZone.map { .string($0) } ?? .null
        ])
    }

    private static func discussion(_ old: Workspace, _ new: Workspace, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        let comments = Dictionary(old.comments.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for comment in new.comments {
            let previous = comments[comment.id]
            if comment.deleted {
                if previous?.deleted == false { list.append(RemoteOperation("comment.delete", ["id": .id(comment.id)])) }
            } else if comment.author == me && previous?.text != comment.text {
                list.append(RemoteOperation("comment.put", [
                    "id": .id(comment.id), "post": .id(comment.post), "parent": .id(comment.parent), "text": .string(comment.text)
                ]))
            }
        }
        // Deleting an item clears its reactions on the server, so only direct toggles are sent.
        let removed = Set(new.posts.filter(\.deleted).map(\.id)).union(new.messages.filter(\.deleted).map(\.id))
        let mine = { (items: [Reaction]) in items.filter { $0.user == me && !removed.contains($0.target.id) } }
        let before = Set(mine(old.reactions).map(\.id)), after = Set(mine(new.reactions).map(\.id))
        for reaction in mine(old.reactions) where !after.contains(reaction.id) {
            list.append(RemoteOperation("reaction.delete", ["id": .id(reaction.id)]))
        }
        for reaction in mine(new.reactions) where !before.contains(reaction.id) {
            list.append(RemoteOperation("reaction.put", [
                "id": .id(reaction.id), "target": try .encoding(reaction.target), "emoji": .string(reaction.emoji.lowercased())
            ]))
        }
        let voted = Set(old.ballots.map(\.id))
        for ballot in new.ballots where ballot.user == me && !voted.contains(ballot.id) {
            list.append(RemoteOperation("poll.vote", [
                "id": .id(ballot.id), "post": .id(ballot.post), "block": .id(ballot.block), "options": .ids(ballot.options)
            ]))
        }
    }

    private static func saved(_ old: Workspace, _ new: Workspace, _ list: inout [RemoteOperation]) throws {
        for id in old.saved.symmetricDifference(new.saved) {
            list.append(RemoteOperation("bookmark.set", ["id": .id(id), "enabled": .bool(new.saved.contains(id))]))
        }
        let before = Dictionary(old.collections.enumerated().map { ($1.id, ($0, $1)) }, uniquingKeysWith: { $1 })
        let after = Set(new.collections.map(\.id))
        for collection in old.collections where !after.contains(collection.id) {
            list.append(RemoteOperation("collection.delete", ["id": .id(collection.id)]))
        }
        for (position, collection) in new.collections.enumerated() {
            if let (index, previous) = before[collection.id], index == position, previous.name == collection.name,
               previous.posts == collection.posts { continue }
            list.append(RemoteOperation("collection.put", [
                "id": .id(collection.id), "name": .string(collection.name), "position": .integer(position),
                "posts": .array(collection.posts.map { .id($0) })
            ]))
        }
    }

    private static func drafts(_ old: Workspace, _ new: Workspace, _ list: inout [RemoteOperation]) throws {
        func compare<Draft: Codable & Equatable>(_ before: [String: Draft], _ after: [String: Draft], prefix: String) throws {
            for key in before.keys where after[key] == nil {
                list.append(RemoteOperation("draft.delete", ["key": .string(prefix + key)]))
            }
            for (key, draft) in after where before[key] != draft {
                guard case var .object(fields) = try JSONValue.encoding(draft) else { continue }
                fields["updatedAt"] = try .encoding(Date())
                list.append(RemoteOperation("draft.put", ["key": .string(prefix + key), "value": .object(fields)]))
            }
        }
        try compare(old.drafts, new.drafts, prefix: "")
        try compare(old.chatDrafts ?? [:], new.chatDrafts ?? [:], prefix: "chat/")
    }

    private static func reports(_ old: Workspace, _ new: Workspace, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        let before = Dictionary(old.reports.map { ($0.id, $0.status) }, uniquingKeysWith: { $1 })
        for report in new.reports {
            if let status = before[report.id] {
                if status != report.status {
                    list.append(RemoteOperation("report.resolve", ["id": .id(report.id), "status": .string(report.status.rawValue)]))
                }
            } else if report.reporter == me {
                list.append(RemoteOperation("report.put", [
                    "id": .id(report.id), "target": try .encoding(report.target), "reason": .string(report.reason.rawValue), "notes": .string(report.notes)
                ]))
            }
        }
    }

    private static func conversations(_ old: Workspace, _ new: Workspace, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        let before = Dictionary(old.conversations.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let after = Set(new.conversations.map(\.id))
        for chat in old.conversations where !after.contains(chat.id) {
            if let requester = chat.requestedBy, requester != me { list.append(RemoteOperation("chat.decline", ["id": .id(chat.id)])) }
        }
        for chat in new.conversations {
            var fields: [String: JSONValue] = [:]
            if let previous = before[chat.id] {
                if !chat.participants.contains(me) && previous.participants.contains(me) {
                    list.append(RemoteOperation("chat.put", ["id": .id(chat.id), "leave": .bool(true)]))
                    continue
                }
                if previous.requestedBy != nil && chat.requestedBy == nil { fields["accept"] = .bool(true) }
                if previous.title != chat.title { fields["title"] = .string(chat.title) }
                if previous.icon != chat.icon { fields["icon"] = .string(chat.icon) }
                let added = chat.participants.subtracting(previous.participants), removed = previous.participants.subtracting(chat.participants)
                if !added.isEmpty { fields["add"] = .ids(added) }
                if !removed.isEmpty { fields["remove"] = .ids(removed) }
                if previous.archivedBy.contains(me) != chat.archivedBy.contains(me) { fields["archived"] = .bool(chat.archivedBy.contains(me)) }
                if previous.mutedBy.contains(me) != chat.mutedBy.contains(me) { fields["muted"] = .bool(chat.mutedBy.contains(me)) }
                if previous.readAt[me] != chat.readAt[me] { fields["read"] = .bool(true) }
                guard !fields.isEmpty else { continue }
            } else {
                fields = ["participants": .ids(chat.participants), "isGroup": .bool(chat.isGroup), "title": .string(chat.title), "icon": .string(chat.icon)]
            }
            fields["id"] = .id(chat.id)
            list.append(RemoteOperation("chat.put", fields))
        }

        let messages = Dictionary(old.messages.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for message in new.messages {
            guard let previous = messages[message.id] else {
                if message.author == me { list.append(try content(message, base: nil)) }
                continue
            }
            if message.deleted {
                if !previous.deleted { list.append(RemoteOperation("message.delete", ["id": .id(message.id)])) }
                continue
            }
            if message.document != previous.document { list.append(try content(message, base: previous.editedAt)) }
            var state: [String: JSONValue] = [:]
            if message.pinned != previous.pinned { state["pinned"] = .bool(message.pinned) }
            if previous.pendingApproval && !message.pendingApproval && message.document == previous.document { state["approve"] = .bool(true) }
            if !state.isEmpty {
                state["id"] = .id(message.id)
                list.append(RemoteOperation("message.state", state))
            }
        }
    }

    private static func content(_ message: ChatMessage, base: Date?) throws -> RemoteOperation {
        RemoteOperation("message.put", [
            "id": .id(message.id), "space": try .encoding(message.space), "document": try .encoding(message.document),
            "reply": .id(message.reply), "baseEditedAt": try base.map { try .encoding($0) } ?? .null
        ])
    }
}

private extension JSONValue {
    /// Sets encode in no particular order, so comparisons sort them first.
    var unordered: JSONValue {
        switch self {
        case let .array(values): return .array(values.map(\.unordered).sorted { String(describing: $0) < String(describing: $1) })
        case let .object(fields): return .object(fields.mapValues(\.unordered))
        default: return self
        }
    }
}

// MARK: - Communities

extension WorkspaceChanges {
    private static func communities(_ old: Workspace, _ new: inout Workspace, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        let before = Dictionary(old.communities.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let after = Set(new.communities.map(\.id))
        for community in old.communities where !after.contains(community.id) && community.owner == me {
            list.append(RemoteOperation("community.delete", ["id": .id(community.id)]))
        }
        for index in new.communities.indices {
            let community = new.communities[index]
            guard let previous = before[community.id] else {
                list.append(try creation(community))
                new.communities[index].serverRevision = 1
                continue
            }
            try compare(previous, &new.communities[index], me, &list)
        }
    }

    private static func creation(_ community: Community) throws -> RemoteOperation {
        RemoteOperation("community.create", [
            "id": .id(community.id), "name": .string(community.name), "about": .string(community.about), "icon": .string(community.icon),
            "palette": .string(community.palette.rawValue), "isPublic": .bool(community.isPublic), "approvalRequired": .bool(community.approvalRequired),
            "rules": .string(community.rules), "categories": try .encoding(community.categories), "channels": try .encoding(community.channels)
        ])
    }

    private static func compare(_ old: Community, _ new: inout Community, _ me: UUID, _ list: inout [RemoteOperation]) throws {
        let id = new.id
        func add(_ name: String, _ fields: [String: JSONValue]) {
            list.append(RemoteOperation("community." + name, fields.merging(["id": .id(id)]) { current, _ in current }))
        }

        let wasMember = old.members.contains { $0.id == me }, isMember = new.members.contains { $0.id == me }
        if (wasMember && !isMember) || (old.joinRequests[me] != nil && new.joinRequests[me] == nil && !isMember) { return add("leave", [:]) }
        if let version = new.members.first(where: { $0.id == me })?.acceptedRules, wasMember,
           old.members.first(where: { $0.id == me })?.acceptedRules != version { add("acceptRules", ["version": .integer(version)]) }

        let settings = [old.name, old.about, old.rules, old.icon, old.palette.rawValue] != [new.name, new.about, new.rules, new.icon, new.palette.rawValue]
            || old.isPublic != new.isPublic || old.approvalRequired != new.approvalRequired || old.capacity != new.capacity
            || old.keywords != new.keywords || old.image?.id != new.image?.id || old.banner?.id != new.banner?.id
        if settings {
            add("settings", [
                "revision": .integer(new.serverRevision ?? 1), "name": .string(new.name), "about": .string(new.about), "icon": .string(new.icon),
                "palette": .string(new.palette.rawValue), "isPublic": .bool(new.isPublic), "approvalRequired": .bool(new.approvalRequired),
                "capacity": .integer(new.capacity), "rules": .string(new.rules), "keywords": .array(new.keywords.map { .string($0) }),
                "image": try new.image.map { try .encoding($0) } ?? .null, "banner": try new.banner.map { try .encoding($0) } ?? .null
            ])
            new.serverRevision = (new.serverRevision ?? 1) + 1
        }
        if old.muted != new.muted { add("mute", ["enabled": .bool(new.muted)]) }

        func ordered<Item: Identifiable & Codable>(_ path: KeyPath<Community, [Item]>, _ put: String, _ delete: String) throws where Item.ID == UUID {
            let before = Dictionary(old[keyPath: path].enumerated().map { ($1.id, ($0, $1)) }, uniquingKeysWith: { $1 })
            for (position, item) in new[keyPath: path].enumerated() {
                let value = try JSONValue.encoding(item)
                if let (index, previous) = before[item.id], index == position, try JSONValue.encoding(previous).unordered == value.unordered { continue }
                add(put, ["value": value, "position": .integer(position)])
            }
            let kept = Set(new[keyPath: path].map(\.id))
            for item in old[keyPath: path] where !kept.contains(item.id) { add(delete, ["record": .id(item.id)]) }
        }
        try ordered(\.categories, "categoryPut", "categoryDelete")
        try ordered(\.roles, "rolePut", "roleDelete")
        try ordered(\.channels, "channelPut", "channelDelete")

        let roles = Set(new.roles.map(\.id))
        let members = Dictionary(old.members.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for member in new.members {
            guard let previous = members[member.id], !member.banned else { continue }
            // Visitors see members without the role list, so only roles present in this community count as assignments.
            let assigned = member.roles.intersection(roles)
            if previous.roles.intersection(roles) != assigned {
                add("assign", ["account": .id(member.id), "roles": .ids(assigned)])
            }
        }
        for account in old.joinRequests.keys where account != me && new.joinRequests[account] == nil {
            add("answer", ["account": .id(account), "approve": .bool(new.members.contains { $0.id == account })])
        }

        let invites = Dictionary(old.invites.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for invite in new.invites {
            if let previous = invites[invite.id] {
                if invite.revoked && !previous.revoked { add("inviteRevoke", ["record": .id(invite.id)]) }
            } else {
                add("invitePut", ["value": try .encoding(invite)])
            }
        }
        let expressions = Set(old.expressions.map(\.id)), kept = Set(new.expressions.map(\.id))
        for expression in new.expressions where !expressions.contains(expression.id) { add("expressionPut", ["value": try .encoding(expression)]) }
        for expression in old.expressions where !kept.contains(expression.id) { add("expressionDelete", ["record": .id(expression.id)]) }

        if old.owner != new.owner {
            add("transfer", ["account": .id(new.owner)])
            new.serverRevision = (new.serverRevision ?? 1) + 1
        }
        for (channel, date) in new.read where old.read[channel] != date {
            list.append(RemoteOperation("channel.preference", ["id": .id(channel), "read": .bool(true)]))
            new.unreadChannels?.remove(channel)
        }
        let channels = Set(new.channels.map(\.id))
        for channel in old.subscriptions.symmetricDifference(new.subscriptions) where channels.contains(channel) {
            list.append(RemoteOperation("channel.preference", ["id": .id(channel), "subscribed": .bool(new.subscriptions.contains(channel))]))
        }
    }
}
