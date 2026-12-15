import AppKit
import SwiftUI

// Scour the tides: the screen's windows slide into a sea at the bottom and bob there, while the
// line (every floating item) hangs above as a cloud to pan, zoom, search and look into. Like Time
// Machine, it takes over the whole screen and puts everything back as it found it.

/// The full-screen window. A borderless window can't take key focus unless it says so.
final class ScourWindow: NSWindow {
  var onEscape: () -> Void = {}
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  override func cancelOperation(_ sender: Any?) { onEscape() }
}

@MainActor
final class ScourController {
  private let model: AppModel
  private var window: ScourWindow?
  private var scour: ScourModel?
  private var monitor: Any?
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  /// Who was frontmost before, to hand focus back to.
  private var previousApp: NSRunningApplication?
  /// For --scour-check: the overlay is up; the windows are pictured (with how long that took,
  /// then how long handing them over took); the overlay is gone, however it went.
  var onShow: ((ScourModel) -> Void)?
  var onArrive: ((ScourModel, _ capture: TimeInterval, _ handover: TimeInterval) -> Void)?
  var onClosed: ((ScourModel) -> Void)?

  init(model: AppModel) {
    self.model = model
  }

  func toggle() {
    if window != nil { close() } else { show() }
  }

  /// Covers the screen the mouse is on at once, still see-through, and lets the tide start coming
  /// in while the windows are pictured. Picturing them takes about half a second, and waiting for
  /// it before anything moved felt like a stall.
  func show() {
    guard window == nil else { return }
    let mouse = NSEvent.mouseLocation
    guard
      let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
        ?? NSScreen.main
    else { return }
    let front = NSWorkspace.shared.frontmostApplication
    previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
    let items = Array(model.floating.prefix(ScourModel.maxItems))
    let size = screen.frame.size
    // Up before capture starts, so capture can leave it out of the picture of the screen.
    let scour = present(on: screen)
    onShow?(scour)
    let started = Date()
    Task {
      // The cloud is laid out off the main thread meanwhile, well before capture is done, and
      // goes in unseen so its text is drawn while there's time to spare.
      let layout = Task.detached(priority: .userInitiated) { ScourModel.layOut(items, in: size) }
      let capture = Task { await WindowCapture.shore(of: screen) }
      let cloud = await layout.value
      // Closed meanwhile.
      guard self.scour === scour, !scour.isClosing else { return }
      scour.ready(cloud)
      let shore = await capture.value
      let captured = Date()
      guard self.scour === scour, !scour.isClosing else { return }
      scour.arrive(shore)
      onArrive?(scour, captured.timeIntervalSince(started), Date().timeIntervalSince(captured))
    }
  }

