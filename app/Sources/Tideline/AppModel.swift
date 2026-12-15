import AppKit
import ServiceManagement

let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"

/// Everything the panel shows, kept in step with the daemon over its socket.
@MainActor
final class AppModel: ObservableObject {
  enum Connection: Equatable {
    case connecting, connected
    case failed(String)
  }

  @Published var floating: [LineItem] = []
  @Published var kept: [LineItem] = []
  @Published var status: DaemonStatus?
  @Published var connection: Connection = .connecting
  /// What's typed in the input. Filters the line as you type; Return adds it as a kept item.
  @Published var draft = ""
  /// A one-off message, e.g. "Tell Sam?" after marking something done.
  @Published var notice: String?
  @Published var focusRequest = 0
  @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
  /// The shortcut that opens the panel from any app; nil when turned off in Settings.
  @Published private(set) var shortcut = Shortcut.saved
  /// Whether registering it failed, which means another app holds it.
  @Published private(set) var shortcutFailed = false
  /// Per secret ("github/token"): a check in progress, or why the last one failed.
  @Published var secretStates: [String: SecretState] = [:]
  /// Where the GitHub CLI is, once looked for; nil while unknown or missing.
  @Published var ghPath: String?

  enum SecretState: Equatable {
    case checking
    case failed(String)
  }

  /// Choosing Signal chats in Settings. The list loads only when asked for, since opening Signal's
  /// database is what makes macOS ask for Signal's Keychain item.
  @Published var choosingSignalChats = false
  @Published var signalChats: SignalChatList = .notLoaded
  @Published var chosenSignalChats = Set(SignalDesktop.chosenChats)
  @Published var prioritySignalChats = Set(SignalDesktop.priorityChats)

  enum SignalChatList: Equatable {
    case notLoaded, loading
    case loaded([SignalChat])
    case failed(String)
  }

  /// Choosing iMessage chats in Settings. Messages' database is read only when asked for, and
  /// Contacts asked about only then.
  @Published var choosingIMessageChats = false
  @Published var iMessageChats: IMessageChatList = .notLoaded
  @Published var chosenIMessageChats = Set(IMessageApp.chosenChats)
  @Published var priorityIMessageChats = Set(IMessageApp.priorityChats)
  /// Whether Tideline can read Messages' database: Full Disk Access, which only the user can turn
  /// on. Checked again whenever the app comes back to the front.
  @Published var iMessageAccess = IMessageApp.access

  enum IMessageChatList: Equatable {
    case notLoaded, loading
    case loaded([IMessageChat])
    case needsAccess
    case failed(String)
  }

  /// Choosing Slack workspaces and conversations in Settings. Slack's cache is read only when
  /// asked for, since that is what may make macOS ask about other apps' data.
  @Published var choosingSlack = false
  @Published var slackWorkspaces: SlackWorkspaceList = .notLoaded
  /// Which workspaces Tideline may read. The app enforces this.
  @Published var chosenSlackWorkspaces = Set(SlackDesktop.chosenWorkspaces)
  /// Which conversations the Slack current reads: ext/channels.json, as last read or saved.
  @Published var slackChannels = SlackChannelsFile.load()
  /// What "Select Channels I've Talked In" did, per workspace.
  @Published var slackNotes: [String: String] = [:]

  enum SlackWorkspaceList {
    case notLoaded, loading
    case loaded([SlackWorkspace])
    case failed(String)
  }

  /// Choosing Discord servers and channels in Settings. Discord's cache is read only when asked for.
  @Published var choosingDiscord = false
  @Published var discordServers: DiscordServerList = .notLoaded
  /// Which servers Tideline may read ("@me" for DMs). The app enforces this.
  @Published var chosenDiscordServers = Set(DiscordDesktop.chosenServers)
  /// Which channels the Discord current reads: ext/channels.json, as last read or saved.
  @Published var discordChannels = DiscordChannelsFile.load()
  /// What "Select Channels I've Talked In" did, per server.
  @Published var discordNotes: [String: String] = [:]
  /// Watches Discord's window while choosing, to learn names as the user clicks around Discord.
  private var discordWatch: Task<Void, Never>?

