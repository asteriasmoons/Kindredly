import SwiftUI
import UIKit

struct ProfileScreen: View {
    @Environment(KindredStore.self) private var store
    let personID: UUID
    @State private var section = ProfileSection.posts
    @State private var editor = false
    @State private var composer: ComposerRequest?
    @State private var report = false
    @State private var block = false
    @State private var conversation: UUID?
    @State private var page = 20

    private enum ProfileSection: String, CaseIterable {
        case posts = "Posts", media = "Media", reposts = "Reposts", about = "About", people = "Connections"
    }

    var body: some View {
        PageContent {
            SectionStatus(section: .profile(personID))
            if let person = store.workspace.person(personID), !store.workspace.blocks.contains(personID) {
                header(person)
                if store.profileVisible(personID) {
                    Picker("Profile section", selection: $section) {
                        ForEach(ProfileSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    profileSection(person)
                } else {
                    KindredEmpty(title: "Private profile", detail: "Request to follow \(person.name) to see more.", icon: "lockwavy")
                }
            } else if !store.awaiting(.profile(personID)) {
                KindredEmpty(title: "Profile unavailable", detail: "This account is hidden or unavailable.", icon: "profilewavy")
            }
        }
        .navigationTitle(personID == store.me ? "Profile" : store.workspace.person(personID)?.name ?? "Profile")
        .navigationBarTitleDisplayMode(.inline)
        .connected(to: .profile(personID))
        .refreshable { await store.refresh(.profile(personID)) }
        .toolbar {
            if personID == store.me {
                ToolbarItemGroup(placement: .primaryAction) {
                    NavigationLink(value: KindredRoute.bookmarks) { AssetIcon("bookmark") }.accessibilityLabel("Bookmarks")
                    NavigationLink(value: KindredRoute.settings) { AssetIcon("settings") }.accessibilityLabel("Settings")
                }
            }
        }
        .sheet(isPresented: $editor) { NavigationStack { ProfileEditor(person: store.profile) } }
        .sheet(isPresented: $report) { ReportSheet(target: Target(.person, personID)) }
        .sheet(item: $composer) { Composer(request: $0) }
        .navigationDestination(item: $conversation) { ChatScreen(space: .direct($0)) }
        .confirmationDialog("Block this account?", isPresented: $block, titleVisibility: .visible) {
            Button("Block", role: .destructive) { store.perform { try store.setBlock(personID, blocked: true) } }
        } message: { Text("This removes the connection and hides this person's content and direct messages.") }
    }

    private func header(_ person: Person) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            KindredBanner(palette: person.palette, icon: "heartsparkle", media: person.bannerMedia)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(person.name)
                        .font(.system(.title, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if personID != store.me {
                        Menu {
                            if let request = store.friendship(personID) {
                                if request.accepted {
                                    Button("Remove friend", role: .destructive) { store.perform { try store.removeConnection(request) } }
                                } else if request.from == store.me {
                                    Button("Cancel friend request") { store.perform { try store.removeConnection(request) } }
                                } else {
                                    Button("Accept friend request") { store.perform { try store.answer(request, accept: true) } }
                                    Button("Decline friend request") { store.perform { try store.answer(request, accept: false) } }
                                }
                            } else {
                                Button("Send friend request") { store.perform { try store.requestFriend(personID) } }
                            }
                            Button(store.workspace.mutes.contains(personID) ? "Unmute" : "Mute") {
                                store.perform { try store.setMute(personID, muted: !store.workspace.mutes.contains(personID)) }
                            }
                            Button("Report profile") { report = true }
                            Button("Block", role: .destructive) { block = true }
                        } label: { AssetIcon("menumore").frame(minWidth: 44, minHeight: 40) }
                            .accessibilityLabel("Profile actions")
                    }
                }
                Text("@" + person.handle).font(.subheadline).foregroundStyle(.secondary)
                if let presence = store.visiblePresence(personID) {
                    Text(presence.rawValue).font(.caption.weight(.semibold)).foregroundStyle(.tint)
                }
                if store.profileVisible(personID) {
                    if !person.bio.isEmpty { Text(person.bio).font(.subheadline).textSelection(.enabled) }
                    if !person.badges.isEmpty {
                        Text(person.badges.joined(separator: " · ")).font(.caption.weight(.semibold)).foregroundStyle(.tint)
                    }
                    relationshipSummary
                }
                if personID == store.me {
                    HStack {
                        Button("Edit profile") { editor = true }.buttonStyle(.bordered)
                        Button { composer = ComposerRequest() } label: { AssetLabel("New post", "editpencil") }.buttonStyle(.borderedProminent)
                    }
                    NavigationLink(value: KindredRoute.requests) { AssetLabel("Connection requests", "inbox") }.font(.subheadline)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack { otherActions }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading) { otherActions }
                    }
                }
            }
            .padding(17)
            .padding(.top, 10)
            .overlay(alignment: .topLeading) {
                KindredAvatar(person).scaleEffect(1.28).padding(.leading, 23).offset(y: -29)
            }
        }
        .background(KindredDesign.paper, in: RoundedRectangle(cornerRadius: 20))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(KindredDesign.line))
    }

    private var relationshipSummary: some View {
        let accepted = store.workspace.edges.filter { $0.accepted && !store.workspace.blocks.contains($0.from) && !store.workspace.blocks.contains($0.to) }
        let person = store.workspace.person(personID)
        let followers = person?.followerCount ?? accepted.filter { $0.kind == .follow && $0.to == personID }.count
        let following = person?.followingCount ?? accepted.filter { $0.kind == .follow && $0.from == personID }.count
        let friends = person?.friendCount ?? accepted.filter { $0.kind == .friend && ($0.from == personID || $0.to == personID) }.count
        return Button {
            section = .people
        } label: {
            Text("\(followers) followers  ·  \(following) following  ·  \(friends) friends")
                .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
        }.buttonStyle(.plain)
    }

    @ViewBuilder
    private var otherActions: some View {
        let pending = store.workspace.edges.contains { $0.kind == .follow && $0.from == store.me && $0.to == personID && !$0.accepted }
        Button(store.follows(personID) ? "Following" : pending ? "Follow requested" : "Follow") {
            store.perform { try store.toggleFollow(personID) }
        }.buttonStyle(.borderedProminent)
        if store.acceptsChat(personID) || store.workspace.conversations.contains(where: {
            !$0.isGroup && $0.participants == [store.me, personID] && store.canOpen($0)
        }) {
            Button { store.perform { conversation = try store.openChat(with: [personID]) } } label: { AssetLabel("Message", "heartlovechat") }
                .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func profileSection(_ person: Person) -> some View {
        switch section {
        case .about:
            VStack(alignment: .leading, spacing: 12) {
                SectionHeading("About")
                if !person.interests.isEmpty { Text(person.interests.joined(separator: ", ")).font(.subheadline) }
                if person.interests.isEmpty && person.links.isEmpty { Text("No interests or links added.").foregroundStyle(.secondary) }
                ForEach(person.links, id: \.self) { link in Link(link.host ?? "Website", destination: link) }
            }.kindredCard()
            ForEach(person.sections ?? []) { section in
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeading(section.title)
                    Text(section.body).font(.subheadline).textSelection(.enabled)
                }.kindredCard()
            }
        case .people:
            let edges = store.workspace.edges.filter { $0.accepted && ($0.from == personID || $0.to == personID) }
            connectionList("Friends", edges.filter { $0.kind == .friend }, owner: personID)
            connectionList("Followers", edges.filter { $0.kind == .follow && $0.to == personID }, owner: personID)
            connectionList("Following", edges.filter { $0.kind == .follow && $0.from == personID }, owner: personID)
        default:
            let posts = store.workspace.posts.filter {
                $0.author == personID && $0.scope == nil && store.canRead($0) &&
                    (section != .reposts || $0.original != nil) &&
                    (section != .media || !$0.document.attachments.isEmpty)
            }.sorted { $0.createdAt > $1.createdAt }
            if posts.isEmpty { KindredEmpty(title: "Nothing shared here yet", detail: "Posts appear here when they’re visible to you.", icon: "lovelist") }
            ForEach(posts.prefix(page)) { PostCard(post: $0) }
            if posts.count > page { Button("Show more") { page += 20 } }
            else { LoadMore(section: .profile(personID)) { page += 30 } }
        }
    }

    private func connectionList(_ title: String, _ edges: [SocialEdge], owner: UUID) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            SectionHeading(title)
            if edges.isEmpty { Text("No connections yet.").font(.footnote).foregroundStyle(.secondary) }
            ForEach(edges) { edge in
                let other = edge.from == owner ? edge.to : edge.from
                if let person = store.workspace.person(other), !store.workspace.blocks.contains(other) {
                    HStack {
                        PersonRow(person: person)
                        if owner == store.me && edge.kind == .follow && edge.to == owner {
                            Button("Remove") { store.perform { try store.removeConnection(edge) } }.font(.caption)
                        }
                    }
                }
            }
        }.kindredCard()
    }
}

