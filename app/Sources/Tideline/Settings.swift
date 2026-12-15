import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// The Settings window, laid out like System Settings: a sidebar of panes, each with a coloured
/// icon (General, the tide, then one per source), and the chosen pane beside it.
@MainActor
final class SettingsController {
  private let model: AppModel
  private let nav = SettingsNavigation()
  private var window: NSWindow?

  init(model: AppModel) {
    self.model = model
  }

  func show() {
    if window == nil {
      // The first time it opens, go straight to a source that needs setting up, if nothing works yet.
      let working = (model.status?.currents ?? []).contains { model.health(of: $0).level == .ok }
      if !working, let first = model.needingSetup.first { nav.pane = .current(first.id) }
      let w = Self.makeWindow(model: model, nav: nav)
      w.center()
      window = w
    }
    model.findSetupTools()
    model.reloadSlackChannels()
    model.reloadDiscordChannels()
    model.loadGitFolders()
    // A menu bar app isn't active by default; without this the window opens behind others.
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  /// The window, also for snapshots so they show what the user sees.
  static func makeWindow(model: AppModel, nav: SettingsNavigation) -> NSWindow {
    let hosting = NSHostingController(rootView: SettingsView(model: model, nav: nav))
    hosting.sceneBridgingOptions = [.toolbars]
    let w = NSWindow(contentViewController: hosting)
    // A toolbar gives System Settings' taller title bar, with the title beside the sidebar and the
    // sidebar running up under it.
    w.toolbar = NSToolbar(identifier: "Settings")
    w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    w.toolbarStyle = .unified
    w.isReleasedWhenClosed = false
    // Named after its pane, as System Settings is. SwiftUI doesn't pass a title up out of a
    // NavigationSplitView, so this sets it.
    nav.titleWatch = nav.$pane.combineLatest(model.$status).sink { [weak w] pane, status in
      w?.title = SettingsPane.title(pane, status)
    }
    return w
  }
}

/// A pane of the Settings window.
enum SettingsPane: Hashable {
  case general, tide
  case current(String)

  static func title(_ pane: SettingsPane?, _ status: DaemonStatus?) -> String {
    switch pane ?? .general {
    case .general: return "General"
    case .tide: return "Tide"
    case .current(let id): return status?.currents.first { $0.id == id }?.name ?? "General"
    }
  }
}

/// Which pane is showing. Kept outside the view so the window can be sent to a pane.
@MainActor
final class SettingsNavigation: ObservableObject {
  @Published var pane: SettingsPane? = .general
  var titleWatch: AnyCancellable?
}

struct SettingsView: View {
  @ObservedObject var model: AppModel
  @ObservedObject var nav: SettingsNavigation
  @State private var columns = NavigationSplitViewVisibility.all

  var body: some View {
    NavigationSplitView(columnVisibility: $columns) {
      SettingsSidebar(model: model, nav: nav)
    } detail: {
      detail
    }
    // The sidebar is how you get around, so it can't be hidden. There's no button for it, but
    // dragging the divider would still collapse it: this puts it straight back.
    .onChange(of: columns) { _, now in
      if now != .all { columns = .all }
    }
    .frame(minWidth: 700, idealWidth: 760, maxWidth: 1000, minHeight: 440, idealHeight: 620)
  }

  @ViewBuilder private var detail: some View {
    switch nav.pane ?? .general {
    case .general:
      GeneralPane(model: model)
    case .tide:
      TidePane(model: model)
    case .current(let id):
      if let current = model.status?.currents.first(where: { $0.id == id }) {
        // Its own identity, so a half-typed token doesn't follow the user to another source.
        CurrentPane(current: current, model: model).id(id)
      } else {
        GeneralPane(model: model)
      }
    }
  }
}

// MARK: - Sidebar

struct SettingsSidebar: View {
  @ObservedObject var model: AppModel
  @ObservedObject var nav: SettingsNavigation

  var body: some View {
    List(selection: $nav.pane) {
      Section {
        SidebarRow(title: "General", look: .general).tag(SettingsPane.general)
        SidebarRow(title: "Tide", look: .tide, mark: tideMark).tag(SettingsPane.tide)
      }
      Section("Sources") {
        if let status = model.status {
          ForEach(status.currents) { current in
            let health = model.health(of: current)
            SidebarRow(
              title: current.name, look: .source(current.id), mark: mark(current, health),
              busy: model.isChecking(current), dimmed: health.level == .unavailable
            )
            .tag(SettingsPane.current(current.id))
          }
          if status.currents.isEmpty {
            Text("None installed").foregroundStyle(.secondary)
          }
        } else {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(model.footer.text).foregroundStyle(.secondary).lineLimit(1)
          }
        }
      }
    }
    .listStyle(.sidebar)
    .navigationSplitViewColumnWidth(215)
    .toolbar(removing: .sidebarToggle)
  }

  /// Green while a source reads, red when it fails, orange for setup the app is asking for. A
  /// source left off on purpose gets nothing: the rest are optional.
  private func mark(_ current: CurrentStatus, _ health: SourceHealth) -> Color? {
    switch health.level {
    case .ok: return .green
    case .failing: return .red
    case .notSetUp: return model.needingSetup.contains { $0.id == current.id } ? .orange : nil
    case .waiting, .unavailable: return nil
    }
  }

  private var tideMark: Color? {
    guard let status = model.status else { return nil }
    if status.lastTide?.status == "error" { return .red }
    if let tide = status.tide, tide.backend != "claude-cli" { return .orange }
    return nil
  }
}

struct SidebarRow: View {
  let title: String
  let look: PaneLook
  var mark: Color? = nil
  var busy = false
  var dimmed = false

  var body: some View {
    HStack(spacing: 8) {
      SettingsIcon(look: look, size: 20)
      Text(title).foregroundStyle(dimmed ? .secondary : .primary)
      Spacer(minLength: 4)
      if busy {
        ProgressView().controlSize(.mini)
      } else if let mark {
        Circle().fill(mark.gradient).frame(width: 8, height: 8)
      }
    }
  }
}

// MARK: - Look

