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

  /// The Settings window, before GitHub is connected or after. With `slack`, only the Slack
  /// section, mid-choice.
  static func renderSettings(to path: String, dark: Bool, connected: Bool, slack: Bool = false) {
    if slack {
      write(SettingsView(model: sampleSlackModel()).background(Color(nsColor: .windowBackgroundColor)), to: path, dark: dark)
      return
    }
    let model = AppModel(preview: [], kept: [], status: sampleStatus(connected: connected))
    model.ghPath = "/opt/homebrew/bin/gh"
    model.chosenSignalChats = connected ? ["s1", "s3"] : []
    model.prioritySignalChats = connected ? ["s1"] : []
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
    write(SettingsView(model: model).background(Color(nsColor: .windowBackgroundColor)), to: path, dark: dark)
  }

  private static func sampleSlackModel() -> AppModel {
    let status = sampleStatus(connected: true)
    let model = AppModel(
      preview: [], kept: [],
      status: DaemonStatus(
        version: status.version, machine: status.machine, isTideMachine: true, pending: 0,
        spent24h: 0, lastTide: nil, currents: status.currents.filter { $0.id == "slack" },
        tide: nil))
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
        id: "k1", alias: 6, title: "Call the plumber", status: "kept", importance: 0.5,
        visibility: nil, lastActivity: ago(hours: 20), people: [], url: nil, source: nil),
      LineItem(
        id: "k2", alias: 7, title: "Send Sam the onboarding checklist", status: "kept",
        importance: 0.6, visibility: nil, lastActivity: ago(hours: 3),
        people: [Person(name: "sam", role: "should_tell")], url: nil, source: nil),
    ]
  }

  private static func item(
    _ n: Int, _ title: String, _ visibility: Double, _ hours: Double, _ people: [(String, String)]
  ) -> LineItem {
    LineItem(
      id: "f\(n)", alias: n, title: title, status: "floating", importance: visibility,
      visibility: visibility, lastActivity: ago(hours: hours),
      people: people.map { Person(name: $0.0, role: $0.1) }, url: "https://example.com",
      source: "github")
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
    let slack = CurrentStatus(
      id: "slack", name: "Slack",
      description: "New messages in the Slack channels and DMs you choose, read from Slack "
        + "Desktop's cache on this Mac. Code is left out.",
      polledAt: connected ? ago(hours: 0.03) : nil, lastError: nil,
      account: connected ? "Sam Sample" : nil, missing: [], secrets: [],
      native: ["slack.messages"], unavailable: [])
    return DaemonStatus(
      version: "0.1.0", machine: "sample", isTideMachine: true, pending: 3, spent24h: 0.42,
      lastTide: TideSummary(startedAt: ago(hours: 0.1), status: "ok", costUsd: 0.03, error: nil),
      currents: [github, signal, slack],
      tide: TideInfo(backend: "claude-cli", claudePath: "/usr/local/bin/claude", model: "sonnet"))
  }
}
