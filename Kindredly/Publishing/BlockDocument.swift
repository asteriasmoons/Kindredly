import Foundation

enum BlockKind: String, CaseIterable, Codable, Identifiable {
    case paragraph, heading, bullets, numbered, checklist, divider, code
    case quote, callout, toggle, icon, emoji, image, gallery, video, link, file, poll

    var id: Self { self }
    var title: String {
        switch self {
        case .bullets: "Bulleted list"
        case .numbered: "Numbered list"
        case .code: "Code block"
        case .icon: "Inline icon"
        case .link: "Link preview"
        default: rawValue.capitalized
        }
    }
}

struct ListLine: Identifiable, Codable, Equatable {
    var id = UUID()
    var text = ""
    var depth = 0
    var checked = false
}

struct BlockMedia: Identifiable, Codable, Equatable {
    var id = UUID()
    let filename: String
    let contentType: String
    var caption = ""
    var altText = ""
}

struct PollOption: Identifiable, Codable, Equatable {
    var id = UUID()
    var text = ""
}

struct PollDefinition: Codable, Equatable {
    enum Results: String, CaseIterable, Codable {
        case always = "Always", afterVoting = "After voting", afterClosing = "After closing"
    }
    var question = ""
    var options = [PollOption(), PollOption()]
    var multipleChoice = false
    var closesAt: Date?
    var results: Results = .afterVoting
}

enum BlockPayload: Codable, Equatable {
    case text(String)
    case heading(String, level: Int)
    case list([ListLine])
    case divider
    case code(String, language: String)
    case callout(String, icon: String)
    case toggle(String, children: [ContentBlock])
    case token(String)
    case media([BlockMedia])
    case link(URL?, label: String)
    case poll(PollDefinition)
}

struct ContentBlock: Identifiable, Codable, Equatable {
    var id = UUID()
    let kind: BlockKind
    var payload: BlockPayload

    init(_ kind: BlockKind) {
        self.kind = kind
        switch kind {
        case .heading: payload = .heading("", level: 1)
        case .bullets, .numbered, .checklist: payload = .list([ListLine()])
        case .divider: payload = .divider
        case .code: payload = .code("", language: "")
        case .callout: payload = .callout("", icon: "sparkle")
        case .toggle: payload = .toggle("", children: [ContentBlock(.paragraph)])
        case .icon: payload = .token("heartfill")
        case .emoji: payload = .token("💛")
        case .image, .gallery, .video, .file: payload = .media([])
        case .link: payload = .link(nil, label: "")
        case .poll: payload = .poll(PollDefinition())
        default: payload = .text("")
        }
    }

    func copied() -> Self {
        var copy = self
        copy.id = UUID()
        switch payload {
        case let .toggle(title, children):
            copy.payload = .toggle(title, children: children.map { $0.copied() })
        default: break
        }
        return copy
    }

    var plainText: String {
        switch payload {
        case let .text(value), let .token(value): value
        case let .heading(value, _), let .code(value, _), let .callout(value, _): value
        case let .toggle(title, children): ([title] + children.map(\.plainText)).joined(separator: " ")
        case let .list(rows): rows.map(\.text).joined(separator: " ")
        case let .media(items): items.map { "\($0.caption) \($0.altText)" }.joined(separator: " ")
        case let .link(url, label): label + (url?.absoluteString ?? "")
        case let .poll(poll): poll.question + " " + poll.options.map(\.text).joined(separator: " ")
        case .divider: ""
        }
    }

    var hasContent: Bool {
        switch payload {
        case let .media(items): !items.isEmpty
        case .divider: false
        default: !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var attachments: [BlockMedia] {
        switch payload {
        case let .media(items): items
        case let .toggle(_, children): children.flatMap(\.attachments)
        default: []
        }
    }

    var flattened: [Self] {
        if case let .toggle(_, children) = payload { return [self] + children.flatMap(\.flattened) }
        return [self]
    }

    func validate() throws {
        switch payload {
        case let .poll(poll):
            let options = poll.options.map { $0.text.cleaned.lowercased() }
            guard !poll.question.cleaned.isEmpty, (2...10).contains(options.count),
                  options.allSatisfy({ !$0.isEmpty }), Set(options).count == options.count
            else { throw KindredError("A poll needs a question and two to ten distinct choices.") }
        case let .link(url, _):
            guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil else {
                throw KindredError("Enter a complete, valid web address.")
            }
        default: break
        }
    }
}

struct BlockDocument: Codable, Equatable {
    static let currentVersion = 1
    var schemaVersion = BlockDocument.currentVersion
    var blocks: [ContentBlock]

    init(blocks: [ContentBlock] = [ContentBlock(.paragraph)]) {
        self.blocks = blocks
    }

    init(text: String) {
        var paragraph = ContentBlock(.paragraph)
        paragraph.payload = .text(text)
        blocks = [paragraph]
    }

    var plainText: String { blocks.map(\.plainText).joined(separator: "\n") }
    var hasContent: Bool { blocks.contains(where: \.hasContent) }
    var attachments: [BlockMedia] { blocks.flatMap(\.attachments) }
    var polls: [ContentBlock] { blocks.flatMap(\.flattened).filter { $0.kind == .poll } }

    func validate() throws {
        let all = blocks.flatMap(\.flattened)
        guard schemaVersion == Self.currentVersion, all.count <= 150,
              Set(all.map(\.id)).count == all.count, plainText.utf8.count <= 160_000 else {
            throw KindredError("This document exceeds the supported size or format.")
        }
        guard hasContent else { throw KindredError("Add some content first.") }
        for block in all { try block.validate() }
    }
}

struct PostDraft: Codable, Equatable {
    var id = UUID()
    var baseRevision: Int?
    var title = ""
    var tags = ""
    var document = BlockDocument()
    var audience: PostAudience = .everyone
    var eventStart = Date().addingTimeInterval(3600)
    var timeZone = TimeZone.current.identifier
    var updatedAt = Date()
}

extension StringProtocol {
    var cleaned: String { String(self).trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension String {
    var searchKey: String { folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }

    var kindredTags: [String] {
        matches(of: /#[\p{L}\p{N}_]+/).map { String($0.output.dropFirst()).lowercased() }
    }

    var kindredMentions: [String] {
        matches(of: /@[a-zA-Z0-9_]+/).map { String($0.output.dropFirst()).lowercased() }
    }
}
