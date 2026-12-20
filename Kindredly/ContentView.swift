import SwiftUI
import AuthenticationServices
import Combine

enum KindredTab: String, CaseIterable, Identifiable {
    case home = "Home", explore = "Explore", communities = "Communities", messages = "Messages", profile = "Profile"
    var id: Self { self }
    var icon: String {
        switch self {
        case .home: "lovehouse"
        case .explore: "sparklesearch"
        case .communities: "groupfill"
        case .messages: "heartlovechat"
        case .profile: "profilewavy"
        }
    }
}

enum KindredRoute: Hashable {
    case person(UUID), post(UUID), community(UUID), channel(PostScope), chat(UUID)
    case topic(String), search, activity, bookmarks, settings, requests
    case invited(CommunityEntry)
    case members(UUID), communitySettings(UUID), moderation(UUID)
}

struct ComposerRequest: Identifiable {
    var scope: PostScope?
    var editing: UUID?
    var original: UUID?
    var id: String {
        if let editing { return "edit-\(editing)" }
        if let original { return "quote-\(original)" }
        if let scope { return "channel-\(scope.channel)" }
        return "personal"
    }
}

struct ContentView: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selected: KindredTab = .home
    @State private var paths: [KindredTab: [KindredRoute]] = [:]

    var body: some View {
        Group {
            if store.mode == nil {
                WelcomeView()
            } else if !store.workspace.onboardingComplete {
                NavigationStack { ProfileEditor(person: store.profile, onboarding: true) }
            } else if sizeClass == .regular {
                NavigationSplitView {
                    List(selection: Binding<KindredTab?>(
                        get: { selected },
                        set: { if let tab = $0 { selected = tab } }
                    )) {
                        ForEach(KindredTab.allCases) { tab in
                            AssetLabel(tab.rawValue, tab.icon).tag(tab)
                        }
                    }
                    .navigationTitle("Kindredly")
                    .safeAreaInset(edge: .bottom) { workspaceLabel }
                    .navigationSplitViewColumnWidth(min: 190, ideal: 220)
                } detail: {
                    stack(for: selected).id(selected)
                }
            } else {
                stack(for: selected)
                    .id(selected)
                    .safeAreaInset(edge: .bottom, spacing: 0) { tabBar }
            }
        }
        .tint(store.mode == nil ? KindredPalette.rose.tint : store.workspace.preferences.accent.tint)
        .preferredColorScheme(colorScheme)
        .task { await store.restore() }
        .onOpenURL(perform: open)
        .task(id: store.mode == .connected && phase == .active) {
            guard store.mode == .connected, phase == .active else { return }
            await store.sync()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await store.heartbeat()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
            // Revoking Apple access ends the session only for accounts that have no other way to sign in.
            if store.mode == .connected, store.usesApple, !store.usesPassword { Task { await store.signOut() } }
        }
        .adaptiveModal(isPresented: Binding(
            get: { store.mode == .connected && store.signInStep == .newPassword }, set: { if !$0 { store.signInStep = nil } }
        )) { PasswordEditor(recovering: true) }
        .onChange(of: store.mode) { _, _ in
            paths = [:]
            selected = .home
        }
        .alert("Kindredly", isPresented: Binding(
            get: { store.error != nil }, set: { if !$0 { store.error = nil } }
        )) {
            Button("OK", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
    }

    private var colorScheme: ColorScheme? {
        guard store.mode != nil else { return nil }
        switch store.workspace.preferences.appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    private var workspaceLabel: some View {
        Text(store.syncStatus)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.bar)
    }

    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            tabButtons(iconOnly: false)
            tabButtons(iconOnly: true)
        }
        .padding(.horizontal, 9)
        .padding(.top, 6)
        .padding(.bottom, 3)
        .background(KindredDesign.paper)
        .overlay(alignment: .top) { Rectangle().fill(KindredDesign.line).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    private func tabButtons(iconOnly: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(KindredTab.allCases) { tab in
                Button {
                    if selected == tab { paths[tab] = [] } else { selected = tab }
                } label: {
                    VStack(spacing: 4) {
                        AssetIcon(tab.icon, size: 21)
                            .frame(width: 50, height: 31)
                            .background(selected == tab ? store.workspace.preferences.accent.tint.opacity(0.13) : .clear, in: Capsule())
                        if !iconOnly { Text(tab.rawValue).font(.caption2.weight(.semibold)).fixedSize() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(selected == tab ? store.workspace.preferences.accent.tint : Color.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.rawValue)
                .accessibilityAddTraits(selected == tab ? .isSelected : [])
            }
        }
    }

    private func stack(for tab: KindredTab) -> some View {
        NavigationStack(path: Binding(get: { paths[tab, default: []] }, set: { paths[tab] = $0 })) {
            root(tab)
                .navigationDestination(for: KindredRoute.self, destination: destination)
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == "kindredly" else { return .systemAction }
                    switch url.host {
                    case "person":
                        guard let id = UUID(uuidString: url.lastPathComponent), store.profileVisible(id) else { return .discarded }
                        paths[tab, default: []].append(.person(id))
                    case "topic":
                        paths[tab, default: []].append(.topic(url.lastPathComponent))
                    case "invite":
                        openInvite(url)
                    default: return .discarded
                    }
                    return .handled
                })
        }
    }

    private func open(_ url: URL) {
        guard url.scheme == "kindredly" else { return }
        if url.host == "auth-callback" { Task { await store.openAuthenticationLink(url) } } else { openInvite(url) }
    }

    private func openInvite(_ url: URL) {
        guard url.scheme == "kindredly", url.host == "invite" else { return }
        guard store.mode != nil, store.workspace.onboardingComplete else {
            store.error = "Sign in and finish setting up your profile, then open this invitation again."
            return
        }
        Task {
            guard let entry = await store.openInvitation(CommunityEntry.inviteToken(url.absoluteString)) else { return }
            selected = .communities
            paths[.communities] = [.invited(entry)]
        }
    }

    @ViewBuilder
    private func root(_ tab: KindredTab) -> some View {
        switch tab {
        case .home: HomeScreen()
        case .explore: ExploreScreen()
        case .communities: CommunitiesScreen()
        case .messages: InboxScreen()
        case .profile: ProfileScreen(personID: store.me)
        }
    }

    @ViewBuilder
    private func destination(_ route: KindredRoute) -> some View {
        switch route {
        case let .person(id): ProfileScreen(personID: id)
        case let .post(id): PostDetail(postID: id)
        case let .community(id): CommunityScreen(id: id)
        case let .invited(entry): CommunityScreen(id: entry.id, inviteCode: entry.code)
        case let .channel(scope): ChannelScreen(scope: scope)
        case let .chat(id): ChatScreen(space: .direct(id))
        case let .topic(name): TopicScreen(topic: name)
        case .search: SearchScreen()
        case .activity: ActivityScreen()
        case .bookmarks: BookmarksScreen()
        case .settings: SettingsScreen()
        case .requests: ConnectionRequests()
        case let .members(id): MemberDirectory(communityID: id)
        case let .communitySettings(id): CommunitySettingsScreen(id: id)
        case let .moderation(id): ModerationScreen(id: id)
        }
    }
}

private struct WelcomeView: View {
    @Environment(KindredStore.self) private var store
    @State private var email = false

    var body: some View {
        PageContent {
            VStack(alignment: .leading, spacing: 20) {
                ZStack(alignment: .bottomLeading) {
                    KindredBanner(palette: .rose, icon: "heartsparkle")
                    Text("Kindredly")
                        .font(.system(.largeTitle, design: .serif, weight: .semibold))
                        .foregroundStyle(KindredDesign.inkOnCover)
                        .padding(22)
                        .accessibilityAddTraits(.isHeader)
                }
                .clipShape(RoundedRectangle(cornerRadius: 23))

                Text("Find your kind of people.")
                    .font(.system(.title, design: .serif, weight: .semibold))
                ForEach(store.accounts) { account in
                    Button { Task { await store.switchAccount(to: account.id) } } label: {
                        AssetLabel(account.handle.isEmpty ? account.email ?? "Continue your account" : "Continue as @\(account.handle)", "profilewavy")
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy)
                }
                AppleSignInButton()
                Button { email = true } label: {
                    AssetLabel("Continue with email", "lovemail").frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .disabled(store.busy || store.configuration == nil)
                Text(store.configuration == nil ? "This build isn’t connected to a Kindredly server yet. The local preview works without one."
                        : "Sign in to share posts, message friends, and join communities.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button { store.preview() } label: {
                    AssetLabel("Open local preview", "starwavy")
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .disabled(store.busy)
                if store.busy { ProgressView("Opening your account…") }
            }
            .kindredCard(padding: 22)
            .padding(.top, 34)
        }
        .adaptiveModal(isPresented: $email) { EmailSignIn() }
    }
}