  private func present(on screen: NSScreen) -> ScourModel {
    let scour = ScourModel(
      shore: .pending, size: screen.frame.size,
      reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      context: { [model] item in try await model.context(for: item) })
    scour.close = { [weak self] after in self?.close(then: after) }
    scour.act = { [model] item, kind in model.act(item, kind) }
    scour.requestCapture = { [weak self] in
      self?.close(then: { WindowCapture.requestPermission() })
    }

    let window = ScourWindow(
      contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    // Above the menu bar and the Dock, as Time Machine was.
    window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.isReleasedWhenClosed = false
    window.acceptsMouseMovedEvents = true
    window.onEscape = { [weak scour] in scour?.escape() }
    window.contentView = NSHostingView(rootView: ScourView(model: model, scour: scour))
    window.setFrame(screen.frame, display: false)

    self.window = window
    self.scour = scour
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    scour.begin()
    watch()
    Task { await model.refresh() }
    return scour
  }

  /// Plays the windows back to where they were, then gets out of the way. `after` runs once the
  /// screen is back, e.g. opening a link; otherwise focus goes back to whoever had it.
  func close(then after: (() -> Void)? = nil) {
    guard let window, let scour, !scour.isClosing else { return }
    scour.beginClosing()
    unwatch()
    Task {
      try? await Task.sleep(for: .seconds(scour.closeDuration))
      self.finish(window, then: after)
    }
  }

  /// Without the animation: the user went somewhere else (⌘Tab, another Space).
  private func closeNow() {
    guard let window else { return }
    unwatch()
    finish(window, then: {})
  }

  private func finish(_ closing: ScourWindow, then after: (() -> Void)?) {
    closing.orderOut(nil)
    closing.contentView = nil
    let closed = scour
    if window === closing {
      window = nil
      scour = nil
    }
    if let closed { onClosed?(closed) }
    if let after { after() } else { previousApp?.activate() }
    previousApp = nil
  }

  private func watch() {
    let center = NotificationCenter.default
    let workspace = NSWorkspace.shared.notificationCenter
    let leave: @Sendable (Notification) -> Void = { [weak self] _ in
      MainActor.assumeIsolated { self?.closeNow() }
    }
    observers = [
      (center, center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: leave)),
      (center, center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: leave)),
      (workspace, workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: leave)),
    ]
    // Two-finger scrolling pans and pinching zooms anywhere on the overlay. The context card
    // doesn't scroll, so nothing else wants these.
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .smartMagnify]) {
      [weak self] event in
      let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
      return handled ? nil : event
    }
  }

  private func unwatch() {
    for (center, token) in observers { center.removeObserver(token) }
    observers = []
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }

  /// Whether the overlay used the event.
  private func handle(_ event: NSEvent) -> Bool {
    guard let window, let scour, event.window === window else { return false }
    let point = CGPoint(
      x: event.locationInWindow.x, y: window.frame.height - event.locationInWindow.y)
    switch event.type {
    case .scrollWheel:
      let precise = event.hasPreciseScrollingDeltas
      if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
        let delta = event.scrollingDeltaY * (precise ? 1 : 8)
        scour.magnify(by: exp(delta * 0.01), around: point)
      } else {
        let k: CGFloat = precise ? 1 : 12
        scour.nudge(by: CGSize(width: event.scrollingDeltaX * k, height: event.scrollingDeltaY * k))
      }
    case .magnify:
      scour.magnify(by: 1 + event.magnification, around: point)
    case .smartMagnify:
      scour.resetCamera()
    default:
      return false
    }
    return true
  }
}

/// The state of one scouring: timing, camera, search and selection. The items themselves come
/// from AppModel, which keeps them in step with the daemon.
@MainActor
final class ScourModel: ObservableObject {
  /// Pending until the windows are pictured.
  @Published private(set) var shore: Shore
  let size: CGSize
  let reduceMotion: Bool
  /// Snapshots draw one still frame at this time instead of animating, fully open unless
  /// `stillProgress` says otherwise.
  let stillTime: Double?
  let stillProgress: Double
  var openDuration: Double { reduceMotion ? 0.35 : 1.25 }
  var closeDuration: Double { reduceMotion ? 0.25 : 0.75 }

  /// When the overlay went up and the tide started coming in.
  private(set) var openedAt = Date()
  /// When the windows were pictured; when the tide starts rising the rest of the way: a moment
  /// later, so the frame that first draws them (and uploads their pictures) is one where nothing
  /// moves; and when the windows set off, once the tide is nearly in.
  private(set) var arrivedAt: Date?
  private(set) var riseAt: Date?
  private(set) var liftAt: Date?
  @Published private(set) var closingAt: Date?
  /// Drives the fades that SwiftUI animates (the sky, the chrome).
  @Published private(set) var shown = false
  /// The cloud is laid out and in place, though unseen until the windows lift.
  @Published private(set) var cloudReady = false
  /// The windows have set off: the cloud's tags start washing up.
  @Published private(set) var lifted = false
  @Published var query = "" {
    didSet { if query != oldValue { searchChanged() } }
  }
  @Published private(set) var selectedID: String?
  @Published private(set) var hoveredID: String?
  @Published private(set) var hoveredWindow: CGWindowID?
  /// The camera: a cloud point q is drawn at cloudCenter + zoom × q + pan.
  @Published private(set) var pan: CGSize = .zero
  @Published private(set) var zoom: CGFloat = 1
  @Published private(set) var contexts: [String: ContextState] = [:]
  @Published private(set) var toast: String?
  @Published private(set) var focusRequest = 0
  /// For --scour-check: when each frame of the sea was built. Nil unless it's measuring.
  var frameLog: [Date]?

  func logFrame() { frameLog?.append(Date()) }

  enum ContextState: Equatable {
    case loading
    case loaded(ItemContext)
    case failed(String)
  }