/// How a pane is pictured: a white symbol on a colour, as System Settings draws its own.
struct PaneLook {
  let symbol: String
  let color: Color

  static let general = PaneLook(symbol: "gearshape.fill", color: Color(nsColor: .systemGray))
  static let tide = PaneLook(symbol: "water.waves", color: Color(red: 0.04, green: 0.55, blue: 0.86))

  /// Each source in its own colour, near its brand's, so they're told apart at a glance.
  static func source(_ id: String) -> PaneLook {
    switch id {
    case "github":
      return PaneLook(symbol: "arrow.triangle.pull", color: Color(red: 0.2, green: 0.22, blue: 0.26))
    case "signal":
      return PaneLook(symbol: "bubble.left.fill", color: Color(red: 0.23, green: 0.46, blue: 0.94))
    case "imessage":
      return PaneLook(symbol: "message.fill", color: Color(red: 0.2, green: 0.76, blue: 0.35))
    case "slack":
      return PaneLook(symbol: "number", color: Color(red: 0.38, green: 0.12, blue: 0.41))
    case "discord":
      return PaneLook(symbol: "gamecontroller.fill", color: Color(red: 0.35, green: 0.4, blue: 0.95))
    case "jmap":
      return PaneLook(symbol: "envelope.fill", color: Color(red: 0.96, green: 0.45, blue: 0.2))
    case "git":
      return PaneLook(symbol: "arrow.triangle.branch", color: Color(red: 0.94, green: 0.31, blue: 0.2))
    default:
      return PaneLook(symbol: "antenna.radiowaves.left.and.right", color: Avatar.color(for: id))
    }
  }
}

/// A rounded square of colour with a white symbol on it.
struct SettingsIcon: View {
  let look: PaneLook
  var size: CGFloat = 20

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size * 0.235, style: .continuous)
    shape
      .fill(look.color.gradient)
      .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
      .overlay(
        Image(systemName: look.symbol)
          .font(.system(size: size * 0.54, weight: .semibold))
          .foregroundStyle(.white)
      )
      .frame(width: size, height: size)
      .shadow(color: .black.opacity(0.16), radius: size > 30 ? 2 : 0.5, y: size > 30 ? 1 : 0.5)
  }
}

/// A person or chat as a coloured circle with initials, or a symbol for a group or channel. Square
/// for a workspace, as Slack draws them.
struct Avatar: View {
  let name: String
  var symbol: String? = nil
  var color: Color? = nil
  var square = false
  var size: CGFloat = 24

  var body: some View {
    let fill = (color ?? Self.color(for: name)).gradient
    ZStack {
      if square {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).fill(fill)
      } else {
        Circle().fill(fill)
      }
      if let symbol {
        Image(systemName: symbol).font(.system(size: size * 0.46, weight: .semibold))
      } else {
        let initials = Self.initials(name)
        Text(initials).font(
          .system(
            size: size * (initials.count > 1 ? 0.38 : 0.46), weight: .semibold, design: .rounded))
      }
    }
    .foregroundStyle(.white)
    .frame(width: size, height: size)
  }

  private static let palette: [Color] = [
    .blue, .indigo, .purple, .pink, .red, .orange, .teal, .green, .brown,
  ]

  /// The same colour for a name every time. Swift's own hash changes with each launch.
  static func color(for name: String) -> Color {
    let n = name.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
    return palette[Int(n % UInt32(palette.count))]
  }

  /// "Alex Example" → "AE", "Priya, Lee" → "PL", "#eng" → "E".
  static func initials(_ name: String) -> String {
    let words = name.split { !$0.isLetter && !$0.isNumber }
    let letters = words.prefix(2).compactMap(\.first)
    return letters.isEmpty ? "?" : String(letters).uppercased()
  }
}

/// The top of a pane: its icon, its name, and what it's for, as System Settings opens its panes.
struct PaneHeader<Accessory: View>: View {
  let look: PaneLook
  let title: String
  let text: String?
  @ViewBuilder var accessory: Accessory

  var body: some View {
    Section {
      VStack(spacing: 6) {
        SettingsIcon(look: look, size: 54).padding(.bottom, 4)
        Text(title).font(.title2.weight(.bold))
        if let text {
          Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        accessory.padding(.top, 4)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 8)
      .padding(.horizontal, 16)
    }
  }
}

/// A dot and a few words in a tinted capsule: how a source or the tide is doing.
struct StatusBadge: View {
  let text: String
  let color: Color
  var busy = false

  var body: some View {
    HStack(spacing: 6) {
      if busy {
        ProgressView().controlSize(.mini)
      } else {
        Circle().fill(color.gradient).frame(width: 8, height: 8)
      }
      Text(text).lineLimit(2).multilineTextAlignment(.center)
    }
    .font(.callout)
    .padding(.horizontal, 11)
    .padding(.vertical, 4)
    .background(Capsule().fill(color.opacity(0.14)))
  }
}

struct ProblemText: View {
  let text: String

  init(_ text: String) {
    self.text = text
  }

  var body: some View {
    Label {
      Text(text)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
    .font(.callout)
  }
}

/// A sentence of explanation, in a row or, with `footer`, under a section.
struct Footnote: View {
  let text: String
  var footer = false

  init(_ text: String, footer: Bool = false) {
    self.text = text
    self.footer = footer
  }

  var body: some View {
    Text(text)
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      // A grouped form puts footers at the trailing edge, which suits buttons, not sentences.
      .multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity, alignment: .leading)
      // In line with the section headers.
      .padding(.horizontal, footer ? 10 : 0)
  }
}

struct LoadingRow: View {
  let text: String

  init(_ text: String) {
    self.text = text
  }

  var body: some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small)
      Text(text).foregroundStyle(.secondary)
    }
  }
}

// MARK: - Health

/// How a source is doing, for its dot in the sidebar and the badge under its name.
struct SourceHealth {
  enum Level { case unavailable, notSetUp, waiting, failing, ok }

  let level: Level
  let text: String

  var color: Color {
    switch level {
    case .ok: return .green
    case .failing: return .red
    case .notSetUp: return .orange
    case .waiting, .unavailable: return .secondary
    }
  }
}

