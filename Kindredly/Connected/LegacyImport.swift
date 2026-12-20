import Foundation

/// What an earlier private workspace contains. Nothing is uploaded until the person chooses to import it.
struct LegacyWorkspace: Identifiable {
    enum Source { case device(URL), iCloud }
    let id: String
    let workspace: Workspace
    let source: Source

    /// Personal posts this person wrote. Community, message, and relationship records described preview-only accounts.
    var posts: [Post] {
        workspace.posts.filter { $0.author == workspace.account && $0.scope == nil && !$0.deleted && $0.original == nil && $0.document.hasContent }
            .sorted { $0.createdAt < $1.createdAt }
    }
}

extension KindredStore {
    /// The largest group of posts sent at once, below the server's hourly publishing limit.
    static let importLimit = 40

    func remainingLegacyPosts(_ legacy: LegacyWorkspace) -> [Post] {
        let imported = Set(workspace.posts.map(\.id))
        return legacy.posts.filter { !imported.contains($0.id) }
    }

    /// Copies private posts into this account with the Only me audience. The original workspace is left unchanged.
    func importLegacy(_ legacy: LegacyWorkspace, media load: (BlockMedia) async throws -> URL) async throws -> Int {
        guard mode == .connected, let connected, let files else { throw KindredError("Sign in to your Kindredly account first.") }
        let posts = Array(remainingLegacyPosts(legacy).prefix(Self.importLimit))
        for item in posts.flatMap(\.document.attachments) where !FileManager.default.fileExists(atPath: files.url(for: item).path) {
            let source = try await load(item)
            try files.cache(try Data(contentsOf: source, options: .mappedIfSafe), for: item)
            try connected.registerImport(item)
        }
        try change { data in
            for post in posts where !data.posts.contains(where: { $0.id == post.id }) {
                data.posts.append(Post(id: post.id, author: data.account, scope: nil, title: post.title, document: post.document,
                                       audience: .onlyMe, tags: post.tags))
            }
        }
        return posts.count
    }
}

enum LegacyWorkspaceFiles {
    /// Finds workspaces that earlier versions saved on this device. Preview and account folders are skipped.
    static func find() -> [LegacyWorkspace] {
        let root = WorkspaceFiles(key: "preview").directory.deletingLastPathComponent()
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder in
            let key = folder.lastPathComponent
            guard key != "preview", !key.hasPrefix("account-"), let envelope = try? WorkspaceFiles(key: key).load() else { return nil }
            return LegacyWorkspace(id: key, workspace: envelope.workspace, source: .device(folder))
        }
    }
}
