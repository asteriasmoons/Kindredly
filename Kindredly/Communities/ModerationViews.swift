import SwiftUI

struct ModerationScreen: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    @State private var filter: ReportStatus = .open
    @State private var selectedReport: SafetyReport?
    @State private var enforcement: Person?

    var body: some View {
        PageContent {
            if let community = store.workspace.community(id), community.allows(.moderate, user: store.me) {
                SectionStatus(section: .moderation(id))
                HStack {
                    NavigationLink("Audit history") { AuditScreen(id: id) }.buttonStyle(.bordered)
                    NavigationLink("Insights") { CommunityInsights(id: id) }.buttonStyle(.bordered)
                }
                requests(community)
                approvals(community)
                SectionHeading("Reports")
                Picker("Report status", selection: $filter) {
                    ForEach(ReportStatus.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                let reports = store.workspace.reports.filter { $0.community == id && $0.status == filter }.sorted { $0.createdAt > $1.createdAt }
                if reports.isEmpty {
                    KindredEmpty(title: "No \(filter.rawValue.lowercased()) cases", detail: "Reports for this community will appear here.", icon: "loveflag")
                }
                ForEach(reports) { report in
                    Button { selectedReport = report } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(report.reason.rawValue).font(.headline)
                                Text(report.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            AssetIcon("chevright", size: 15)
                        }.contentShape(Rectangle()).kindredCard(padding: 12)
                    }.buttonStyle(.plain)
                }
                let restricted = community.members.filter { $0.banned || ($0.timeoutUntil.map { $0 > Date() } ?? false) }
                if !restricted.isEmpty {
                    SectionHeading("Restricted members")
                    ForEach(restricted) { membership in
                        if let person = store.workspace.person(membership.id) {
                            Button { enforcement = person } label: {
                                HStack {
                                    Text(person.name)
                                    Spacer()
                                    Text(membership.banned ? "Banned" : "Timed out").font(.caption).foregroundStyle(.secondary)
                                }.kindredCard(padding: 12)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            } else {
                KindredEmpty(title: "Moderation unavailable", detail: "Your current role does not have moderation access.", icon: "starshield")
            }
        }
        .navigationTitle("Moderation")
        .navigationBarTitleDisplayMode(.inline)
        .connected(to: .moderation(id))
        .refreshable { await store.refresh(.moderation(id)) }
        .sheet(item: $selectedReport) { CaseDetail(reportID: $0.id, communityID: id) }
        .sheet(item: $enforcement) { MemberEnforcement(community: id, person: $0) }
    }

    @ViewBuilder
    private func requests(_ community: Community) -> some View {
        if !community.joinRequests.isEmpty {
            SectionHeading("Membership requests")
            ForEach(community.joinRequests.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { member in
                if let person = store.workspace.person(member) {
                    VStack(alignment: .leading, spacing: 9) {
                        PersonRow(person: person)
                        HStack {
                            Button("Approve") { store.perform { try store.answerJoin(community.id, user: member, approve: true) } }.buttonStyle(.borderedProminent)
                            Button("Decline") { store.perform { try store.answerJoin(community.id, user: member, approve: false) } }.buttonStyle(.bordered)
                        }
                    }.kindredCard(padding: 12)
                }
            }
        }
    }

    @ViewBuilder
    private func approvals(_ community: Community) -> some View {
        let posts = store.workspace.posts.filter { $0.scope?.community == id && $0.pendingApproval && store.canRead($0) }
        let messages = store.workspace.messages.filter {
            guard case let .channel(scope) = $0.space else { return false }
            return scope.community == id && $0.pendingApproval && !$0.deleted && store.canReadMessage($0)
        }
        if !posts.isEmpty || !messages.isEmpty {
            SectionHeading("Awaiting approval")
            ForEach(posts) { PostCard(post: $0) }
            ForEach(messages) { message in
                VStack(alignment: .leading, spacing: 9) {
                    Text(store.workspace.person(message.author)?.name ?? "Member").font(.headline)
                    BlockRenderer(document: message.document)
                    HStack {
                        Button("Approve message") {
                            store.perform {
                                guard store.canModerate(message.space) else { throw KindredError("You cannot review this message.") }
                                try store.change { data in
                                    guard let index = data.messages.firstIndex(where: { $0.id == message.id && !$0.deleted && $0.pendingApproval }),
                                          let space = data.communities.firstIndex(where: { $0.id == id }) else {
                                        throw KindredError("The message was already handled.")
                                    }
                                    data.messages[index].pendingApproval = false
                                    data.communities[space].audit.append(CommunityAudit(actor: store.me, action: "Approved message", detail: message.id.uuidString))
                                }
                            }
                        }.buttonStyle(.borderedProminent)
                        Button("Reject", role: .destructive) { store.perform { try store.removeMessage(message) } }.buttonStyle(.bordered)
                    }
                }.kindredCard()
            }
        }
    }
}

private struct CaseDetail: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let reportID: UUID
    let communityID: UUID
    @State private var requestedStatus: ReportStatus?
    @State private var enforcement: Person?

    var body: some View {
        NavigationStack {
            PageContent {
                if let space = store.workspace.community(communityID), space.allows(.moderate, user: store.me),
                   let report = store.workspace.reports.first(where: { $0.id == reportID && $0.community == communityID }) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeading(report.reason.rawValue)
                        Text(report.status.rawValue).font(.caption.weight(.semibold)).foregroundStyle(.tint)
                        if !report.notes.isEmpty { Text(report.notes).textSelection(.enabled) }
                        Text(report.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                    }.kindredCard()
                    context(report)
                    if report.status == .open {
                        ViewThatFits(in: .horizontal) {
                            HStack { actions(report) }.fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading) { actions(report) }
                        }
                    }
                } else {
                    KindredEmpty(title: "Case unavailable", detail: "Review access or the report status may have changed.", icon: "loveflag")
                }
            }
            .navigationTitle("Moderation case")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { kindredClose { dismiss() } }
            .sheet(item: $enforcement) { MemberEnforcement(community: communityID, person: $0) }
            .confirmationDialog("Close this case?", isPresented: Binding(get: { requestedStatus != nil }, set: { if !$0 { requestedStatus = nil } })) {
                Button(requestedStatus == .resolved ? "Resolve" : "Dismiss case") {
                    guard let status = requestedStatus, let report = store.workspace.reports.first(where: { $0.id == reportID }) else { return }
                    store.perform { try store.resolveReport(report, status: status) }
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ report: SafetyReport) -> some View {
        Button("Resolve") { requestedStatus = .resolved }.buttonStyle(.borderedProminent)
        Button("Dismiss case") { requestedStatus = .dismissed }.buttonStyle(.bordered)
        if let person = author(report.target), person.id != store.me {
            Button("Moderate member") { enforcement = person }.buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func context(_ report: SafetyReport) -> some View {
        if report.target.kind == .post, let post = store.workspace.post(report.target.id), store.canRead(post) {
            PostCard(post: post, detailed: true)
        } else if [.message, .channelMessage].contains(report.target.kind),
                  let message = store.workspace.messages.first(where: { $0.id == report.target.id && !$0.deleted && store.canReadMessage($0) }) {
            BlockRenderer(document: message.document).kindredCard()
        } else if report.target.kind == .comment,
                  let comment = store.workspace.comments.first(where: { $0.id == report.target.id && !$0.deleted }),
                  store.canSee(report.target) {
            Text(comment.text).kindredCard().textSelection(.enabled)
        } else if report.target.kind == .community, let community = store.workspace.community(report.target.id) {
            Text(community.name).kindredCard()
        } else {
            Text("Reported content is unavailable.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func author(_ target: Target) -> Person? {
        let id: UUID?
        switch target.kind {
        case .person: id = target.id
        case .post: id = store.workspace.post(target.id)?.author
        case .comment: id = store.workspace.comments.first(where: { $0.id == target.id })?.author
        case .message, .channelMessage: id = store.workspace.messages.first(where: { $0.id == target.id })?.author
        default: id = nil
        }
        return id.flatMap(store.workspace.person)
    }
}

struct AuditScreen: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    @State private var filter = ""

    var body: some View {
        PageContent {
            if let community = store.workspace.community(id), community.allows(.moderate, user: store.me) {
                SearchField(prompt: "Filter actions", text: $filter)
                let events = community.audit.filter { filter.isEmpty || $0.action.searchKey.contains(filter.searchKey) }.reversed()
                if events.isEmpty {
                    KindredEmpty(title: "No audit events found", detail: "Administrative actions will appear here.", icon: "docshistory")
                }
                ForEach(events) { event in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(event.action).font(.headline)
                        Text(store.workspace.person(event.actor)?.name ?? "Former member").font(.subheadline)
                        if !event.detail.isEmpty { Text(event.detail).font(.caption).textSelection(.enabled) }
                        Text(event.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }.kindredCard(padding: 12)
                }
            }
        }.navigationTitle("Audit history")
            .connected(to: .moderation(id))
    }
}

struct CommunityInsights: View {
    @Environment(KindredStore.self) private var store
    let id: UUID
    @State private var days = 7

    var body: some View {
        PageContent {
            if let community = store.workspace.community(id), community.allows(.moderate, user: store.me) {
                Picker("Time period", selection: $days) {
                    Text("Last 7 days").tag(7)
                    Text("Last 30 days").tag(30)
                    Text("Last 90 days").tag(90)
                }.pickerStyle(.menu)
                if store.connected != nil {
                    SectionStatus(section: .insights(id, days: days))
                    if let report = store.connected?.insights[id], report.days == days {
                        if report.available { aggregates(report) } else { tooFew }
                    }
                } else if community.members.filter({ !$0.banned }).count < 3 {
                    tooFew
                } else {
                    let start = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? .distantPast
                    let posts = store.workspace.posts.filter { $0.scope?.community == id && $0.createdAt >= start && !$0.pendingApproval && store.canRead($0) }
                    let ids = Set(posts.map(\.id))
                    let messages = store.workspace.messages.filter {
                        guard case let .channel(scope) = $0.space else { return false }
                        return scope.community == id && !$0.pendingApproval && !$0.deleted && $0.createdAt >= start && store.canReadMessage($0)
                    }
                    let members = community.members.filter { !$0.banned }
                    VStack(spacing: 13) {
                        LabeledContent("Members", value: "\(members.count)")
                        LabeledContent("New members", value: "\(members.filter { $0.joined >= start }.count)")
                        LabeledContent("Active contributors", value: "\(Set(posts.map(\.author) + messages.map(\.author)).count)")
                        LabeledContent("Posts", value: "\(posts.count)")
                        LabeledContent("Messages", value: "\(messages.count)")
                        LabeledContent("Replies", value: "\(store.workspace.comments.filter { ids.contains($0.post) && !$0.deleted && !store.workspace.blocks.contains($0.author) }.count)")
                    }.kindredCard()
                }
            }
        }.navigationTitle("Insights")
            .connected(to: .insights(id, days: days))
    }

    private var tooFew: some View {
        KindredEmpty(title: "Too few members for insights", detail: "Aggregate activity becomes available as the community grows.", icon: "chartcircle")
    }

    private func aggregates(_ report: InsightReport) -> some View {
        VStack(spacing: 13) {
            LabeledContent("Members", value: "\(report.members)")
            LabeledContent("New members", value: "\(report.newMembers ?? 0)")
            LabeledContent("Active contributors", value: "\(report.contributors ?? 0)")
            LabeledContent("Posts", value: "\(report.posts ?? 0)")
            LabeledContent("Messages", value: "\(report.messages ?? 0)")
            LabeledContent("Replies", value: "\(report.replies ?? 0)")
        }.kindredCard()
    }
}