extension AppModel {
  func health(of current: CurrentStatus) -> SourceHealth {
    let unavailable = current.unavailable ?? []
    let native = current.native ?? []
    let isSignal = native.contains(SignalDesktop.capability)
    let isIMessage = native.contains(IMessageApp.capability)
    let isSlack = native.contains(SlackDesktop.capability)
    let isDiscord = native.contains(DiscordDesktop.capability)
    let isGit = native.contains(AppModel.gitCapability)
    if unavailable.contains(SignalDesktop.capability) {
      return SourceHealth(level: .unavailable, text: "Needs Signal Desktop on this Mac")
    }
    if unavailable.contains(SlackDesktop.capability) {
      return SourceHealth(level: .unavailable, text: "Needs Slack Desktop on this Mac")
    }
    if unavailable.contains(DiscordDesktop.capability) {
      return SourceHealth(level: .unavailable, text: "Needs Discord on this Mac")
    }
    if !unavailable.isEmpty {
      return SourceHealth(level: .unavailable, text: "Not available on this Mac")
    }
    if !current.unsetSecrets.isEmpty { return SourceHealth(level: .notSetUp, text: "Not connected") }
    if isSignal, chosenSignalChats.isEmpty {
      return SourceHealth(level: .notSetUp, text: "No chats chosen")
    }
    if isIMessage, chosenIMessageChats.isEmpty {
      return SourceHealth(level: .notSetUp, text: "No chats chosen")
    }
    if isIMessage, iMessageAccess == .denied {
      return SourceHealth(level: .failing, text: "Needs Full Disk Access")
    }
    if isSlack, chosenSlackWorkspaces.isEmpty || slackSummaryText == "None" {
      return SourceHealth(level: .notSetUp, text: "No conversations chosen")
    }
    if isDiscord, chosenDiscordServers.isEmpty || discordSummaryText == "None" {
      return SourceHealth(level: .notSetUp, text: "No channels chosen")
    }
    if isGit, let folders = gitFolders, folders.isEmpty {
      return SourceHealth(level: .notSetUp, text: "No folders chosen")
    }
    if current.lastError != nil { return SourceHealth(level: .failing, text: "Last check failed") }
    guard let polled = current.polledAt else {
      return SourceHealth(level: .waiting, text: "Waiting for the first check")
    }
    let chats = isIMessage ? chosenIMessageChats.count : chosenSignalChats.count
    let who =
      isSignal || isIMessage
      ? "Reading \(chats) chat\(chats == 1 ? "" : "s")"
      : isSlack
        ? "Reading \(slackSummaryText)"
        : isDiscord
          ? "Reading \(discordSummaryText)"
          : isGit && gitFolders != nil
            ? "Watching \(gitSummary(gitFolders ?? []))"
            : current.account.map { "Connected as \($0)" } ?? "Connected"
    return SourceHealth(level: .ok, text: "\(who) · checked \(Ago.short(polled)) ago")
  }

  /// Whether a secret, or the first read after choosing chats, is being checked right now.
  func isChecking(_ current: CurrentStatus) -> Bool {
    let keys = (current.secrets ?? []).map(\.key) + ["chats"]
    return keys.contains { secretStates["\(current.id)/\($0)"] == .checking }
  }
}

// MARK: - General

struct GeneralPane: View {
  @ObservedObject var model: AppModel

  var body: some View {
    Form {
      PaneHeader(
        look: .general, title: "General",
        text: "The shortcut that opens Tideline, whether it starts when you log in, and where it "
          + "keeps its files."
      ) { EmptyView() }
      Section {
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
          isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) })
        )
        .toggleStyle(.switch)
      }
      Section("Files") {
        LabeledContent("Data folder") {
          Button("Show in Finder") { NSWorkspace.shared.open(Paths.home) }
        }
        LabeledContent("Daemon log") {
          Button("Open") { NSWorkspace.shared.open(Paths.daemonLog) }
        }
      }
      Section("Version") {
        LabeledContent("Tideline", value: appVersion)
        LabeledContent("Daemon", value: model.status?.version ?? "Not running")
      }
    }
    .formStyle(.grouped)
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

// MARK: - Tide

/// How tides run: Claude Code on the user's login, or the fake backend when it isn't found.
struct TidePane: View {
  @ObservedObject var model: AppModel

  var body: some View {
    Form {
      PaneHeader(
        look: .tide, title: "Tide",
        text: "Every few minutes, when something new has come in, Claude reads it and updates the "
          + "line: new items, repeats merged, and what to let wash out."
      ) {
        if let badge {
          StatusBadge(text: badge.text, color: badge.color, busy: badge.busy)
        }
      }
      if let status = model.status {
        if let tide = status.tide { runsWith(tide) }
        activity(status)
      } else {
        Section { LoadingRow(model.footer.text) }
      }
    }
    .formStyle(.grouped)
  }

  @ViewBuilder private func runsWith(_ tide: TideInfo) -> some View {
    Section {
      if tide.backend == "claude-cli" {
        LabeledContent("Runs with") { Text("Claude Code (claude -p)") }
        LabeledContent("Model") { Text(tide.model) }
        if let path = tide.claudePath {
          LabeledContent("Claude Code") {
            Text(path).foregroundStyle(.secondary).textSelection(.enabled).truncationMode(.middle)
          }
        }
      } else {
        LabeledContent("Runs with") { Text("The fake tide: one item per thread, no LLM") }
        Footnote(
          "Install Claude Code and sign in with claude in a terminal. Tideline finds it on your "
            + "login shell's PATH within a minute.")
      }
    } header: {
      Text("Claude")
    } footer: {
      Footnote(
        "Tides use your Claude login with no tools, MCP servers or hooks, and can only return "
          + "changes to the line.", footer: true)
    }
  }

  @ViewBuilder private func activity(_ status: DaemonStatus) -> some View {
    Section("Activity") {
      LabeledContent("Last tide") {
        if let last = status.lastTide {
          Text(lastTide(last))
        } else {
          Text("None yet")
        }
      }
      if let error = status.lastTide?.error { ProblemText(error) }
      LabeledContent("Waiting to be read") {
        Text(
          status.pending == 0
            ? "Nothing new"
            : "\(status.pending) new observation\(status.pending == 1 ? "" : "s")")
      }
      LabeledContent("Spent") { Text(String(format: "$%.2f in the last 24 hours", status.spent24h)) }
    }
  }

