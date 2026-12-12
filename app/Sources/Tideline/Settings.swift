import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The Settings window: connect sources, see how the tide runs, and app preferences.
@MainActor
final class SettingsController {
  private let model: AppModel
  private var window: NSWindow?

  init(model: AppModel) {
    self.model = model
  }

  func show() {
    if window == nil {
      let hosting = NSHostingController(rootView: SettingsView(model: model))
      let w = NSWindow(contentViewController: hosting)
      w.title = "Tideline Settings"
      w.styleMask = [.titled, .closable]
      w.isReleasedWhenClosed = false
      w.center()
      window = w
    }
    model.findSetupTools()
    model.reloadSlackChannels()
    // A menu bar app isn't active by default; without this the window opens behind others.
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}

struct SettingsView: View {
  @ObservedObject var model: AppModel

  var body: some View {
    Form {
      if let status = model.status {
        ForEach(status.currents) { CurrentSection(current: $0, model: model) }
        if status.currents.isEmpty {
          Section("Sources") {
            Text("No sources are installed.").foregroundStyle(.secondary)
          }
        }
        if let tide = status.tide { TideSection(tide: tide, spent: status.spent24h) }
      } else {
        Section {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(model.footer.text).foregroundStyle(.secondary)
          }
        }
      }
      Section("General") {
        LabeledContent("Keyboard shortcut") {
          HStack(spacing: 8) {
            if model.shortcut != .standard {
              Button("Reset") { model.setShortcut(.standard) }
                .help("Use \(Shortcut.standard.display)")
            }
            ShortcutRecorder(model: model)
          }
        }
        .help("Opens the panel from any app")
        if let problem = shortcutProblem {
          VStack(alignment: .leading, spacing: 6) {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
              .font(.callout)
              .foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
            if model.shortcut?.takenBySystem == true {
              Button("Open Keyboard Settings…") {
                if let url = URL(
                  string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
                {
                  NSWorkspace.shared.open(url)
                }
              }
            }
          }
        }
        Toggle(
          "Open at Login",
          isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
        LabeledContent("Data folder") {
          Button("Show in Finder") { NSWorkspace.shared.open(Paths.home) }
        }
        LabeledContent("Daemon log") {
          Button("Open") { NSWorkspace.shared.open(Paths.daemonLog) }
        }
      }
    }
    .formStyle(.grouped)
    .frame(width: 520, height: 560)
  }

  /// Why the shortcut won't open the panel, if it won't. Checked on every render, so turning the
  /// system's shortcut off clears it.
  private var shortcutProblem: String? {
    guard let shortcut = model.shortcut else { return nil }
    if shortcut.takenBySystem {
      return "macOS uses \(shortcut.display) for one of its own shortcuts, so Tideline won't see "
        + "it. Turn that off in Keyboard Settings → Keyboard Shortcuts, or choose another."
    }
    if model.shortcutFailed { return "Another app is using \(shortcut.display). Choose another." }
    return nil
  }
}

/// Click, then press the new shortcut. Esc cancels; Delete turns the shortcut off.
struct ShortcutRecorder: View {
  @ObservedObject var model: AppModel
  @State private var recording = false
  @State private var monitor: Any?

  var body: some View {
    Button {
      recording ? cancel() : record()
    } label: {
      Text(recording ? "Type Shortcut…" : model.shortcut?.display ?? "None")
        .frame(minWidth: 100)
    }
    .help(recording ? "Esc cancels. Delete turns the shortcut off." : "Click to change")
    // Don't leave the shortcut unregistered if the user wanders off mid-recording.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) {
      _ in cancel()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
      cancel()
    }
    .onDisappear { cancel() }
  }

  private func record() {
    recording = true
    model.registerShortcut(paused: true)
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      handle(event)
      return nil
    }
  }

