import Foundation

struct KindredError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum ProfileVisibility: String, CaseIterable, Codable { case everyone = "Everyone", approved = "Approved followers" }
enum ContactPolicy: String, CaseIterable, Codable { case everyone = "Everyone", friends = "Friends only", nobody = "No one" }
enum Presence: String, CaseIterable, Codable { case online = "Online", idle = "Away", busy = "Do not disturb", invisible = "Invisible" }

enum KindredPalette: String, CaseIterable, Codable {
    case rose = "Rose", lilac = "Lilac", moss = "Moss", honey = "Honey", tide = "Tide"
}

struct Person: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var handle: String
    var bio = ""
    var interests: [String] = []
    var links: [URL] = []
    var avatar = "smile-2"
    var avatarMedia: BlockMedia?
    var bannerMedia: BlockMedia?
    var palette: KindredPalette = .rose
    var visibility: ProfileVisibility = .everyone
    var contact: ContactPolicy = .everyone
    var presence: Presence = .online
    var lastActive = Date()
    var showPresence = true
    var badges: [String] = []
    var sections: [ProfileNote]?
    var followerCount: Int?
    var followingCount: Int?
    var friendCount: Int?
}

struct ProfileNote: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = ""
    var body = ""
}

struct SocialEdge: Identifiable, Codable {
    enum Kind: String, Codable { case follow, friend }
    let id: UUID
    var from: UUID
    var to: UUID
    var kind: Kind
    var accepted: Bool
    var createdAt = Date()
}

enum PostAudience: String, Codable, CaseIterable {
    case everyone = "Public", followers = "Followers", friends = "Friends", onlyMe = "Only me"
}

struct PostScope: Hashable, Codable {
    let community: UUID
    let channel: UUID
}

struct Post: Identifiable, Codable {
    let id: UUID
    let author: UUID
    let scope: PostScope?
    var title: String
    var document: BlockDocument
    var audience: PostAudience
    var original: UUID?
    var tags: [String] = []
    var createdAt = Date()
    var editedAt: Date?
    var revision = 1
    var revisions: [PostRevision] = []
    var pinned = false
    var locked = false
    var pendingApproval = false
    var deleted = false
    var eventStart: Date?
    var eventZone: String?
    var eventCancelled = false
    var commentCount: Int?
    var reactionCount: Int?
}

struct PostRevision: Identifiable, Codable {
    var id: Int
    var title: String
    var document: BlockDocument
    var date: Date
}

struct Comment: Identifiable, Codable {
    var id = UUID()
    let post: UUID
    let parent: UUID?
    let author: UUID
    var text: String
    var createdAt = Date()
    var editedAt: Date?
    var deleted = false
}

struct Target: Hashable, Codable {
    enum Kind: String, Codable { case person, post, comment, conversation, message, community, channelMessage }
    let kind: Kind
    let id: UUID
    init(_ kind: Kind, _ id: UUID) {
        self.kind = kind
        self.id = id
    }
}

struct Reaction: Identifiable, Codable {
    var id = UUID()
    let target: Target
    let user: UUID
    let emoji: String
}

struct Ballot: Identifiable, Codable {
    var id = UUID()
    let post: UUID
    let block: UUID
    let user: UUID
    var options: Set<UUID>
}

/// Vote totals from the server. The app never receives another person's ballot.
struct PollTally: Codable {
    let post: UUID
    let block: UUID
    var voters: Int
    var counts: [UUID: Int]
}

struct BookmarkCollection: Identifiable, Codable {
    var id = UUID()
    var name: String
    var posts: [UUID] = []
}

enum RSVPStatus: String, Codable, CaseIterable { case going = "Going", interested = "Interested", declined = "Can't go" }

struct EventResponse: Codable {
    let post: UUID
    let user: UUID
    var status: RSVPStatus
}

enum NotificationCategory: String, CaseIterable, Codable {
    case social = "Social", mentions = "Mentions", messages = "Messages", communities = "Communities", events = "Events"
}

struct ActivityItem: Identifiable, Codable {
    var id = UUID()
    let user: UUID
    let actor: UUID?
    let category: NotificationCategory
    let action: String
    let target: Target?
    var createdAt = Date()
    var read = false
}

enum AppearanceMode: String, Codable, CaseIterable { case system = "System", light = "Light", dark = "Dark" }

struct Preferences: Codable {
    var appearance: AppearanceMode = .system
    var accent: KindredPalette = .rose
    var defaultAudience: PostAudience = .everyone
    var disabledNotifications: Set<NotificationCategory> = []
    var chatTint = true
    var chronological = true
    var hiddenSuggestions: Set<Target> = []
    var showRelationships: Bool?
}

struct OnboardingDraft: Codable, Equatable {
    var person: Person
    var interests: String
    var website: String
    var avatar: [BlockMedia]
    var banner: [BlockMedia]
}

struct Workspace: Codable {
    var formatVersion = 1
    let account: UUID
    var onboardingComplete = false
    var onboardingDraft: OnboardingDraft?
    var people: [Person]
    var edges: [SocialEdge] = []
    var blocks: Set<UUID> = []
    var mutes: Set<UUID> = []
    var posts: [Post] = []
    var comments: [Comment] = []
    var reactions: [Reaction] = []
    var ballots: [Ballot] = []
    var saved: Set<UUID> = []
    var collections: [BookmarkCollection] = []
    var drafts: [String: PostDraft] = [:]
    var chatDrafts: [String: ChatDraft]?
    var activities: [ActivityItem] = []
    var communities: [Community] = []
    var messages: [ChatMessage] = []
    var conversations: [Conversation] = []
    var reports: [SafetyReport] = []
    var eventResponses: [EventResponse] = []
    var preferences = Preferences()
    var pollTallies: [PollTally]?
    var groupInvitations: [GroupInvitation]?
    var topics: [String]?

    func person(_ id: UUID) -> Person? { people.first { $0.id == id } }
    func post(_ id: UUID) -> Post? { posts.first { $0.id == id } }
    func community(_ id: UUID) -> Community? { communities.first { $0.id == id } }
    func conversation(_ id: UUID) -> Conversation? { conversations.first { $0.id == id } }
}