  private func lastTide(_ t: TideSummary) -> String {
    var text = "\(Ago.short(t.startedAt)) ago"
    if t.status == "running" { text += " · running" }
    if t.status == "error" { text += " · failed" }
    if let cost = t.costUsd, cost > 0 { text += String(format: " · $%.2f", cost) }
    return text
  }

  private var badge: (text: String, color: Color, busy: Bool)? {
    guard let status = model.status else { return nil }
    if let tide = status.tide, tide.backend != "claude-cli" {
      return ("Claude Code wasn't found", .orange, false)
    }
    guard let last = status.lastTide else { return ("No tides yet", .secondary, false) }
    switch last.status {
    case "running": return ("A tide is coming in", .blue, true)
    case "error": return ("The last tide failed", .red, false)
    default: return ("Last tide \(Ago.short(last.startedAt)) ago", .green, false)
    }
  }
}

// MARK: - Sources

/// One source: how it's doing, a field for each secret it needs, and what it reads.
struct CurrentPane: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    let health = model.health(of: current)
    let checking = model.isChecking(current)
    Form {
      PaneHeader(look: .source(current.id), title: current.name, text: current.description) {
        StatusBadge(
          text: checking ? "Checking with \(current.name)…" : health.text, color: health.color,
          busy: checking)
      }
      if let error = current.lastError, !checking, current.unsetSecrets.isEmpty {
        Section { ProblemText(error) }
      }
      if !(current.secrets ?? []).isEmpty {
        Section {
          ForEach(current.secrets ?? [], id: \.key) { secret in
            SecretRow(current: current, secret: secret, model: model)
          }
        }
      }
      if available {
        if has(SignalDesktop.capability) { SignalChatsSection(current: current, model: model) }
        if has(IMessageApp.capability) { IMessageChatsSection(current: current, model: model) }
        if has(SlackDesktop.capability) { SlackSection(current: current, model: model) }
        if has(DiscordDesktop.capability) { DiscordSection(current: current, model: model) }
        if has(AppModel.gitCapability) { GitSection(current: current, model: model) }
      }
    }
    .formStyle(.grouped)
    .safeAreaInset(edge: .bottom, spacing: 0) { doneBar }
  }

  private var available: Bool { (current.unavailable ?? []).isEmpty }
  private func has(_ capability: String) -> Bool { (current.native ?? []).contains(capability) }

  /// While choosing chats or channels: what's chosen so far, and Done, always in reach.
  @ViewBuilder private var doneBar: some View {
    if has(SignalDesktop.capability), model.choosingSignalChats, case .loaded = model.signalChats {
      ChooserBar(summary: SignalChatsSection.summary(model)) {
        model.finishChoosingSignalChats(current: current)
      }
    } else if has(IMessageApp.capability), model.choosingIMessageChats,
      case .loaded = model.iMessageChats
    {
      ChooserBar(summary: IMessageChatsSection.summary(model)) {
        model.finishChoosingIMessageChats(current: current)
      }
    } else if has(SlackDesktop.capability), model.choosingSlack, case .loaded = model.slackWorkspaces {
      ChooserBar(summary: model.chosenSlackWorkspaces.isEmpty ? "None" : model.slackSummaryText) {
        model.finishChoosingSlack(current: current)
      }
    } else if has(DiscordDesktop.capability), model.choosingDiscord,
      case .loaded = model.discordServers
    {
      ChooserBar(summary: model.chosenDiscordServers.isEmpty ? "None" : model.discordSummaryText) {
        model.finishChoosingDiscord(current: current)
      }
    }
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
            Label {
              Text("Saved").foregroundStyle(.secondary)
            } icon: {
              Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            Button("Replace…") { replacing = true }
          }
        }
      } else {
        Text(secret.label).fontWeight(.medium)
        HStack(spacing: 8) {
          SecureField(secret.label, text: $value, prompt: Text("Paste it here"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .onSubmit(save)
          Button("Save", action: save)
            .buttonStyle(.borderedProminent)
            .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
          if secret.set {
            Button("Cancel") {
              replacing = false
              value = ""
            }
          }
        }
        if let help = secret.help { Footnote(help) }
        HStack(spacing: 14) {
          if let link = secret.url, let url = URL(string: link), url.scheme == "https" {
            Link("Create one on \(url.host ?? "the web") ↗", destination: url)
          }
          if secret.importFrom == "gh", model.ghPath != nil {
            Button {
              model.importSecret(current, secret)
            } label: {
              Label("Use GitHub CLI Login", systemImage: "terminal")
            }
            .disabled(busy)
            .help("Runs gh auth token and saves what it prints")
          }
        }
      }
      if case .failed(let message) = state { ProblemText(message) }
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

// MARK: - Choosing chats and channels

/// The title over a chooser, and what choosing means.
struct ChooserHeader: View {
  let title: String
  let text: String

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title)
      Text(text)
        .font(.callout)
        .fontWeight(.regular)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// A chat, conversation or channel to choose: who or what it is, a star for the ones that matter
/// most, and a switch. `covered` is on when a broader choice ("All direct messages") includes it.
struct ChooserRow: View {
  let avatar: Avatar
  let title: String
  var dimTitle = false
  let detail: String
  var preview: String? = nil
  let starred: Bool
  let chosen: Bool
  var covered = false
  let star: () -> Void
  let choose: (Bool) -> Void

  var body: some View {
    HStack(spacing: 10) {
      avatar
      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .lineLimit(1)
          .truncationMode(.tail)
          .foregroundStyle(dimTitle ? .secondary : .primary)
        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        if let preview {
          Text(preview).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
        }
      }
      Spacer(minLength: 8)
      StarButton(starred: starred, action: star)
      Toggle(title, isOn: Binding(get: { chosen || covered }, set: choose))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(covered)
    }
  }
}

/// A workspace or server: turned on, Tideline may read it.
struct ChooserGroupRow: View {
  let avatar: Avatar
  let title: String
  var dimTitle = false
  let detail: String
  let on: Bool
  let set: (Bool) -> Void

  var body: some View {
    HStack(spacing: 10) {
      avatar
      VStack(alignment: .leading, spacing: 1) {
        Text(title).fontWeight(.medium).foregroundStyle(dimTitle ? .secondary : .primary)
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      Toggle(title, isOn: Binding(get: { on }, set: set))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
    }
  }
}

struct StarButton: View {
  let starred: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: starred ? "star.fill" : "star")
        .foregroundStyle(starred ? Color.yellow : Color.secondary)
    }
    .buttonStyle(.borderless)
    .help(starred ? "Matters most. Click to unstar." : "Mark as mattering most")
  }
}

