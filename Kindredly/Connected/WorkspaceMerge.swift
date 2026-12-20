import Foundation

/// A part of the product that can be loaded, refreshed, and observed on its own.
enum RemoteSection: Hashable {
    case bootstrap, explore, bookmarks
    case home(friends: Bool, ranked: Bool)
    case topic(String), communities(String), people(String), search(String, since: Date?)
    case profile(UUID), post(UUID), chat(UUID), channel(UUID), community(UUID), moderation(UUID)
    case channelSearch(UUID, String), messageSearch(UUID, String), members(UUID, String, role: UUID?), insights(UUID, days: Int)
    case invite(String)

    var request: [String: JSONValue] {
        switch self {
        case .bootstrap: return ["section": .string("bootstrap")]
        case .explore: return ["section": .string("explore")]
        case .bookmarks: return ["section": .string("bookmarks")]
        case let .home(friends, ranked):
            return ["section": .string(friends ? "friends" : "home"), "sort": .string(ranked ? "reactions" : "newest")]
        case let .topic(name): return ["section": .string("topic"), "topic": .string(name)]
        case let .communities(query): return ["section": .string("communities"), "query": .string(query)]
        case let .people(query): return ["section": .string("people"), "query": .string(query)]
        case let .search(query, since):
            var fields: [String: JSONValue] = ["section": .string("search"), "query": .string(query)]
            if let since { fields["since"] = .string(Wire.string(from: since)) }
            return fields
        case let .profile(id): return ["section": .string("profile"), "id": .id(id)]
        case let .post(id): return ["section": .string("post"), "id": .id(id)]
        case let .chat(id): return ["section": .string("chat"), "id": .id(id), "limit": .integer(50)]
        case let .channel(id): return ["section": .string("channel"), "id": .id(id), "limit": .integer(50)]
        case let .community(id): return ["section": .string("community"), "id": .id(id)]
        case let .moderation(id): return ["section": .string("moderation"), "id": .id(id), "limit": .integer(50)]
        case let .channelSearch(id, query): return ["section": .string("search"), "id": .id(id), "query": .string(query)]
        case let .messageSearch(id, query): return ["section": .string("messageSearch"), "id": .id(id), "query": .string(query)]
        case let .members(id, query, role):
            var fields: [String: JSONValue] = ["section": .string("members"), "id": .id(id), "query": .string(query), "limit": .integer(50)]
            if let role { fields["role"] = .id(role) }
            return fields
        case let .insights(id, days): return ["section": .string("insights"), "id": .id(id), "days": .integer(days)]
        case let .invite(code): return ["section": .string("invite"), "code": .string(code)]
        }
    }

    /// Private broadcast topics that announce a change to this section.
    var topics: [String] {
        func topic(_ scope: String, _ id: UUID) -> String { "kindredly:\(scope):\(id.uuidString.lowercased())" }
        switch self {
        case let .post(id): return [topic("post", id)]
        case let .chat(id): return [topic("chat", id)]
        case let .channel(id): return [topic("channel", id)]
        case let .community(id), let .moderation(id), let .members(id, _, _): return [topic("community", id)]
        default: return []
        }
    }

    /// The item this section shows, if it shows exactly one.
    var subject: UUID? {
        switch self {
        case let .post(id), let .chat(id), let .channel(id), let .community(id): return id
        default: return nil
        }
    }

    /// Losing access to one of these means its cached content must be hidden too.
    var isScoped: Bool { subject != nil }

    fileprivate func covers(_ post: Post, in data: Workspace) -> Bool {
        switch self {
        case .explore: return post.scope == nil && post.audience == .everyone
        case let .home(friendsOnly, ranked):
            guard !ranked, post.scope == nil else { return false }
            return post.author == data.account || data.edges.contains { edge in
                guard edge.accepted else { return false }
                if edge.kind == .friend { return Set([edge.from, edge.to]) == [data.account, post.author] }
                return !friendsOnly && edge.from == data.account && edge.to == post.author
            }
        case .bootstrap: return RemoteSection.home(friends: false, ranked: false).covers(post, in: data)
        case let .topic(name): return post.scope == nil && post.tags.contains(name)
        case .bookmarks: return data.saved.contains(post.id)
        case let .profile(id): return post.scope == nil && post.author == id
        case let .post(id): return post.id == id
        case let .channel(id): return post.scope?.channel == id
        case let .moderation(id): return post.scope?.community == id && post.pendingApproval
        default: return false
        }
    }

