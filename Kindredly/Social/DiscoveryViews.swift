import SwiftUI

struct HomeScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var composer: ComposerRequest?
    @State private var friendsOnly = false
    @State private var limit = 20

    private var section: RemoteSection { .home(friends: friendsOnly, ranked: !store.workspace.preferences.chronological) }

    private var posts: [Post] {
        store.workspace.posts.filter {
            $0.scope == nil && store.canRead($0) && !store.workspace.mutes.contains($0.author) &&
            ($0.author == store.me || store.friends(with: $0.author) || (!friendsOnly && store.follows($0.author)))
        }.sorted {
            if !store.workspace.preferences.chronological {
                let lhs = store.reactionCount($0)
                let rhs = store.reactionCount($1)
                if lhs != rhs { return lhs > rhs }
            }
            return $0.createdAt > $1.createdAt
        }
    }

    var body: some View {
        PageContent {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.mode == .preview ? "Local preview" : store.syncStatus)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("Your feed")
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            Button { composer = ComposerRequest() } label: {
                HStack(spacing: 12) {
                    KindredAvatar(store.profile)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(store.workspace.drafts["personal"] != nil ? "Continue your draft" : "What’s on your mind?")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text("Write a post")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    AssetIcon("editpencil", size: 20).foregroundStyle(.tint)
                }
                .kindredCard(padding: 13)
            }
            .buttonStyle(.plain)
            HStack {
                Picker("Feed", selection: $friendsOnly) {
                    Text("Following").tag(false)
                    Text("Friends").tag(true)
                }
                .pickerStyle(.segmented)
                Menu {
                    Button("Newest first") { store.perform { try store.change { $0.preferences.chronological = true } } }
                    Button("Most reacted") { store.perform { try store.change { $0.preferences.chronological = false } } }
                } label: { AssetIcon("sort", size: 18).frame(minWidth: 44, minHeight: 40) }
                    .accessibilityLabel("Feed order")
            }
            SectionStatus(section: section)
            if posts.isEmpty && !store.awaiting(section) {
                KindredEmpty(title: "Your feed is quiet", detail: "Follow someone or write a post to get started.", icon: "starhome")
            }
            ForEach(posts.prefix(limit)) { PostCard(post: $0) }
            if posts.count > limit { Button("Show more posts") { limit += 20 }.buttonStyle(.bordered) }
            else { LoadMore(section: section, title: "Show more posts") { limit += 30 } }
        }
        .connected(to: section)
        .navigationTitle("Kindredly")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                NavigationLink(value: KindredRoute.search) { AssetIcon("searchwavy").frame(minWidth: 40, minHeight: 44) }.accessibilityLabel("Search")
                NavigationLink(value: KindredRoute.activity) { AssetIcon("bellfill").frame(minWidth: 40, minHeight: 44) }.accessibilityLabel("Notifications")
            }
        }
        .sheet(item: $composer) { Composer(request: $0) }
        .refreshable { await store.sync(); await store.refresh(section) }
    }
}

enum ExploreCategory: String, CaseIterable {
    case posts = "Posts", people = "People", topics = "Topics", communities = "Communities"
}

struct ExploreScreen: View {
    @Environment(KindredStore.self) private var store
    @State private var category: ExploreCategory = .posts