/// A filter field that sits in a row, like a search field.
struct FilterRow: View {
  let prompt: String
  @Binding var text: String

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
      TextField("Filter", text: $text, prompt: Text(prompt))
        .labelsHidden()
        .textFieldStyle(.plain)
      if !text.isEmpty {
        Button {
          text = ""
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
        }
        .buttonStyle(.borderless)
        .help("Clear")
      }
    }
  }
}

/// Pinned under a chooser: what's chosen so far, and Done.
struct ChooserBar: View {
  let summary: String
  let done: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      Divider()
      HStack {
        Text(summary == "None" ? "Nothing chosen yet" : "Chosen: \(summary)")
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer()
        Button("Done", action: done).buttonStyle(.borderedProminent)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 10)
    }
    .background(.bar)
  }
}

/// Which Signal chats Tideline may read. The app enforces this, not the current.
struct SignalChatsSection: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    if model.choosingSignalChats {
      chooser
    } else {
      Section {
        LabeledContent("Chats") {
          HStack(spacing: 8) {
            Text(Self.summary(model)).foregroundStyle(.secondary)
            Button(model.chosenSignalChats.isEmpty ? "Choose Chats…" : "Change…") {
              model.chooseSignalChats()
            }
          }
        }
        if case .failed(let message) = model.secretStates["\(current.id)/chats"] {
          ProblemText(message)
        }
      } footer: {
        if model.chosenSignalChats.isEmpty {
          Footnote(
            "Nothing is read from Signal until you choose chats. macOS will ask whether Tideline "
              + "may use Signal's key from your Keychain: Always Allow saves it asking at every "
              + "launch.", footer: true)
        }
      }
    }
  }

  static func summary(_ model: AppModel) -> String {
    let n = model.chosenSignalChats.count
    guard n > 0 else { return "None" }
    let chats = n == 1 ? "1 chat" : "\(n) chats"
    let starred = model.prioritySignalChats.count
    return starred > 0 ? "\(chats), \(starred) ★" : chats
  }

  @ViewBuilder private var chooser: some View {
    switch model.signalChats {
    case .notLoaded, .loading:
      Section { LoadingRow("Opening Signal's database…") }
    case .failed(let message):
      Section {
        ProblemText(message)
        HStack {
          Spacer()
          Button("Cancel") { model.choosingSignalChats = false }
          Button("Try Again") {
            model.signalChats = .notLoaded
            model.chooseSignalChats()
          }
        }
      }
    case .loaded(let chats):
      Section {
        ForEach(chats) { row($0) }
      } header: {
        ChooserHeader(
          title: "Choose Chats",
          text: "Messages from these chats are copied into Tideline and read by Claude in tides. "
            + "Star the ones that matter most: anything asked or planned there is treated as "
            + "important.")
      }
    }
  }

  private func row(_ chat: SignalChat) -> some View {
    let starred = model.prioritySignalChats.contains(chat.id)
    let avatar =
      chat.isNoteToSelf
      ? Avatar(name: chat.name, symbol: "note.text", color: PaneLook.source("signal").color)
      : Avatar(name: chat.name, symbol: chat.isGroup ? "person.2.fill" : nil)
    return ChooserRow(
      avatar: avatar, title: chat.name, detail: detail(chat), starred: starred,
      chosen: model.chosenSignalChats.contains(chat.id),
      star: { model.setSignalPriority(chat.id, on: !starred) },
      choose: { model.setSignalChat(chat.id, chosen: $0) })
  }

  private func detail(_ chat: SignalChat) -> String {
    let kind = chat.isNoteToSelf ? "Your notes" : chat.isGroup ? "Group" : "Direct message"
    guard let active = chat.activeAt else { return kind }
    return "\(kind) · active \(Ago.short(ISO8601DateFormatter().string(from: active))) ago"
  }
}

