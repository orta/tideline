import AppKit
import SwiftUI

/// Renders the panel offscreen with sample data, for checking the layout without a daemon.
@MainActor
enum Snapshot {
  /// The panel. With `setup`, GitHub has no token yet, so the setup row shows.
  static func render(to path: String, dark: Bool, setup: Bool = false) {
    let model = AppModel(
      preview: sampleFloating, kept: sampleKept, status: sampleStatus(connected: !setup))
    let view = LineView(model: model)
      .background(Color(nsColor: .windowBackgroundColor))
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .padding(1)
    write(view, to: path, dark: dark)
  }

  /// The Settings window. Before anything is connected it opens on GitHub's setup; connected, on
  /// Signal mid-choice. With `slack`, `discord` or `imessage`, that pane mid-choice. `pane`
  /// ("general", "tide" or a current's id) picks another.
  static func renderSettings(
    to path: String, dark: Bool, connected: Bool, slack: Bool = false, discord: Bool = false,
    imessage: Bool = false, pane: String? = nil
  ) {
    let nav = SettingsNavigation()
    let model: AppModel
    if slack {
      model = sampleSlackModel()
      nav.pane = .current("slack")
    } else if discord {
      model = sampleDiscordModel()
      nav.pane = .current("discord")
    } else if imessage {
      model = AppModel(preview: [], kept: [], status: sampleStatus(connected: true))
      nav.pane = .current("imessage")
      model.chosenIMessageChats = ["m1", "m4"]
      model.priorityIMessageChats = ["m1"]
      model.choosingIMessageChats = true
      let day: TimeInterval = 86_400
      model.iMessageChats = .loaded([
        IMessageChat(id: "m1", name: "Alex Example", isGroup: false, isNoteToSelf: false, textService: nil, activeAt: Date().addingTimeInterval(-300)),
        IMessageChat(id: "m2", name: "Sam, Priya and 2 others", isGroup: true, isNoteToSelf: false, textService: nil, activeAt: Date().addingTimeInterval(-day / 4)),
        IMessageChat(id: "m3", name: "+44 7700 900123", isGroup: false, isNoteToSelf: false, textService: "SMS", activeAt: Date().addingTimeInterval(-day / 2)),
        IMessageChat(id: "m4", name: "Note to Self", isGroup: false, isNoteToSelf: true, textService: nil, activeAt: Date().addingTimeInterval(-day * 2)),
      ])
    } else {
      model = AppModel(preview: [], kept: [], status: sampleStatus(connected: connected))
      model.chosenSignalChats = connected ? ["s1", "s3"] : []
      model.prioritySignalChats = connected ? ["s1"] : []
      nav.pane = .current(connected ? "signal" : "github")
      if connected {
        // Mid-choice, so the chooser's layout shows too.
        model.choosingSignalChats = true
        let day: TimeInterval = 86_400
        model.signalChats = .loaded([
          SignalChat(id: "s1", name: "Alex Example", isGroup: false, isNoteToSelf: false, activeAt: Date().addingTimeInterval(-600)),
          SignalChat(id: "s2", name: "Climbing crew", isGroup: true, isNoteToSelf: false, activeAt: Date().addingTimeInterval(-day / 3)),
          SignalChat(id: "s3", name: "Note to Self", isGroup: false, isNoteToSelf: true, activeAt: Date().addingTimeInterval(-day)),
        ])
      }
    }
    model.ghPath = "/opt/homebrew/bin/gh"
    if !imessage {
      // Not this Mac's own choices: the sample shouldn't depend on who renders it.
      model.chosenIMessageChats = []
      model.priorityIMessageChats = []
    }
    model.iMessageAccess = .allowed
    if !slack {
      // Not this Mac's own choices: the sample shouldn't depend on who renders it.
      model.chosenSlackWorkspaces = connected ? ["TACME"] : []
      model.slackChannels = SlackChannelsFile(json: [
        "workspaces": ["TACME": ["name": "Acme", "channels": [["id": "C1", "name": "#eng-platform"]]]]
      ])
    }
    if !discord {
      model.chosenDiscordServers = []
      model.discordChannels = DiscordChannelsFile(json: [:])
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    model.gitFolders =
      connected
      ? [GitFolder(path: home + "/dev", repos: 144), GitFolder(path: home + "/Work", repos: 0)]
      : []
    switch pane {
    case nil: break
    case "general": nav.pane = .general
    case "tide": nav.pane = .tide
    case let id?: nav.pane = .current(id)
    }
    writeWindow(SettingsController.makeWindow(model: model, nav: nav), to: path, dark: dark)
  }

  /// Scouring the tides, fully open, on a 1512×982 screen with painted stand-in windows. With
  /// `select`, the first item's card is open; with `noCapture`, windows float as icons as they do
  /// without Screen Recording permission.
  static func renderScour(
    to path: String, select: Bool, query: String?, noCapture: Bool, progress: Double = 1
  ) {
    let size = CGSize(width: 1512, height: 982)
    let items = sampleScourItems
    let model = AppModel(preview: items, kept: [], status: sampleStatus(connected: true))
    let shore = Shore(
      backdrop: nil, flotsam: sampleFlotsam(capture: !noCapture), canCapture: !noCapture)
    let scour = ScourModel(
      shore: shore, size: size, stillTime: 7.3, stillProgress: progress,
      context: { _ in throw RPCError("no daemon in snapshots") })
    let placements = scour.placements(for: items)
    if select, let first = placements.first {
      scour.preload(
        ItemContext(
          id: first.id, notes: "Sam wants this reviewed before Friday's release.",
          evidence: [
            EvidenceEntry(
              id: "o1", current: "slack", kind: "mention",
              summary: "Thread in #eng-platform, Sam: could someone look at the webhook retry PR before Friday?",
              occurredAt: ago(hours: 5), url: "https://example.com", place: "Thread in #eng-platform",
              messages: [
                EvidenceMessage(from: "Sam", at: ago(hours: 5.2), text: "Webhook retries are hammering the billing API again"),
                EvidenceMessage(from: "Priya", at: ago(hours: 5.1), text: "Backoff PR is up, it just needs a review"),
                EvidenceMessage(from: "Sam", at: ago(hours: 5), text: "@you could you look at it before Friday's release?"),
              ], more: 0, addedAt: ago(hours: 4.9)),
            EvidenceEntry(
              id: "o2", current: "github", kind: "review_requested",
              summary: "review_requested: Retry backoff for webhooks (acme/app#412)",
              occurredAt: ago(hours: 3), url: "https://example.com", place: "acme/app#412",
              messages: [EvidenceMessage(from: "priya", at: nil, text: "Rebased on main, CI should be green now")],
              more: 0, addedAt: ago(hours: 2.9)),
          ], evidenceCount: 2, createdAt: ago(hours: 4.9),
          origin: ItemOrigin(at: ago(hours: 4.9), observationCount: 6, backend: "claude-cli", model: nil),
          events: [ItemEvent(kind: "merged", at: ago(hours: 2.9), title: "Look at Priya's webhook PR")]),
        selecting: first)
    }
    if let query { scour.query = query }
    write(ScourView(model: model, scour: scour), to: path, dark: true)
  }

  /// `count` sample items: the twenty below, then variations on them.
  static func scourItems(_ count: Int) -> [LineItem] {
    let base = sampleScourItems
    return (0..<count).map { i in
      let b = base[i % base.count]
      guard i >= base.count else { return b }
      return LineItem(
        id: "x\(i)", alias: 100 + i, title: "\(b.title) (\(i / base.count + 1))", status: b.status,
        importance: b.importance, visibility: (b.visibility ?? 0.3) * 0.7, lastActivity: b.lastActivity,
        people: b.people, url: b.url, source: b.source, labels: b.labels)
    }
  }

  private static var sampleScourItems: [LineItem] {
    let rows: [(String, Double, String, [(String, String)])] = [
      ("Review acme/app#412: retry backoff for webhooks", 0.92, "github", [("Sam", "requester")]),
      ("Respond to review comments on acme/app#398", 0.78, "github", [("Sam", "requester")]),
      ("Reply to Priya about the Q3 roadmap doc", 0.71, "slack", [("Priya", "requester")]),
      ("Draft the incident write-up for Tuesday's outage", 0.66, "slack",
       [("Sam", "stakeholder"), ("Priya", "stakeholder")]),
      ("Send Sam the onboarding checklist", 0.6, "slack", [("Sam", "requester")]),
      ("Fix failing CI on acme/app#409", 0.55, "github", []),
      ("Answer Alex about Saturday climbing", 0.5, "signal", [("Alex", "requester")]),
      ("Update the on-call rota for January", 0.48, "slack", [("Sam", "stakeholder")]),
      ("Sign the lease renewal", 0.45, "jmap", []),
      ("Book the offsite venue for March", 0.4, "jmap", [("Priya", "stakeholder")]),
      ("Check in on the design review for search", 0.35, "slack", [("Priya", "requester")]),
      ("Review acme/infra#88: bump Postgres to 17", 0.32, "github", [("Lee", "requester")]),
      ("Share slides from the planning meeting", 0.3, "slack", [("Jordan", "should_tell")]),
      ("Bring the camping stove back to Alex", 0.27, "signal", [("Alex", "should_tell")]),
      ("Look at the flaky upload test", 0.25, "github", [("Lee", "stakeholder")]),
      ("Approve Lee's expense report", 0.22, "jmap", [("Lee", "requester")]),
      ("Pick up the parcel from the post office", 0.18, "signal", []),
      ("Follow up with Jordan on the vendor contract", 0.12, "jmap", [("Jordan", "waiting_on")]),
      ("Reply to the recruiter", 0.1, "jmap", []),
      ("Merge the docs typo fix", 0.08, "github", []),
    ]
    return rows.enumerated().map { i, row in
      LineItem(
        id: "s\(i)", alias: 10 + i, title: row.0, status: "floating", importance: min(1, row.1 + 0.1),
        visibility: row.1, lastActivity: ago(hours: Double(i) * 2.5 + 1),
        people: row.3.map { Person(name: $0.0, role: $0.1) }, url: "https://example.com",
        source: row.2, labels: row.2 == "github" ? ["app"] : nil)
    }
  }

  private static func sampleFlotsam(capture: Bool) -> [Flotsam] {
    // Back to front, as WindowCapture gives them.
    let windows: [(String, CGRect, NSColor, Bool)] = [
      ("Notes", CGRect(x: 70, y: 470, width: 380, height: 430), .systemYellow, false),
      ("Mail", CGRect(x: 690, y: 70, width: 740, height: 520), .systemBlue, false),
      ("Terminal", CGRect(x: 1010, y: 560, width: 460, height: 320), .black, true),
      ("Browser", CGRect(x: 380, y: 130, width: 1000, height: 760), .systemTeal, false),
      ("Chat", CGRect(x: 180, y: 300, width: 760, height: 520), .systemPurple, true),
      ("Editor", CGRect(x: 60, y: 50, width: 920, height: 640), .systemIndigo, true),
    ]
    return windows.enumerated().map { i, w in
      Flotsam(
        id: CGWindowID(100 + i * 7), frame: w.1, globalFrame: w.1,
        image: capture ? paintWindow(w.1.size, accent: w.2, dark: w.3) : nil,
        title: capture ? "\(w.0) window" : nil, appName: w.0, pid: 0,
        icon: NSWorkspace.shared.icon(for: .application))
    }
  }

  /// A stand-in window: title bar, traffic lights, a sidebar and some lines of "text".
  private static func paintWindow(_ size: CGSize, accent: NSColor, dark: Bool) -> CGImage? {
    let w = Int(size.width)
    let h = Int(size.height)
    guard
      let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    let body = dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.97, alpha: 1)
    let bar = dark ? NSColor(white: 0.2, alpha: 1) : NSColor(white: 0.9, alpha: 1)
    let ink = dark ? NSColor(white: 0.55, alpha: 1) : NSColor(white: 0.7, alpha: 1)
    let full = CGRect(x: 0, y: 0, width: w, height: h)
    ctx.addPath(CGPath(roundedRect: full, cornerWidth: 12, cornerHeight: 12, transform: nil))
    ctx.clip()
    ctx.setFillColor(body.cgColor)
    ctx.fill(full)
    ctx.setFillColor(bar.cgColor)
    ctx.fill(CGRect(x: 0, y: h - 30, width: w, height: 30))
    for (i, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
      ctx.setFillColor(color.cgColor)
      ctx.fillEllipse(in: CGRect(x: 12 + i * 20, y: h - 21, width: 12, height: 12))
    }
    ctx.setFillColor(accent.withAlphaComponent(dark ? 0.35 : 0.18).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: min(200, w / 4), height: h - 30))
    var seed: UInt64 = UInt64(w * 31 + h)
    var y = h - 60
    while y > 20 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let length = 0.3 + Double(seed >> 40) / Double(1 << 24) * 0.6
      let x0 = min(200, w / 4) + 24
      ctx.setFillColor((seed % 7 == 0 ? accent : ink).withAlphaComponent(0.8).cgColor)
      ctx.fill(CGRect(x: x0, y: y, width: Int(Double(w - x0 - 30) * length), height: 7))
      y -= 22
    }
    return ctx.makeImage()
  }

  private static func sampleSlackModel() -> AppModel {
    let model = AppModel(preview: [], kept: [], status: sampleStatus(connected: true))
    let now = Date().timeIntervalSince1970
    func conv(
      _ id: String, _ kind: SlackConversation.Kind, _ name: String, yours: Double?, active: Double
    ) -> SlackConversation {
      SlackConversation(
        id: id, kind: kind, name: name, aliases: [SlackConversation.normalize(name)], user: nil,
        isMember: true, isArchived: false, lastActivity: now - active * 3600,
        lastYours: yours.map { now - $0 * 3600 }, cachedMessages: 20)
    }
    let acme = SlackWorkspace(
      id: "TACME", name: "Acme", domain: "acme", url: nil, selfId: nil, people: [:],
      conversations: [
        conv("C1", .channel, "#eng-platform", yours: 2, active: 0.5),
        conv("D1", .im, "Sam Jones", yours: 5, active: 5),
        conv("C2", .privateChannel, "#release-crew", yours: 30, active: 3),
        conv("G1", .mpim, "Priya, Lee", yours: nil, active: 26),
        conv("C3", .channel, "#incidents", yours: nil, active: 50),
      ], messages: [], file: "")
    let side = SlackWorkspace(
      id: "TSIDE", name: "Side Project", domain: "sideproject", url: nil, selfId: nil, people: [:],
      conversations: [], messages: [], file: "")
    model.chosenSlackWorkspaces = ["TACME"]
    model.slackChannels = SlackChannelsFile(json: [
      "workspaces": [
        "TACME": [
          "name": "Acme",
          "channels": [["id": "C1", "name": "#eng-platform", "star": true], ["id": "D1", "name": "@Sam Jones"]],
        ]
      ]
    ])
    model.slackNotes = ["TACME": "Added 2 of 3."]
    model.choosingSlack = true
    model.slackWorkspaces = .loaded([acme, side])
    return model
  }

  private static func sampleDiscordModel() -> AppModel {
    let model = AppModel(preview: [], kept: [], status: sampleStatus(connected: true))
    let now = Date().timeIntervalSince1970
    func channel(
      _ id: String, _ server: String, _ kind: DiscordChannel.Kind, _ name: String?,
      yours: Double?, active: Double, people: [String] = [], preview: String? = nil,
      parentName: String? = nil
    ) -> DiscordChannel {
      DiscordChannel(
        id: id, server: server, kind: kind, name: name, parent: nil, parentName: parentName,
        owner: nil, people: people, lastActivity: now - active * 3600,
        lastYours: yours.map { now - $0 * 3600 }, cachedMessages: 13, fetchedAt: now - active * 3600,
        preview: preview)
    }
    let dms = DiscordServer(
      id: "@me", name: nil,
      channels: [
        channel("101", "@me", .direct, nil, yours: 3, active: 2, people: ["ned"],
          preview: "ned: can you send me the stats by Friday?"),
        channel("102", "@me", .group, nil, yours: nil, active: 30, people: ["elle", "Ganashal"],
          preview: "elle: this one?"),
      ])
    let puzzmo = DiscordServer(
      id: "201", name: "Puzzmo",
      channels: [
        channel("211", "201", .text, "big-crossword", yours: 0.5, active: 0.5),
        channel("212", "201", .thread, "Typeshift is no longer showing totals", yours: nil, active: 20,
          parentName: "feedback"),
        channel("213", "201", .text, nil, yours: nil, active: 48,
          preview: "Winterbay: new puzzle drops at midnight UTC"),
        channel("214", "201", .text, "general-site-discussion", yours: nil, active: 70),
      ])
    let other = DiscordServer(
      id: "301", name: nil,
      channels: [channel("311", "301", .text, nil, yours: nil, active: 100, preview: "bot: build passed")])
    model.chosenDiscordServers = ["201", "@me"]
    model.discordChannels = DiscordChannelsFile(json: [
      "servers": [
        "201": [
          "name": "Puzzmo",
          "channels": [["id": "211", "name": "#big-crossword", "star": true], ["id": "213"]],
        ],
        "@me": ["name": "Direct Messages", "all": true],
      ]
    ])
    model.discordNotes = ["201": "Added 1 of 1."]
    model.choosingDiscord = true
    model.discordServers = .loaded([dms, puzzmo, other])
    return model
  }

  private static func write<V: View>(_ view: V, to path: String, dark: Bool) {
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let hosting = NSHostingView(rootView: view)
    hosting.appearance = appearance
    hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
    let window = NSWindow(
      contentRect: hosting.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = appearance
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()

    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
  }

  /// A real window, title bar and toolbar included, drawn off to the side where it can't be seen.
  private static func writeWindow(_ window: NSWindow, to path: String, dark: Bool) {
    NSApp.setActivationPolicy(.accessory)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.setContentSize(NSSize(width: 760, height: 620))
    window.alphaValue = 0
    window.orderFrontRegardless()
    // Let SwiftUI lay out, and bridge the title and toolbar into the window.
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    guard let frame = window.contentView?.superview,
      let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
    else { return }
    frame.cacheDisplay(in: frame.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    window.orderOut(nil)
  }

  private static func ago(hours: Double) -> String {
    ISO8601DateFormatter().string(from: Date().addingTimeInterval(-hours * 3600))
  }

  private static var sampleFloating: [LineItem] {
    [
      item(1, "Review acme/app#412: retry backoff for webhooks", 0.92, 1.5, [("sam", "requester")]),
      item(2, "Reply to Priya about the Q3 roadmap doc", 0.71, 4, [("priya", "requester")]),
      item(3, "Fix failing CI on acme/app#409", 0.55, 9, []),
      item(4, "Review acme/infra#88: bump Postgres to 17", 0.32, 30, [("lee", "requester")]),
      item(5, "Follow up with Jordan on the vendor contract", 0.12, 70, [("jordan", "waiting_on")]),
    ]
  }

  private static var sampleKept: [LineItem] {
    [
      LineItem(
        id: "k3", alias: 8, title: "Fix the flaky retry test in acme/app", status: "kept",
        importance: 0.6, visibility: nil, lastActivity: ago(hours: 5),
        people: [Person(name: "lee", role: "requester")], url: "https://example.com",
        source: "github", labels: nil,
        doneSuggestion: DoneSuggestion(
          reason: "Pushed “Stop the retry test racing the clock” to acme/app",
          at: ago(hours: 0.2), url: "https://github.com/acme/app/commit/abc")),
      LineItem(
        id: "k1", alias: 6, title: "Call the plumber", status: "kept", importance: 0.5,
        visibility: nil, lastActivity: ago(hours: 20), people: [], url: nil, source: nil,
        labels: nil),
      LineItem(
        id: "k2", alias: 7, title: "Send Sam the onboarding checklist", status: "kept",
        importance: 0.6, visibility: nil, lastActivity: ago(hours: 3),
        people: [Person(name: "sam", role: "should_tell")], url: nil, source: nil, labels: nil),
    ]
  }

  private static func item(
    _ n: Int, _ title: String, _ visibility: Double, _ hours: Double, _ people: [(String, String)]
  ) -> LineItem {
    LineItem(
      id: "f\(n)", alias: n, title: title, status: "floating", importance: visibility,
      visibility: visibility, lastActivity: ago(hours: hours),
      people: people.map { Person(name: $0.0, role: $0.1) }, url: "https://example.com",
      source: "github", labels: ["app"])
  }

  private static func sampleStatus(connected: Bool) -> DaemonStatus {
    let github = CurrentStatus(
      id: "github", name: "GitHub",
      description: "Your GitHub notifications: review requests, mentions, assignments and replies.",
      polledAt: ago(hours: 0.04),
      lastError: connected ? nil : "no secret \"token\" for github",
      account: connected ? "octocat" : nil,
      missing: connected ? [] : ["secret token"],
      secrets: [
        SecretStatus(
          key: "token", set: connected, label: "Personal access token",
          help: "A classic token with the notifications and repo scopes. Fine-grained tokens "
            + "can't read notifications.",
          url: "https://github.com/settings/tokens/new?scopes=notifications,repo",
          importFrom: "gh")
      ], native: [], unavailable: [])
    let signal = CurrentStatus(
      id: "signal", name: "Signal",
      description: "New messages in the Signal chats you choose, read from Signal Desktop on this "
        + "Mac. Disappearing and view-once messages, spoilers and code are left out.",
      polledAt: connected ? ago(hours: 0.02) : nil, lastError: nil,
      account: connected ? "Sam Sample" : nil, missing: [], secrets: [],
      native: ["signal.messages"], unavailable: [])
    let imessage = CurrentStatus(
      id: "imessage", name: "iMessage",
      description: "New messages in the Messages chats you choose (iMessage, SMS and RCS), read "
        + "from Messages on this Mac. Names come from your Contacts; phone numbers and email "
        + "addresses are never copied. Tapbacks and unsent messages are left out.",
      polledAt: connected ? ago(hours: 0.02) : nil, lastError: nil,
      account: connected ? "Sam Sample" : nil, missing: [], secrets: [],
      native: ["imessage.messages"], unavailable: [])
    let slack = CurrentStatus(
      id: "slack", name: "Slack",
      description: "New messages in the Slack channels and DMs you choose, read from Slack "
        + "Desktop's cache on this Mac. Code is left out.",
      polledAt: connected ? ago(hours: 0.03) : nil, lastError: nil,
      account: connected ? "Sam Sample" : nil, missing: [], secrets: [],
      native: ["slack.messages"], unavailable: [])
    let discord = CurrentStatus(
      id: "discord", name: "Discord",
      description: "Messages in the Discord channels and DMs you choose, read from the Discord "
        + "app's cache on this Mac as they were when you last opened each one. Spoilers and code "
        + "are left out.",
      polledAt: connected ? ago(hours: 0.03) : nil, lastError: nil,
      account: connected ? "Sam Sample" : nil, missing: [], secrets: [],
      native: ["discord.messages"], unavailable: [])
    let git = CurrentStatus(
      id: "git", name: "Git",
      description: "Your pushes from the git repositories in folders you choose, read from git's "
        + "own logs on this machine. Commit messages only, never code. Pushes tell Tideline what "
        + "you've finished.",
      polledAt: connected ? ago(hours: 0.02) : nil, lastError: nil,
      account: connected ? "Sam Sample" : nil, missing: [], secrets: [],
      native: ["git.pushes"], unavailable: [])
    let email = CurrentStatus(
      id: "jmap", name: "Email",
      description: "New mail in your Fastmail inbox, read over JMAP with a read-only token. Mailing "
        + "lists, newsletters and automated mail are left out, and email ranks below your other "
        + "sources.",
      polledAt: nil, lastError: nil, account: nil, missing: ["secret token"],
      secrets: [
        SecretStatus(
          key: "token", set: false, label: "Fastmail API token",
          help: "A read-only JMAP token. In Fastmail: Settings → Privacy & Security → Manage API "
            + "tokens → New API token, type JMAP, with Read-only access.",
          url: "https://www.fastmail.help/hc/en-us/articles/5254602856719", importFrom: nil)
      ], native: [], unavailable: [])
    return DaemonStatus(
      version: "0.1.0", machine: "sample", isTideMachine: true, pending: 3, spent24h: 0.42,
      lastTide: TideSummary(startedAt: ago(hours: 0.1), status: "ok", costUsd: 0.03, error: nil),
      currents: [github, signal, imessage, slack, discord, git, email],
      tide: TideInfo(backend: "claude-cli", claudePath: "/usr/local/bin/claude", model: "sonnet"))
  }
}

/// Scours the tides for real, measures it, and reports. For tuning the animation: run it, change
/// something, run it again.
@MainActor
enum ScourCheck {
  private static var controller: ScourController?

  /// `delay` waits before starting, e.g. for a profiler to attach.
  static func run(items: Int, seconds: Double, delay: Double, repeats: Int = 1) {
    let model = AppModel(preview: Snapshot.scourItems(items), kept: [], status: nil)
    let controller = ScourController(model: model)
    Self.controller = controller
    var timings = (capture: 0.0, present: 0.0)
    controller.onShow = { scour in scour.frameLog = [] }
    controller.onArrive = { scour, capture, handover in
      timings = (capture, handover)
      Task {
        try? await Task.sleep(for: .seconds(scour.openDuration + seconds))
        controller.close()
      }
    }
    // However it closes: on schedule, or early because something else took focus.
    var left = repeats
    controller.onClosed = { scour in
      print(report(scour, items: items, timings: timings))
      left -= 1
      guard left > 0 else { exit(0) }
      print("--")
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { controller.show() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(repeats) * (seconds + 4) + 15) {
      print("gave up: the overlay never closed")
      exit(2)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { controller.show() }
  }

  private static func report(
    _ scour: ScourModel, items: Int, timings: (capture: Double, present: Double)
  ) -> String {
    let frames = scour.frameLog ?? []
    let shown = scour.openedAt
    let opened = scour.liftAt ?? Date()
    let closing = scour.closingAt ?? Date()
    let early = scour.closingAt == nil
    let fps = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
    let shore = scour.shore
    var lines = [
      "screen: \(Int(scour.size.width))×\(Int(scour.size.height)) at \(Int(fps)) Hz, \(items) items",
      "windows: \(shore.flotsam.count), pictured \(shore.flotsam.filter { $0.image != nil }.count), "
        + "backdrop \(shore.backdrop != nil ? "yes" : "no"), Screen Recording \(shore.canCapture ? "yes" : "no")",
      String(format: "capture: %.0f ms (", timings.capture * 1000)
        + shore.timings.map { String(format: "%@ %.0f", $0.0, $0.1 * 1000) }.joined(separator: ", ")
        + String(format: "), then %.0f ms to hand them over", timings.present * 1000),
      frames.first.map { String(format: "first frame: %.0f ms after the overlay went up", $0.timeIntervalSince(shown) * 1000) }
        ?? "first frame: none",
    ]
    func phase(_ name: String, _ from: Date, _ to: Date) {
      let times = frames.filter { $0 >= from && $0 <= to }
      guard times.count > 2 else {
        lines.append("\(name): \(times.count) frames")
        return
      }
      let pairs = zip(times.dropFirst(), times).map { ($0.timeIntervalSince($1) * 1000, $1) }
      let gaps = pairs.map(\.0).sorted()
      let worstAt = pairs.max { $0.0 < $1.0 }!.1.timeIntervalSince(opened)
      let span = times.last!.timeIntervalSince(times.first!)
      let budget = 1000 / fps
      let hitches = gaps.filter { $0 > budget * 1.5 }.count
      lines.append(
        String(
          format: "%@: %d frames, %.0f fps, median %.1f ms, p95 %.1f ms, worst %.1f ms at %.2f s, %d over %.0f ms",
          name, times.count, Double(times.count - 1) / span, gaps[gaps.count / 2],
          gaps[min(gaps.count - 1, Int(Double(gaps.count) * 0.95))], gaps.last!, worstAt, hitches,
          budget * 1.5))
    }
    phase("tide in", shown, scour.arrivedAt ?? opened)
    phase("arrival", scour.arrivedAt ?? opened, scour.riseAt ?? opened)
    phase("tide rising", scour.riseAt ?? opened, opened)
    phase("opening", opened, opened.addingTimeInterval(scour.openDuration))
    let landed = opened.addingTimeInterval(scour.openDuration + 2.2)
    phase("landing", opened.addingTimeInterval(scour.openDuration), landed)
    phase("settled", landed, closing)
    phase("closing", closing, closing.addingTimeInterval(scour.closeDuration))
    if early { lines.append("closed early: something else took focus") }
    return lines.joined(separator: "\n")
  }
}