    var body: some View {
        PageContent {
            Text("Explore").font(.system(.largeTitle, design: .serif, weight: .semibold)).accessibilityAddTraits(.isHeader)
            NavigationLink(value: KindredRoute.search) {
                HStack { AssetLabel("Search Kindredly", "searchwavy"); Spacer(); AssetIcon("chevright", size: 14) }
                    .foregroundStyle(.secondary).kindredCard(padding: 13)
            }.buttonStyle(.plain)
            categoryPicker($category)
            DiscoveryResults(category: category, query: "", discovery: true)
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SearchScreen: View {
    @State private var query = ""
    @State private var category: ExploreCategory = .posts
    @State private var date: SearchDate = .anytime
    @State private var submitted = ""

    var body: some View {
        PageContent {
            SearchField(prompt: "Search Kindredly", text: $query)
            categoryPicker($category)
            if category == .posts {
                Picker("Date", selection: $date) {
                    ForEach(SearchDate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu)
            }
            if query.cleaned.isEmpty {
                KindredEmpty(title: "What are you looking for?", detail: "Search for a name, a phrase, or a hashtag.", icon: "searchwavy")
            } else {
                DiscoveryResults(category: category, query: query.cleaned, discovery: false, date: date, submitted: submitted)
            }
        }.navigationTitle("Search").navigationBarTitleDisplayMode(.inline)
            .task(id: query) {
                // Wait for a pause in typing before asking the server.
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                submitted = query.cleaned
            }
    }
}

private func categoryPicker(_ category: Binding<ExploreCategory>) -> some View {
    ViewThatFits(in: .horizontal) {
        Picker("Results", selection: category) {
            ForEach(ExploreCategory.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
        Picker("Results", selection: category) {
            ForEach(ExploreCategory.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.menu)
    }
}

enum SearchDate: String, CaseIterable {
    case anytime = "Any time", week = "Past week", month = "Past month"

    /// The start of a day, so the same choice keeps identifying the same search.
    var since: Date? {
        let days = self == .week ? -7 : -30
        return self == .anytime ? nil : Calendar.current.date(byAdding: .day, value: days, to: Calendar.current.startOfDay(for: Date()))
    }

    func permits(_ date: Date) -> Bool {
        switch self {
        case .anytime: return true
        case .week: return date >= Date().addingTimeInterval(-604_800)
        case .month: return date >= Date().addingTimeInterval(-2_592_000)
        }
    }
}

private struct DiscoveryResults: View {
    @Environment(KindredStore.self) private var store
    let category: ExploreCategory
    let query: String
    let discovery: Bool
    var date: SearchDate = .anytime
    var submitted = ""
    @State private var limit = 20

    private var section: RemoteSection? {
        guard discovery else { return submitted.isEmpty ? nil : .search(submitted, since: date.since) }
        switch category {
        case .posts, .topics: return .explore
        case .people: return .people("")
        case .communities: return .communities("")
        }
    }

    /// The server's matches, which can include results that don't contain the exact phrase.
    private var found: SectionResults? {
        guard !discovery, let section, let connected = store.connected, connected.state(section).loaded else { return nil }
        return connected.state(section).results
    }

    private func matches(_ text: String) -> Bool {
        query.isEmpty || text.searchKey.contains(query.searchKey.trimmingCharacters(in: CharacterSet(charactersIn: "@#")))
    }

    private func eligible(_ post: Post) -> Bool {
        store.canRead(post) && !post.pendingApproval && !store.workspace.mutes.contains(post.author) && date.permits(post.createdAt) &&
            (!discovery || (post.scope == nil && post.audience == .everyone && !hidden(Target(.post, post.id))))
    }

    private func hidden(_ target: Target) -> Bool {
        discovery && store.workspace.preferences.hiddenSuggestions.contains(target)
    }

    var body: some View {
        Group {
            if let section { SectionStatus(section: section) }
            switch category {
            case .posts:
                let posts = store.workspace.posts.filter { eligible($0) && (found?.posts.contains($0.id) == true
                    || matches($0.title + " " + $0.document.plainText + " " + $0.tags.joined(separator: " ")))
                }.sorted { $0.createdAt > $1.createdAt }
                if posts.isEmpty { empty }
                ForEach(posts.prefix(limit)) { PostCard(post: $0) }
                more(posts.count)
            case .people:
                let people = store.workspace.people.filter {
                    $0.id != store.me && !store.workspace.blocks.contains($0.id) && !store.workspace.mutes.contains($0.id) &&
                    !$0.handle.isEmpty && !hidden(Target(.person, $0.id)) &&
                    (found?.people.contains($0.id) == true || matches("\($0.name) \($0.handle)"))
                }.sorted {
                    if discovery {
                        let lhs = Set($0.interests).intersection(store.profile.interests).count
                        let rhs = Set($1.interests).intersection(store.profile.interests).count
                        if lhs != rhs { return lhs > rhs }
                    }
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                if people.isEmpty { empty }
                else if discovery { Text("People with shared interests appear first.").font(.footnote).foregroundStyle(.secondary) }
                ForEach(people.prefix(limit)) { person in PersonRow(person: person, discovery: discovery).kindredCard(padding: 11) }
                more(people.count)
            case .topics:
                let tags = Set(store.workspace.posts.filter {
                    $0.scope == nil && $0.audience == .everyone && store.canRead($0) && !store.workspace.mutes.contains($0.author)
                }.flatMap { $0.tags + $0.document.plainText.kindredTags }).union(store.workspace.topics ?? []).filter(matches).sorted()
                if tags.isEmpty { empty }
                ForEach(tags.prefix(limit), id: \.self) { tag in
                    NavigationLink(value: KindredRoute.topic(tag)) { AssetLabel("#" + tag, "hashtag").kindredCard(padding: 12) }.buttonStyle(.plain)
                }
                more(tags.count)
            case .communities:
                let spaces = store.workspace.communities.filter {
                    ($0.isPublic || (!discovery && $0.member(store.me) != nil)) &&
                        !hidden(Target(.community, $0.id)) && matches("\($0.name) \($0.about)")
                }
                if spaces.isEmpty { empty }
                ForEach(spaces.prefix(limit)) { CommunityRow(community: $0, showHide: discovery) }
                more(spaces.count)
            }
        }
        .onChange(of: query) { _, _ in limit = 20 }
        .connected(to: section)
    }

    @ViewBuilder
    private var empty: some View {
        if section.map({ !store.awaiting($0) }) ?? (store.connected == nil) {
            KindredEmpty(title: "Nothing to show here yet", detail: discovery ? "New results will appear here as Kindredly grows." : "Try a different search or date range.", icon: "docssearch")
        }
    }

    @ViewBuilder private func more(_ count: Int) -> some View {
        if count > limit { Button("Show more results") { limit += 20 }.buttonStyle(.bordered) }
        else if let section { LoadMore(section: section, title: "Show more results") { limit += 30 } }
    }
}

struct TopicScreen: View {
    @Environment(KindredStore.self) private var store
    let topic: String

    var body: some View {
        PageContent {
            let posts = store.workspace.posts.filter {
                $0.scope == nil && $0.audience == .everyone && store.canRead($0) &&
                    ($0.tags + $0.document.plainText.kindredTags).contains(topic) && !store.workspace.mutes.contains($0.author)
            }.sorted { $0.createdAt > $1.createdAt }
            SectionStatus(section: .topic(topic))
            if posts.isEmpty && !store.awaiting(.topic(topic)) { KindredEmpty(title: "No posts for this topic", detail: "Public posts with this hashtag appear here.", icon: "hashtag") }
            ForEach(posts) { PostCard(post: $0) }
            LoadMore(section: .topic(topic))
        }.navigationTitle("#" + topic).navigationBarTitleDisplayMode(.inline)
            .connected(to: .topic(topic))
            .refreshable { await store.refresh(.topic(topic)) }
    }
}

struct PersonRow: View {
    @Environment(KindredStore.self) private var store
    let person: Person
    var discovery = false

    var body: some View {
        HStack(spacing: 10) {
            NavigationLink(value: KindredRoute.person(person.id)) {
                HStack(spacing: 10) {
                    KindredAvatar(person)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(person.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text("@" + person.handle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.buttonStyle(.plain)
            Spacer(minLength: 6)
            if discovery {
                Button(store.follows(person.id) ? "Following" : store.workspace.edges.contains(where: {
                    $0.kind == .follow && $0.from == store.me && $0.to == person.id && !$0.accepted
                }) ? "Requested" : "Follow") {
                    store.perform { try store.toggleFollow(person.id) }
                }.buttonStyle(.bordered).font(.caption)
                Menu {
                    Button("Hide suggestion") {
                        store.perform { try store.change { $0.preferences.hiddenSuggestions.insert(Target(.person, person.id)) } }
                    }
                } label: { AssetIcon("menumore", size: 16).frame(minWidth: 36, minHeight: 44) }
                    .accessibilityLabel("Suggestion actions")
            }
        }
    }
}
