import CoreTransferable
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct Composer: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let request: ComposerRequest
    @State private var draft = PostDraft()
    @State private var loaded = false
    @State private var preview = false
    @State private var discard = false
    @State private var undoStack: [BlockDocument] = []
    @State private var redoStack: [BlockDocument] = []
    @State private var restoring = false
    @State private var suggestions = ""
    @FocusState private var field: UUID?

    private var channelKind: ChannelKind? { request.scope.flatMap { store.channel($0)?.1.kind } }
    private var title: String {
        if request.editing != nil { return "Edit post" }
        if request.original != nil { return "Quote post" }
        return channelKind?.createTitle ?? "New post"
    }

    var body: some View {
        NavigationStack {
            PageContent {
                if preview {
                    if !draft.title.cleaned.isEmpty { Text(draft.title).font(.title.bold()) }
                    BlockRenderer(document: draft.document).kindredCard()
                } else {
                    if request.scope == nil {
                        LabeledContent("Audience") {
                            Picker("Audience", selection: $draft.audience) {
                                ForEach(PostAudience.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }.labelsHidden()
                        }.kindredCard(padding: 11)
                    }
                    TextField("Title", text: $draft.title, axis: .vertical)
                        .font(.title2.weight(.semibold))
                        .kindredCard()
                    if request.scope != nil { TextField("Tags or album, separated by commas", text: $draft.tags).kindredCard() }
                    if channelKind == .events { eventFields }
                    editor
                }
                if let original = request.original, let post = store.workspace.post(original), store.canRead(post) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Quoting \(store.workspace.person(post.author)?.name ?? "a post")").font(.subheadline.bold())
                        Text(post.title.isEmpty ? post.document.plainText : post.title).lineLimit(3).foregroundStyle(.secondary)
                    }.kindredCard()
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Menu {
                        Button("Save draft and close") {
                            if persist() { dismiss() }
                        }
                        Button("Discard draft", role: .destructive) { discard = true }
                    } label: {
                        AssetIcon("closearrow").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel("Close composer")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.editing == nil ? "Publish" : "Save") { publish() }
                        .fontWeight(.semibold)
                        .disabled(!loaded)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button(preview ? "Edit" : "Preview") { field = nil; preview.toggle() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Menu {
                        Button { restoreDocument(undo: true) } label: { AssetLabel("Undo", "undo") }.disabled(undoStack.isEmpty)
                        Button { restoreDocument(undo: false) } label: { AssetLabel("Redo", "redo") }.disabled(redoStack.isEmpty)
                    } label: { AssetIcon("menumore") }.accessibilityLabel("Editing actions")
                }
            }
            .task { load() }
            .onChange(of: draft.document) { before, _ in
                guard loaded else { return }
                if restoring { restoring = false; return }
                undoStack.append(before)
                if undoStack.count > 60 { undoStack.removeFirst() }
                redoStack.removeAll()
            }
            .onChange(of: draft) { _, _ in if loaded { _ = persist() } }
            .confirmationDialog("Discard this draft?", isPresented: $discard, titleVisibility: .visible) {
                Button("Discard draft", role: .destructive) {
                    if store.perform({ try store.deleteDraft(request.id) }) { dismiss() }
                }
            } message: { Text("Any edits in this draft will be removed.") }
        }
    }

    private var eventFields: some View {
        VStack(alignment: .leading) {
            DatePicker("Starts", selection: $draft.eventStart, in: Date()...)
            Picker("Event time zone", selection: $draft.timeZone) {
                ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0.replacingOccurrences(of: "_", with: " ")).tag($0) }
            }
        }
        .environment(\.timeZone, TimeZone(identifier: draft.timeZone) ?? .current)
        .kindredCard()
    }

    private var editor: some View {
        Group {
            ForEach($draft.document.blocks) { $block in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(block.kind.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Menu {
                            Button("Move up") { move(block.id, by: -1) }
                            Button("Move down") { move(block.id, by: 1) }
                            Button("Duplicate") {
                                if let index = draft.document.blocks.firstIndex(where: { $0.id == block.id }) {
                                    draft.document.blocks.insert(block.copied(), at: index + 1)
                                }
                            }
                            Button("Remove", role: .destructive) { draft.document.blocks.removeAll { $0.id == block.id } }
                        } label: { AssetIcon("menumore", size: 18).frame(minWidth: 44, minHeight: 34) }
                            .accessibilityLabel("\(block.kind.title) actions")
                    }
                    BlockInput(block: $block)
                        .focused($field, equals: block.id)
                }
                .kindredCard()
            }
            Menu {
                ForEach(BlockKind.allCases) { kind in
                    Button(kind.title) {
                        let block = ContentBlock(kind)
                        draft.document.blocks.append(block)
                        field = block.id
                    }
                }
            } label: {
                AssetLabel("Add block", "addwavy").frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.bordered)
            if request.scope == nil {
                DisclosureGroup("Insert a mention") {
                    SearchField(prompt: "Find someone", text: $suggestions)
                    ForEach(store.workspace.people.filter {
                        $0.id != store.me && store.profileVisible($0.id) &&
                            (suggestions.isEmpty || "\($0.name) \($0.handle)".searchKey.contains(suggestions.searchKey))
                    }.prefix(6)) { person in
                        Button("@\(person.handle)") {
                            if let id = field, let index = draft.document.blocks.firstIndex(where: { $0.id == id }),
                               case let .text(value) = draft.document.blocks[index].payload {
                                draft.document.blocks[index].payload = .text(value + " @" + person.handle + " ")
                            } else {
                                var block = ContentBlock(.paragraph)
                                block.payload = .text("@\(person.handle) ")
                                draft.document.blocks.append(block)
                            }
                        }.padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func load() {
        guard !loaded else { return }
        if let existing = store.workspace.drafts[request.id] {
            draft = existing
        } else if let id = request.editing, let post = store.workspace.post(id), store.canRead(post) {
            draft = PostDraft(id: id, baseRevision: post.revision, title: post.title, tags: post.tags.joined(separator: ", "),
                              document: post.document, audience: post.audience, eventStart: post.eventStart ?? Date().addingTimeInterval(3600),
                              timeZone: post.eventZone ?? TimeZone.current.identifier)
        } else {
            draft.audience = store.workspace.preferences.defaultAudience
            if channelKind == .polls { draft.document.blocks = [ContentBlock(.poll)] }
            if channelKind == .gallery { draft.document.blocks = [ContentBlock(.gallery)] }
        }
        loaded = true
    }

    private func persist() -> Bool {
        if let existing = store.workspace.drafts[request.id], existing == draft { return true }
        return store.perform { try store.saveDraft(draft, key: request.id) }
    }

    private func publish() {
        if store.perform({ _ = try store.publish(draft, key: request.id, scope: request.scope, original: request.original, editing: request.editing) }) {
            dismiss()
        }
    }

    private func move(_ id: UUID, by delta: Int) {
        guard let index = draft.document.blocks.firstIndex(where: { $0.id == id }),
              draft.document.blocks.indices.contains(index + delta) else { return }
        draft.document.blocks.swapAt(index, index + delta)
    }

    private func restoreDocument(undo: Bool) {
        if undo, let previous = undoStack.popLast() {
            redoStack.append(draft.document)
            restoring = true
            draft.document = previous
        } else if !undo, let next = redoStack.popLast() {
            undoStack.append(draft.document)
            restoring = true
            draft.document = next
        }
    }
}

struct BlockInput: View {
    @Binding var block: ContentBlock
    var depth = 0
    @State private var selection: TextSelection?

    var body: some View {
        switch block.payload {
        case .text:
            let text = payload({ if case let .text(text) = $0 { return text }; return "" }, write: { .text($0) })
            VStack(alignment: .leading, spacing: 7) {
                TextEditor(text: text, selection: $selection)
                    .frame(minHeight: 86)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(block.kind.title)
                HStack(spacing: 6) {
                    IconButton(title: "Bold selection", icon: "bold") { format(text, with: "**") }
                    IconButton(title: "Italicize selection", icon: "italics") { format(text, with: "*") }
                    IconButton(title: "Strikethrough selection", icon: "strikethrough") { format(text, with: "~~") }
                    Menu {
                        ForEach(KindredDesign.emoji, id: \.self) { value in
                            Button(value) { insert(value, in: text) }
                        }
                    } label: { AssetIcon("smile", size: 19).frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("Insert emoji")
                }
            }
        case let .heading(text, level):
            TextField("Heading", text: Binding(get: { text }, set: { block.payload = .heading($0, level: level) }), axis: .vertical)
            Picker("Heading level", selection: Binding(get: { level }, set: { block.payload = .heading(text, level: $0) })) {
                ForEach(1...3, id: \.self) { Text("Level \($0)").tag($0) }
            }
        case .list:
            listEditor(payload({ if case let .list(items) = $0 { return items }; return [] }, write: { .list($0) }))
        case .divider:
            Divider()
        case let .code(value, language):
            TextField("Language", text: Binding(get: { language }, set: { block.payload = .code(value, language: $0) }))
            TextEditor(text: Binding(get: { value }, set: { block.payload = .code($0, language: language) }))
                .frame(minHeight: 100)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("Code")
        case let .callout(value, icon):
            Picker("Icon", selection: Binding(get: { icon }, set: { block.payload = .callout(value, icon: $0) })) {
                ForEach(["sparkle", "heartfill", "starfill", "flower"], id: \.self) { icon in AssetLabel(icon, icon).tag(icon) }
            }
            TextField("Callout text", text: Binding(get: { value }, set: { block.payload = .callout($0, icon: icon) }), axis: .vertical)
        case let .toggle(title, _):
            TextField("Section title", text: Binding(get: { title }, set: { replacement in
                if case let .toggle(_, children) = block.payload { block.payload = .toggle(replacement, children: children) }
            }))
            toggleChildren(payload({ if case let .toggle(_, children) = $0 { return children }; return [] },
                                   write: { .toggle(title, children: $0) }))
        case let .token(value):
            if block.kind == .icon {
                Picker("Icon", selection: Binding(get: { value }, set: { block.payload = .token($0) })) {
                    ForEach(["heartfill", "starfill", "sparkle", "flower", "moonsparkle"], id: \.self) { icon in AssetLabel(icon, icon).tag(icon) }
                }
            } else {
                TextField("Emoji", text: Binding(get: { value }, set: { block.payload = .token(String($0.prefix(12))) }))
            }
        case .media:
            MediaInputs(kind: block.kind, items: payload({ if case let .media(items) = $0 { return items }; return [] }, write: { .media($0) }))
        case let .link(url, label):
            TextField("https://", text: Binding(get: { url?.absoluteString ?? "" }, set: { block.payload = .link(URL(string: $0), label: label) }))
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Link title", text: Binding(get: { label }, set: { block.payload = .link(url, label: $0) }))
        case .poll:
            PollInput(poll: payload({ if case let .poll(poll) = $0 { return poll }; return PollDefinition() }, write: { .poll($0) }))
        }
    }

    private func selectedRange(in text: String) -> Range<String.Index>? {
        guard let selection, case let .selection(range) = selection.indices,
              range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex else { return nil }
        return range
    }

    private func format(_ text: Binding<String>, with delimiter: String) {
        let value = text.wrappedValue
        guard let range = selectedRange(in: value), !range.isEmpty else { return }
        insert(delimiter + String(value[range]) + delimiter, in: text)
    }

    private func insert(_ token: String, in text: Binding<String>) {
        var value = text.wrappedValue
        let range = selectedRange(in: value) ?? value.endIndex..<value.endIndex
        let offset = value.distance(from: value.startIndex, to: range.lowerBound)
        value.replaceSubrange(range, with: token)
        text.wrappedValue = value
        let index = value.index(value.startIndex, offsetBy: min(value.count, offset + token.count))
        selection = TextSelection(insertionPoint: index)
    }

    private func payload<Value>(_ read: @escaping (BlockPayload) -> Value, write: @escaping (Value) -> BlockPayload) -> Binding<Value> {
        Binding(get: { read(block.payload) }, set: { block.payload = write($0) })
    }

    private func listEditor(_ items: Binding<[ListLine]>) -> some View {
        VStack(alignment: .leading) {
            ForEach(items) { $line in
                HStack {
                    if block.kind == .checklist { Toggle("Checked", isOn: $line.checked).labelsHidden() }
                    TextField("List item", text: $line.text, axis: .vertical)
                    Menu {
                        Button("Indent") { line.depth = min(4, line.depth + 1) }
                        Button("Outdent") { line.depth = max(0, line.depth - 1) }
                        Button("Remove", role: .destructive) { items.wrappedValue.removeAll { $0.id == line.id } }
                    } label: { AssetIcon("menumore", size: 16) }.accessibilityLabel("List item actions")
                }
                .padding(.leading, CGFloat(line.depth) * 12)
            }
            Button("Add item") { items.wrappedValue.append(ListLine()) }
        }
    }

    private func toggleChildren(_ items: Binding<[ContentBlock]>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items) { $child in
                VStack(alignment: .leading) {
                    HStack {
                        Text(child.kind.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            items.wrappedValue.removeAll { $0.id == child.id }
                        } label: { AssetIcon("trash", size: 15) }.accessibilityLabel("Remove block")
                    }
                    BlockInput(block: $child, depth: depth + 1)
                }
            }
            Menu("Add nested block") {
                ForEach(BlockKind.allCases.filter { $0 != .toggle || depth < 2 }) { kind in
                    Button(kind.title) { items.wrappedValue.append(ContentBlock(kind)) }
                }
            }
        }
        .padding(.leading, 10)
    }
}

struct MediaInputs: View {
    @Environment(KindredStore.self) private var store
    let kind: BlockKind
    @Binding var items: [BlockMedia]
    @State private var importer = false
    @State private var photo: PhotosPickerItem?
    @State private var importing = false

    var allowed: [UTType] {
        switch kind {
        case .image, .gallery: [.image]
        case .video: [.movie]
        default: [.pdf, .plainText]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach($items) { $item in
                VStack(alignment: .leading, spacing: 7) {
                    AttachmentView(item: item)
                    TextField("Caption", text: $item.caption)
                    if UTType(item.contentType)?.conforms(to: .image) == true {
                        TextField("Image description for VoiceOver", text: $item.altText)
                    }
                    Menu("File actions") {
                        Button("Move earlier") {
                            if let index = items.firstIndex(where: { $0.id == item.id }), index > 0 { items.swapAt(index, index - 1) }
                        }
                        Button("Move later") {
                            if let index = items.firstIndex(where: { $0.id == item.id }), index + 1 < items.count { items.swapAt(index, index + 1) }
                        }
                        Button("Remove", role: .destructive) { items.removeAll { $0.id == item.id } }
                    }
                }
            }
            if items.count < (kind == .gallery ? 12 : 1) {
                HStack {
                    Button { importer = true } label: { AssetLabel("Choose file", "docsattachment") }
                    if kind == .image || kind == .gallery {
                        PhotosPicker(selection: $photo, matching: .images) { AssetLabel("Photos", "docsimage") }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(importing)
            }
            if importing { ProgressView("Importing…") }
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: allowed) { result in
            store.perform { items.append(try store.importMedia(try result.get(), allowed: allowed)) }
        }
        .task(id: photo) {
            guard let photo else { return }
            importing = true
            defer { importing = false; self.photo = nil }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self),
                      let type = photo.supportedContentTypes.first(where: { $0.conforms(to: .image) }),
                      let suffix = type.preferredFilenameExtension, data.count <= 50_000_000 else {
                    throw KindredError("This photo could not be imported.")
                }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
                defer { try? FileManager.default.removeItem(at: url) }
                try data.write(to: url, options: .completeFileProtection)
                items.append(try store.importMedia(url, allowed: allowed))
            } catch is CancellationError { }
            catch { store.present(error) }
        }
    }
}

private struct PollInput: View {
    @Binding var poll: PollDefinition

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextField("Question", text: $poll.question)
            ForEach($poll.options) { $option in
                HStack {
                    TextField("Choice", text: $option.text)
                    if poll.options.count > 2 {
                        IconButton(title: "Remove choice", icon: "trash") {
                            poll.options.removeAll { $0.id == option.id }
                        }
                    }
                }
            }
            Button("Add choice") { poll.options.append(PollOption()) }.disabled(poll.options.count >= 10)
            Toggle("Multiple choices", isOn: $poll.multipleChoice)
            Toggle("Set closing date", isOn: Binding(
                get: { poll.closesAt != nil },
                set: { poll.closesAt = $0 ? Date().addingTimeInterval(86_400) : nil }
            ))
            if poll.closesAt != nil {
                DatePicker("Closes", selection: Binding(get: { poll.closesAt ?? Date() }, set: { poll.closesAt = $0 }))
            }
            Picker("Show results", selection: $poll.results) {
                ForEach(PollDefinition.Results.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
    }
}