  private func handle(_ event: NSEvent) {
    let bare = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    let code = Int(event.keyCode)
    if bare, code == kVK_Escape {
      cancel()
    } else if bare, code == kVK_Delete || code == kVK_ForwardDelete {
      save(nil)
    } else if let shortcut = Shortcut(event: event) {
      save(shortcut)
    } else {
      NSSound.beep()
    }
  }

  private func cancel() {
    guard recording else { return }
    stopRecording()
    model.registerShortcut()
  }

  private func save(_ shortcut: Shortcut?) {
    stopRecording()
    model.setShortcut(shortcut)
  }

  private func stopRecording() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    recording = false
  }
}

/// One source: whether it's working, and a field for each secret it needs.
struct CurrentSection: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    Section {
      LabeledContent("Status") {
        HStack(spacing: 6) {
          if checking {
            ProgressView().controlSize(.small)
          } else {
            Circle().fill(health.color).frame(width: 7, height: 7)
          }
          Text(checking ? "Checking with \(current.name)…" : health.text)
        }
      }
      if let error = current.lastError, !checking, current.unsetSecrets.isEmpty {
        Text(error)
          .font(.callout)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      ForEach(current.secrets ?? [], id: \.key) { secret in
        SecretRow(current: current, secret: secret, model: model)
      }
      if isSignal, unavailable.isEmpty {
        SignalChatsRow(current: current, model: model)
      }
      if isSlack, unavailable.isEmpty {
        SlackRow(current: current, model: model)
      }
    } header: {
      Text(current.name)
    } footer: {
      if let description = current.description {
        Text(description).foregroundStyle(.secondary)
      }
    }
  }

  private var unavailable: [String] { current.unavailable ?? [] }
  private var isSignal: Bool { (current.native ?? []).contains(SignalDesktop.capability) }
  private var isSlack: Bool { (current.native ?? []).contains(SlackDesktop.capability) }

  private var checking: Bool {
    let keys = (current.secrets ?? []).map(\.key) + ["chats"]
    return keys.contains { model.secretStates["\(current.id)/\($0)"] == .checking }
  }

  private var health: (text: String, color: Color) {
    if unavailable.contains(SignalDesktop.capability) {
      return ("Needs Signal Desktop on this Mac", .secondary)
    }
    if unavailable.contains(SlackDesktop.capability) {
      return ("Needs Slack Desktop on this Mac", .secondary)
    }
    if !unavailable.isEmpty { return ("Not available on this Mac", .secondary) }
    if !current.unsetSecrets.isEmpty { return ("Not connected", .orange) }
    if isSignal, model.chosenSignalChats.isEmpty { return ("No chats chosen", .orange) }
    if isSlack, model.chosenSlackWorkspaces.isEmpty || model.slackSummaryText == "None" {
      return ("No conversations chosen", .orange)
    }
    if current.lastError != nil { return ("Last check failed", .red) }
    guard let polled = current.polledAt else { return ("Waiting for the first check", .secondary) }
    let chats = model.chosenSignalChats.count
    let who =
      isSignal
      ? "Reading \(chats) chat\(chats == 1 ? "" : "s")"
      : isSlack
        ? "Reading \(model.slackSummaryText)"
        : current.account.map { "Connected as \($0)" } ?? "Connected"
    return ("\(who) · checked \(Ago.short(polled)) ago", .green)
  }
}

/// A secret: paste it, or borrow a login the user already has. Once set it's only ever replaced,
/// never shown: the daemon doesn't send secrets back.
struct SecretRow: View {
  let current: CurrentStatus
  let secret: SecretStatus
  @ObservedObject var model: AppModel
  @State private var value = ""
  @State private var replacing = false