struct ProfileEditor: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var person: Person
    @State private var interests: String
    @State private var url: String
    @State private var avatarItems: [BlockMedia]
    @State private var bannerItems: [BlockMedia]
    var onboarding: Bool
    @State private var loadedOnboarding = false
    @State private var saving = false
    @State private var sections: [ProfileNote]

    init(person: Person, onboarding: Bool = false) {
        _person = State(initialValue: person)
        _interests = State(initialValue: person.interests.joined(separator: ", "))
        _url = State(initialValue: person.links.first?.absoluteString ?? "")
        _avatarItems = State(initialValue: [person.avatarMedia].compactMap { $0 })
        _bannerItems = State(initialValue: [person.bannerMedia].compactMap { $0 })
        _sections = State(initialValue: person.sections ?? [])
        self.onboarding = onboarding
    }

    var body: some View {
        Form {
            Section("Identity") {
                TextField("Display name", text: $person.name)
                TextField("Handle", text: $person.handle)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Bio", text: $person.bio, axis: .vertical).lineLimit(2...5)
                TextField("Interests, separated by commas", text: $interests, axis: .vertical)
                TextField("Website", text: $url).keyboardType(.URL).textInputAutocapitalization(.never)
            }
            Section("Appearance") {
                Picker("Avatar", selection: $person.avatar) {
                    ForEach(KindredDesign.avatars, id: \.self) { asset in AssetLabel(asset, asset).tag(asset) }
                }
                Picker("Profile accent", selection: $person.palette) {
                    ForEach(KindredPalette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                DisclosureGroup("Avatar photo") { MediaInputs(kind: .image, items: $avatarItems) }
                DisclosureGroup("Banner photo") { MediaInputs(kind: .image, items: $bannerItems) }
            }
            if !onboarding {
                Section("About sections") {
                    ForEach($sections) { $section in
                        VStack(alignment: .leading) {
                            TextField("Section title", text: $section.title).font(.headline)
                            TextField("Text", text: $section.body, axis: .vertical).lineLimit(2...8)
                        }
                    }
                    .onDelete { sections.remove(atOffsets: $0) }
                    .onMove { sections.move(fromOffsets: $0, toOffset: $1) }
                    if sections.count < 6 { Button("Add section") { sections.append(ProfileNote()) } }
                }
                Section("Privacy & activity") {
                    Picker("Profile visibility", selection: $person.visibility) {
                        ForEach(ProfileVisibility.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Message requests from", selection: $person.contact) {
                        ForEach(ContactPolicy.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Presence", selection: $person.presence) {
                        ForEach(Presence.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Show activity status", isOn: $person.showPresence)
                }
            }
        }
        .navigationTitle(onboarding ? "Set up your profile" : "Edit profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !onboarding { kindredClose { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(onboarding ? "Continue" : "Save") { save() }.disabled(saving)
            }
            if onboarding {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Sign out") { Task { await store.signOut() } }
                }
            }
        }
        .task {
            guard onboarding, !loadedOnboarding else { return }
            if let draft = store.workspace.onboardingDraft {
                person = draft.person
                interests = draft.interests
                url = draft.website
                avatarItems = draft.avatar
                bannerItems = draft.banner
            }
            loadedOnboarding = true
        }
        .onChange(of: currentOnboarding) { _, draft in
            guard onboarding, loadedOnboarding, store.mode != nil,
                  !store.workspace.onboardingComplete, store.workspace.onboardingDraft != draft else { return }
            store.perform { try store.change { $0.onboardingDraft = draft } }
        }
    }

    private var currentOnboarding: OnboardingDraft {
        OnboardingDraft(person: person, interests: interests, website: url, avatar: avatarItems, banner: bannerItems)
    }

    private func save() {
        let valid = store.perform {
            guard person.bio.count <= 500 else { throw KindredError("Keep your bio under 500 characters.") }
            person.interests = Array(interests.split(separator: ",").map { $0.cleaned.lowercased() }.filter { !$0.isEmpty }.prefix(12))
            if url.cleaned.isEmpty { person.links = [] }
            else {
                guard let link = URL(string: url.cleaned), ["http", "https"].contains(link.scheme?.lowercased() ?? ""),
                      link.host != nil, link.user == nil, link.password == nil else { throw KindredError("Enter a valid website address.") }
                person.links = [link]
            }
            person.avatarMedia = avatarItems.first
            person.bannerMedia = bannerItems.first
            let named = sections.filter { !$0.title.cleaned.isEmpty || !$0.body.cleaned.isEmpty }
            guard named.allSatisfy({ (1...60).contains($0.title.cleaned.count) && $0.body.count <= 2000 }) else {
                throw KindredError("Give each section a title up to 60 characters and text up to 2,000.")
            }
            person.sections = named.isEmpty ? nil : named
        }
        guard valid else { return }
        saving = true
        Task {
            defer { saving = false }
            if await store.submitProfile(person, complete: onboarding), !onboarding { dismiss() }
        }
    }
}

struct ConnectionRequests: View {
    @Environment(KindredStore.self) private var store

    var body: some View {
        PageContent {
            let requests = store.workspace.edges.filter { $0.to == store.me && !$0.accepted && !store.workspace.blocks.contains($0.from) }
            if requests.isEmpty { KindredEmpty(title: "You’re all caught up", detail: "Friend and follow requests will appear here.", icon: "inbox") }
            ForEach(requests) { request in
                if let person = store.workspace.person(request.from) {
                    VStack(alignment: .leading, spacing: 10) {
                        PersonRow(person: person)
                        Text(request.kind == .friend ? "Friend request" : "Follow request").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Accept") { store.perform { try store.answer(request, accept: true) } }.buttonStyle(.borderedProminent)
                            Button("Decline") { store.perform { try store.answer(request, accept: false) } }.buttonStyle(.bordered)
                        }
                    }.kindredCard()
                }
            }
        }.navigationTitle("Connection requests").navigationBarTitleDisplayMode(.inline)
    }
}