/// Which Messages chats Tideline may read. The app enforces this, not the current. Reading them
/// takes Full Disk Access, which only the user can turn on; names come from Contacts.
struct IMessageChatsSection: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    Group {
      if model.choosingIMessageChats {
        chooser
      } else {
        Section {
          LabeledContent("Chats") {
            HStack(spacing: 8) {
              Text(Self.summary(model)).foregroundStyle(.secondary)
              Button(model.chosenIMessageChats.isEmpty ? "Choose Chats…" : "Change…") {
                model.chooseIMessageChats()
              }
            }
          }
          if !model.chosenIMessageChats.isEmpty, model.iMessageAccess == .denied {
            accessRow
          }
          if case .failed(let message) = model.secretStates["\(current.id)/chats"] {
            ProblemText(message)
          }
        } footer: {
          if model.chosenIMessageChats.isEmpty {
            Footnote(
              "Nothing is read from Messages until you choose chats. Tideline reads Messages' "
                + "history on this Mac, which needs Full Disk Access, and names people from your "
                + "Contacts, so phone numbers and email addresses are never copied.", footer: true)
          }
        }
      }
    }
    .onAppear { model.iMessageAccess = IMessageApp.access }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
      _ in model.iMessageAccess = IMessageApp.access
    }
  }

  static func summary(_ model: AppModel) -> String {
    let n = model.chosenIMessageChats.count
    guard n > 0 else { return "None" }
    let chats = n == 1 ? "1 chat" : "\(n) chats"
    let starred = model.priorityIMessageChats.count
    return starred > 0 ? "\(chats), \(starred) ★" : chats
  }

  private var accessRow: some View {
    LabeledContent("Full Disk Access") {
      Button("Open Privacy & Security…") { IMessageApp.openFullDiskAccessSettings() }
    }
  }

  @ViewBuilder private var chooser: some View {
    switch model.iMessageChats {
    case .notLoaded, .loading:
      Section { LoadingRow("Reading Messages…") }
    case .needsAccess:
      Section {
        ProblemText("Tideline needs Full Disk Access to read Messages.")
        Footnote(
          "In System Settings → Privacy & Security → Full Disk Access, turn on Tideline, then try "
            + "again. If it still can't read Messages, quit and reopen Tideline.")
        HStack {
          Spacer()
          Button("Cancel") {
            model.choosingIMessageChats = false
            model.iMessageChats = .notLoaded
          }
          Button("Open Privacy & Security…") { IMessageApp.openFullDiskAccessSettings() }
          Button("Try Again") {
            model.iMessageChats = .notLoaded
            model.chooseIMessageChats()
          }
        }
      }
    case .failed(let message):
      Section {
        ProblemText(message)
        HStack {
          Spacer()
          Button("Cancel") {
            model.choosingIMessageChats = false
            model.iMessageChats = .notLoaded
          }
          Button("Try Again") {
            model.iMessageChats = .notLoaded
            model.chooseIMessageChats()
          }
        }
      }
    case .loaded(let chats):
      Section {
        if chats.isEmpty {
          Text("Messages has no chats on this Mac yet.").foregroundStyle(.secondary)
        }
        ForEach(chats) { row($0) }
      } header: {
        ChooserHeader(
          title: "Choose Chats",
          text: "Messages from these chats are copied into Tideline and read by Claude in tides. "
            + "Star the ones that matter most: anything asked or planned there is treated as "
            + "important.")
      } footer: {
        if !ContactNames.isAllowed {
          HStack(alignment: .firstTextBaseline) {
            Footnote(
              "Tideline can't read your Contacts, so chats show numbers and addresses here, and "
                + "Claude sees “Unknown contact”.", footer: true)
            Spacer()
            Button("Open Privacy & Security…") { IMessageApp.openContactsSettings() }
              .controlSize(.small)
          }
        }
      }
    }
  }

  private func row(_ chat: IMessageChat) -> some View {
    let starred = model.priorityIMessageChats.contains(chat.id)
    let avatar =
      chat.isNoteToSelf
      ? Avatar(name: chat.name, symbol: "note.text", color: PaneLook.source("imessage").color)
      : Avatar(name: chat.name, symbol: chat.isGroup ? "person.2.fill" : nil)
    return ChooserRow(
      avatar: avatar, title: chat.name, detail: detail(chat), starred: starred,
      chosen: model.chosenIMessageChats.contains(chat.id),
      star: { model.setIMessagePriority(chat.id, on: !starred) },
      choose: { model.setIMessageChat(chat.id, chosen: $0) })
  }

  private func detail(_ chat: IMessageChat) -> String {
    var kind = chat.isNoteToSelf ? "Your notes" : chat.isGroup ? "Group" : "Direct message"
    if let service = chat.textService { kind += " · \(service)" }
    guard let active = chat.activeAt else { return kind }
    return "\(kind) · active \(Ago.short(ISO8601DateFormatter().string(from: active))) ago"
  }
}

/// Slack: which workspaces Tideline may read (the app enforces this), and which conversations in
/// them the Slack current reads (ext/channels.json, which Claude may edit too).
struct SlackSection: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    if model.choosingSlack {
      chooser
    } else {
      Section {
        LabeledContent("Conversations") {
          HStack(spacing: 8) {
            Text(model.chosenSlackWorkspaces.isEmpty ? "None" : model.slackSummaryText)
              .foregroundStyle(.secondary)
            Button(model.chosenSlackWorkspaces.isEmpty ? "Choose…" : "Change…") {
              model.chooseSlack()
            }
          }
        }
        if !model.chosenSlackWorkspaces.isEmpty {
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
          ProblemText(message)
        }
      } footer: {
        if model.chosenSlackWorkspaces.isEmpty {
          Footnote(
            "Nothing is read from Slack until you choose workspaces and conversations. Tideline "
              + "reads the Slack app's own cache on this Mac, so it needs no token. macOS may ask "
              + "whether Tideline can access data from other apps.", footer: true)
        }
      }
    }
  }

  @ViewBuilder private var chooser: some View {
    switch model.slackWorkspaces {
    case .notLoaded, .loading:
      Section { LoadingRow("Reading Slack's cache…") }
    case .failed(let message):
      Section {
        ProblemText(message)
        HStack {
          Spacer()
          Button("Cancel") { model.choosingSlack = false }
          Button("Try Again") { model.chooseSlack() }
        }
      }
    case .loaded(let workspaces):
      Section {
        if workspaces.isEmpty {
          Text("Slack hasn't cached any workspaces yet. Open Slack and sign in.")
            .foregroundStyle(.secondary)
        }
        ForEach(workspaces) { ws in
          ChooserGroupRow(
            avatar: Avatar(name: ws.name, square: true, size: 26), title: ws.name,
            detail: detail(ws), on: model.chosenSlackWorkspaces.contains(ws.id),
            set: { model.setSlackWorkspace(ws, on: $0) })
        }
      } header: {
        ChooserHeader(
          title: "Workspaces",
          text: "Turn on the workspaces Tideline may read, then choose conversations in each. "
            + "Their messages are copied into Tideline and read by Claude in tides. Star the ones "
            + "that matter most.")
      }
      ForEach(workspaces.filter { model.chosenSlackWorkspaces.contains($0.id) }) { ws in
        SlackConversationsSection(ws: ws, model: model)
      }
    }
  }

  private func detail(_ ws: SlackWorkspace) -> String {
    let n = ws.conversations.count
    let site = ws.domain.map { "\($0).slack.com · " } ?? ""
    return "\(site)\(n) conversation\(n == 1 ? "" : "s")"
  }
}

/// The conversations in one workspace that's turned on.
struct SlackConversationsSection: View {
  let ws: SlackWorkspace
  @ObservedObject var model: AppModel
  @State private var filter = ""
  @State private var showAll = false

