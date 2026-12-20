import Foundation

enum PreviewWorkspace {
    static func make() -> Workspace {
        let owner = Person(name: "Asteria Moon", handle: "asteriamoon", bio: "Here for good stories and good company.",
                           interests: ["slow living", "design", "journaling"], avatar: "love-2", palette: .rose)
        let june = Person(name: "June Park", handle: "junebug", bio: "Tiny drawings, large mugs of tea.",
                          interests: ["illustration", "journaling"], avatar: "happy-3", palette: .moss, badges: ["Artist"])
        let theo = Person(name: "Theo Rivera", handle: "theomakes", bio: "Making things with my hands.",
                          interests: ["design", "pottery"], avatar: "smile-4", palette: .tide)
        let imani = Person(name: "Imani Brooks", handle: "imaninotes", bio: "Plant person and perpetual reader.",
                           interests: ["books", "plants"], avatar: "cool", palette: .lilac)
        let noa = Person(name: "Noa Bell", handle: "noabell", bio: "Collecting songs for the long way home.",
                         interests: ["music", "photography"], avatar: "smile-3", palette: .honey)
        var data = Workspace(account: owner.id, onboardingComplete: true, people: [owner, june, theo, imani, noa])
        data.edges = [
            SocialEdge(id: UUID(), from: owner.id, to: june.id, kind: .follow, accepted: true),
            SocialEdge(id: UUID(), from: owner.id, to: theo.id, kind: .friend, accepted: true),
            SocialEdge(id: UUID(), from: imani.id, to: owner.id, kind: .friend, accepted: false)
        ]
        let first = Post(id: UUID(), author: june.id, scope: nil, title: "A small ritual for slow mornings",
                         document: BlockDocument(text: "I started leaving my sketchbook open on the kitchen table. One cup of tea, one little drawing, and the day feels a bit more like mine. What’s a small thing that makes your mornings feel like yours?"),
                         audience: .everyone, tags: ["slowliving", "sketchbook"], createdAt: Date().addingTimeInterval(-1320))
        let second = Post(id: UUID(), author: theo.id, scope: nil, title: "",
                          document: BlockDocument(text: "First batch of mugs out of the kiln today. Half of them lean a little. They’re absolutely the ones I’m keeping. #pottery"),
                          audience: .everyone, createdAt: Date().addingTimeInterval(-10_800))
        let third = Post(id: UUID(), author: imani.id, scope: nil, title: "The quiet shelf",
                         document: BlockDocument(text: "Looking for books where the setting feels like another character. Bonus points for an old house or an unruly garden. #books"),
                         audience: .everyone, createdAt: Date().addingTimeInterval(-18_000))
        data.posts = [first, second, third]
        data.comments = [Comment(post: first.id, parent: nil, author: theo.id, text: "Opening a window before I open my phone. It makes a difference on grey mornings.")]
        data.reactions = [Reaction(target: Target(.post, first.id), user: theo.id, emoji: "💛"),
                          Reaction(target: Target(.post, first.id), user: imani.id, emoji: "💛"),
                          Reaction(target: Target(.post, second.id), user: june.id, emoji: "✨")]
        data.saved = [first.id]
        data.collections = [BookmarkCollection(name: "Slow mornings", posts: [first.id])]
        let gathering = ChannelCategory(name: "Gather")
        let create = ChannelCategory(name: "Make & share")
        var channelList = [
            CommunityChannel(name: "welcome", kind: .announcements, category: gathering.id, topic: "News and updates from the studio."),
            CommunityChannel(name: "the-table", kind: .text, category: gathering.id, topic: "Pull up a chair and say hello."),
            CommunityChannel(name: "ideas", kind: .forum, category: gathering.id),
            CommunityChannel(name: "calendar", kind: .events, category: gathering.id),
            CommunityChannel(name: "studio-fm", kind: .voice, category: gathering.id),
            CommunityChannel(name: "guest-talks", kind: .stage, category: gathering.id),
            CommunityChannel(name: "work-in-progress", kind: .feed, category: create.id),
            CommunityChannel(name: "photo-wall", kind: .gallery, category: create.id),
            CommunityChannel(name: "field-notes", kind: .resources, category: create.id),
            CommunityChannel(name: "take-a-vote", kind: .polls, category: create.id),
            CommunityChannel(name: "finished-pieces", kind: .showcase, category: create.id)
        ]
        channelList[2].topic = "Bring a question, share an idea, or start a discussion."
        let studio = Community(owner: owner.id, name: "The Little Studio", about: "A place for curious makers, unfinished work, and the joy of practicing together.",
                               icon: "starwindow", palette: .lilac, rules: "Be generous with feedback. Share your own work or credit the original maker.",
                               members: [owner, june, theo, imani].map { CommunityMember(id: $0.id, acceptedRules: 1) },
                               roles: [CommunityRole(name: "Steward", permissions: [.moderate, .invite, .official])],
                               categories: [gathering, create], channels: channelList)
        let garden = Community(owner: imani.id, name: "The Secret Garden", about: "Plant swaps, windowsill gardening, and celebrations of new leaves.",
                               icon: "sunflower", palette: .moss, approvalRequired: false,
                               rules: "Keep advice kind and meet locally in public places for any swaps.",
                               members: [CommunityMember(id: imani.id, acceptedRules: 1)],
                               channels: [CommunityChannel(name: "greenhouse", kind: .text)])
        let bookClub = Community(owner: noa.id, name: "Dog-Eared Pages", about: "A quiet reading group with very loud feelings about endings.",
                                 icon: "openlovebook", palette: .honey, approvalRequired: false,
                                 rules: "Label spoilers and read at your own pace.",
                                 members: [CommunityMember(id: noa.id, acceptedRules: 1)],
                                 channels: [CommunityChannel(name: "reading-room", kind: .forum)])
        data.communities = [studio, garden, bookClub]
        let chat = Conversation(owner: theo.id, participants: [theo.id, owner.id], isGroup: false)
        let request = Conversation(owner: imani.id, participants: [imani.id, owner.id], isGroup: false, requestedBy: imani.id)
        data.conversations = [chat, request]
        data.messages = [
            ChatMessage(space: .direct(chat.id), author: theo.id, document: BlockDocument(text: "I saved you the lilac mug from today’s batch. Want a photo when it cools?")),
            ChatMessage(space: .direct(request.id), author: imani.id, document: BlockDocument(text: "Hi! June said you might have a recommendation for a good reading journal.")),
            ChatMessage(space: .channel(PostScope(community: studio.id, channel: channelList[1].id)), author: june.id,
                        document: BlockDocument(text: "What are you making this week? I’m finally binding those little sketchbooks."))
        ]
        data.posts.append(Post(id: UUID(), author: owner.id, scope: PostScope(community: studio.id, channel: channelList[0].id),
                               title: "Welcome to the studio", document: BlockDocument(text: "Make yourself at home. Share what you’re working on, ask another maker a question, or join our next open table."),
                               audience: .everyone, pinned: true))
        data.posts.append(Post(id: UUID(), author: owner.id, scope: PostScope(community: studio.id, channel: channelList[3].id),
                               title: "Open studio hour", document: BlockDocument(text: "Bring a project and work alongside the studio for an hour."),
                               audience: .everyone, eventStart: Date().addingTimeInterval(259_200), eventZone: TimeZone.current.identifier))
        data.addActivity(for: owner.id, actor: imani.id, .social, "sent you a friend request", target: Target(.person, imani.id))
        data.addActivity(for: owner.id, actor: theo.id, .messages, "sent you a message", target: Target(.conversation, chat.id))
        return data
    }
}
