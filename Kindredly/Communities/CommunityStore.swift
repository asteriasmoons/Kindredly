import Foundation

extension KindredStore {
    func createCommunity(_ name: String, about: String, rules: String, isPublic: Bool, approval: Bool, icon: String, palette: KindredPalette) throws -> UUID {
        let name = name.cleaned
        guard (2...60).contains(name.count), about.count <= 800, rules.count <= 10_000,
              !workspace.communities.contains(where: { $0.owner == me && $0.name.searchKey == name.searchKey }) else {
            throw KindredError("Use a distinct name of 2–60 characters and shorter descriptions or rules.")
        }
        var community = Community(owner: me, name: name, about: about.cleaned, icon: icon, palette: palette,
                                  isPublic: isPublic, approvalRequired: approval, rules: rules.cleaned,
                                  members: [CommunityMember(id: me, acceptedRules: 1)])
        let category = ChannelCategory(name: "Start here")
        community.categories = [category]
        community.channels = [
            CommunityChannel(name: "welcome", kind: .announcements, category: category.id),
            CommunityChannel(name: "general", kind: .text, category: category.id)
        ]
        community.audit = [CommunityAudit(actor: me, action: "Created community", detail: name)]
        try change { $0.communities.append(community) }
        return community.id
    }

    func updateCommunity(_ id: UUID, permission: CommunityPermission = .manage, audit: String,
                         _ edit: (inout Community) throws -> Void) throws {
        try change { data in
            guard let index = data.communities.firstIndex(where: { $0.id == id }),
                  data.communities[index].allows(permission, user: me) else { throw KindredError("Your role cannot make this change.") }
            try edit(&data.communities[index])
            data.communities[index].audit.append(CommunityAudit(actor: me, action: audit, detail: ""))
        }
    }

    func communityForInvite(_ code: String) -> Community? {
        let token = code.cleaned.lowercased()
        if let connected { return connected.invitations[token].flatMap(workspace.community) }
        return workspace.communities.first { $0.invites.contains { $0.code == token && $0.active } }
    }

    /// Looks up an invitation. Connected accounts ask the server, which checks expiry, limits, and bans.
    func openInvitation(_ code: String) async -> CommunityEntry? {
        let token = code.cleaned.lowercased()
        if let connected {
            guard !token.isEmpty, await connected.load(.invite(token)) else {
                error = connected.state(.invite(token)).failure ?? "This invitation is unavailable."
                return nil
            }
        }
        guard let community = communityForInvite(token) else {
            error = "This invitation is invalid, expired, or revoked."
            return nil
        }
        return CommunityEntry(id: community.id, code: token)
    }

    func join(_ id: UUID, rules: Int, code: String? = nil) throws {
        if let connected {
            var fields: [String: JSONValue] = ["id": .id(id), "version": .integer(rules)]
            if let code { fields["code"] = .string(code.cleaned.lowercased()) }
            return try connected.enqueue([RemoteOperation("community.join", fields)])
        }
        try change { data in
            guard let index = data.communities.firstIndex(where: { $0.id == id }) else { throw KindredError("This community is unavailable.") }
            var community = data.communities[index]
            guard community.member(me) == nil else { return }
            guard !community.members.contains(where: { $0.id == me && $0.banned }) else { throw KindredError("This community has restricted your access.") }
            guard rules == community.ruleVersion, community.members.filter({ !$0.banned }).count < community.capacity else {
                throw KindredError("The rules changed or this community has reached capacity.")
            }
            let invite = code.flatMap { token in community.invites.firstIndex { $0.code == token.cleaned.lowercased() && $0.active } }
            guard community.isPublic || invite != nil else { throw KindredError("This community requires a valid invitation.") }
            if community.approvalRequired {
                community.joinRequests[me] = rules
                if let invite { community.joinRequestInvites[me] = community.invites[invite].id }
            } else {
                community.members.append(CommunityMember(id: me, acceptedRules: rules))
                if let invite { community.invites[invite].redemptions.insert(me) }
            }
            data.communities[index] = community
        }
    }

    func reacceptRules(_ id: UUID, version: Int) throws {
        try change { data in
            guard let index = data.communities.firstIndex(where: { $0.id == id && $0.ruleVersion == version }),
                  let member = data.communities[index].members.firstIndex(where: { $0.id == me && !$0.banned })
            else { throw KindredError("Refresh to read the current rules.") }
            data.communities[index].members[member].acceptedRules = version
        }
    }