    fileprivate func covers(_ message: ChatMessage) -> Bool {
        switch (self, message.space) {
        case let (.chat(id), .direct(chat)): return id == chat
        case let (.channel(id), .channel(scope)): return id == scope.channel
        case let (.moderation(id), .channel(scope)): return id == scope.community && message.pendingApproval
        default: return false
        }
    }
}

struct PageCursor: Codable, Equatable {
    var before: Date?
    var cursorID: UUID?
    var offset: Int?

    var request: [String: JSONValue] {
        var fields: [String: JSONValue] = [:]
        if let before { fields["before"] = .string(Wire.string(from: before)) }
        if let cursorID { fields["cursorID"] = .id(cursorID) }
        if let offset { fields["offset"] = .integer(offset) }
        return fields
    }
}

struct SectionResults: Codable, Equatable {
    var posts: [UUID] = []
    var people: [UUID] = []
    var communities: [UUID] = []
}

struct InsightReport: Codable {
    struct Day: Codable, Identifiable {
        var id: String { day }
        let day: String
        let members: Int
        let posts: Int
        let messages: Int
    }
    let community: UUID
    let days: Int
    let available: Bool
    let members: Int
    var newMembers: Int?
    var contributors: Int?
    var posts: Int?
    var messages: Int?
    var replies: Int?
    var history: [Day]?
}

struct ReadResponse: Decodable {
    struct MemberPage: Decodable {
        let community: UUID
        let members: [CommunityMember]
    }
    let cursor: PageCursor?
    let topics: [String]
    let results: SectionResults
    let workspace: Workspace
    let drafts: [String: JSONValue]
    let chatDrafts: [String: JSONValue]
    let memberPage: MemberPage?
    let insights: InsightReport?
}

/// Local edits that the server has not confirmed. A refresh never overwrites them.
struct UnconfirmedEdits {
    var ids: Set<UUID> = []
    var families: Set<String> = []
    var draftKeys: Set<String> = []

    init(_ mutations: [PendingMutation]) {
        for operation in mutations.flatMap(\.operations) {
            if let key = operation.draftKey { draftKeys.insert(key); continue }
            families.insert(operation.family)
            guard case let .object(fields) = operation.data else { continue }
            for (name, value) in fields where name != "document" { ids.formUnion(value.identifiers) }
        }
    }
}

extension Workspace {
    /// Adds a server response to the cached workspace and removes items the server no longer returns.
    mutating func merge(_ response: ReadResponse, section: RemoteSection, after page: PageCursor?, keeping edits: UnconfirmedEdits) {
        let remote = response.workspace
        guard remote.account == account else { return }
        onboardingComplete = remote.onboardingComplete || (onboardingComplete && edits.families.contains("profile"))
        if !edits.families.contains("preferences") && !edits.families.contains("privacy") { preferences = remote.preferences }
        topics = response.topics.isEmpty ? topics : response.topics
        mergePeople(remote, edits)
        mergeRelationships(remote, section, edits)
        mergePosts(response, section, page, edits)
        mergeMessages(response, section, page, edits)
        mergeCommunities(response, section, edits)

        if !edits.families.contains("bookmark") { saved = remote.saved }
        if edits.families.isDisjoint(with: ["collection", "bookmark"]) { collections = remote.collections }
        if !edits.families.contains("notice") { activities = remote.activities }
        groupInvitations = remote.groupInvitations
        if !edits.families.contains("report") {
            let me = account
            reports.removeAll { report in
                if report.reporter == me { return true }
                if case let .moderation(id) = section { return report.community == id }
                return false
            }
            reports.upsert(remote.reports)
        }
        if section == .bootstrap {
            drafts = Self.drafts(response.drafts, local: drafts) { edits.draftKeys.contains($0) }
            chatDrafts = Self.drafts(response.chatDrafts, local: chatDrafts ?? [:]) { edits.draftKeys.contains("chat/" + $0) }
        }
    }

    private static func drafts<Draft: Codable>(_ remote: [String: JSONValue], local: [String: Draft], unsent: (String) -> Bool) -> [String: Draft] {
        var result = local.filter { unsent($0.key) }
        for (key, value) in remote where !unsent(key) {
            // A draft written by a newer version stays on the server untouched instead of blocking the whole refresh.
            if let data = try? Wire.encoder.encode(value), let draft = try? Wire.decoder.decode(Draft.self, from: data) { result[key] = draft }
        }
        return result
    }