  var close: (_ after: (() -> Void)?) -> Void = { _ in }
  var act: (LineItem, String) -> Void = { _, _ in }
  var requestCapture: () -> Void = {}
  private let fetchContext: (LineItem) async throws -> ItemContext
  private var dragStart: CGSize?
  private var toastTask: Task<Void, Never>?

  init(
    shore: Shore, size: CGSize, cloud: Cloud = .empty, reduceMotion: Bool = false,
    stillTime: Double? = nil, stillProgress: Double = 1,
    context: @escaping (LineItem) async throws -> ItemContext
  ) {
    self.shore = shore
    self.size = size
    self.cloud = cloud
    self.reduceMotion = reduceMotion
    self.stillTime = stillTime
    self.stillProgress = stillProgress
    self.fetchContext = context
    if stillTime != nil {
      shown = stillProgress >= 0.5
      arrivedAt = .distantPast
      riseAt = .distantPast
      liftAt = .distantPast
      cloudReady = true
      lifted = true
    }
  }

  // MARK: - Timing

  var isClosing: Bool { closingAt != nil }
  var arrived: Bool { arrivedAt != nil }

  /// How far the tide comes in before the windows are pictured, and how long that takes.
  static let earlyLevel: CGFloat = 0.3
  private let earlyRise = 0.45
  /// A pause between drawing the pictured windows and moving anything.
  private let settle = 0.1
  /// The rest of the tide coming in, and how far into that the windows set off: the water first,
  /// then the windows.
  private var riseDuration: Double { reduceMotion ? 0 : 0.6 }
  private var seaLead: Double { reduceMotion ? 0 : 0.4 }
  /// From the windows being pictured to setting off. The cloud's tags start washing up then too.
  var liftDelay: Double { settle + seaLead }

  func begin() {
    openedAt = Date()
  }

  /// The cloud is laid out.
  func ready(_ cloud: Cloud) {
    self.cloud = cloud
    cloudReady = true
  }

  /// The windows are pictured: put them where they were, then let them go.
  func arrive(_ shore: Shore) {
    guard !isClosing, !arrived else { return }
    self.shore = shore
    let now = Date()
    arrivedAt = now
    riseAt = now.addingTimeInterval(settle)
    liftAt = now.addingTimeInterval(liftDelay)
    withAnimation(.easeInOut(duration: openDuration * 0.8).delay(settle)) { shown = true }
    lifted = true
    focusRequest += 1
  }

  func beginClosing() {
    closingAt = Date()
    selectedID = nil
    withAnimation(.easeInOut(duration: closeDuration)) { shown = false }
  }

  /// Seconds since opening, for the waves.
  func time(at date: Date) -> Double {
    stillTime ?? date.timeIntervalSince(openedAt)
  }

  /// The windows: 0 while the desktop is still the desktop, 1 once they're afloat, and back down
  /// to 0 as it closes (from wherever opening had got to).
  func progress(at date: Date) -> Double {
    if stillTime != nil { return stillProgress }
    guard let liftAt else { return 0 }
    func opened(_ d: Date) -> Double { clamp01(d.timeIntervalSince(liftAt) / openDuration) }
    guard let closingAt else { return opened(date) }
    return opened(closingAt) * (1 - clamp01(date.timeIntervalSince(closingAt) / closeDuration))
  }

  /// The sea: 0 drained below the screen, 1 risen. It comes in a little at once, waits for the
  /// windows to be pictured, rises the rest of the way before they set off, and drains as it all
  /// closes.
  func seaLevel(at date: Date) -> CGFloat {
    if stillTime != nil { return reduceMotion || stillProgress > 0 ? 1 : Self.earlyLevel }
    if reduceMotion { return 1 }
    guard let closingAt else { return openLevel(at: date) }
    let drained = Ease.inOutCubic(clamp01(date.timeIntervalSince(closingAt) / closeDuration))
    return openLevel(at: closingAt) * CGFloat(1 - drained)
  }

  private func openLevel(at date: Date) -> CGFloat {
    func early(_ d: Date) -> CGFloat {
      Self.earlyLevel * CGFloat(Ease.outCubic(clamp01(d.timeIntervalSince(openedAt) / earlyRise)))
    }
    guard let riseAt, date > riseAt else { return early(date) }
    guard riseDuration > 0 else { return 1 }
    let from = early(riseAt)
    // Starts gently, from where the early rise left it.
    let f = Ease.inOutCubic(clamp01(date.timeIntervalSince(riseAt) / riseDuration))
    return from + (1 - from) * CGFloat(f)
  }