  private var state: AppModel.SecretState? { model.secretStates["\(current.id)/\(secret.key)"] }
  private var busy: Bool { state == .checking }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if secret.set && !replacing {
        LabeledContent(secret.label) {
          HStack(spacing: 8) {
            Text("Saved").foregroundStyle(.secondary)
            Button("Replace…") { replacing = true }
          }
        }
      } else {
        Text(secret.label)
        HStack(spacing: 8) {
          SecureField(secret.label, text: $value, prompt: Text("Paste it here"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .onSubmit(save)
          Button("Save", action: save)
            .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
          if secret.set {
            Button("Cancel") {
              replacing = false
              value = ""
            }
          }
        }
        if let help = secret.help {
          Text(help)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 14) {
          if let link = secret.url, let url = URL(string: link), url.scheme == "https" {
            Link("Create one on \(url.host ?? "the web") ↗", destination: url)
          }
          if secret.importFrom == "gh", model.ghPath != nil {
            Button("Use GitHub CLI Login") { model.importSecret(current, secret) }
              .disabled(busy)
              .help("Runs gh auth token and saves what it prints")
          }
        }
      }
      if case .failed(let message) = state {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.callout)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.vertical, 2)
    .onChange(of: secret.set) { _, isSet in
      if isSet, state == nil { replacing = false }
    }
  }

  private func save() {
    let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !v.isEmpty, !busy else { return }
    Task {
      if await model.setSecret(current, secret, value: v) {
        value = ""
        replacing = false
      }
    }
  }
}

/// How tides run: Claude Code on the user's login, or the fake backend when it isn't found.
struct TideSection: View {
  let tide: TideInfo
  let spent: Double

  var body: some View {
    Section {
      if tide.backend == "claude-cli" {
        LabeledContent("Runs with") { Text("Claude Code (claude -p) · \(tide.model)") }
        if let path = tide.claudePath {
          LabeledContent("Claude Code") {
            Text(path).foregroundStyle(.secondary).textSelection(.enabled).truncationMode(.middle)
          }
        }
        LabeledContent("Spent") { Text(String(format: "$%.2f in the last 24h", spent)) }
      } else {
        LabeledContent("Runs with") { Text("The fake tide: one item per thread, no LLM") }
        Text(
          "Install Claude Code and sign in with claude in a terminal. Tideline finds it on your "
            + "login shell's PATH within a minute."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    } header: {
      Text("Tide")
    } footer: {
      Text(
        "Tides use your Claude login with no tools, MCP servers or hooks, and can only return "
          + "changes to the line."
      )
      .foregroundStyle(.secondary)
    }
  }
}

/// Which Signal chats Tideline may read. The app enforces this, not the current.
struct SignalChatsRow: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    if model.choosingSignalChats {
      chooser
    } else {
      LabeledContent("Chats") {
        HStack(spacing: 8) {
          Text(summary).foregroundStyle(.secondary)
          Button(model.chosenSignalChats.isEmpty ? "Choose Chats…" : "Change…") {
            model.chooseSignalChats()
          }
        }
      }
      if model.chosenSignalChats.isEmpty {
        Text(
          "Nothing is read from Signal until you choose chats. macOS will ask whether Tideline "
            + "may use Signal's key from your Keychain: Always Allow saves it asking at every launch."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      if case .failed(let message) = model.secretStates["\(current.id)/chats"] {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.callout)
          .foregroundStyle(.red)
          .textSelection(.enabled)
      }
    }
  }

  private var summary: String {
    let n = model.chosenSignalChats.count
    guard n > 0 else { return "None" }
    let chats = n == 1 ? "1 chat" : "\(n) chats"
    let starred = model.prioritySignalChats.count
    return starred > 0 ? "\(chats), \(starred) ★" : chats
  }

  @ViewBuilder private var chooser: some View {
    switch model.signalChats {
    case .notLoaded, .loading:
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Opening Signal's database…").foregroundStyle(.secondary)
      }
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel") { model.choosingSignalChats = false }
        Button("Try Again") {
          model.signalChats = .notLoaded
          model.chooseSignalChats()
        }
      }
    case .loaded(let chats):
      Text(
        "Messages from these chats are copied into Tideline and read by Claude in tides. Star the "
          + "ones that matter most: anything asked or planned there is treated as important."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      ForEach(chats) { chat in
        HStack {
          Toggle(
            isOn: Binding(
              get: { model.chosenSignalChats.contains(chat.id) },
              set: { model.setSignalChat(chat.id, chosen: $0) })
          ) {
            VStack(alignment: .leading, spacing: 1) {
              Text(chat.name)
              Text(detail(chat)).font(.caption).foregroundStyle(.secondary)
            }
          }
          .toggleStyle(.checkbox)
          Spacer()
          let starred = model.prioritySignalChats.contains(chat.id)
          Button {
            model.setSignalPriority(chat.id, on: !starred)
          } label: {
            Image(systemName: starred ? "star.fill" : "star")
              .foregroundStyle(starred ? Color.yellow : Color.secondary)
          }
          .buttonStyle(.borderless)
          .help(starred ? "Matters most. Click to unstar." : "Mark as mattering most")
        }
      }
      HStack {
        Spacer()
        Button("Done") { model.finishChoosingSignalChats(current: current) }
      }
    }
  }

