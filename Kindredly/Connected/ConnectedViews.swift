import SwiftUI
import UIKit

extension KindredStore {
    /// True until the first response arrives, so a screen doesn't claim to be empty while it is still loading.
    func awaiting(_ section: RemoteSection) -> Bool {
        guard let connected else { return false }
        let state = connected.state(section)
        return !state.loaded && state.failure == nil
    }

    func refresh(_ section: RemoteSection) async {
        guard let connected else { return }
        await connected.flush()
        await connected.load(section)
    }
}

private struct SectionLoader: ViewModifier {
    private struct Key: Equatable {
        let section: RemoteSection?
        let session: ObjectIdentifier?
    }
    @Environment(KindredStore.self) private var store
    let section: RemoteSection?

    func body(content: Content) -> some View {
        content.task(id: Key(section: section, session: store.connected.map(ObjectIdentifier.init))) {
            guard let section, let connected = store.connected else { return }
            await connected.appear(section)
            // The task lives as long as the screen. Cancellation means the screen went away.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            connected.disappear(section)
        }
    }
}

extension View {
    /// Loads a section while this screen is visible and keeps it current. The local preview ignores it.
    func connected(to section: RemoteSection?) -> some View { modifier(SectionLoader(section: section)) }

    /// Presents a sheet on iPhone and a full-screen cover on iPad.
    func adaptiveModal<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        modifier(AdaptiveModal(isPresented: isPresented, modal: content))
    }
}

private struct AdaptiveModal<Modal: View>: ViewModifier {
    @Binding var isPresented: Bool
    @ViewBuilder let modal: () -> Modal

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad { content.fullScreenCover(isPresented: $isPresented, content: modal) }
        else { content.sheet(isPresented: $isPresented, content: modal) }
    }
}

/// Loading, error, and offline states for a connected section. Shows nothing in the local preview.
struct SectionStatus: View {
    @Environment(KindredStore.self) private var store
    let section: RemoteSection

    var body: some View {
        if let connected = store.connected {
            let state = connected.state(section)
            if let failure = state.failure {
                VStack(alignment: .leading, spacing: 10) {
                    Text(failure).font(.subheadline)
                    Button("Try again") { Task { await store.refresh(section) } }.buttonStyle(.bordered)
                }.kindredCard(padding: 13)
            } else if state.loading && !state.loaded {
                ProgressView("Loading…").frame(maxWidth: .infinity)
            }
        }
    }
}

/// Requests the next older page when the server has one.
struct LoadMore: View {
    @Environment(KindredStore.self) private var store
    let section: RemoteSection
    var title = "Show more"
    var loaded: () -> Void = {}

    var body: some View {
        if let connected = store.connected, connected.state(section).cursor != nil {
            Button(connected.state(section).loading ? "Loading…" : title) {
                Task { if await connected.load(section, more: true) { loaded() } }
            }
            .buttonStyle(.bordered)
            .disabled(connected.state(section).loading)
        }
    }
}

/// Changes the server refused, with the text the person wrote.
struct UnsentChanges: View {
    @Environment(KindredStore.self) private var store

    var body: some View {
        PageContent {
            let rejected = store.connected?.outbox.rejected ?? []
            let waiting = store.connected?.waiting ?? 0
            if waiting > 0 { Text("\(waiting) changes will send when you’re back online.").font(.subheadline).foregroundStyle(.secondary) }
            if rejected.isEmpty && waiting == 0 {
                KindredEmpty(title: "Everything is sent", detail: "Anything that can’t be delivered is kept here so you can copy or retry it.", icon: "checkwavy")
            }
            ForEach(rejected) { change in
                VStack(alignment: .leading, spacing: 10) {
                    Text(change.title).font(.headline)
                    if let content = change.content { Text(content).font(.subheadline).textSelection(.enabled) }
                    Text(change.reason).font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button("Retry") { store.perform { try store.connected?.retry(change) } }.buttonStyle(.borderedProminent)
                        Button("Discard", role: .destructive) { store.perform { try store.connected?.discard(change) } }.buttonStyle(.bordered)
                    }
                }.kindredCard()
            }
        }.navigationTitle("Unsent changes").navigationBarTitleDisplayMode(.inline)
    }
}

/// Copies posts from an earlier private workspace. Nothing is read until the person asks, and nothing is shared publicly.
struct LegacyImportScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var found: [LegacyWorkspace] = []
    @State private var searching = false
    @State private var searched = false
    @State private var importing: String?
    @State private var confirm: LegacyWorkspace?
    @State private var reader = LegacyCloudReader()

    var body: some View {
        PageContent {
            Text("Earlier versions kept a private workspace on this device and in iCloud. You can copy your own posts from it into this account. They arrive with the Only me audience, and the original workspace stays where it is.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button(searched ? "Look again" : "Look for an earlier workspace") { Task { await search() } }
                .buttonStyle(.borderedProminent).disabled(searching || importing != nil)
            if searching { ProgressView("Looking…") }
            if searched && found.isEmpty && !searching {
                KindredEmpty(title: "No earlier workspace", detail: "There is nothing to copy on this device or in this iCloud account.", icon: "docssearch")
            }
            ForEach(found) { legacy in
                let remaining = store.remainingLegacyPosts(legacy).count
                VStack(alignment: .leading, spacing: 9) {
                    Text(source(legacy)).font(.headline)
                    Text(remaining == 0 ? "All \(legacy.posts.count) personal posts are in this account." : "\(remaining) of \(legacy.posts.count) personal posts can be copied.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if importing == legacy.id { ProgressView("Copying…") }
                    else if remaining > 0 {
                        Button("Copy \(min(remaining, KindredStore.importLimit)) posts") { confirm = legacy }.buttonStyle(.bordered).disabled(importing != nil)
                    }
                }.kindredCard()
            }
        }
        .navigationTitle("Earlier workspace")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Copy these posts?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            Button("Copy as Only me") {
                guard let legacy = confirm else { return }
                Task { await copy(legacy) }
            }
        } message: { Text("They upload to your Kindredly account, and only you can see them.") }
    }

    private func source(_ legacy: LegacyWorkspace) -> String {
        if case .iCloud = legacy.source { return "iCloud workspace" }
        return "Workspace on this device"
    }

    private func search() async {
        searching = true
        defer { searching = false; searched = true }
        found = LegacyWorkspaceFiles.find()
        do { found += try await reader.find() }
        catch { if found.isEmpty { store.present(error) } }
    }

    private func copy(_ legacy: LegacyWorkspace) async {
        importing = legacy.id
        defer { importing = nil }
        do { _ = try await store.importLegacy(legacy) { try await reader.file(for: $0, in: legacy) } }
        catch { store.present(error) }
    }
}