    func leaveCommunity(_ id: UUID) throws {
        try change { data in
            guard let index = data.communities.firstIndex(where: { $0.id == id && $0.owner != me }) else {
                throw KindredError("Transfer ownership before leaving this community.")
            }
            data.communities[index].members.removeAll { $0.id == me && !$0.banned }
            data.communities[index].joinRequests.removeValue(forKey: me)
            data.communities[index].joinRequestInvites.removeValue(forKey: me)
            data.communities[index].read.removeAll()
            data.communities[index].subscriptions.removeAll()
        }
    }

    func answerJoin(_ id: UUID, user: UUID, approve: Bool) throws {
        try updateCommunity(id, permission: .moderate, audit: approve ? "Approved join request" : "Declined join request") { community in
            guard let version = community.joinRequests[user] else { throw KindredError("This request was already handled.") }
            if approve {
                guard community.ruleVersion == version, community.members.filter({ !$0.banned }).count < community.capacity,
                      !community.members.contains(where: { $0.id == user }) else { throw KindredError("The request is no longer eligible.") }
                if let inviteID = community.joinRequestInvites[user] {
                    guard let index = community.invites.firstIndex(where: { $0.id == inviteID && $0.active })
                    else { throw KindredError("The invitation expired or has reached its limit.") }
                    community.invites[index].redemptions.insert(user)
                } else if !community.isPublic {
                    throw KindredError("This request needs an invitation.")
                }
                community.members.append(CommunityMember(id: user, acceptedRules: version))
            }
            community.joinRequests.removeValue(forKey: user)
            community.joinRequestInvites.removeValue(forKey: user)
        }
    }

    func enforceFilter(in community: Community, channel: CommunityChannel, text: String, isChat: Bool, requireReview: Bool = false) throws {
        if community.allows(.moderate, user: me, channel: channel) { return }
        if community.keywords.contains(where: { !$0.isEmpty && text.searchKey.contains($0.searchKey) }) {
            throw KindredError("A community content filter prevented this submission.")
        }
        if requireReview && channel.requiresApproval { throw KindredError("Comments are paused in channels that require approval.") }
        if isChat && channel.slowMode > 0 {
            let space = ChatSpace.channel(PostScope(community: community.id, channel: channel.id))
            if let last = workspace.messages.last(where: { $0.space == space && $0.author == me }),
               Date().timeIntervalSince(last.createdAt) < Double(channel.slowMode) {
                throw KindredError("Slow mode is on. Wait a little before sending again.")
            }
        }
    }

    func unread(_ scope: PostScope) -> Bool {
        guard let (community, _) = channel(scope) else { return false }
        if connected != nil, let unread = community.unreadChannels { return unread.contains(scope.channel) }
        let mark = community.read[scope.channel] ?? .distantPast
        return workspace.posts.contains { $0.scope == scope && $0.author != me && $0.createdAt > mark && canRead($0) } ||
            workspace.messages.contains { $0.space == .channel(scope) && $0.author != me && $0.createdAt > mark && canReadMessage($0) && !$0.deleted }
    }

    func markChannelRead(_ scope: PostScope) throws {
        guard unread(scope) else { return }
        try change { data in
            if let index = data.communities.firstIndex(where: { $0.id == scope.community }) {
                data.communities[index].read[scope.channel] = Date()
            }
        }
    }

    func toggleSubscription(_ scope: PostScope) throws {
        guard channel(scope) != nil else { throw KindredError("This channel is unavailable.") }
        try change { data in
            guard let index = data.communities.firstIndex(where: { $0.id == scope.community }) else { return }
            if data.communities[index].subscriptions.contains(scope.channel) { data.communities[index].subscriptions.remove(scope.channel) }
            else { data.communities[index].subscriptions.insert(scope.channel) }
        }
    }