  enum DiscordServerList {
    case notLoaded, loading
    case loaded([DiscordServer])
    case failed(String)
  }

  let supervisor = Supervisor()
  var closePanel: () -> Void = {}
  var openSettings: () -> Void = {}
  /// Takes over the screen to scour the tides: the line as a cloud above the windows, afloat.
  var openScour: () -> Void = {}
  /// What the shortcut does: show the panel, or hide it if it's showing.
  var togglePanel: () -> Void = {}
  private var hotKey: HotKey?
  private var conn: RPCConnection?
  private var retry: Task<Void, Never>?

  init() {}

  /// For snapshots: fixed data, no daemon.
  init(preview floating: [LineItem], kept: [LineItem], status: DaemonStatus?) {
    self.floating = floating
    self.kept = kept
    self.status = status
    connection = .connected
  }

  // MARK: - Connection

  func start() {
    supervisor.onChange = { [weak self] state in
      Task { @MainActor in self?.supervisorChanged(state) }
    }
    supervisor.start()
    connectSoon(after: 0.3)
  }

  private func supervisorChanged(_ state: Supervisor.State) {
    if case .failed(let message) = state, conn == nil { connection = .failed(message) }
  }

  private func connectSoon(after seconds: Double) {
    retry?.cancel()
    retry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled else { return }
      await self?.connect()
    }
  }

  private func connect() async {
    do {
      let c = try RPCConnection.connect(to: Paths.socket.path)
      c.handle("native.capabilities") { _ in NativeBridge.capabilities }
      c.handle("native.call") { params in try await NativeBridge.call(params) }
      c.handle("items.changed") { [weak self] _ in
        await self?.refresh()
        return nil
      }
      c.onClose = { [weak self] in
        Task { @MainActor in self?.disconnected() }
      }
      conn = c
      _ = try await c.call("hello", ["client": "app", "version": appVersion])
      connection = .connected
      supervisor.markHealthy()
      await refresh()
      loadGitFolders()
    } catch {
      conn?.close()
      conn = nil
      if connection == .connected { connection = .connecting }
      connectSoon(after: 1)
    }
  }

  private func disconnected() {
    conn = nil
    if connection == .connected { connection = .connecting }
    connectSoon(after: 1)
  }

  func refresh() async {
    guard let conn else { return }
    do {
      let line = try await conn.call("line", nil, as: LineResponse.self)
      floating = line.floating
      kept = line.kept
      status = try await conn.call("status", nil, as: DaemonStatus.self)
      offerSetupOnce()
    } catch {
      notice = error.localizedDescription
    }
  }

  // MARK: - Setup

  /// Sources that can't run until the user gives them something, e.g. GitHub without a token.
  /// Only while none is connected: after that the tide has something to read, and the others
  /// (email for someone not on Fastmail) are optional, waiting in Settings.
  var needingSetup: [CurrentStatus] {
    let withSecrets = (status?.currents ?? []).filter { !($0.secrets ?? []).isEmpty }
    if withSecrets.contains(where: { $0.unsetSecrets.isEmpty }) { return [] }
    return withSecrets
  }

  /// The first time the app finds a source that needs a token, it opens Settings by itself. After
  /// that the panel's setup row is the reminder.
  private func offerSetupOnce() {
    let key = "offeredSetup"
    guard !needingSetup.isEmpty, !UserDefaults.standard.bool(forKey: key) else { return }
    UserDefaults.standard.set(true, forKey: key)
    openSettings()
  }

  /// Sends a secret to the daemon, which stores it and polls with it straight away. Returns
  /// whether that poll worked.
  @discardableResult
  func setSecret(_ current: CurrentStatus, _ secret: SecretStatus, value: String) async -> Bool {
    let id = "\(current.id)/\(secret.key)"
    guard let conn else {
      secretStates[id] = .failed("Not connected to the daemon yet.")
      return false
    }
    secretStates[id] = .checking
    do {
      let check = try await conn.call(
        "secrets.set", ["current": current.id, "key": secret.key, "value": value],
        as: SecretCheck.self)
      secretStates[id] = check.ok ? nil : .failed(check.error ?? "\(current.name) refused it.")
      await refresh()
      return check.ok
    } catch {
      secretStates[id] = .failed(error.localizedDescription)
      return false
    }
  }

  func chooseSignalChats() {
    choosingSignalChats = true
    if case .loaded = signalChats { return }
    signalChats = .loading
    Task {
      do {
        let chats = try await Task.detached { try SignalReader.shared.recentChats() }.value
        signalChats = .loaded(chats)
      } catch {
        signalChats = .failed(error.localizedDescription)
      }
    }
  }

  func setSignalChat(_ id: String, chosen: Bool) {
    if chosen { chosenSignalChats.insert(id) } else { chosenSignalChats.remove(id) }
    SignalDesktop.chosenChats = chosenSignalChats.sorted()
    if !chosen { setSignalPriority(id, on: false) }
  }

  /// Starring a chat chooses it too: a chat can't matter most and go unread.
  func setSignalPriority(_ id: String, on: Bool) {
    if on { prioritySignalChats.insert(id) } else { prioritySignalChats.remove(id) }
    SignalDesktop.priorityChats = prioritySignalChats.sorted()
    if on, !chosenSignalChats.contains(id) { setSignalChat(id, chosen: true) }
  }

  /// Done choosing: read the chosen chats now rather than at the next scheduled poll.
  func finishChoosingSignalChats(current: CurrentStatus) {
    choosingSignalChats = false
    guard !chosenSignalChats.isEmpty, let conn else { return }
    let id = "\(current.id)/chats"
    secretStates[id] = .checking
    Task {
      do {
        let check = try await conn.call("currents.poll", ["current": current.id], as: SecretCheck.self)
        secretStates[id] = check.ok ? nil : .failed(check.error ?? "Signal couldn't be read.")
      } catch {
        secretStates[id] = .failed(error.localizedDescription)
      }
      await refresh()
    }
  }

  // MARK: - iMessage

  func chooseIMessageChats() {
    choosingIMessageChats = true
    if case .loaded = iMessageChats { return }
    iMessageChats = .loading
    Task {
      // Names come from Contacts. Ask now, while the user is choosing: never in the background.
      _ = await ContactNames.requestAccess()
      iMessageAccess = IMessageApp.access
      switch iMessageAccess {
      case .denied:
        iMessageChats = .needsAccess
      case .missing:
        iMessageChats = .failed("Messages hasn't been used on this Mac yet.")
      case .allowed:
        do {
          let chats = try await Task.detached { try IMessageReader.shared.recentChats() }.value
          iMessageChats = .loaded(chats)
        } catch {
          iMessageChats = .failed(error.localizedDescription)
        }
      }
    }
  }

  func setIMessageChat(_ id: String, chosen: Bool) {
    if chosen { chosenIMessageChats.insert(id) } else { chosenIMessageChats.remove(id) }
    IMessageApp.chosenChats = chosenIMessageChats.sorted()
    if !chosen { setIMessagePriority(id, on: false) }
  }

  /// Starring a chat chooses it too: a chat can't matter most and go unread.
  func setIMessagePriority(_ id: String, on: Bool) {
    if on { priorityIMessageChats.insert(id) } else { priorityIMessageChats.remove(id) }
    IMessageApp.priorityChats = priorityIMessageChats.sorted()
    if on, !chosenIMessageChats.contains(id) { setIMessageChat(id, chosen: true) }
  }

  /// Done choosing: read the chosen chats now rather than at the next scheduled poll.
  func finishChoosingIMessageChats(current: CurrentStatus) {
    choosingIMessageChats = false
    guard !chosenIMessageChats.isEmpty, let conn else { return }
    let id = "\(current.id)/chats"
    secretStates[id] = .checking
    Task {
      do {
        let check = try await conn.call("currents.poll", ["current": current.id], as: SecretCheck.self)
        secretStates[id] = check.ok ? nil : .failed(check.error ?? "Messages couldn't be read.")
      } catch {
        secretStates[id] = .failed(error.localizedDescription)
      }
      await refresh()
    }
  }

  // MARK: - Slack

  /// Picks up edits Claude (or the user) made to ext/channels.json.
  func reloadSlackChannels() {
    slackChannels = SlackChannelsFile.load()
  }

  func chooseSlack() {
    choosingSlack = true
    reloadSlackChannels()
    slackWorkspaces = .loading
    Task {
      do {
        let list = try await Task.detached { try SlackReader.shared.allWorkspaces() }.value
        slackWorkspaces = .loaded(list)
      } catch {
        slackWorkspaces = .failed(error.localizedDescription)
      }
    }
  }

  func setSlackWorkspace(_ ws: SlackWorkspace, on: Bool) {
    if on { chosenSlackWorkspaces.insert(ws.id) } else { chosenSlackWorkspaces.remove(ws.id) }
    SlackDesktop.chosenWorkspaces = chosenSlackWorkspaces.sorted()
    // Its entry in channels.json carries its name, so Claude can find it there.
    if on { editSlackChannels { $0.ensure(ws) } }
  }

  func setSlackConversation(_ c: SlackConversation, chosen: Bool, in ws: SlackWorkspace) {
    editSlackChannels { $0.set(c, chosen: chosen, in: ws) }
  }

  func setSlackStar(_ c: SlackConversation, on: Bool, in ws: SlackWorkspace) {
    editSlackChannels { $0.setStar(c, on, in: ws) }
  }

  func setSlackDirectMessages(_ on: Bool, in ws: SlackWorkspace) {
    editSlackChannels { $0.setDirectMessages(on, in: ws) }
  }

  /// Chooses every conversation where the user sent something in the last `days` days, as far as
  /// Slack's cache knows.
  func chooseSlackConversationsTalkedIn(_ ws: SlackWorkspace, days: Double = 7) {
    let since = Date().timeIntervalSince1970 - days * 86_400
    let recent = ws.conversations.filter { ($0.lastYours ?? 0) >= since }
    let added = recent.filter { !slackChannels.isChosen($0, in: ws) }
    editSlackChannels { file in
      for c in added { file.set(c, chosen: true, in: ws) }
    }
    slackNotes[ws.id] =
      recent.isEmpty
      ? "You haven't posted here in the last week."
      : added.isEmpty
        ? "All \(recent.count) were already chosen."
        : "Added \(added.count) of \(recent.count)."
  }

  /// Re-reads the file before changing it: Claude may have edited it since.
  private func editSlackChannels(_ change: (inout SlackChannelsFile) -> Void) {
    var file = SlackChannelsFile.load()
    change(&file)
    do {
      try file.save()
      slackChannels = file
    } catch {
      notice = "Couldn't save Slack's channel list: \(error.localizedDescription)"
    }
  }

  /// Done choosing: read now rather than at the next scheduled poll, and let go of the cache.
  func finishChoosingSlack(current: CurrentStatus) {
    choosingSlack = false
    slackNotes = [:]
    slackWorkspaces = .notLoaded
    guard !chosenSlackWorkspaces.isEmpty, let conn else { return }
    let id = "\(current.id)/chats"
    secretStates[id] = .checking
    Task {
      do {
        let check = try await conn.call("currents.poll", ["current": current.id], as: SecretCheck.self)
        secretStates[id] = check.ok ? nil : .failed(check.error ?? "Slack couldn't be read.")
      } catch {
        secretStates[id] = .failed(error.localizedDescription)
      }
      await refresh()
    }
  }

  /// What's chosen in the workspaces that are turned on, from ext/channels.json alone, so showing
  /// it never reads Slack's cache.
  var slackSummary: (workspaces: Int, conversations: Int, starred: Int, allDirectMessages: Int) {
    var out = (workspaces: 0, conversations: 0, starred: 0, allDirectMessages: 0)
    for id in chosenSlackWorkspaces {
      out.workspaces += 1
      guard let s = slackChannels.summary(for: id) else { continue }
      out.conversations += s.channels
      out.starred += s.starred
      if s.directMessages { out.allDirectMessages += 1 }
    }
    return out
  }

  var slackSummaryText: String {
    let s = slackSummary
    var parts: [String] = []
    if s.conversations > 0 {
      parts.append(s.conversations == 1 ? "1 conversation" : "\(s.conversations) conversations")
    }
    if s.allDirectMessages > 0 { parts.append("all DMs") }
    guard !parts.isEmpty else { return "None" }
    var text = parts.joined(separator: " + ")
    if s.workspaces > 1 { text += " in \(s.workspaces) workspaces" }
    if s.starred > 0 { text += ", \(s.starred) ★" }
    return text
  }

  // MARK: - Discord

  func reloadDiscordChannels() {
    discordChannels = DiscordChannelsFile.load()
  }

  func chooseDiscord() {
    choosingDiscord = true
    reloadDiscordChannels()
    discordServers = .loading
    Task {
      do {
        let list = try await Task.detached { try DiscordReader.shared.allServers() }.value
        discordServers = .loaded(list)
      } catch {
        discordServers = .failed(error.localizedDescription)
      }
    }
    // Discord keeps no names on disk: while the chooser is open, each channel the user opens in
    // Discord gets its name from the window title.
    // It stops when choosing does, or after a while if Settings was closed mid-choice.
    discordWatch?.cancel()
    discordWatch = Task { [weak self] in
      let until = Date().addingTimeInterval(15 * 60)
      while !Task.isCancelled, Date() < until {
        try? await Task.sleep(for: .seconds(1))
        guard let self, self.choosingDiscord else { return }
        guard case .loaded = self.discordServers else { continue }
        let learned = await Task.detached { DiscordReader.shared.learnFromWindow() }.value
        guard learned, self.choosingDiscord,
          let list = try? await Task.detached(operation: { try DiscordReader.shared.allServers() }).value
        else { continue }
        self.discordServers = .loaded(list)
      }
    }
  }

  func cancelChoosingDiscord() {
    choosingDiscord = false
    discordWatch?.cancel()
    discordWatch = nil
  }

  func setDiscordServer(_ s: DiscordServer, on: Bool) {
    if on { chosenDiscordServers.insert(s.id) } else { chosenDiscordServers.remove(s.id) }
    DiscordDesktop.chosenServers = chosenDiscordServers.sorted()
    if on { editDiscordChannels { $0.ensure(s) } }
  }

  func setDiscordChannel(_ c: DiscordChannel, chosen: Bool, in s: DiscordServer) {
    editDiscordChannels { $0.set(c, chosen: chosen, in: s) }
  }

  func setDiscordStar(_ c: DiscordChannel, on: Bool, in s: DiscordServer) {
    editDiscordChannels { $0.setStar(c, on, in: s) }
  }

  func setDiscordAll(_ on: Bool, in s: DiscordServer) {
    editDiscordChannels { $0.setAll(on, in: s) }
  }

  /// Chooses every channel where the cache holds a message the user sent in the last `days` days.
  func chooseDiscordChannelsTalkedIn(_ s: DiscordServer, days: Double = 7) {
    let since = Date().timeIntervalSince1970 - days * 86_400
    let recent = s.channels.filter { ($0.lastYours ?? 0) >= since }
    let added = recent.filter { !discordChannels.isChosen($0, in: s) }
    editDiscordChannels { file in
      for c in added { file.set(c, chosen: true, in: s) }
    }
    discordNotes[s.id] =
      recent.isEmpty
      ? "Nothing of yours from the last week is cached."
      : added.isEmpty
        ? "All \(recent.count) were already chosen."
        : "Added \(added.count) of \(recent.count)."
  }

  /// Re-reads the file before changing it: Claude may have edited it since.
  private func editDiscordChannels(_ change: (inout DiscordChannelsFile) -> Void) {
    var file = DiscordChannelsFile.load()
    change(&file)
    do {
      try file.save()
      discordChannels = file
    } catch {
      notice = "Couldn't save Discord's channel list: \(error.localizedDescription)"
    }
  }

  /// Done choosing: read now rather than at the next scheduled poll.
  func finishChoosingDiscord(current: CurrentStatus) {
    cancelChoosingDiscord()
    discordNotes = [:]
    discordServers = .notLoaded
    guard !chosenDiscordServers.isEmpty, let conn else { return }
    let id = "\(current.id)/chats"
    secretStates[id] = .checking
    Task {
      do {
        let check = try await conn.call("currents.poll", ["current": current.id], as: SecretCheck.self)
        secretStates[id] = check.ok ? nil : .failed(check.error ?? "Discord couldn't be read.")
      } catch {
        secretStates[id] = .failed(error.localizedDescription)
      }
      await refresh()
    }
  }

  /// What's chosen in the servers that are turned on, from ext/channels.json alone.
  var discordSummaryText: String {
    var channels = 0
    var starred = 0
    var everything = 0
    var allDMs = false
    var servers = 0
    for id in chosenDiscordServers {
      if id != DiscordDesktop.directMessages { servers += 1 }
      guard let s = discordChannels.summary(for: id) else { continue }
      channels += s.channels
      starred += s.starred
      if s.all, id == DiscordDesktop.directMessages {
        allDMs = true
      } else if s.all {
        everything += 1
      }
    }
    var parts: [String] = []
    if channels > 0 { parts.append(channels == 1 ? "1 channel" : "\(channels) channels") }
    if everything > 0 { parts.append(everything == 1 ? "all of 1 server" : "all of \(everything) servers") }
    if allDMs { parts.append("all DMs") }
    guard !parts.isEmpty else { return "None" }
    var text = parts.joined(separator: " + ")
    if servers > 1, everything == 0 { text += " in \(servers) servers" }
    if starred > 0 { text += ", \(starred) ★" }
    return text
  }

  /// Looks for the tools the setup screen can borrow logins from.
  func findSetupTools() {
    Task {
      ghPath = await Task.detached { LoginShell.find("gh") }.value
    }
  }

  /// Borrows a login the user already has instead of asking them to paste a token. Only "gh" for
  /// now: `gh auth token`.
  func importSecret(_ current: CurrentStatus, _ secret: SecretStatus) {
    guard secret.importFrom == "gh", ghPath != nil else { return }
    let id = "\(current.id)/\(secret.key)"
    secretStates[id] = .checking
    Task {
      let token = await Task.detached { LoginShell.run("gh auth token") }.value ?? ""
      guard !token.isEmpty, !token.contains(" ") else {
        secretStates[id] = .failed(
          "The GitHub CLI isn't signed in. Run gh auth login in a terminal, then try again.")
        return
      }
      await setSecret(current, secret, value: token)
    }
  }

  // MARK: - Git

  /// Served by the daemon itself, on every platform, so it never waits on the app.
  static let gitCapability = "git.pushes"
  /// The folders the git current reads pushes from, kept in the daemon's config.json. Nil until
  /// the daemon has said.
  @Published var gitFolders: [GitFolder]? = nil

  func loadGitFolders() {
    guard let conn else { return }
    Task {
      if let res = try? await conn.call("git.folders", nil, as: GitFolders.self) {
        gitFolders = res.folders
      }
    }
  }

  /// Asks for folders to watch, then has the daemon save them and read them straight away.
  func addGitFolders(current: CurrentStatus) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = "Watch"
    panel.message =
      "Choose the folder you keep your code in. Tideline reads pushes from the git repositories "
      + "in it, up to three folders down."
    panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
    setGitFolders((gitFolders ?? []).map(\.path) + panel.urls.map(\.path), current: current)
  }

  func removeGitFolder(_ folder: GitFolder, current: CurrentStatus) {
    setGitFolders((gitFolders ?? []).map(\.path).filter { $0 != folder.path }, current: current)
  }

  private func setGitFolders(_ paths: [String], current: CurrentStatus) {
    guard let conn else {
      notice = "Not connected to the daemon yet."
      return
    }
    let id = "\(current.id)/chats"
    secretStates[id] = .checking
    Task {
      do {
        let res = try await conn.call("git.setFolders", ["folders": paths], as: GitFolders.self)
        gitFolders = res.folders
        secretStates[id] = nil
      } catch {
        secretStates[id] = .failed(error.localizedDescription)
      }
      await refresh()
    }
  }

  func gitSummary(_ folders: [GitFolder]) -> String {
    let repos = folders.reduce(0) { $0 + $1.repos }
    return "\(repos) repositor\(repos == 1 ? "y" : "ies")"
  }

  // MARK: - Actions

  func act(_ item: LineItem, _ kind: String) {
    guard let conn else { return }
    Task {
      do {
        let result = try await conn.call("act", ["id": item.id, "kind": kind], as: ActResult.self)
        if kind == "done", !result.tell.isEmpty {
          notice = result.tell.map { "Tell \($0.name)?" + ($0.note.map { " \($0)" } ?? "") }
            .joined(separator: "\n")
        }
        await refresh()
      } catch {
        notice = error.localizedDescription
      }
    }
  }

  func submit() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, let conn else { return }
    Task {
      do {
        _ = try await conn.call("submit", ["text": text])
        draft = ""
        await refresh()
      } catch {
        notice = error.localizedDescription
      }
    }
  }

  /// Where an item came from, for looking into it while scouring.
  func context(for item: LineItem) async throws -> ItemContext {
    guard let conn else { throw RPCError("Not connected to the daemon yet.") }
    return try await conn.call("item.context", ["id": item.id], as: ItemContext.self)
  }

  func tideNow() {
    guard let conn else { return }
    Task { _ = try? await conn.call("tideNow") }
  }

  func open(_ item: LineItem) {
    guard let url = item.url, ItemLink.open(url) else { return }
    closePanel()
  }

  /// What made a tide think an item is done, e.g. the push on GitHub.
  func openDoneEvidence(_ item: LineItem) {
    guard let url = item.doneSuggestion?.url, ItemLink.open(url) else { return }
    closePanel()
  }

  func panelShown() {
    focusRequest += 1
    Task { await refresh() }
  }

  func setLaunchAtLogin(_ on: Bool) {
    do {
      if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    } catch {
      notice = "Couldn't change Open at Login: \(error.localizedDescription)"
    }
    launchAtLogin = SMAppService.mainApp.status == .enabled
  }

  /// Saves a new shortcut (nil turns it off) and starts listening for it.
  func setShortcut(_ new: Shortcut?) {
    Shortcut.saved = new
    shortcut = new
    registerShortcut()
  }

  /// Registers the shortcut in place of the last one. While Settings records a new one it's
  /// `paused`, so pressing the current shortcut there records it instead of opening the panel.
  func registerShortcut(paused: Bool = false) {
    hotKey = nil
    shortcutFailed = false
    guard let shortcut, !paused else { return }
    hotKey = HotKey(shortcut) { [weak self] in
      MainActor.assumeIsolated { self?.togglePanel() }
    }
    shortcutFailed = hotKey == nil
  }

  // MARK: - What the panel shows

  var visibleFloating: [LineItem] { matching(floating) }
  var visibleKept: [LineItem] { matching(kept) }

  /// Local, as-you-type matching on titles, people and GitHub labels. Milestone 4 adds FTS and
  /// embeddings.
  private func matching(_ items: [LineItem]) -> [LineItem] {
    let words = draft.lowercased().split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return items }
    return items.filter { item in
      let haystack = ([item.title] + item.people.map(\.name) + (item.labels ?? []))
        .joined(separator: " ").lowercased()
      return words.allSatisfy { haystack.contains($0) }
    }
  }

  /// The footer: a healthy summary, or the first problem worth knowing about.
  var footer: (text: String, healthy: Bool) {
    switch connection {
    case .connecting:
      return ("Starting the daemon…", true)
    case .failed(let message):
      return (message, false)
    case .connected:
      guard let s = status else { return ("Connected", true) }
      let unconnected = Set(needingSetup.map(\.id))
      let problems =
        s.currents.compactMap { c -> String? in
          // A current this Mac can't run (Signal without Signal Desktop) isn't a problem.
          if !(c.unavailable ?? []).isEmpty { return nil }
          // Nor is an optional one left unconnected once another source is.
          if !c.unsetSecrets.isEmpty {
            return unconnected.contains(c.id) ? "\(c.name) isn't connected yet" : nil
          }
          return c.lastError.map { "\(c.name): \($0)" }
        } + (s.lastTide?.error.map { ["Last tide failed: \($0)"] } ?? [])
      if let problem = problems.first { return (problem, false) }
      var parts = [s.lastTide.map { "Tide \(Ago.short($0.startedAt)) ago" } ?? "No tides yet"]
      if s.pending > 0 { parts.append("\(s.pending) waiting") }
      if s.spent24h > 0 { parts.append(String(format: "$%.2f in 24h", s.spent24h)) }
      return (parts.joined(separator: " · "), true)
    }
  }
}