    private mutating func mergePeople(_ remote: Workspace, _ edits: UnconfirmedEdits) {
        var known = Dictionary(people.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { $1 })
        for var person in remote.people {
            guard let index = known[person.id] else {
                known[person.id] = people.count
                people.append(person)
                continue
            }
            if person.id == account && edits.families.contains("profile") { continue }
            let previous = people[index]
            person.sections = person.sections ?? previous.sections
            person.followerCount = person.followerCount ?? previous.followerCount
            person.followingCount = person.followingCount ?? previous.followingCount
            person.friendCount = person.friendCount ?? previous.friendCount
            people[index] = person
        }
    }

    private mutating func mergeRelationships(_ remote: Workspace, _ section: RemoteSection, _ edits: UnconfirmedEdits) {
        let me = account
        if edits.families.isDisjoint(with: ["edge", "block"]) {
            let mine = { (edge: SocialEdge) in edge.from == me || edge.to == me }
            edges.removeAll { edge in
                if mine(edge) { return true }
                if case let .profile(id) = section { return edge.from == id || edge.to == id }
                return false
            }
            edges.upsert(remote.edges)
            blocks = remote.blocks
        }
        if !edits.families.contains("mute") { mutes = remote.mutes }
    }

    private mutating func mergePosts(_ response: ReadResponse, _ section: RemoteSection, _ page: PageCursor?, _ edits: UnconfirmedEdits) {
        let remote = response.workspace
        let returned = Set(remote.posts.map(\.id))
        let missing = Set(posts.filter { post in
            section.covers(post, in: self) && !returned.contains(post.id) && !edits.ids.contains(post.id)
                && Self.inside(post.createdAt, page: page, next: response.cursor)
        }.map(\.id))
        posts.removeAll { missing.contains($0.id) }
        let revisions = Dictionary(posts.map { ($0.id, $0.revisions) }, uniquingKeysWith: { $1 })
        // Only the post screen receives revision history. Other pages keep what that screen already loaded.
        var includesHistory = false
        if case .post = section { includesHistory = true }
        posts.upsert(remote.posts.filter { !edits.ids.contains($0.id) }.map { post in
            var post = post
            if !includesHistory { post.revisions = revisions[post.id] ?? [] }
            return post
        })

        if case let .post(id) = section {
            let kept = Set(remote.comments.map(\.id))
            comments.removeAll { $0.post == id && !kept.contains($0.id) && !edits.ids.contains($0.id) && Self.inside($0.createdAt, page: page, next: response.cursor) }
        }
        comments.removeAll { missing.contains($0.post) }
        comments.upsert(remote.comments.filter { !edits.ids.contains($0.id) })
        comments.sort { $0.createdAt < $1.createdAt }

        let refreshed = returned.union(remote.comments.map(\.id)).union(remote.messages.map(\.id))
        if !edits.families.contains("reaction") {
            reactions.removeAll { refreshed.contains($0.target.id) || missing.contains($0.target.id) }
            reactions.upsert(remote.reactions.map { reaction in
                // The server stores custom emoji identifiers in lowercase. The views compare them with Swift's uppercase form.
                guard reaction.emoji.hasPrefix("custom:"), let id = UUID(uuidString: String(reaction.emoji.dropFirst(7))) else { return reaction }
                return Reaction(id: reaction.id, target: reaction.target, user: reaction.user, emoji: "custom:\(id)")
            })
        }
        if !edits.families.contains("poll") {
            ballots.removeAll { returned.contains($0.post) || missing.contains($0.post) }
            ballots.upsert(remote.ballots)
            var tallies = pollTallies ?? []
            tallies.removeAll { returned.contains($0.post) || missing.contains($0.post) }
            pollTallies = tallies + (remote.pollTallies ?? [])
        }
        if !edits.families.contains("event") {
            eventResponses.removeAll { returned.contains($0.post) || missing.contains($0.post) }
            eventResponses += remote.eventResponses
        }
    }

    /// Whether a cached item falls inside the span of time a page describes.
    private static func inside(_ date: Date, page: PageCursor?, next: PageCursor?) -> Bool {
        if page?.offset != nil || next?.offset != nil { return false }
        if let upper = page?.before, date >= upper { return false }
        if let lower = next?.before, date < lower { return false }
        return true
    }

