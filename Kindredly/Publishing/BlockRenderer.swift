import AVKit
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct KindredImage: View {
    @Environment(KindredStore.self) private var store
    let item: BlockMedia
    var compact = false
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: compact ? .fill : .fit)
                        .accessibilityLabel(item.altText.isEmpty ? item.filename : item.altText)
                } else if failed {
                    Color.secondary.opacity(0.12)
                        .overlay { AssetIcon("docsimage", size: 28) }
                        .accessibilityLabel("Image unavailable")
                } else {
                    Color.secondary.opacity(0.08).overlay { ProgressView() }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .task(id: item.id) {
            image = nil
            failed = false
            do {
                let url = try await store.mediaURL(item)
                try Task.checkCancellation()
                let maximum = compact ? 920 : 2200
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                       kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: maximum
                   ] as CFDictionary) {
                    image = UIImage(cgImage: pixels)
                }
                failed = image == nil
            } catch is CancellationError { }
            catch { failed = true }
        }
    }
}

struct AttachmentView: View {
    @Environment(KindredStore.self) private var store
    let item: BlockMedia
    @State private var fullSize = false
    @State private var file: URL?
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let type = UTType(item.contentType)
            if type?.conforms(to: .image) == true {
                Button { fullSize = true } label: {
                    KindredImage(item: item, compact: true)
                        .frame(height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.altText.isEmpty ? "View \(item.filename)" : "View \(item.altText)")
                .fullScreenCover(isPresented: $fullSize) {
                    VStack {
                        HStack {
                            Spacer()
                            IconButton(title: "Close image", icon: "closearrow") { fullSize = false }
                        }
                        KindredImage(item: item)
                        if !item.caption.isEmpty { Text(item.caption).padding() }
                    }
                    .padding()
                    .background(KindredDesign.canvas)
                }
            } else if failed {
                Text("Attachment unavailable").foregroundStyle(.secondary)
            } else if let player {
                VideoPlayer(player: player)
                    .frame(minHeight: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .onDisappear { player.pause() }
            } else if let file {
                ShareLink(item: file, preview: SharePreview(item.filename)) {
                    AssetLabel(item.filename, "docsattachment")
                }
            } else {
                ProgressView("Loading attachment…")
            }
            if let progress = store.connected?.uploads[item.id] {
                ProgressView("Uploading…", value: progress).font(.caption)
            }
            if !item.caption.isEmpty {
                Text(item.caption).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: item.id) {
            let type = UTType(item.contentType)
            guard type?.conforms(to: .image) != true else { return }
            file = nil
            player = nil
            failed = false
            do {
                let url = try await store.mediaURL(item)
                try Task.checkCancellation()
                if type?.conforms(to: .movie) == true { player = AVPlayer(url: url) }
                else { file = url }
            } catch is CancellationError { }
            catch { failed = true }
        }
    }
}

struct BlockRenderer: View {
    let document: BlockDocument
    var post: Post?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(document.blocks) { block in
                RenderedBlock(block: block, post: post)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RenderedBlock: View {
    let block: ContentBlock
    let post: Post?

    var body: some View {
        switch block.payload {
        case let .text(value):
            if block.kind == .quote {
                HStack(alignment: .top, spacing: 10) {
                    AssetIcon("quote", size: 17).foregroundStyle(.tint)
                    TaggedText(value: value).font(.body.italic())
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
            } else {
                TaggedText(value: value)
            }
        case let .heading(value, level):
            TaggedText(value: value).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case let .list(items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(items) { item in
                    let index = items.firstIndex(where: { $0.id == item.id }) ?? 0
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(block.kind == .numbered ? "\(index + 1)." :
                                block.kind == .checklist ? (item.checked ? "☑" : "☐") : "•")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(block.kind == .checklist ? (item.checked ? "Checked" : "Unchecked") : "")
                        TaggedText(value: item.text)
                    }
                    .padding(.leading, CGFloat(min(4, max(0, item.depth))) * 13)
                }
            }
        case .divider:
            Divider()
        case let .code(value, language):
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    if !language.isEmpty { Text(language).font(.caption.weight(.semibold)) }
                    Spacer()
                    Button("Copy") { UIPasteboard.general.string = value }.font(.caption)
                }
                ScrollView(.horizontal) {
                    Text(value).font(.system(.footnote, design: .monospaced)).fixedSize()
                }
            }
            .padding(12)
            .background(KindredDesign.canvas, in: RoundedRectangle(cornerRadius: 11))
        case let .callout(value, icon):
            HStack(alignment: .top, spacing: 10) {
                AssetIcon(icon, size: 18).foregroundStyle(.tint)
                TaggedText(value: value)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 11))
        case let .toggle(title, children):
            DisclosureGroup(title.isEmpty ? "More" : title) {
                BlockRenderer(document: BlockDocument(blocks: children), post: post)
                    .padding(.top, 9)
            }
        case let .token(value):
            if block.kind == .icon {
                AssetIcon(value, size: 26).foregroundStyle(.tint).accessibilityHidden(false).accessibilityLabel(value)
            } else { Text(value).font(.title3) }
        case let .media(items):
            if block.kind == .gallery {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 182), spacing: 10)], spacing: 10) {
                    ForEach(items) { AttachmentView(item: $0) }
                }
            } else { ForEach(items) { AttachmentView(item: $0) } }
        case let .link(url, label):
            if let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host {
                Link(destination: url) {
                    HStack(spacing: 12) {
                        AssetIcon("linkcircle")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(label.isEmpty ? host : label).font(.subheadline.weight(.semibold))
                            Text(host).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        AssetIcon("rightarrow", size: 15)
                    }
                    .padding(12)
                    .background(KindredDesign.canvas, in: RoundedRectangle(cornerRadius: 11))
                }
            }
        case let .poll(poll):
            PollCard(post: post, block: block.id, poll: poll)
        }
    }
}