  private static let shown = 12
  private var allDMs: Bool { model.slackChannels.directMessages(in: ws) }

  var body: some View {
    Section {
      Toggle(
        "All direct messages",
        isOn: Binding(get: { allDMs }, set: { model.setSlackDirectMessages($0, in: ws) })
      )
      .toggleStyle(.switch)
      HStack(spacing: 8) {
        Button("Select Channels I've Talked In This Week") {
          model.chooseSlackConversationsTalkedIn(ws)
        }
        .help("Chooses every conversation where you sent a message in the last 7 days")
        if let note = model.slackNotes[ws.id] {
          Text(note).font(.caption).foregroundStyle(.secondary)
        }
      }
      FilterRow(prompt: "Filter conversations", text: $filter)
      ForEach(visible) { row($0) }
      if hidden > 0 {
        Button("Show \(hidden) More") { showAll = true }.buttonStyle(.link)
      }
    } header: {
      HStack(spacing: 6) {
        Avatar(name: ws.name, square: true, size: 16)
        Text(ws.name)
      }
    }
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
    let slack = PaneLook.source("slack").color
    let avatar: Avatar
    switch c.kind {
    case .channel: avatar = Avatar(name: c.name, symbol: "number", color: slack)
    case .privateChannel: avatar = Avatar(name: c.name, symbol: "lock.fill", color: slack)
    case .im: avatar = Avatar(name: c.name)
    case .mpim: avatar = Avatar(name: c.name, symbol: "person.2.fill")
    }
    return ChooserRow(
      avatar: avatar, title: c.name, detail: describe(c), starred: starred,
      chosen: model.slackChannels.isChosen(c, in: ws),
      // With "All direct messages" on, DMs are read whatever their own switch says.
      covered: c.isDirect && allDMs,
      star: { model.setSlackStar(c, on: !starred, in: ws) },
      choose: { model.setSlackConversation(c, chosen: $0, in: ws) })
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

/// Git: the folders whose repositories Tideline reads pushes from. They live in the daemon's
/// config.json, not the current's ext/, because they're what the current can reach.
struct GitSection: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    Section {
      if let folders = model.gitFolders {
        ForEach(folders) { folder in
          HStack(spacing: 10) {
            Avatar(
              name: folder.path, symbol: "folder.fill", color: PaneLook.source("git").color,
              square: true, size: 26)
            VStack(alignment: .leading, spacing: 2) {
              Text(Self.display(folder.path))
              Text(folder.repos == 0 ? "No repositories found" : model.gitSummary([folder]))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Remove") { model.removeGitFolder(folder, current: current) }
          }
        }
        LabeledContent(folders.isEmpty ? "Folders" : "") {
          Button(folders.isEmpty ? "Choose…" : "Add Folder…") { model.addGitFolders(current: current) }
        }
      } else {
        LoadingRow("Asking the daemon…")
      }
      if case .failed(let message) = model.secretStates["\(current.id)/chats"] {
        ProblemText(message)
      }
    } footer: {
      Footnote(
        "Tideline reads git's own record of your pushes from the repositories in these folders, up "
          + "to three folders down, whatever you push with. The tide gets the branch and your commit "
          + "messages, never code. When a push looks like it finishes something you kept, it asks "
          + "whether it's done.", footer: true)
    }
  }

  /// ~/dev rather than /Users/you/dev.
  static func display(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
  }
}

/// Discord: which servers Tideline may read (the app enforces this), and which channels in them the
/// Discord current reads (ext/channels.json, which Claude may edit too).
struct DiscordSection: View {
  let current: CurrentStatus
  @ObservedObject var model: AppModel

  var body: some View {
    if model.choosingDiscord {
      chooser
    } else {
      Section {
        LabeledContent("Channels") {
          HStack(spacing: 8) {
            Text(model.chosenDiscordServers.isEmpty ? "None" : model.discordSummaryText)
              .foregroundStyle(.secondary)
            Button(model.chosenDiscordServers.isEmpty ? "Choose…" : "Change…") {
              model.chooseDiscord()
            }
          }
        }
        if !model.chosenDiscordServers.isEmpty {
          LabeledContent("Channel list") {
            Button("Show in Finder") {
              NSWorkspace.shared.activateFileViewerSelecting([DiscordDesktop.channelsFile])
            }
          }
          .help(
            "channels.json: which channels Tideline reads. Edit it, or ask Claude to, e.g. "
              + "“also watch #announcements”. Only servers turned on here are ever read.")
        }
        if case .failed(let message) = model.secretStates["\(current.id)/chats"] {
          ProblemText(message)
        }
      } footer: {
        if model.chosenDiscordServers.isEmpty {
          Footnote(
            "Nothing is read from Discord until you choose servers and channels. Tideline reads "
              + "the Discord app's own cache on this Mac, so it needs no token. That cache only has "
              + "what Discord loaded when you opened a channel, so messages arrive when you next "
              + "open it.", footer: true)
        }
      }
    }
  }

  @ViewBuilder private var chooser: some View {
    switch model.discordServers {
    case .notLoaded, .loading:
      Section { LoadingRow("Reading Discord's cache…") }
    case .failed(let message):
      Section {
        ProblemText(message)
        HStack {
          Spacer()
          Button("Cancel") { model.cancelChoosingDiscord() }
          Button("Try Again") { model.chooseDiscord() }
        }
      }
    case .loaded(let servers):
      Section { names }
      Section {
        if servers.isEmpty {
          Text("Discord hasn't cached any channels yet. Open Discord and read a few.")
            .foregroundStyle(.secondary)
        }
        ForEach(servers) { s in
          ChooserGroupRow(
            avatar: Self.avatar(s), title: s.label,
            dimTitle: s.name == nil && !s.isDirectMessages, detail: detail(s),
            on: model.chosenDiscordServers.contains(s.id),
            set: { model.setDiscordServer(s, on: $0) })
        }
      } header: {
        ChooserHeader(
          title: "Servers",
          text: "Turn on the servers Tideline may read, then choose channels in each. Only channels "
            + "you've opened in Discord in the last three weeks are listed. Their messages are "
            + "copied into Tideline and read by Claude in tides. Star the ones that matter most.")
      }
      ForEach(servers.filter { model.chosenDiscordServers.contains($0.id) }) { s in
        DiscordChannelsSection(server: s, model: model)
      }
    }
  }