  // MARK: - Layout

  /// The most items the cloud shows: the most visible.
  nonisolated static let maxItems = 150
  /// Where the cloud hangs: between the search bar and the horizon.
  nonisolated static let topInset: CGFloat = 170
  var cloudCenter: CGPoint {
    let horizon = size.height * Sea.horizon
    return CGPoint(x: size.width / 2, y: Self.topInset + (horizon - Self.topInset) / 2)
  }

  struct Placement: Identifiable, Sendable {
    let item: LineItem
    /// Relative to the cloud's centre, at zoom 1.
    let point: CGPoint
    /// At zoom 1, already shrunk if that's what it took to fit the cloud in the sky.
    let fontSize: CGFloat
    /// The most visible items are set in a heavier weight.
    let emphasis: Bool
    /// 0 for the most visible: it's in the middle and washes up first.
    let rank: Int
    var id: String { item.id }
  }

  /// A laid-out cloud, and what it was laid out for.
  struct Cloud: Sendable {
    let key: [String]
    let placed: [Placement]
    static let empty = Cloud(key: [], placed: [])
  }

  private var cloud: Cloud

  /// Most visible in the middle and largest. Only redone when an item comes, goes or changes size,
  /// so the cloud doesn't shuffle as visibility drifts.
  func placements(for items: [LineItem]) -> [Placement] {
    if Self.key(for: items) != cloud.key { cloud = Self.layOut(items, in: size) }
    // Same places, fresh item data (people, visibility) for drawing.
    lastPlacements = zip(cloud.placed, items).map {
      Placement(
        item: $1, point: $0.point, fontSize: $0.fontSize, emphasis: $0.emphasis, rank: $0.rank)
    }
    return lastPlacements
  }

  /// What a layout depends on: the items, their titles and sizes.
  nonisolated static func key(for items: [LineItem]) -> [String] {
    items.map { "\($0.id):\(TagMetrics.fontSize($0.visibility ?? 0)):\($0.title)" }
  }

  /// Pure, so it can run while the windows are pictured.
  nonisolated static func layOut(_ items: [LineItem], in size: CGSize) -> Cloud {
    let fonts = items.map { TagMetrics.fontSize($0.visibility ?? 0) }
    let sizes = zip(items, fonts).map { TagMetrics.size(title: $0.title, fontSize: $1) }
    let points = CloudLayout.place(sizes)
    let fit = CloudLayout.fit(
      points: points, sizes: sizes,
      in: CGSize(width: size.width - 80, height: size.height * Sea.horizon - topInset - 30))
    return Cloud(
      key: key(for: items),
      placed: items.indices.map { i in
        Placement(
          item: items[i], point: CGPoint(x: points[i].x * fit, y: points[i].y * fit),
          fontSize: fonts[i] * fit, emphasis: fonts[i] >= 20, rank: i)
      })
  }

  // MARK: - Camera

  func nudge(by delta: CGSize) {
    pan.width += delta.width
    pan.height += delta.height
  }

  func drag(_ translation: CGSize) {
    let start = dragStart ?? pan
    dragStart = start
    pan = CGSize(width: start.width + translation.width, height: start.height + translation.height)
  }

  /// Lets go with a little momentum.
  func endDrag(_ translation: CGSize, predicted: CGSize) {
    dragStart = nil
    withAnimation(.easeOut(duration: 0.6)) {
      nudge(by: CGSize(
        width: (predicted.width - translation.width) * 0.45,
        height: (predicted.height - translation.height) * 0.45))
    }
  }

  /// Keeps whatever is under `point` there while zooming.
  func magnify(by factor: CGFloat, around point: CGPoint) {
    let next = min(3, max(0.3, zoom * factor))
    let k = next / zoom
    let dx = point.x - cloudCenter.x
    let dy = point.y - cloudCenter.y
    pan = CGSize(width: dx - k * (dx - pan.width), height: dy - k * (dy - pan.height))
    zoom = next
  }