    func setPostState(_ post: Post, pin: Bool = false, lock: Bool = false, approve: Bool = false, cancelEvent: Bool = false) throws {
        guard let scope = post.scope, let (community, channel) = channel(scope),
              community.allows(.moderate, user: me, channel: channel) || (cancelEvent && post.author == me)
        else { throw KindredError("Your role cannot make this change.") }
        try change { data in
            guard let index = data.posts.firstIndex(where: { $0.id == post.id && !$0.deleted }),
                  let communityIndex = data.communities.firstIndex(where: { $0.id == community.id }) else { return }
            if pin { data.posts[index].pinned.toggle() }
            if lock { data.posts[index].locked.toggle() }
            if approve { data.posts[index].pendingApproval = false }
            if cancelEvent { data.posts[index].eventCancelled = true }
            let action = cancelEvent ? "Cancelled event" : approve ? "Approved post" : pin ? "Changed post pin" : "Changed thread lock"
            data.communities[communityIndex].audit.append(CommunityAudit(actor: me, action: action, detail: post.id.uuidString))
        }
    }

    func resolveReport(_ report: SafetyReport, status: ReportStatus) throws {
        guard let community = report.community, workspace.community(community)?.allows(.moderate, user: me) == true
        else { throw KindredError("You cannot handle this report.") }
        try change { data in
            guard let index = data.reports.firstIndex(where: { $0.id == report.id && $0.status == .open }),
                  let communityIndex = data.communities.firstIndex(where: { $0.id == community })
            else { throw KindredError("This report was already handled.") }
            data.reports[index].status = status
            data.communities[communityIndex].audit.append(CommunityAudit(actor: me, action: "\(status.rawValue) report", detail: report.id.uuidString))
        }
    }

    func enforce(_ action: Enforcement, against target: UUID, in id: UUID, reason: String, minutes: Int) throws {
        let reason = reason.cleaned
        guard (1...500).contains(reason.count), (1...40_320).contains(minutes) else {
            throw KindredError("Enter a reason and a duration from one minute to twenty-eight days.")
        }
        if let connected {
            return try connected.enqueue([RemoteOperation("community.enforce", [
                "id": .id(id), "account": .id(target), "action": .string(action.rawValue), "reason": .string(reason), "minutes": .integer(minutes)
            ])])
        }
        try change { data in
            guard let index = data.communities.firstIndex(where: { $0.id == id }) else { throw KindredError("Community unavailable.") }
            var community = data.communities[index]
            guard community.allows(.moderate, user: me), target != me, target != community.owner,
                  let targetIndex = community.members.firstIndex(where: { $0.id == target }),
                  let actor = community.member(me) else { throw KindredError("You cannot moderate this member.") }
            if community.owner != me {
                let actorRank = community.roles.firstIndex { actor.roles.contains($0.id) } ?? Int.max
                let targetRank = community.roles.firstIndex { community.members[targetIndex].roles.contains($0.id) } ?? Int.max
                guard actorRank < targetRank else { throw KindredError("The member’s role is outside your moderation scope.") }
            }
            switch action {
            case .warn: break
            case .timeout: community.members[targetIndex].timeoutUntil = Date().addingTimeInterval(Double(minutes * 60))
            case .ban:
                community.members[targetIndex].banned = true
                community.members[targetIndex].roles = []
            case .restore:
                community.members[targetIndex].banned = false
                community.members[targetIndex].timeoutUntil = nil
            }
            community.audit.append(CommunityAudit(actor: me, action: action.rawValue, detail: "\(target.uuidString) · \(reason)"))
            data.communities[index] = community
            data.addActivity(for: target, actor: nil, .communities, "A moderation action was applied in \(community.name)", target: nil)
        }
    }

    func deleteCommunity(_ id: UUID) throws {
        try change { data in
            guard data.community(id)?.owner == me else { throw KindredError("Only the owner can delete this community.") }
            let ids = Set(data.posts.filter { $0.scope?.community == id }.map(\.id))
            data.posts.removeAll { ids.contains($0.id) }
            data.comments.removeAll { ids.contains($0.post) }
            data.ballots.removeAll { ids.contains($0.post) }
            data.eventResponses.removeAll { ids.contains($0.post) }
            data.messages.removeAll {
                if case let .channel(scope) = $0.space { return scope.community == id }
                return false
            }
            data.communities.removeAll { $0.id == id }
            data.saved.subtract(ids)
            for index in data.collections.indices { data.collections[index].posts.removeAll(where: ids.contains) }
        }
    }
}
