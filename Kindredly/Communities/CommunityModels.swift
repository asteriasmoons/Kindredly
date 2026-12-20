import Foundation

enum ChannelKind: String, Codable, CaseIterable, Identifiable {
    case text = "Text", forum = "Forum", feed = "Feed", gallery = "Gallery"
    case announcements = "Announcements", resources = "Resources", polls = "Polls"
    case events = "Events", showcase = "Showcase", voice = "Voice", stage = "Stage"

    var id: Self { self }
    var icon: String {
        switch self {
        case .text: "chathashtag"
        case .forum: "commentlines"
        case .feed: "lovelist"
        case .gallery: "docsimage"
        case .announcements: "bellfill"
        case .resources: "openbook"
        case .polls: "chartcircle"
        case .events: "lovecalendar"
        case .showcase: "starhandtrophy"
        case .voice: "micfill"
        case .stage: "starchat"
        }
    }

    var createTitle: String {
        switch self {
        case .forum: "New topic"
        case .gallery: "Add to gallery"
        case .announcements: "Write announcement"
        case .resources: "Add resource"
        case .polls: "Create poll"
        case .events: "Schedule event"
        case .showcase: "Share a creation"
        default: "New post"
        }
    }
}

enum CommunityPermission: String, CaseIterable, Codable {
    case view = "View channel", publish = "Publish", official = "Publish announcements"
    case vote = "Vote", moderate = "Moderate", manage = "Manage community", invite = "Create invites"
    case connect = "Join audio", speak = "Speak"
}

struct CommunityRole: Identifiable, Codable {
    var id = UUID()
    var name: String
    var permissions: Set<CommunityPermission>
}

struct CommunityMember: Identifiable, Codable {
    let id: UUID
    var roles: Set<UUID> = []
    var acceptedRules: Int
    var joined = Date()
    var timeoutUntil: Date?
    var banned = false
}

struct ChannelCategory: Identifiable, Codable {
    var id = UUID()
    var name: String
}

struct ChannelOverride: Codable, Identifiable {
    var id: UUID { role }
    let role: UUID
    var allow: Set<CommunityPermission> = []
    var deny: Set<CommunityPermission> = []
}

struct CommunityChannel: Identifiable, Codable {
    var id = UUID()
    var name: String
    var kind: ChannelKind
    var category: UUID?
    var topic = ""
    var overrides: [ChannelOverride] = []
    var slowMode = 0
    var requiresApproval = false
}

struct CommunityInvite: Identifiable, Codable {
    var id = UUID()
    var code = UUID().uuidString.lowercased()
    var expiresAt: Date
    var limit: Int
    var redemptions: Set<UUID> = []
    var revoked = false
    var active: Bool { !revoked && expiresAt > Date() && redemptions.count < limit }
}

struct CommunityAudit: Identifiable, Codable {
    var id = UUID()
    let actor: UUID
    let action: String
    let detail: String
    var date = Date()
}

struct CommunityExpression: Identifiable, Codable {
    enum Kind: String, CaseIterable, Codable { case emoji = "Emoji", sticker = "Sticker" }
    var id = UUID()
    var name: String
    var kind: Kind
    var media: BlockMedia
}

struct Community: Identifiable, Codable {
    var id = UUID()
    var owner: UUID
    var name: String
    var about: String
    var icon = "flower"
    var image: BlockMedia?
    var banner: BlockMedia?
    var palette: KindredPalette = .moss
    var isPublic = true
    var approvalRequired = false
    var capacity = 10_000
    var rules = ""
    var ruleVersion = 1
    var members: [CommunityMember]
    var joinRequests: [UUID: Int] = [:]
    var joinRequestInvites: [UUID: UUID] = [:]
    var roles: [CommunityRole] = []
    var categories: [ChannelCategory] = []
    var channels: [CommunityChannel] = []
    var invites: [CommunityInvite] = []
    var keywords: [String] = []
    var expressions: [CommunityExpression] = []
    var audit: [CommunityAudit] = []
    var read: [UUID: Date] = [:]
    var subscriptions: Set<UUID> = []
    var muted = false
    var created = Date()
    var memberCount: Int?
    var unreadChannels: Set<UUID>?
    var serverRevision: Int?
    /// True when the server sent only part of the member list.
    var partial: Bool?

    var memberTotal: Int { memberCount ?? members.filter { !$0.banned }.count }

    func member(_ id: UUID) -> CommunityMember? { members.first { $0.id == id && !$0.banned } }

    func allows(_ permission: CommunityPermission, user: UUID, channel: CommunityChannel? = nil) -> Bool {
        guard let membership = member(user) else { return false }
        if user == owner { return true }
        guard membership.acceptedRules == ruleVersion else { return false }
        let restricted: Set<CommunityPermission> = [.publish, .official, .vote, .connect, .speak]
        if restricted.contains(permission), let timeout = membership.timeoutUntil, timeout > Date() { return false }
        let assigned = roles.filter { membership.roles.contains($0.id) }
        let base: Set<CommunityPermission> = [.view, .publish, .vote, .connect, .speak]
        let overrides = (channel?.overrides ?? []).filter { membership.roles.contains($0.role) }
        if overrides.contains(where: { $0.deny.contains(permission) }) { return false }
        if overrides.contains(where: { $0.allow.contains(permission) }) { return true }
        return base.contains(permission) || assigned.contains { $0.permissions.contains(permission) }
    }
}

enum ReportReason: String, CaseIterable, Codable {
    case spam = "Spam", harassment = "Harassment", privacy = "Privacy", safety = "Safety", other = "Other"
}
enum ReportStatus: String, CaseIterable, Codable { case open = "Open", resolved = "Resolved", dismissed = "Dismissed" }

struct SafetyReport: Identifiable, Codable {
    var id = UUID()
    let reporter: UUID
    let target: Target
    let community: UUID?
    let reason: ReportReason
    let notes: String
    var status: ReportStatus = .open
    var createdAt = Date()
}

enum Enforcement: String, CaseIterable { case warn = "Warn", timeout = "Timeout", ban = "Ban", restore = "Restore access" }

struct IntegrationIdentity: Codable, Identifiable {
    enum Scope: String, Codable { case channelEvents, publicResources }
    let id: UUID
    let community: UUID
    let scopes: Set<Scope>
    let revokedAt: Date?
}

struct IntegrationEvent: Codable {
    let id: UUID
    let community: UUID
    let channel: UUID?
    let timestamp: Date
    let kind: String
}

/// A community opened directly or through an invitation code.
struct CommunityEntry: Identifiable, Hashable {
    let id: UUID
    let code: String?

    static func inviteToken(_ input: String) -> String {
        let token = input.cleaned.lowercased()
        if let url = URL(string: token), url.scheme == "kindredly", url.host == "invite" { return url.lastPathComponent }
        return token
    }
}