  func resetCamera() {
    withAnimation(.spring(duration: 0.6)) {
      pan = .zero
      zoom = 1
    }
  }

  /// Brings a cloud point to the middle of the clear sky, left of the card when one is open.
  private func look(at point: CGPoint) {
    let cardShift = selectedID == nil ? 0 : (ContextCard.width + 40) / 2
    withAnimation(.spring(duration: 0.7)) {
      pan = CGSize(width: -zoom * point.x - cardShift, height: -zoom * point.y)
    }
  }

  // MARK: - Search

  func matches(_ item: LineItem) -> Bool {
    let words = query.lowercased().split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return true }
    let haystack =
      ([item.title, "#\(item.alias)", item.source ?? "mine"] + item.people.map(\.name)
      + (item.labels ?? []))
      .joined(separator: " ").lowercased()
    return words.allSatisfy { haystack.contains($0) }
  }

  /// What the cloud last drew, for search to look at.
  private(set) var lastPlacements: [Placement] = []

  private func searchChanged() {
    let hits = lastPlacements.filter { matches($0.item) }
    guard !query.isEmpty, !hits.isEmpty else { return }
    let n = CGFloat(hits.count)
    let mid = CGPoint(
      x: hits.map(\.point.x).reduce(0, +) / n, y: hits.map(\.point.y).reduce(0, +) / n)
    look(at: mid)
  }

  /// Return in the search field: look into the best match.
  func submitSearch() {
    guard let first = lastPlacements.first(where: { matches($0.item) }) else { return }
    select(first)
  }

  /// A person or a source from the chips: search for it, or stop if it's already the search.
  func toggleFacet(_ term: String) {
    query = query.caseInsensitiveCompare(term) == .orderedSame ? "" : term
  }

  // MARK: - Selection

  func select(_ placement: Placement) {
    guard selectedID != placement.id else {
      deselect()
      return
    }
    withAnimation(.spring(duration: 0.35)) { selectedID = placement.id }
    look(at: placement.point)
    load(placement.item)
  }

  func deselect() {
    withAnimation(.spring(duration: 0.3)) { selectedID = nil }
  }

  func hover(_ id: String?, _ on: Bool) {
    if on { hoveredID = id } else if hoveredID == id { hoveredID = nil }
  }

  func hoverWindow(_ id: CGWindowID, _ on: Bool) {
    if on { hoveredWindow = id } else if hoveredWindow == id { hoveredWindow = nil }
  }

  /// Escape backs out one step at a time: the card, then the search, then the whole thing.
  func escape() {
    if selectedID != nil {
      deselect()
    } else if !query.isEmpty {
      query = ""
    } else {
      close(nil)
    }
  }

  private func load(_ item: LineItem) {
    if case .loaded = contexts[item.id] { return }
    contexts[item.id] = .loading
    Task {
      do {
        contexts[item.id] = .loaded(try await fetchContext(item))
      } catch {
        contexts[item.id] = .failed(error.localizedDescription)
      }
    }
  }

  /// For snapshots.
  func preload(_ context: ItemContext, selecting placement: Placement) {
    contexts[context.id] = .loaded(context)
    selectedID = placement.id
    pan = CGSize(width: -placement.point.x - (ContextCard.width + 40) / 2, height: -placement.point.y)
  }

  // MARK: - Acting

  func keep(_ item: LineItem) {
    act(item, "keep")
    deselect()
    say("Kept #\(item.alias). It's on your list now.")
  }

  func dismiss(_ item: LineItem) {
    act(item, "dismiss")
    deselect()
    say("Dismissed #\(item.alias).")
  }

  func open(_ url: String) {
    guard URL(string: url)?.scheme == "https" else { return }
    close { ItemLink.open(url) }
  }

  /// Back to a window: the overlay plays out, then that app (and, with Accessibility, that very
  /// window) comes to the front.
  func returnTo(_ flotsam: Flotsam) {
    close {
      NSRunningApplication(processIdentifier: flotsam.pid)?.activate()
      Accessibility.raise(pid: flotsam.pid, frame: flotsam.globalFrame)
    }
  }

  private func say(_ text: String) {
    withAnimation { toast = text }
    toastTask?.cancel()
    toastTask = Task {
      try? await Task.sleep(for: .seconds(2.5))
      guard !Task.isCancelled else { return }
      withAnimation { toast = nil }
    }
  }
}

