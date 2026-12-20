import SwiftUI
import UserNotifications

struct PostCard: View {
    @Environment(KindredStore.self) private var store
    let post: Post
    var detailed = false
    @State private var composer: ComposerRequest?
    @State private var report = false
    @State private var delete = false
    @State private var reactList = false
    @State private var history = false

    private var author: Person? { store.workspace.person(post.author) }
    private var mayModerate: Bool {
        guard let scope = post.scope, let (community, channel) = store.channel(scope) else { return false }
        return community.allows(.moderate, user: store.me, channel: channel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if !post.title.isEmpty {
                if detailed { Text(post.title).font(.system(.title2, design: .serif, weight: .semibold)) }
                else {
                    NavigationLink(value: KindredRoute.post(post.id)) {
                        Text(post.title).font(.system(.title2, design: .serif, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
            }
            if let date = post.eventStart { event(date) }
            if post.document.hasContent {
                BlockRenderer(document: detailed ? post.document : BlockDocument(blocks: Array(post.document.blocks.prefix(4))), post: post)
            }
            if !detailed && post.document.blocks.count > 4 {
                NavigationLink("Read full post", value: KindredRoute.post(post.id)).font(.subheadline.weight(.semibold))
            }
            if let id = post.original { original(id) }
            let tags = Array(Set(post.tags + post.document.plainText.kindredTags)).sorted()
            if !tags.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(tags, id: \.self) { tag in
                            NavigationLink(value: KindredRoute.topic(tag)) {
                                Text("#\(tag)").font(.caption.weight(.medium))
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(.tint.opacity(0.09), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            Divider()
            footer
        }
        .kindredCard()
        .sheet(item: $composer) { Composer(request: $0) }
        .sheet(isPresented: $report) { ReportSheet(target: Target(.post, post.id)) }
        .sheet(isPresented: $reactList) { ReactorSheet(target: Target(.post, post.id)) }
        .sheet(isPresented: $history) { RevisionHistory(postID: post.id) }
        .confirmationDialog("Delete this post?", isPresented: $delete, titleVisibility: .visible) {
            Button("Delete post", role: .destructive) { store.perform { try store.removePost(post) } }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            if let author {
                NavigationLink(value: KindredRoute.person(author.id)) {
                    HStack(alignment: .center, spacing: 9) {
                        KindredAvatar(author)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(author.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text(post.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.buttonStyle(.plain)
            }
            Spacer()
            if post.pinned { AssetIcon("pin", size: 16).accessibilityHidden(false).accessibilityLabel("Pinned") }
            if post.pendingApproval { Text("Awaiting approval").font(.caption).foregroundStyle(.secondary) }
            if post.scope == nil && post.author == store.me {
                Text(post.audience.rawValue).font(.caption).foregroundStyle(.secondary)
            }
            Menu {
                Button {
                    store.perform { try store.bookmark(post.id) }
                } label: { AssetLabel(store.workspace.saved.contains(post.id) ? "Remove bookmark" : "Bookmark", "bookmark") }
                if !store.workspace.collections.isEmpty {
                    Menu("Collections") {
                        ForEach(store.workspace.collections) { collection in
                            Button(collection.posts.contains(post.id) ? "Remove from \(collection.name)" : collection.name) {
                                store.perform { try store.bookmark(post.id, collection: collection.id) }
                            }
                        }
                    }
                }
                if post.author == store.me {
                    Button { composer = ComposerRequest(scope: post.scope, editing: post.id, original: post.original) } label: { AssetLabel("Edit post", "editpencil") }
                } else {
                    Button { report = true } label: { AssetLabel("Report post", "loveflag") }
                }
                if (post.author == store.me || mayModerate), !post.revisions.isEmpty {
                    Button("Revision history") { history = true }
                }
                if post.scope == nil {
                    Button("Hide from Explore") {
                        store.perform { try store.change { $0.preferences.hiddenSuggestions.insert(Target(.post, post.id)) } }
                    }
                }
                if mayModerate {
                    Button(post.pinned ? "Unpin" : "Pin") { store.perform { try store.setPostState(post, pin: true) } }
                    Button(post.locked ? "Unlock discussion" : "Lock discussion") { store.perform { try store.setPostState(post, lock: true) } }
                    if post.pendingApproval {
                        Button("Approve post") { store.perform { try store.setPostState(post, approve: true) } }
                    }
                }
                if (mayModerate || post.author == store.me), post.eventStart != nil, !post.eventCancelled {
                    Button("Cancel event", role: .destructive) { store.perform { try store.setPostState(post, cancelEvent: true) } }
                }
                if post.author == store.me || mayModerate {
                    Button("Delete post", role: .destructive) { delete = true }
                }
            } label: { AssetIcon("menumore").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Post actions")
        }
    }

    private var footer: some View {
        let reactions = store.reactions(Target(.post, post.id))
        let reactionCount = store.reactionCount(post)
        let replyCount = store.replyCount(post)
        return HStack(spacing: 4) {
            Menu {
                ForEach(KindredDesign.emoji, id: \.self) { emoji in
                    Button(emoji) { store.perform { try store.react(Target(.post, post.id), emoji: emoji) } }
                }
                if let scope = post.scope, let (community, _) = store.channel(scope) {
                    ForEach(community.expressions.filter { $0.kind == .emoji }) { emoji in
                        Button(emoji.name) { store.perform { try store.react(Target(.post, post.id), emoji: "custom:\(emoji.id)") } }
                    }
                }
                if !reactions.isEmpty { Button("View reactions") { reactList = true } }
            } label: {
                AssetLabel("\(reactionCount)", reactions.contains { $0.user == store.me } ? "heartfill" : "heartoutline", size: 17)
                    .frame(minWidth: 50, minHeight: 40)
            }.accessibilityLabel("Reactions, \(reactionCount)")
            if detailed {
                AssetLabel("\(replyCount)", "commentdotsoutline", size: 17)
                    .frame(minWidth: 50, minHeight: 40)
                    .accessibilityLabel("\(replyCount) replies")
            } else {
                NavigationLink(value: KindredRoute.post(post.id)) {
                    AssetLabel("\(replyCount)", "commentdotsoutline", size: 17)
                        .frame(minWidth: 50, minHeight: 40)
                }.accessibilityLabel("\(replyCount) replies")
            }
            if !post.pendingApproval && (post.audience == .everyone || post.author == store.me || post.scope != nil) {
                Menu {
                    Button("Repost") {
                        var draft = PostDraft()
                        draft.audience = post.author == store.me ? post.audience : store.workspace.preferences.defaultAudience
                        store.perform { _ = try store.publish(draft, key: "repost-\(post.id)", scope: post.scope, original: post.id) }
                    }
                    Button("Quote post") { composer = ComposerRequest(scope: post.scope, original: post.id) }
                } label: { AssetIcon("repeatarrows", size: 19).frame(minWidth: 44, minHeight: 40) }
                    .accessibilityLabel("Repost or quote")
            }
            Spacer()
            IconButton(title: store.workspace.saved.contains(post.id) ? "Remove bookmark" : "Bookmark", icon: "bookmark") {
                store.perform { try store.bookmark(post.id) }
            }.foregroundStyle(store.workspace.saved.contains(post.id) ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func original(_ id: UUID) -> some View {
        if let original = store.workspace.post(id), store.canRead(original) {
            NavigationLink(value: KindredRoute.post(id)) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.workspace.person(original.author)?.name ?? "Post").font(.caption.weight(.semibold))
                    Text(original.title.isEmpty ? original.document.plainText : original.title).font(.subheadline).lineLimit(3)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).background(KindredDesign.canvas, in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain)
        } else {
            Text("Original post unavailable").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func event(_ date: Date) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            let zone = TimeZone(identifier: post.eventZone ?? "") ?? .current
            AssetLabel(post.eventCancelled ? "Event cancelled" : date.formatted(.dateTime.weekday().month().day().hour().minute()), "lovecalendar")
                .font(.subheadline.weight(.semibold))
            if zone.identifier != TimeZone.current.identifier {
                Text("Scheduled in \(zone.identifier.replacingOccurrences(of: "_", with: " "))").font(.caption).foregroundStyle(.secondary)
            }
            if !post.eventCancelled && date > Date() {
                let status = store.workspace.eventResponses.first { $0.post == post.id && $0.user == store.me }?.status
                HStack {
                    Menu(status?.rawValue ?? "RSVP") {
                        ForEach(RSVPStatus.allCases, id: \.self) { response in
                            Button(response.rawValue) { store.perform { try store.respond(to: post, status: response) } }
                        }
                    }.buttonStyle(.bordered)
                    Button("Remind me") {
                        store.remindOnServer(post)
                        Task {
                            do {
                                let center = UNUserNotificationCenter.current()
                                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                                    throw KindredError("Enable notification access in Settings to schedule a reminder.")
                                }
                                let content = UNMutableNotificationContent()
                                content.title = "Kindredly event reminder"
                                content.body = "An event you saved is starting soon."
                                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow - 900), repeats: false)
                                try await center.add(UNNotificationRequest(identifier: post.id.uuidString, content: content, trigger: trigger))
                            } catch { store.present(error) }
                        }
                    }.buttonStyle(.bordered)
                }
            }
        }.padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(KindredDesign.canvas, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct PostDetail: View {
    @Environment(KindredStore.self) private var store
    let postID: UUID
    @State private var text = ""
    @State private var parent: Comment?
    @State private var editing: Comment?
    @State private var reported: Comment?
    @State private var deleting: Comment?
    @State private var newest = false
    @FocusState private var focused: Bool

    var body: some View {
        PageContent {
            SectionStatus(section: .post(postID))
            if let post = store.workspace.post(postID), store.canRead(post) {
                PostCard(post: post, detailed: true)
                HStack {
                    SectionHeading("Discussion")
                    Spacer()
                    Menu(newest ? "Newest first" : "Oldest first") {
                        Button("Oldest first") { newest = false }
                        Button("Newest first") { newest = true }
                    }
                }
                if post.locked { Text("This discussion is locked.").font(.subheadline).foregroundStyle(.secondary) }
                let rows = commentRows
                if rows.isEmpty { Text("No replies yet.").font(.subheadline).foregroundStyle(.secondary) }
                ForEach(rows) { row in commentView(row.comment, depth: row.depth, locked: post.locked) }
                LoadMore(section: .post(postID), title: "Show earlier replies")
            } else if !store.awaiting(.post(postID)) {
                KindredEmpty(title: "Post unavailable", detail: "The post may have been removed or its audience changed.", icon: "docshide")
            }
        }
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
        .connected(to: .post(postID))
        .refreshable { await store.refresh(.post(postID)) }
        .safeAreaInset(edge: .bottom) {
            if let post = store.workspace.post(postID), store.canRead(post), !post.locked && !post.pendingApproval {
                replyBar(post)
            }
        }
        .sheet(item: $reported) { ReportSheet(target: Target(.comment, $0.id)) }
        .confirmationDialog("Delete reply?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete reply", role: .destructive) {
                if let deleting { store.perform { try store.removeComment(deleting) } }
                deleting = nil
            }
        }
    }

    private struct Row: Identifiable {
        var id: UUID { comment.id }
        let comment: Comment
        let depth: Int
    }

    private var commentRows: [Row] {
        let comments = store.workspace.comments.filter { $0.post == postID && !store.workspace.blocks.contains($0.author) }
            .sorted { newest ? $0.createdAt > $1.createdAt : $0.createdAt < $1.createdAt }
        let available = Set(comments.map(\.id))
        var grouped = Dictionary(grouping: comments) { item -> UUID? in
            if let parent = item.parent, available.contains(parent) { return parent }
            return nil
        }
        var rows: [Row] = []
        func append(_ items: [Comment], depth: Int) {
            for item in items {
                rows.append(Row(comment: item, depth: min(depth, 3)))
                if let children = grouped.removeValue(forKey: item.id) { append(children, depth: depth + 1) }
            }
        }
        append(grouped.removeValue(forKey: nil) ?? [], depth: 0)
        return rows
    }

    private func commentView(_ comment: Comment, depth: Int, locked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if comment.deleted {
                Text("Reply removed").italic().foregroundStyle(.secondary)
            } else {
                HStack {
                    NavigationLink(value: KindredRoute.person(comment.author)) {
                        Text(store.workspace.person(comment.author)?.name ?? "Member").font(.subheadline.weight(.semibold))
                    }.buttonStyle(.plain)
                    Spacer()
                    Text(comment.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                    Menu {
                        if comment.author == store.me {
                            Button("Edit") { editing = comment; parent = nil; text = comment.text; focused = true }.disabled(locked)
                            Button("Delete", role: .destructive) { deleting = comment }
                        } else { Button("Report") { reported = comment } }
                    } label: { AssetIcon("menumore", size: 17).frame(minWidth: 44, minHeight: 30) }
                        .accessibilityLabel("Reply actions")
                }
                TaggedText(value: comment.text).textSelection(.enabled)
                HStack(spacing: 18) {
                    if !locked {
                        Button("Reply") { parent = comment; editing = nil; text = ""; focused = true }
                    }
                    let target = Target(.comment, comment.id)
                    Button {
                        store.perform { try store.react(target, emoji: "💛") }
                    } label: { AssetLabel("\(store.reactions(target).count)", "heartoutline", size: 15) }
                        .accessibilityLabel("React to reply")
                }.font(.caption.weight(.semibold))
            }
        }
        .kindredCard(padding: 12)
        .padding(.leading, CGFloat(depth * 16))
    }

    private func replyBar(_ post: Post) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let parent {
                HStack {
                    Text("Replying to \(store.workspace.person(parent.author)?.name ?? "a reply")").font(.caption)
                    Spacer()
                    Button("Cancel") { self.parent = nil }.font(.caption)
                }
            }
            if editing != nil {
                HStack {
                    Text("Editing reply").font(.caption)
                    Spacer()
                    Button("Cancel") { editing = nil; text = "" }.font(.caption)
                }
            }
            HStack {
                TextField("Write a reply", text: $text, axis: .vertical).lineLimit(1...5)
                    .focused($focused)
                IconButton(title: editing == nil ? "Send reply" : "Save reply", icon: "sendbutton") {
                    if store.perform({ try store.saveComment(post: post, text: text, parent: parent?.id, editing: editing?.id) }) {
                        text = ""; parent = nil; editing = nil
                    }
                }.disabled(text.cleaned.isEmpty)
            }
        }.padding(.horizontal, 17).padding(.vertical, 5).background(.bar)
    }
}

struct ReportSheet: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let target: Target
    @State private var reason: ReportReason = .spam
    @State private var notes = ""
    @State private var submitted = false

    var body: some View {
        NavigationStack {
            Form {
                if submitted {
                    Text(store.mode == .preview ? "Report saved in the local preview." : "Thank you. Your report was sent privately for review.")
                } else {
                    Picker("Reason", selection: $reason) {
                        ForEach(ReportReason.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    TextField("Additional context", text: $notes, axis: .vertical).lineLimit(3...7)
                    Button("Submit report", role: .destructive) {
                        if store.perform({ try store.report(target, reason: reason, notes: notes) }) { submitted = true }
                    }
                }
            }
            .navigationTitle("Report")
            .toolbar { kindredClose { dismiss() } }
        }
    }
}

private struct ReactorSheet: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let target: Target

    var body: some View {
        NavigationStack {
            List(store.reactions(target)) { reaction in
                if let person = store.workspace.person(reaction.user), store.profileVisible(person.id) {
                    HStack {
                        KindredAvatar(person)
                        Text(person.name)
                        Spacer()
                        if reaction.emoji.hasPrefix("custom:") {
                            let expressions = store.workspace.post(target.id)?.scope.flatMap { store.channel($0)?.0.expressions } ?? []
                            if let expression = expressions.first(where: { "custom:\($0.id)" == reaction.emoji }) {
                                KindredImage(item: expression.media).frame(width: 28, height: 28).accessibilityLabel(expression.name)
                            } else { Text("Emoji unavailable").font(.caption) }
                        } else { Text(reaction.emoji) }
                    }
                }
            }
            .navigationTitle("Reactions")
            .toolbar { kindredClose { dismiss() } }
        }
    }
}


private struct RevisionHistory: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let postID: UUID

    var body: some View {
        NavigationStack {
            PageContent {
                if let post = store.workspace.post(postID), store.canRead(post),
                   post.author == store.me || post.scope.flatMap({ store.channel($0) }).map({
                       $0.0.allows(.moderate, user: store.me, channel: $0.1)
                   }) == true {
                    ForEach(post.revisions.reversed()) { revision in
                        DisclosureGroup("Revision \(revision.id) · \(revision.date.formatted(date: .abbreviated, time: .shortened))") {
                            VStack(alignment: .leading, spacing: 12) {
                                if !revision.title.isEmpty { Text(revision.title).font(.headline) }
                                BlockRenderer(document: revision.document)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
                        }.kindredCard()
                    }
                } else {
                    KindredEmpty(title: "History unavailable", detail: "You don’t have access to past revisions.", icon: "docshistory")
                }
            }
            .navigationTitle("Revision history")
            .toolbar { kindredClose { dismiss() } }
        }
    }
}
