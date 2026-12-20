import Foundation

struct Conversation: Identifiable, Codable {
    var id = UUID()
    var owner: UUID
    var participants: Set<UUID>
    var title = ""
    var icon = "heartlovechat"
    var isGroup: Bool
    var requestedBy: UUID?
    var archivedBy: Set<UUID> = []
    var mutedBy: Set<UUID> = []
    var readAt: [UUID: Date] = [:]
    var createdAt = Date()
    var unreadCount: Int?
}

struct GroupInvitation: Identifiable, Codable {
    let id: UUID
    var title: String
    var icon: String
    var inviter: UUID
    var expiresAt: Date
}

enum ChatSpace: Hashable, Codable {
    case direct(UUID)
    case channel(PostScope)
}

struct ChatMessage: Identifiable, Codable {
    var id = UUID()
    let space: ChatSpace
    let author: UUID
    var document: BlockDocument
    var reply: UUID?
    var createdAt = Date()
    var editedAt: Date?
    var deleted = false
    var pinned = false
    var pendingApproval = false
}


struct ChatDraft: Codable, Equatable {
    let id: UUID
    var text: String
    var attachments: [BlockMedia]
    var reply: UUID?
}

extension ChatSpace {
    var draftKey: String {
        switch self {
        case let .direct(id): return "direct-\(id)"
        case let .channel(scope): return "chat-\(scope.channel)"
        }
    }
}