/// Places tags on an outward spiral without overlaps, first in the middle, like a word cloud.
enum CloudLayout {
  /// Centres relative to the cloud's middle, in the order given. `stretch` widens the spiral to
  /// suit a sky that is wider than it is tall.
  static func place(_ sizes: [CGSize], gap: CGFloat = 14, stretch: CGFloat = 2.4) -> [CGPoint] {
    var taken: [CGRect] = []
    var centers: [CGPoint] = []
    for size in sizes {
      let w = size.width + gap
      let h = size.height + gap
      var theta: CGFloat = 0
      var spot = CGPoint.zero
      for _ in 0..<60_000 {
        let r = 4 * theta
        spot = CGPoint(x: r * cos(theta) * stretch, y: r * sin(theta))
        let rect = CGRect(x: spot.x - w / 2, y: spot.y - h / 2, width: w, height: h)
        if !taken.contains(where: { $0.intersects(rect) }) {
          taken.append(rect)
          break
        }
        // About 5pt along the spiral per step.
        theta += max(0.01, 5 / max(r * stretch, 5))
      }
      centers.append(spot)
    }
    return centers
  }

  /// How much to shrink the cloud so it all shows at first, but never so far that the smallest
  /// tags stop being readable: past that, the rest is a pan away.
  static func fit(points: [CGPoint], sizes: [CGSize], in area: CGSize) -> CGFloat {
    var halfWidth: CGFloat = 1
    var halfHeight: CGFloat = 1
    for (p, size) in zip(points, sizes) {
      halfWidth = max(halfWidth, abs(p.x) + size.width / 2)
      halfHeight = max(halfHeight, abs(p.y) + size.height / 2)
    }
    return min(1, max(0.75, min(area.width / (2 * halfWidth), area.height / (2 * halfHeight))))
  }
}

/// How big a tag is. The cloud is laid out from these and the tags drawn with them, so they
/// have to agree.
enum TagMetrics {
  /// 13pt for an item about to wash out, up to 26pt for the most visible.
  static func fontSize(_ visibility: Double) -> CGFloat {
    let v = min(1, max(0, visibility / 0.9))
    return (13 + 13 * sqrt(v)).rounded()
  }

  static func weight(_ fontSize: CGFloat) -> NSFont.Weight { fontSize >= 20 ? .semibold : .medium }

  static func label(_ title: String) -> String {
    title.count <= 60 ? title : String(title.prefix(59)) + "…"
  }

  static func hPad(_ s: CGFloat) -> CGFloat { s * 0.65 }
  static func vPad(_ s: CGFloat) -> CGFloat { s * 0.34 }
  static func spacing(_ s: CGFloat) -> CGFloat { s * 0.4 }
  static func iconWidth(_ s: CGFloat) -> CGFloat { s * 0.85 }

  /// Core Text, so it's safe off the main thread.
  static func size(title: String, fontSize s: CGFloat) -> CGSize {
    let font = NSFont.systemFont(ofSize: s, weight: weight(s))
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: label(title), attributes: [.font: font]))
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
    return CGSize(
      width: ceil(width) + iconWidth(s) + spacing(s) + 2 * hPad(s),
      height: ceil(ascent + descent + leading) + 2 * vPad(s))
  }
}

/// When a floating item washes out if nothing new arrives. Mirrors daemon/fade.ts: visibility
/// halves every 12 + 60 × importance hours and the item washes out below 0.05.
enum WashOut {
  static let below = 0.05

  static func interval(visibility: Double, importance: Double) -> TimeInterval? {
    guard visibility > below else { return nil }
    return (12 + 60 * importance) * 3600 * log2(visibility / below)
  }

  static func text(visibility: Double?, importance: Double) -> String {
    guard let v = visibility, let t = interval(visibility: v, importance: importance) else {
      return "Washing out now"
    }
    let hours = t / 3600
    if hours < 1 { return "Washes out within the hour" }
    if hours < 1.5 { return "Washes out in about an hour" }
    if hours < 36 { return "Washes out in about \(Int(hours.rounded())) hours" }
    let days = Int((hours / 24).rounded())
    return "Washes out in about \(days) day\(days == 1 ? "" : "s")"
  }
}
