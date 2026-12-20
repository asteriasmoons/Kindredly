import Foundation
import ImageIO
import UniformTypeIdentifiers

struct WorkspaceEnvelope: Codable {
    var workspace: Workspace
    var revision = UUID()
}

struct WorkspaceFiles {
    let directory: URL

    var snapshot: URL { directory.appendingPathComponent("workspace-v1.json") }
    var media: URL { directory.appendingPathComponent("Media", isDirectory: true) }

    init(key: String) {
        let root = URL.applicationSupportDirectory.appendingPathComponent("Kindredly", isDirectory: true)
        directory = root.appendingPathComponent(key, isDirectory: true)
    }

    func load() throws -> WorkspaceEnvelope? {
        guard FileManager.default.fileExists(atPath: snapshot.path) else { return nil }
        let value = try JSONDecoder().decode(WorkspaceEnvelope.self, from: Data(contentsOf: snapshot))
        guard value.workspace.formatVersion == 1 else { throw KindredError("This workspace requires a newer version of Kindredly.") }
        return value
    }

    func save(_ value: WorkspaceEnvelope) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: snapshot, options: [.atomic, .completeFileProtection])
    }

    private var outbox: URL { directory.appendingPathComponent("outbox-v1.json") }

    func loadOutbox() throws -> Outbox {
        guard FileManager.default.fileExists(atPath: outbox.path) else { return Outbox() }
        return try Wire.decoder.decode(Outbox.self, from: Data(contentsOf: outbox))
    }

    func saveOutbox(_ value: Outbox) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Wire.encoder.encode(value).write(to: outbox, options: [.atomic, .completeFileProtection])
    }

    func url(for attachment: BlockMedia) -> URL {
        media.appendingPathComponent(attachment.id.uuidString)
            .appendingPathExtension(UTType(attachment.contentType)?.preferredFilenameExtension ?? "bin")
    }

    func importMedia(_ source: URL, allowed: [UTType]) throws -> BlockMedia {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let info = try source.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 50_000_000,
              let type = info.contentType, allowed.contains(where: { type.conforms(to: $0) })
        else { throw KindredError("Choose a supported image, video, PDF, or text file up to 50 MB.") }
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard data.count == size else { throw KindredError("The file changed while it was being imported.") }
        if type.conforms(to: .image) {
            guard let image = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 16_000, height <= 16_000,
                  width * height <= 100_000_000 else {
                throw KindredError("This image is unreadable or exceeds 100 megapixels.")
            }
        }
        if type.conforms(to: .pdf), !data.starts(with: Data("%PDF-".utf8)) {
            throw KindredError("This file is not a valid PDF.")
        }
        let attachment = BlockMedia(filename: source.lastPathComponent, contentType: type.identifier)
        try cache(data, for: attachment)
        return attachment
    }

    func cache(_ data: Data, for mediaItem: BlockMedia) throws {
        guard (1...50_000_000).contains(data.count) else { throw KindredError("This file exceeds the media limit.") }
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try data.write(to: url(for: mediaItem), options: [.atomic, .completeFileProtection])
    }

    func pruneLocalMedia(keeping attachments: [BlockMedia], now: Date = Date()) {
        let known = Set(attachments.map { url(for: $0).lastPathComponent })
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: media, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }
        for entry in contents where !known.contains(entry.lastPathComponent) {
            guard UUID(uuidString: entry.deletingPathExtension().lastPathComponent) != nil,
                  let metadata = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  metadata.isRegularFile == true, let modified = metadata.contentModificationDate,
                  now.timeIntervalSince(modified) > 604_800 else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    func erase() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}

extension Workspace {
    var referencedMedia: [BlockMedia] {
        var media = people.flatMap { [$0.avatarMedia, $0.bannerMedia].compactMap { $0 } }
        media += communities.flatMap { [$0.image, $0.banner].compactMap { $0 } + $0.expressions.map(\.media) }
        media += posts.flatMap { $0.document.attachments + $0.revisions.flatMap { $0.document.attachments } }
        media += messages.flatMap { $0.document.attachments }
        media += drafts.values.flatMap { $0.document.attachments }
        if let onboardingDraft { media += onboardingDraft.avatar + onboardingDraft.banner }
        if let chatDrafts { media += chatDrafts.values.flatMap(\.attachments) }
        var visited = Set<UUID>()
        return media.filter { visited.insert($0.id).inserted }
    }
}