    private mutating func mergeMessages(_ response: ReadResponse, _ section: RemoteSection, _ page: PageCursor?, _ edits: UnconfirmedEdits) {
        let remote = response.workspace
        let returned = Set(remote.messages.map(\.id))
        messages.removeAll { message in
            section.covers(message) && !returned.contains(message.id) && !edits.ids.contains(message.id)
                && Self.inside(message.createdAt, page: page, next: response.cursor)
        }
        messages.upsert(remote.messages.filter { !edits.ids.contains($0.id) })
        messages.sort { $0.createdAt < $1.createdAt }

        let chats = Set(remote.conversations.map(\.id))
        if section == .bootstrap && chats.count < 60 {
            let gone = Set(conversations.map(\.id)).subtracting(chats).subtracting(edits.ids)
            conversations.removeAll { gone.contains($0.id) }
            messages.removeAll { if case let .direct(id) = $0.space { return gone.contains(id) }; return false }
        }
        conversations.upsert(remote.conversations.filter { !edits.ids.contains($0.id) })
    }

    private mutating func mergeCommunities(_ response: ReadResponse, _ section: RemoteSection, _ edits: UnconfirmedEdits) {
        let remote = response.workspace
        if section == .bootstrap {
            let returned = Set(remote.communities.map(\.id))
            let me = account
            for gone in communities where gone.member(me) != nil && !returned.contains(gone.id) && !edits.ids.contains(gone.id) { forgetCommunity(gone.id) }
        }
        for var community in remote.communities where !edits.ids.contains(community.id) {
            community.audit.sort { $0.date < $1.date }
            community.invites.reverse()
            guard let index = communities.firstIndex(where: { $0.id == community.id }) else {
                communities.append(community)
                continue
            }
            let previous = communities[index]
            if community.partial == true || section != .community(community.id) {
                let returned = Set(community.members.map(\.id))
                community.members += previous.members.filter { !returned.contains($0.id) }
                if community.audit.isEmpty { community.audit = previous.audit }
            }
            communities[index] = community
        }
        if let page = response.memberPage, let index = communities.firstIndex(where: { $0.id == page.community }), !edits.ids.contains(page.community) {
            communities[index].members.upsert(page.members)
        }
    }

    mutating func forgetCommunity(_ id: UUID) {
        let gone = Set(posts.filter { $0.scope?.community == id }.map(\.id))
        posts.removeAll { gone.contains($0.id) }
        comments.removeAll { gone.contains($0.post) }
        messages.removeAll { if case let .channel(scope) = $0.space { return scope.community == id }; return false }
        communities.removeAll { $0.id == id }
    }

    /// Hides cached content after the server reports that access ended.
    mutating func forget(_ section: RemoteSection) {
        switch section {
        case let .post(id):
            posts.removeAll { $0.id == id }
            comments.removeAll { $0.post == id }
        case let .chat(id):
            conversations.removeAll { $0.id == id }
            messages.removeAll { $0.space == .direct(id) }
        case let .channel(id):
            posts.removeAll { $0.scope?.channel == id }
            messages.removeAll { if case let .channel(scope) = $0.space { return scope.channel == id }; return false }
            for index in communities.indices { communities[index].channels.removeAll { $0.id == id } }
        case let .community(id): forgetCommunity(id)
        default: break
        }
    }

    /// Keeps the on-device cache bounded. Saved posts, conversations, and drafts are always kept.
    mutating func trimCache() {
        guard posts.count > 600 || messages.count > 3000 else { return }
        let keep = saved.union(collections.flatMap(\.posts)).union(posts.sorted { $0.createdAt > $1.createdAt }.prefix(400).map(\.id))
        posts.removeAll { !keep.contains($0.id) }
        comments.removeAll { !keep.contains($0.post) }
        messages = Array(messages.suffix(2000))
        let targets = Set(posts.map(\.id)).union(comments.map(\.id)).union(messages.map(\.id))
        reactions.removeAll { !targets.contains($0.target.id) }
    }
}

extension Array where Element: Identifiable {
    mutating func upsert(_ items: [Element]) {
        var known = Dictionary(enumerated().map { ($1.id, $0) }, uniquingKeysWith: { $1 })
        for item in items {
            if let index = known[item.id] { self[index] = item }
            else {
                known[item.id] = count
                append(item)
            }
        }
    }
}