  private func detail(_ chat: SignalChat) -> String {
    let kind = chat.isNoteToSelf ? "Your notes" : chat.isGroup ? "Group" : "Direct message"
    guard let active = chat.activeAt else { return kind }
    return "\(kind) · active \(Ago.short(ISO8601DateFormatter().string(from: active))) ago"
  }
}

/// Slack: which workspaces Tideline may read (the app enforces this), and which conversations in
/// them the Slack current reads (ext/channels.json, which Claude may edit too).
struct SlackRow: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    if model.choosingSlack {
      chooser
    } else {
      LabeledContent("Conversations") {
        HStack(spacing: 8) {
          Text(model.chosenSlackWorkspaces.isEmpty ? "None" : model.slackSummaryText)
            .foregroundStyle(.secondary)
          Button(model.chosenSlackWorkspaces.isEmpty ? "Choose…" : "Change…") { model.chooseSlack() }
        }
      }
      if model.chosenSlackWorkspaces.isEmpty {
        Text(
          "Nothing is read from Slack until you choose workspaces and conversations. Tideline reads "
            + "the Slack app's own cache on this Mac, so it needs no token. macOS may ask whether "
            + "Tideline can access data from other apps."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      } else {
        LabeledContent("Channel list") {
          Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([SlackDesktop.channelsFile])
          }
        }
        .help(
          "channels.json: which conversations Tideline reads. Edit it, or ask Claude to, e.g. "
            + "“also watch #incidents”. Only workspaces turned on here are ever read.")
      }
      if case .failed(let message) = model.secretStates["\(current.id)/chats"] {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.callout)
          .foregroundStyle(.red)
          .textSelection(.enabled)
      }
    }
  }

  @ViewBuilder private var chooser: some View {
    switch model.slackWorkspaces {
    case .notLoaded, .loading:
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Reading Slack's cache…").foregroundStyle(.secondary)
      }
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel") { model.choosingSlack = false }
        Button("Try Again") { model.chooseSlack() }
      }
    case .loaded(let workspaces):
      Text(
        "Tick the workspaces Tideline may read, then the conversations in each. Their messages are "
          + "copied into Tideline and read by Claude in tides. Star the ones that matter most."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      if workspaces.isEmpty {
        Text("Slack hasn't cached any workspaces yet. Open Slack and sign in.")
          .foregroundStyle(.secondary)
      }
      ForEach(workspaces) { ws in
        SlackWorkspaceRows(ws: ws, model: model)
      }
      HStack {
        Spacer()
        Button("Done") { model.finishChoosingSlack(current: current) }
      }
    }
  }
}

/// One workspace in the Slack chooser: a checkbox, and once it's on, its conversations.
struct SlackWorkspaceRows: View {
  let ws: SlackWorkspace
  @ObservedObject var model: AppModel
  @State private var filter = ""
  @State private var showAll = false