  static func avatar(_ s: DiscordServer, size: CGFloat = 26) -> Avatar {
    if s.isDirectMessages {
      return Avatar(
        name: s.label, symbol: "bubble.left.and.bubble.right.fill",
        color: PaneLook.source("discord").color, size: size)
    }
    if s.name == nil { return Avatar(name: s.label, symbol: "questionmark", color: .gray, size: size) }
    return Avatar(name: s.label, size: size)
  }

  private func detail(_ s: DiscordServer) -> String {
    let n = s.channels.count
    var text = "\(n) \(s.isDirectMessages ? "conversation" : "channel")\(n == 1 ? "" : "s") cached"
    if let yours = s.lastYours {
      text += " · you posted \(DiscordChannelsSection.ago(yours)) ago"
    } else if let active = s.lastActivity {
      text += " · active \(DiscordChannelsSection.ago(active)) ago"
    }
    return text
  }

  /// Discord keeps no names on disk; Tideline reads them off its window as the user moves around.
  @ViewBuilder private var names: some View {
    if Accessibility.isTrusted {
      Label {
        Footnote(
          "Discord doesn't save server or channel names. With this open, click through the servers "
            + "and channels you want in Discord, and their names appear here.")
      } icon: {
        Image(systemName: "info.circle.fill").foregroundStyle(.blue)
      }
    } else {
      VStack(alignment: .leading, spacing: 6) {
        Label {
          Footnote(
            "Discord doesn't save server or channel names. Tideline can read them from Discord's "
              + "window title as you move around, with Accessibility permission.")
        } icon: {
          Image(systemName: "info.circle.fill").foregroundStyle(.blue)
        }
        Button("Allow Accessibility…") { Accessibility.requestTrust() }
      }
    }
  }
}

/// The channels in one server that's turned on.
struct DiscordChannelsSection: View {
  let server: DiscordServer
  @ObservedObject var model: AppModel
  @State private var filter = ""
  @State private var showAll = false

  private static let shown = 12
  private var all: Bool { model.discordChannels.all(in: server) }

  var body: some View {
    Section {
      Toggle(
        server.isDirectMessages ? "All direct messages" : "Every channel I open in this server",
        isOn: Binding(get: { all }, set: { model.setDiscordAll($0, in: server) })
      )
      .toggleStyle(.switch)
      HStack(spacing: 8) {
        Button("Select Channels I've Talked In This Week") {
          model.chooseDiscordChannelsTalkedIn(server)
        }
        .help("Chooses every channel where you sent a message in the last 7 days")
        if let note = model.discordNotes[server.id] {
          Text(note).font(.caption).foregroundStyle(.secondary)
        }
      }
      if server.channels.count > 6 {
        FilterRow(prompt: "Filter channels", text: $filter)
      }
      ForEach(visible) { row($0) }
      if hidden > 0 {
        Button("Show \(hidden) More") { showAll = true }.buttonStyle(.link)
      }
    } header: {
      HStack(spacing: 6) {
        DiscordSection.avatar(server, size: 16)
        Text(server.label)
      }
    }
  }

  private var matching: [DiscordChannel] {
    let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
    guard !q.isEmpty else { return server.channels }
    return server.channels.filter {
      $0.label.lowercased().contains(q) || ($0.preview?.lowercased().contains(q) ?? false)
    }
  }

  private var visible: [DiscordChannel] {
    showAll || !filter.isEmpty ? matching : Array(matching.prefix(Self.shown))
  }

  private var hidden: Int { matching.count - visible.count }

  private func row(_ c: DiscordChannel) -> some View {
    let starred = model.discordChannels.isStarred(c, in: server)
    let discord = PaneLook.source("discord").color
    let avatar: Avatar
    switch c.kind {
    case .text: avatar = Avatar(name: c.label, symbol: "number", color: c.name == nil ? .gray : discord)
    case .thread: avatar = Avatar(name: c.label, symbol: "text.bubble.fill", color: discord)
    case .forum:
      avatar = Avatar(
        name: c.label, symbol: "bubble.left.and.text.bubble.right.fill",
        color: c.name == nil ? .gray : discord)
    case .direct: avatar = Avatar(name: c.people.first ?? c.label)
    case .group: avatar = Avatar(name: c.label, symbol: "person.2.fill")
    }
    return ChooserRow(
      avatar: avatar, title: c.label, dimTitle: c.name == nil && !c.isDirect, detail: describe(c),
      preview: c.name == nil || c.isDirect ? c.preview : nil, starred: starred,
      chosen: model.discordChannels.isChosen(c, in: server),
      // With "every channel" on, each is read whatever its own switch says; so is each post in a
      // chosen forum.
      covered: all || inChosenForum(c),
      star: { model.setDiscordStar(c, on: !starred, in: server) },
      choose: { model.setDiscordChannel(c, chosen: $0, in: server) })
  }

  private func inChosenForum(_ c: DiscordChannel) -> Bool {
    guard c.inForum, let forum = server.channels.first(where: { $0.id == c.parent }) else {
      return false
    }
    return model.discordChannels.isChosen(forum, in: server)
  }

  private func describe(_ c: DiscordChannel) -> String {
    let kind: String
    switch c.kind {
    case .text: kind = "Channel"
    case .forum: kind = c.posts == 1 ? "Forum · 1 post" : "Forum · \(c.posts) posts"
    case .thread:
      let noun = c.inForum ? "Post" : "Thread"
      kind = c.parentName.map { "\(noun) in #\($0)" } ?? noun
    case .direct: kind = "Direct message"
    case .group: kind = "Group DM"
    }
    if let yours = c.lastYours { return "\(kind) · you posted \(Self.ago(yours)) ago" }
    if let active = c.lastActivity { return "\(kind) · active \(Self.ago(active)) ago" }
    return kind
  }

  static func ago(_ time: Double) -> String {
    Ago.short(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: time)))
  }
}