struct TaggedText: View {
    @Environment(KindredStore.self) private var store
    let value: String

    @Environment(\.openURL) private var openURL

    var body: some View {
        Text(content)
            .environment(\.openURL, OpenURLAction { url in
                let web = ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil && url.user == nil && url.password == nil
                let local = url.scheme == "kindredly" && ["topic", "person"].contains(url.host ?? "")
                guard web || local else { return .discarded }
                openURL(url)
                return .handled
            })
    }

    private var content: AttributedString {
        var result = (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(value)
        let visible = String(result.characters)
        for hit in visible.matches(of: /(@[a-zA-Z0-9_]+|#[\p{L}\p{N}_]+)/) {
            let token = String(hit.output.0)
            let name = String(token.dropFirst()).lowercased()
            let url: URL?
            if token.hasPrefix("@"), let person = store.workspace.people.first(where: { $0.handle == name && store.profileVisible($0.id) }) {
                url = URL(string: "kindredly://person/\(person.id.uuidString)")
            } else if token.hasPrefix("#") {
                var target = URLComponents()
                target.scheme = "kindredly"
                target.host = "topic"
                target.path = "/\(name)"
                url = target.url
            } else {
                url = nil
            }
            if let url {
                let start = result.characters.index(result.startIndex, offsetBy: visible.distance(from: visible.startIndex, to: hit.range.lowerBound))
                let end = result.characters.index(start, offsetBy: token.count)
                result[start..<end].link = url
            }
        }
        return result
    }
}

private struct PollCard: View {
    @Environment(KindredStore.self) private var store
    let post: Post?
    let block: UUID
    let poll: PollDefinition
    @State private var selection: Set<UUID> = []

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let ballots = store.workspace.ballots.filter { $0.post == post?.id && $0.block == block && !store.workspace.blocks.contains($0.user) }
            let voted = ballots.first { $0.user == store.me }
            let closed = poll.closesAt.map { $0 <= context.date } ?? false
            let totals = post.flatMap { store.pollTotals(post: $0.id, block: block) }
            let showResults = totals != nil && (poll.results == .always || (poll.results == .afterVoting && voted != nil) || closed)
            VStack(alignment: .leading, spacing: 9) {
                AssetLabel(poll.question.isEmpty ? "Poll" : poll.question, "chartcircle").font(.headline)
                ForEach(poll.options) { option in
                    Button {
                        if selection.contains(option.id) { selection.remove(option.id) }
                        else if poll.multipleChoice { selection.insert(option.id) }
                        else { selection = [option.id] }
                    } label: {
                        HStack {
                            if selection.contains(option.id) || voted?.options.contains(option.id) == true {
                                AssetIcon("checkwavy", size: 16)
                            }
                            Text(option.text)
                            Spacer()
                            if showResults { Text("\(totals?[option.id] ?? 0)").monospacedDigit() }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .disabled(post == nil || closed || voted != nil)
                }
                HStack {
                    if let post, !closed, voted == nil {
                        Button("Vote") { store.perform { try store.vote(post: post, block: block, options: selection) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(selection.isEmpty)
                    }
                    if closed { Text("Closed").font(.footnote).foregroundStyle(.secondary) }
                    else if let end = poll.closesAt { Text(end.formatted(.relative(presentation: .named))).font(.footnote).foregroundStyle(.secondary) }
                    else if voted != nil { Text("Vote recorded").font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .padding(13)
            .background(KindredDesign.canvas, in: RoundedRectangle(cornerRadius: 13))
        }
    }
}