  private static let shown = 12
  private var on: Bool { model.chosenSlackWorkspaces.contains(ws.id) }
  private var allDMs: Bool { model.slackChannels.directMessages(in: ws) }

  var body: some View {
    Toggle(isOn: Binding(get: { on }, set: { model.setSlackWorkspace(ws, on: $0) })) {
      VStack(alignment: .leading, spacing: 1) {
        Text(ws.name).fontWeight(.medium)
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
    }
    .toggleStyle(.checkbox)
    if on {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Button("Select Channels I've Talked In This Week") {
            model.chooseSlackConversationsTalkedIn(ws)
          }
          .help("Chooses every conversation where you sent a message in the last 7 days")
          if let note = model.slackNotes[ws.id] {
            Text(note).font(.caption).foregroundStyle(.secondary)
          }
        }
        Toggle(
          "All direct messages",
          isOn: Binding(get: { allDMs }, set: { model.setSlackDirectMessages($0, in: ws) })
        )
        .toggleStyle(.checkbox)
        TextField("Filter", text: $filter, prompt: Text("Filter conversations"))
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
        ForEach(visible) { row($0) }
        if hidden > 0 {
          Button("Show \(hidden) More") { showAll = true }.buttonStyle(.link)
        }
      }
      .padding(.leading, 22)
    }
  }

  private var detail: String {
    let n = ws.conversations.count
    let site = ws.domain.map { "\($0).slack.com · " } ?? ""
    return "\(site)\(n) conversation\(n == 1 ? "" : "s")"
  }

  /// Chosen ones, and ones the user is in; archived channels only if chosen.
  private var matching: [SlackConversation] {
    let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
    return ws.conversations.filter { c in
      let listed = model.slackChannels.isChosen(c, in: ws) || (c.isMember && !c.isArchived)
      return listed && (q.isEmpty || c.name.lowercased().contains(q))
    }
  }

  private var visible: [SlackConversation] {
    showAll || !filter.isEmpty ? matching : Array(matching.prefix(Self.shown))
  }

  private var hidden: Int { matching.count - visible.count }

  private func row(_ c: SlackConversation) -> some View {
    let starred = model.slackChannels.isStarred(c, in: ws)
    return HStack {
      Toggle(
        isOn: Binding(
          get: { model.slackChannels.isChosen(c, in: ws) },
          set: { model.setSlackConversation(c, chosen: $0, in: ws) })
      ) {
        VStack(alignment: .leading, spacing: 1) {
          Text(c.name).lineLimit(1).truncationMode(.tail)
          Text(describe(c)).font(.caption).foregroundStyle(.secondary)
        }
      }
      .toggleStyle(.checkbox)
      // With "All direct messages" on, DMs are read whatever their own box says.
      .disabled(c.isDirect && allDMs)
      Spacer()
      Button {
        model.setSlackStar(c, on: !starred, in: ws)
      } label: {
        Image(systemName: starred ? "star.fill" : "star")
          .foregroundStyle(starred ? Color.yellow : Color.secondary)
      }
      .buttonStyle(.borderless)
      .help(starred ? "Matters most. Click to unstar." : "Mark as mattering most")
    }
  }

  private func describe(_ c: SlackConversation) -> String {
    let kind: String
    switch c.kind {
    case .channel: kind = "Channel"
    case .privateChannel: kind = "Private channel"
    case .im: kind = "Direct message"
    case .mpim: kind = "Group DM"
    }
    let iso = ISO8601DateFormatter()
    let when: String
    if let yours = c.lastYours {
      when = " · you posted \(Ago.short(iso.string(from: Date(timeIntervalSince1970: yours)))) ago"
    } else if let active = c.lastActivity {
      when = " · active \(Ago.short(iso.string(from: Date(timeIntervalSince1970: active)))) ago"
    } else {
      when = ""
    }
    return kind + when + (c.cachedMessages == 0 ? " · nothing cached yet" : "")
  }
}
