import AppKit
import SwiftUI

/// Back to front: the screen as it was, then the night sky fading over it, the line as a cloud,
/// the sea with the windows afloat in it, and the search bar and context card on top.
struct ScourView: View {
  @ObservedObject var model: AppModel
  @ObservedObject var scour: ScourModel

  var body: some View {
    let items = Array(model.floating.prefix(ScourModel.maxItems))
    // Laid out off the main thread while the windows are pictured; until then, nothing.
    let placements = scour.cloudReady ? scour.placements(for: items) : []
    let sources = SourceStyle.names(model.status)
    let selected = placements.first { $0.id == scour.selectedID }

    ZStack(alignment: .topLeading) {
      Backdrop(shore: scour.shore, size: scour.size, shown: scour.shown)
      // The tide comes in first. Until the windows lift, everything above the sea is there but
      // all but invisible (SwiftUI skips drawing what's fully transparent), so drawing it the first
      // time happens now, while frames have time to spare, not in the middle of the flight.
      if scour.cloudReady {
        CloudLayer(scour: scour, placements: placements)
          .opacity(scour.shown ? 1 : Self.unseen)
        if items.isEmpty && scour.arrived {
          EmptySky(connected: model.connection == .connected)
            .position(scour.cloudCenter)
            .opacity(scour.shown ? 1 : 0)
        }
      }
      Ocean(scour: scour)
      ScourChrome(scour: scour, items: items, sources: sources)
        .opacity(scour.shown ? 1 : Self.unseen)
      if let selected {
        ContextCard(
          item: selected.item, state: scour.contexts[selected.id], sources: sources, scour: scour
        )
        .padding(.top, ScourModel.topInset - 24)
        .padding(.trailing, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .transition(.move(edge: .trailing).combined(with: .opacity))
      }
    }
    .frame(width: scour.size.width, height: scour.size.height)
    .environment(\.colorScheme, .dark)
  }

  /// Too faint to see, but drawn.
  static let unseen = 0.002
}

// MARK: - Sky

private struct Backdrop: View {
  let shore: Shore
  let size: CGSize
  let shown: Bool

  var body: some View {
    ZStack {
      if let image = shore.backdrop {
        Image(decorative: image, scale: 1)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .frame(width: size.width, height: size.height)
          .clipped()
      }
      Sky().opacity(shown ? 1 : ScourView.unseen)
    }
    .frame(width: size.width, height: size.height)
  }
}

private struct Sky: View {
  var body: some View {
    ZStack {
      LinearGradient(
        stops: [
          .init(color: Color(red: 0.02, green: 0.04, blue: 0.10), location: 0),
          .init(color: Color(red: 0.05, green: 0.10, blue: 0.20), location: 0.38),
          .init(color: Color(red: 0.23, green: 0.37, blue: 0.49), location: Sea.horizon),
          .init(color: Color(red: 0.03, green: 0.09, blue: 0.16), location: 1),
        ], startPoint: .top, endPoint: .bottom)
      GeometryReader { geo in
        RadialGradient(
          colors: [Color(red: 0.62, green: 0.82, blue: 1).opacity(0.13), .clear],
          center: UnitPoint(x: 0.5, y: Sea.horizon), startRadius: 0,
          endRadius: geo.size.width * 0.45)
      }
      Stars()
    }
    // Full-screen gradients drawn by Core Graphics cost a frame or two on the main thread.
    .drawingGroup()
  }
}

/// A fixed scatter, so the sky doesn't change between scourings.
private struct Stars: View {
  var body: some View {
    Canvas { ctx, size in
      var seed: UInt64 = 0x7469_6465
      func next() -> CGFloat {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return CGFloat(seed >> 33) / CGFloat(UInt32.max >> 1)
      }
      for _ in 0..<140 {
        let x = next() * size.width
        let y = pow(next(), 1.6) * size.height * (Sea.horizon - 0.04)
        let r = 0.5 + next() * 1.1
        let alpha = 0.15 + next() * 0.5
        ctx.fill(
          Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
          with: .color(.white.opacity(alpha)))
      }
    }
    .allowsHitTesting(false)
  }
}

private struct EmptySky: View {
  let connected: Bool

  var body: some View {
    VStack(spacing: 10) {
      Image(systemName: "water.waves").font(.system(size: 34, weight: .light))
      Text(connected ? "The line is clear" : "Waiting for the daemon…")
        .font(.system(size: 22, weight: .semibold))
      Text("Nothing has washed up. The tide will bring things in.")
        .font(.system(size: 14))
        .opacity(0.7)
    }
    .foregroundStyle(.white.opacity(0.75))
  }
}

// MARK: - The sea

/// The sea's surface: a few sine swells per layer, so a window can sit on it and tilt with it.
struct Sea {
  /// Where the far edge of the sea is, as a fraction of the screen's height.
  static let horizon: CGFloat = 0.72

  struct Swell {
    let amplitude: CGFloat
    let length: CGFloat
    let speed: Double
    let phase: Double
  }

  /// 0 is the horizon; the far row of windows rides 1 and the near row 2.
  static let layers: [(base: CGFloat, swells: [Swell])] = [
    (horizon, [Swell(amplitude: 4, length: 520, speed: 0.5, phase: 0),
               Swell(amplitude: 2.5, length: 210, speed: -0.8, phase: 1.3)]),
    (0.80, [Swell(amplitude: 9, length: 640, speed: 0.7, phase: 0.4),
            Swell(amplitude: 4, length: 260, speed: -1.0, phase: 2.1),
            Swell(amplitude: 1.8, length: 115, speed: 1.6, phase: 0.7)]),
    (0.91, [Swell(amplitude: 13, length: 780, speed: 0.6, phase: 1.7),
            Swell(amplitude: 6, length: 330, speed: -0.9, phase: 0.2),
            Swell(amplitude: 2.4, length: 150, speed: 1.4, phase: 2.9)]),
  ]

  let size: CGSize
  /// 0: drained below the bottom of the screen. 1: risen.
  let level: CGFloat
  /// 1 normally; small with Reduce Motion.
  let calm: CGFloat

  func surface(_ layer: Int, _ x: CGFloat, _ t: Double) -> CGFloat {
    let (base, swells) = Self.layers[layer]
    let k = size.height / 1000 * calm
    let drained = size.height + 60
    var y = drained + (base * size.height - drained) * level
    for s in swells {
      y += s.amplitude * k * CGFloat(sin(Double(x / s.length) * 2 * .pi + s.speed * t + s.phase))
    }
    return y
  }
}

private struct WaveShape: Shape {
  let sea: Sea
  let layer: Int
  let t: Double
  var crestOnly = false

  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.minX, y: sea.surface(layer, rect.minX, t)))
    var x = rect.minX
    while x < rect.maxX {
      x = min(rect.maxX, x + 6)
      path.addLine(to: CGPoint(x: x, y: sea.surface(layer, x, t)))
    }
    if !crestOnly {
      path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
      path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
      path.closeSubpath()
    }
    return path
  }
}

enum Ease {
  static func outCubic(_ t: Double) -> Double { 1 - pow(1 - t, 3) }
  static func inOutCubic(_ t: Double) -> Double {
    t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
  }
}

private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat { a + (b - a) * CGFloat(t) }

func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }

/// Where a window floats: which swell it rides, how far along, and how big.
struct Mooring: Identifiable {
  let flotsam: Flotsam
  /// 1: the far row (windows that were further back); 2: the near row.
  let row: Int
  let x: CGFloat
  let size: CGSize
  let phase: Double
  /// The share of the opening to wait before setting off: the window you were in goes first.
  let delay: Double
  /// Back to front, as on the desktop.
  let order: Int
  var id: CGWindowID { flotsam.id }

  static let maxDelay = 0.22

  struct Pose {
    var center: CGPoint
    var size: CGSize
    var angle: Double
  }

  /// The front half of the windows ride the near swell, the rest the far one, so drawing far row
  /// then near row keeps them stacked as they were. Each row keeps its windows' left-to-right order.
  static func plan(_ flotsam: [Flotsam], in size: CGSize) -> [Mooring] {
    let n = flotsam.count
    guard n > 0 else { return [] }
    let nearCount = (n + 1) / 2
    let indexed = Array(flotsam.enumerated())
    let far = Array(indexed.prefix(n - nearCount))
    let near = Array(indexed.suffix(nearCount))
    return row(far, row: 1, of: n, in: size) + row(near, row: 2, of: n, in: size)
  }

  private static func row(
    _ windows: [(offset: Int, element: Flotsam)], row: Int, of total: Int, in size: CGSize
  ) -> [Mooring] {
    let byX = windows.sorted { $0.element.frame.midX < $1.element.frame.midX }
    let margin = size.width * 0.07
    let slot = (size.width - 2 * margin) / CGFloat(max(1, byX.count))
    // The far row sits a little off the near one's slots, so windows peek out between.
    let shift = row == 1 && byX.count > 1 ? slot * 0.22 : 0
    let height = size.height * (row == 1 ? 0.115 : 0.16)
    let maxWidth = min(size.width * (row == 1 ? 0.17 : 0.22), slot * 1.25)
    var out: [Mooring] = []
    for (i, entry) in byX.enumerated() {
      let f = entry.element
      let aspect = max(0.2, f.frame.width / max(f.frame.height, 1))
      var w = height * aspect
      var h = height
      if w > maxWidth {
        w = maxWidth
        h = w / aspect
      }
      let fromFront = Double(total - 1 - entry.offset) / Double(max(1, total - 1))
      out.append(
        Mooring(
          flotsam: f, row: row, x: margin + slot * (CGFloat(i) + 0.5) + shift,
          size: CGSize(width: w, height: h), phase: Double(f.id % 97) * 0.61,
          delay: maxDelay * fromFront, order: entry.offset))
    }
    return out.sorted { $0.order < $1.order }
  }

  /// Afloat: carried along a little, bobbing, tilted to the swell under it. While opening or
  /// closing, somewhere on the way between that and where the window was on the desktop.
  func pose(sea: Sea, t: Double, progress: Double, reduceMotion: Bool) -> Pose {
    let calm = Double(sea.calm)
    let x = self.x + CGFloat(12 * calm * sin(0.21 * t + phase))
    // Sampled across the window, so a wide one doesn't jitter on small ripples.
    let span = size.width / 3
    let left = sea.surface(row, x - span, t)
    let right = sea.surface(row, x + span, t)
    let mid = sea.surface(row, x, t)
    let tilt = Double(atan2(right - left, 2 * span)) * 0.85 + 0.03 * calm * sin(0.7 * t + phase * 1.7)
    let bob = CGFloat(3 * calm * sin(1.3 * t + phase))
    let afloat = CGPoint(x: x, y: (left + right + 2 * mid) / 4 - 0.22 * size.height + bob)
    if reduceMotion { return Pose(center: afloat, size: size, angle: tilt) }

    let q = min(1, max(0, (progress - delay) / (1 - Self.maxDelay)))
    // Out sideways first, then down into the water.
    let across = Ease.outCubic(q)
    let down = Ease.inOutCubic(q)
    let start = flotsam.frame
    return Pose(
      center: CGPoint(x: lerp(start.midX, afloat.x, across), y: lerp(start.midY, afloat.y, down)),
      size: CGSize(width: lerp(start.width, size.width, down), height: lerp(start.height, size.height, down)),
      angle: tilt * q)
  }
}

private struct Ocean: View {
  @ObservedObject var scour: ScourModel

  var body: some View {
    let size = scour.size
    let moorings = Mooring.plan(scour.shore.flotsam, in: size)

    TimelineView(.animation(minimumInterval: nil, paused: scour.stillTime != nil)) { timeline in
      let _ = scour.logFrame()
      let t = scour.time(at: timeline.date)
      let p = scour.progress(at: timeline.date)
      let sea = Sea(
        size: size, level: scour.seaLevel(at: timeline.date), calm: scour.reduceMotion ? 0.15 : 1)
      let poses = moorings.map { $0.pose(sea: sea, t: t, progress: p, reduceMotion: scour.reduceMotion) }

      ZStack(alignment: .topLeading) {
        // Everything that moves each frame, drawn by the GPU in one pass. Left to Core Graphics,
        // repainting the waves' gradients took most of each frame.
        ZStack(alignment: .topLeading) {
          WaveShape(sea: sea, layer: 0, t: t)
            .fill(
              LinearGradient(
                colors: [Color(red: 0.05, green: 0.21, blue: 0.31), Color(red: 0.02, green: 0.08, blue: 0.14)],
                startPoint: UnitPoint(x: 0.5, y: Sea.horizon), endPoint: .bottom))
          WaveShape(sea: sea, layer: 0, t: t, crestOnly: true)
            .stroke(Color(red: 0.7, green: 0.88, blue: 1).opacity(0.35), lineWidth: 1)
          windows(moorings, poses, row: 1)
          WaveShape(sea: sea, layer: 1, t: t)
            .fill(
              LinearGradient(
                colors: [Color(red: 0.04, green: 0.19, blue: 0.29).opacity(0.92), Color(red: 0.02, green: 0.07, blue: 0.12)],
                startPoint: UnitPoint(x: 0.5, y: Sea.layers[1].base - 0.02), endPoint: .bottom))
          WaveShape(sea: sea, layer: 1, t: t, crestOnly: true)
            .stroke(Color.white.opacity(0.2), lineWidth: 1.2)
          windows(moorings, poses, row: 2)
          WaveShape(sea: sea, layer: 2, t: t)
            .fill(
              LinearGradient(
                colors: [Color(red: 0.03, green: 0.15, blue: 0.25).opacity(0.9), Color(red: 0.01, green: 0.04, blue: 0.09)],
                startPoint: UnitPoint(x: 0.5, y: Sea.layers[2].base - 0.04), endPoint: .bottom))
          WaveShape(sea: sea, layer: 2, t: t, crestOnly: true)
            .stroke(Color.white.opacity(0.24), lineWidth: 1.4)
        }
        .frame(width: size.width, height: size.height)
        .drawingGroup()
        .allowsHitTesting(false)

        // What the pointer finds: a clear stand-in for each window, posed the same.
        ForEach(Array(moorings.enumerated()), id: \.element.id) { i, m in
          Color.clear
            .contentShape(Rectangle())
            .frame(width: poses[i].size.width, height: poses[i].size.height)
            .rotationEffect(.radians(poses[i].angle))
            .position(poses[i].center)
            .onHover { scour.hoverWindow(m.id, $0) }
            .onTapGesture { scour.returnTo(m.flotsam) }
        }
        if let i = moorings.firstIndex(where: { $0.id == scour.hoveredWindow }) {
          WindowLabel(flotsam: moorings[i].flotsam)
            .position(x: poses[i].center.x, y: poses[i].center.y - poses[i].size.height / 2 - 26)
        }
      }
      .frame(width: size.width, height: size.height)
      .opacity(scour.reduceMotion ? p : 1)
    }
  }

  /// One row's windows, back to front.
  private func windows(_ moorings: [Mooring], _ poses: [Mooring.Pose], row: Int) -> some View {
    ForEach(Array(moorings.enumerated()).filter { $0.element.row == row }, id: \.element.id) { i, m in
      let hovered = scour.hoveredWindow == m.id
      FlotsamView(flotsam: m.flotsam, size: poses[i].size, hovered: hovered)
        .rotationEffect(.radians(poses[i].angle))
        .scaleEffect(hovered ? 1.06 : 1)
        .position(poses[i].center)
    }
  }
}

private struct FlotsamView: View {
  let flotsam: Flotsam
  let size: CGSize
  let hovered: Bool

  var body: some View {
    let radius = max(4, min(12, size.width * 0.025))
    let side = min(size.width, size.height) * 0.36
    ZStack {
      if let image = flotsam.image {
        Image(decorative: image, scale: 1)
          .resizable()
          .interpolation(.high)
      } else {
        // No Screen Recording permission: the app's icon on a card the window's shape.
        Rectangle().fill(Color(red: 0.16, green: 0.19, blue: 0.24))
        VStack(spacing: side * 0.12) {
          if let icon = flotsam.icon {
            Image(nsImage: icon).resizable().frame(width: side, height: side)
          }
          Text(flotsam.appName)
            .font(.system(size: max(9, side * 0.2), weight: .medium))
            .foregroundStyle(.white.opacity(0.8))
            .lineLimit(1)
        }
      }
    }
    .frame(width: size.width, height: size.height)
    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .strokeBorder(Color.white.opacity(hovered ? 0.75 : 0.14), lineWidth: hovered ? 2 : 1))
  }
}

private struct WindowLabel: View {
  let flotsam: Flotsam

  var body: some View {
    HStack(spacing: 6) {
      if let icon = flotsam.icon {
        Image(nsImage: icon).resizable().frame(width: 16, height: 16)
      }
      Text(flotsam.title.map { "\(flotsam.appName) — \($0)" } ?? flotsam.appName)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: 360)
        .fixedSize()
      Text("Click to go back").foregroundStyle(.white.opacity(0.5))
    }
    .font(.system(size: 12, weight: .medium))
    .foregroundStyle(.white)
    .padding(.horizontal, 10)
    .padding(.vertical, 5)
    .background(Capsule().fill(Color.black.opacity(0.55)))
    .allowsHitTesting(false)
  }
}

// MARK: - The cloud

private enum TagState: Equatable {
  case plain, focused, related, match, faded
}

private struct CloudLayer: View {
  @ObservedObject var scour: ScourModel
  let placements: [ScourModel.Placement]

  var body: some View {
    let focusID = scour.selectedID ?? scour.hoveredID
    let focus = placements.first { $0.id == focusID }
    let related = focus.map { Self.related(to: $0.item, in: placements) } ?? []
    let relatedIDs = Set(related.map(\.id))
    let searching = !scour.query.trimmingCharacters(in: .whitespaces).isEmpty
    let center = scour.cloudCenter
    let zoom = scour.zoom
    let at = { (p: CGPoint) in CGPoint(x: center.x + zoom * p.x, y: center.y + zoom * p.y) }

    ZStack(alignment: .topLeading) {
      // The open sky: click to put the card away, drag to pan.
      Color.clear
        .contentShape(Rectangle())
        .onTapGesture { scour.deselect() }
      ZStack(alignment: .topLeading) {
        if let focus, !related.isEmpty {
          Constellation(from: at(focus.point), to: related.map { at($0.point) })
        }
        ForEach(placements) { placement in
          let state: TagState =
            placement.id == scour.selectedID
            ? .focused
            : searching
              ? (scour.matches(placement.item) ? .match : .faded)
              : relatedIDs.contains(placement.id) ? .related : .plain
          TagView(
            placement: placement, zoom: zoom, state: state, animateIn: scour.stillTime == nil,
            go: scour.lifted, delay: landingDelay(placement.rank),
            onHover: { scour.hover(placement.id, $0) }
          )
          .position(at(placement.point))
          .onTapGesture { scour.select(placement) }
          .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
      }
      .offset(scour.pan)
      .animation(.spring(duration: 0.6), value: placements.map(\.id))
    }
    .frame(width: scour.size.width, height: scour.size.height)
    .simultaneousGesture(
      DragGesture(minimumDistance: 4)
        .onChanged { scour.drag($0.translation) }
        .onEnded { scour.endDrag($0.translation, predicted: $0.predictedEndTranslation) })
  }

  /// The most visible wash up first, as the windows set off, spread evenly so no two frames each
  /// draw a crowd of tags.
  private func landingDelay(_ rank: Int) -> Double {
    scour.liftDelay + Double(rank) * min(0.035, 1.5 / Double(max(1, placements.count - 1)))
  }

  /// Items that share someone with this one.
  static func related(to item: LineItem, in placements: [ScourModel.Placement]) -> [ScourModel.Placement] {
    let people = Set(item.people.map { $0.name.lowercased() })
    guard !people.isEmpty else { return [] }
    return placements.filter { other in
      other.id != item.id && other.item.people.contains { people.contains($0.name.lowercased()) }
    }
  }
}

/// Lines from the item in focus to the others that share its people.
private struct Constellation: View {
  let from: CGPoint
  let to: [CGPoint]

  var body: some View {
    Canvas { ctx, _ in
      for point in to {
        var path = Path()
        path.move(to: from)
        path.addLine(to: point)
        ctx.stroke(
          path, with: .color(Color(red: 0.7, green: 0.88, blue: 1).opacity(0.45)),
          style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 5]))
      }
    }
    .drawingGroup()
    .allowsHitTesting(false)
  }
}

private struct TagView: View {
  let placement: ScourModel.Placement
  let zoom: CGFloat
  let state: TagState
  let animateIn: Bool
  /// Whether to start washing up, and after how long.
  let go: Bool
  let delay: Double
  let onHover: (Bool) -> Void
  @State private var landed = false
  @State private var hovering = false

  var body: some View {
    let item = placement.item
    let s = placement.fontSize * zoom
    let style = SourceStyle(item.source)
    HStack(spacing: TagMetrics.spacing(s)) {
      Image(systemName: style.symbol)
        .font(.system(size: s * 0.68, weight: .semibold))
        .foregroundStyle(style.tint.opacity(state == .faded ? 0.5 : 1))
        .frame(width: TagMetrics.iconWidth(s))
      Text(TagMetrics.label(item.title))
        .font(.system(size: s, weight: placement.emphasis ? .semibold : .medium))
        .lineLimit(1)
        .fixedSize()
    }
    .foregroundStyle(Color.white.opacity(textOpacity(item)))
    .padding(.horizontal, TagMetrics.hPad(s))
    .padding(.vertical, TagMetrics.vPad(s))
    .background(Capsule().fill(fill))
    .overlay(Capsule().strokeBorder(stroke, lineWidth: state == .focused ? 1.5 : 1))
    .shadow(color: glow, radius: state == .focused ? 16 : 8)
    .contentShape(Capsule())
    .scaleEffect(hovering ? 1.05 : 1)
    .opacity(landed ? (state == .faded ? 0.18 : 1) : ScourView.unseen)
    // Each one washes up out of the sea.
    .offset(y: landed ? 0 : 280)
    .animation(.spring(duration: 0.25), value: hovering)
    .animation(.easeOut(duration: 0.25), value: state)
    .onHover {
      hovering = $0
      onHover($0)
    }
    .help(item.title)
    .onAppear {
      if !animateIn { landed = true } else if go { land() }
    }
    .onChange(of: go) { if go { land() } }
  }

  private func land() {
    withAnimation(.spring(response: 0.9, dampingFraction: 0.72).delay(delay)) { landed = true }
  }

  /// Like the panel: an item fades as it loses visibility.
  private func textOpacity(_ item: LineItem) -> Double {
    if state == .focused || state == .match || hovering { return 1 }
    return 0.5 + 0.5 * min(1, (item.visibility ?? 0) / 0.6)
  }

  private var fill: Color {
    switch state {
    case .focused: Color(red: 0.25, green: 0.6, blue: 0.85).opacity(0.45)
    case .match, .related: Color.white.opacity(0.13)
    case .plain, .faded: Color.white.opacity(hovering ? 0.14 : 0.07)
    }
  }

  private var stroke: Color {
    switch state {
    case .focused: Color(red: 0.6, green: 0.85, blue: 1).opacity(0.9)
    case .match: Color(red: 0.55, green: 0.9, blue: 1).opacity(0.75)
    case .related: Color(red: 0.6, green: 0.85, blue: 1).opacity(0.5)
    case .plain, .faded: Color.white.opacity(hovering ? 0.3 : 0.13)
    }
  }

  private var glow: Color {
    switch state {
    case .focused: Color(red: 0.4, green: 0.75, blue: 1).opacity(0.55)
    case .match: Color(red: 0.4, green: 0.8, blue: 1).opacity(0.35)
    default: .clear
    }
  }
}

// MARK: - Chrome

private struct ScourChrome: View {
  @ObservedObject var scour: ScourModel
  let items: [LineItem]
  let sources: [String: String]
  @FocusState private var searchFocused: Bool

  var body: some View {
    VStack(spacing: 14) {
      ZStack {
        HStack {
          Label("Scour the tides", systemImage: "binoculars.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white.opacity(0.75))
          Spacer()
          Text(summary)
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.55))
          Button {
            scour.close(nil)
          } label: {
            HStack(spacing: 6) {
              Text("esc").font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.45))
              Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(0.12)))
            }
          }
          .buttonStyle(.plain)
          .foregroundStyle(.white.opacity(0.85))
          .help("Back to your windows")
        }
        search
      }
      facets
      if !scour.shore.canCapture {
        Hint(
          text: "Your windows float as app icons. Allow Screen Recording to see them.",
          action: "Allow…", perform: scour.requestCapture)
      }
      if let toast = scour.toast {
        Text(toast)
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.white)
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(Capsule().fill(Color(red: 0.2, green: 0.55, blue: 0.45).opacity(0.85)))
          .transition(.move(edge: .top).combined(with: .opacity))
      }
    }
    .padding(.horizontal, 28)
    .padding(.top, 22)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  private var summary: String {
    items.count == 1 ? "1 on the line" : "\(items.count) on the line"
  }

  private var search: some View {
    let hits = items.filter(scour.matches).count
    return HStack(spacing: 12) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(.white.opacity(0.6))
      TextField(
        "", text: $scour.query,
        prompt: Text("Search the line, a person, or #42").foregroundStyle(.white.opacity(0.38))
      )
      .textFieldStyle(.plain)
      .font(.system(size: 20))
      .foregroundStyle(.white)
      .focused($searchFocused)
      .onSubmit { scour.submitSearch() }
      if !scour.query.isEmpty {
        Text(hits == 0 ? "No matches" : "\(hits) of \(items.count)")
          .font(.system(size: 12).monospacedDigit())
          .foregroundStyle(.white.opacity(0.55))
        Button {
          scour.query = ""
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.5))
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
    .frame(width: 600)
    .background(Capsule().fill(Color.white.opacity(0.08)))
    .background(.ultraThinMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
    .onAppear { searchFocused = true }
    .onChange(of: scour.focusRequest) { searchFocused = true }
  }

  private var facets: some View {
    HStack(spacing: 8) {
      ForEach(Facet.all(items, sources: sources)) { facet in
        let active = scour.query.caseInsensitiveCompare(facet.term) == .orderedSame
        Button {
          scour.toggleFacet(facet.term)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: facet.symbol)
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(facet.tint)
            Text(facet.label)
            Text("\(facet.count)").foregroundStyle(.white.opacity(0.45))
          }
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.white.opacity(0.85))
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(Capsule().fill(Color.white.opacity(active ? 0.24 : 0.07)))
          .overlay(Capsule().strokeBorder(Color.white.opacity(active ? 0.4 : 0.1)))
          .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(active ? "Show everything" : "Show only \(facet.label)")
      }
    }
  }
}

/// A source or a person to narrow the cloud to.
private struct Facet: Identifiable {
  let id: String
  let label: String
  let symbol: String
  let tint: Color
  let count: Int
  let term: String

  /// Every source, then the people who come up most.
  static func all(_ items: [LineItem], sources: [String: String]) -> [Facet] {
    var bySource: [String: Int] = [:]
    var byPerson: [String: (name: String, count: Int)] = [:]
    for item in items {
      if let source = item.source { bySource[source, default: 0] += 1 }
      for name in Set(item.people.map(\.name)) {
        byPerson[name.lowercased(), default: (name, 0)].count += 1
      }
    }
    let sourceFacets = bySource.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
      .map { id, count in
        let style = SourceStyle(id)
        return Facet(
          id: "source:\(id)", label: sources[id] ?? SourceStyle.fallbackName(id),
          symbol: style.symbol, tint: style.tint, count: count, term: id)
      }
    let people = byPerson.values
      .sorted { $0.count > $1.count || ($0.count == $1.count && $0.name < $1.name) }
      .prefix(6)
      .map {
        Facet(
          id: "person:\($0.name.lowercased())", label: $0.name, symbol: "person.fill",
          tint: .white.opacity(0.7), count: $0.count, term: $0.name)
      }
    return sourceFacets + people
  }
}

private struct Hint: View {
  let text: String
  let action: String
  let perform: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "eye.slash").foregroundStyle(.white.opacity(0.6))
      Text(text).foregroundStyle(.white.opacity(0.75))
      Button(action, action: perform).controlSize(.small)
    }
    .font(.system(size: 12))
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .background(Capsule().fill(Color.white.opacity(0.07)))
  }
}

// MARK: - Looking into an item

struct ContextCard: View {
  static let width: CGFloat = 400

  let item: LineItem
  let state: ScourModel.ContextState?
  let sources: [String: String]
  @ObservedObject var scour: ScourModel

  var body: some View {
    let style = SourceStyle(item.source)
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 6) {
        Image(systemName: style.symbol).foregroundStyle(style.tint)
        Text(
          [sourceName(item.source), "#\(item.alias)", "\(Ago.short(item.lastActivity)) ago"]
            .joined(separator: " · "))
        Spacer()
        Button(action: scour.deselect) {
          Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
        }
        .buttonStyle(.plain)
        .help("Close")
      }
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(.white.opacity(0.6))

      Text(item.title)
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)

      HStack(spacing: 8) {
        VisibilityDots(value: item.visibility ?? 0)
        Text(WashOut.text(visibility: item.visibility, importance: item.importance))
          .font(.system(size: 12))
          .foregroundStyle(.white.opacity(0.6))
      }

      if !item.people.isEmpty {
        FlowLayout(spacing: 6) {
          ForEach(item.people, id: \.self) { person in
            Button {
              scour.toggleFacet(person.name)
            } label: {
              HStack(spacing: 5) {
                Image(systemName: "person.fill").font(.system(size: 9))
                Text(person.name).fontWeight(.medium)
                Text(Self.role(person.role)).foregroundStyle(.white.opacity(0.5))
              }
              .font(.system(size: 12))
              .foregroundStyle(.white.opacity(0.9))
              .padding(.horizontal, 9)
              .padding(.vertical, 4)
              .background(Capsule().fill(Color.white.opacity(0.1)))
              .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Everything on the line with \(person.name)")
          }
        }
      }

      Divider().overlay(Color.white.opacity(0.08))
      evidence
      Divider().overlay(Color.white.opacity(0.08))

      HStack(spacing: 8) {
        Button {
          scour.keep(item)
        } label: {
          Label("Keep", systemImage: "pin.fill").frame(minWidth: 60)
        }
        .buttonStyle(.borderedProminent)
        Button {
          scour.dismiss(item)
        } label: {
          Label("Dismiss", systemImage: "xmark")
        }
        .buttonStyle(.bordered)
        Spacer()
        if let url = item.url {
          Button {
            scour.open(url)
          } label: {
            Label("Open", systemImage: "arrow.up.right")
          }
          .buttonStyle(.bordered)
          .help(url)
        }
      }
      .controlSize(.large)
    }
    .padding(22)
    .frame(width: Self.width)
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color(red: 0.04, green: 0.08, blue: 0.15).opacity(0.78)))
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .strokeBorder(Color.white.opacity(0.14)))
    .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
  }

  @ViewBuilder private var evidence: some View {
    switch state {
    case .loaded(let context):
      Provenance(
        context: context, sources: sources, open: scour.open,
        maxHeight: max(180, scour.size.height - 470))
    case .failed(let message):
      Text(message).font(.system(size: 12)).foregroundStyle(.orange)
    case .loading, nil:
      ProgressView().controlSize(.small)
    }
  }

  private func sourceName(_ id: String?) -> String {
    guard let id else { return "Added by you" }
    return sources[id] ?? SourceStyle.fallbackName(id)
  }

  static func role(_ role: String) -> String {
    switch role {
    case "requester": "asked"
    case "waiting_on": "you're waiting on them"
    case "should_tell": "tell when done"
    default: "involved"
    }
  }
}

/// Where an item came from, as a story told oldest first: what was said where, the tide that
/// surfaced it (and what it made of it), anything folded in since, and what you did with it.
private struct Provenance: View {
  let context: ItemContext
  let sources: [String: String]
  let open: (String) -> Void
  let maxHeight: CGFloat

  enum Moment: Identifiable {
    case evidence(EvidenceEntry)
    case tide(ItemOrigin, notes: String?)
    case gap(Int)
    case event(ItemEvent, index: Int)
    case added(String)

    var id: String {
      switch self {
      case .evidence(let e): "o:\(e.id)"
      case .tide: "tide"
      case .gap: "gap"
      case .event(let e, let i): "e:\(e.kind):\(i)"
      case .added: "added"
      }
    }
  }

  var body: some View {
    let moments = Self.moments(context)
    let notesUp = context.origin == nil
    VStack(alignment: .leading, spacing: 10) {
      if notesUp, let notes = context.notes, !notes.isEmpty {
        Text(notes)
          .font(.system(size: 13))
          .foregroundStyle(.white.opacity(0.75))
          .fixedSize(horizontal: false, vertical: true)
      }
      Text("WHERE IT CAME FROM")
        .font(.system(size: 10, weight: .semibold))
        .tracking(0.8)
        .foregroundStyle(.white.opacity(0.45))
      CappedHeight(cap: maxHeight) {
        ScrollView(.vertical) {
          VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(moments.enumerated()), id: \.element.id) { i, moment in
              MomentRow(
                moment: moment, last: i == moments.count - 1, sources: sources, open: open)
            }
          }
          .padding(.trailing, 4)
        }
        .scrollIndicators(.automatic)
      }
    }
  }

  /// Evidence, the tide and events in the order they happened. When some evidence is left out,
  /// the first piece stays (it's where it started) and a gap stands for the rest.
  static func moments(_ context: ItemContext) -> [Moment] {
    var dated: [(Date, Int, Moment)] = []
    let date = { (iso: String) in Ago.date(iso) ?? .distantPast }
    for (i, e) in context.evidence.enumerated() {
      dated.append((date(e.occurredAt), 0, .evidence(e)))
      if i == 0, context.evidenceCount > context.evidence.count {
        dated.append((date(e.occurredAt), 1, .gap(context.evidenceCount - context.evidence.count)))
      }
    }
    if let origin = context.origin {
      dated.append((date(origin.at), 2, .tide(origin, notes: context.notes)))
    } else if context.evidence.isEmpty {
      dated.append((date(context.createdAt ?? ""), 2, .added(context.createdAt ?? "")))
    }
    for (i, e) in (context.events ?? []).enumerated() {
      dated.append((date(e.at), 3, .event(e, index: i)))
    }
    // Stable: ties keep evidence, then gap, then tide, then events.
    return dated.enumerated()
      .sorted { ($0.element.0, $0.element.1, $0.offset) < ($1.element.0, $1.element.1, $1.offset) }
      .map(\.element.2)
  }
}

private struct MomentRow: View {
  let moment: Provenance.Moment
  let last: Bool
  let sources: [String: String]
  let open: (String) -> Void
  @State private var hovering = false

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      marker
        .frame(width: 18, height: 18)
      content
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.bottom, last ? 0 : 14)
    // The rail joining this moment to the next.
    .background(alignment: .topLeading) {
      if !last {
        Rectangle()
          .fill(Color.white.opacity(0.12))
          .frame(width: 1)
          .padding(.top, 22)
          .padding(.bottom, 2)
          .padding(.leading, 8.5)
      }
    }
    .padding(6)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color.white.opacity(hovering && url != nil ? 0.06 : 0)))
    .padding(-6)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .onTapGesture { if let url { open(url) } }
    .help(help)
  }

  private var url: String? {
    if case .evidence(let e) = moment { return e.url }
    return nil
  }

  private var help: String {
    switch moment {
    case .evidence(let e): e.url ?? ""
    case .tide(let o, _): ["A tide on \(o.backend)", o.model].compactMap { $0 }.joined(separator: ", ")
    default: ""
    }
  }

  @ViewBuilder private var marker: some View {
    switch moment {
    case .evidence(let e):
      let style = SourceStyle(e.current)
      Image(systemName: style.symbol)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(style.tint)
        .frame(width: 18, height: 18)
        .background(Circle().fill(style.tint.opacity(0.16)))
    case .tide:
      Image(systemName: "water.waves")
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(Color(red: 0.55, green: 0.85, blue: 1))
        .frame(width: 18, height: 18)
        .background(Circle().fill(Color(red: 0.55, green: 0.85, blue: 1).opacity(0.16)))
    case .gap:
      Image(systemName: "ellipsis")
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(.white.opacity(0.4))
    case .event(let e, _):
      Image(systemName: Self.symbol(e.kind))
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(.white.opacity(0.75))
        .frame(width: 18, height: 18)
        .background(Circle().fill(Color.white.opacity(0.1)))
    case .added:
      Image(systemName: "pencil")
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(.white.opacity(0.75))
        .frame(width: 18, height: 18)
        .background(Circle().fill(Color.white.opacity(0.1)))
    }
  }

  @ViewBuilder private var content: some View {
    switch moment {
    case .evidence(let e):
      VStack(alignment: .leading, spacing: 5) {
        header(where: Self.place(e, sources: sources), at: e.occurredAt, opens: e.url != nil)
        let messages = e.messages ?? []
        if messages.isEmpty {
          Text(e.summary)
            .font(.system(size: 12.5))
            .foregroundStyle(.white.opacity(0.82))
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          ForEach(Array(messages.enumerated()), id: \.offset) { _, m in
            Text("\(Text(m.from).fontWeight(.semibold).foregroundStyle(Color.white.opacity(0.95)))  \(m.text)")
              .font(.system(size: 12.5))
              .foregroundStyle(.white.opacity(0.78))
              .lineLimit(4)
              .fixedSize(horizontal: false, vertical: true)
              .help(m.at.map { "\(Ago.short($0)) ago" } ?? "")
          }
          if let more = e.more, more > 0 {
            Text(more == 1 ? "and 1 more message" : "and \(more) more messages")
              .font(.system(size: 11))
              .foregroundStyle(.white.opacity(0.42))
          }
        }
      }
    case .tide(let origin, let notes):
      VStack(alignment: .leading, spacing: 5) {
        header(
          where: origin.observationCount == 1
            ? "Washed up in a tide of 1 update" : "Washed up in a tide of \(origin.observationCount) updates",
          at: origin.at, opens: false)
        if let notes, !notes.isEmpty {
          Text(notes)
            .font(.system(size: 12.5).italic())
            .foregroundStyle(.white.opacity(0.72))
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    case .gap(let n):
      Text(n == 1 ? "1 more in between" : "\(n) more in between")
        .font(.system(size: 11))
        .foregroundStyle(.white.opacity(0.42))
        .padding(.top, 2)
    case .event(let e, _):
      VStack(alignment: .leading, spacing: 3) {
        header(where: Self.describe(e), at: e.at, opens: false)
        if e.kind == "merged" || e.kind == "done_suggested", let title = e.title {
          Text("“\(title)”")
            .font(.system(size: 12.5))
            .foregroundStyle(.white.opacity(0.72))
            .lineLimit(2)
        }
      }
    case .added(let at):
      header(where: "You added this", at: at, opens: false)
    }
  }

  private func header(where text: String, at: String, opens: Bool) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(text)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.6))
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 4)
      if !at.isEmpty, !Ago.short(at).isEmpty {
        Text("\(Ago.short(at)) ago")
          .font(.system(size: 11))
          .foregroundStyle(.white.opacity(0.42))
          .fixedSize()
      }
      if opens {
        Image(systemName: "arrow.up.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(.white.opacity(hovering ? 0.9 : 0.4))
      }
    }
    .frame(minHeight: 18)
  }

  /// "Slack · Thread in #eng", "GitHub · acme/app#412 · review requested".
  static func place(_ e: EvidenceEntry, sources: [String: String]) -> String {
    let source = sources[e.current] ?? SourceStyle.fallbackName(e.current)
    // Kinds a place already implies say nothing more.
    let plain: Set<String> = [
      "channel", "direct", "group", "group_dm", "thread_reply", "note_to_self", "cc", "sent", "huddle",
      "push",
    ]
    let kind = plain.contains(e.kind) ? nil : e.kind.replacingOccurrences(of: "_", with: " ")
    return [source, e.place, kind].compactMap { $0 }.joined(separator: " · ")
  }

  static func describe(_ e: ItemEvent) -> String {
    switch e.kind {
    case "merged": "A later tide folded in"
    case "keep": "You kept it"
    case "dismiss": "You dismissed it"
    case "done": "You marked it done"
    case "reopen": "You reopened it"
    case "done_suggested": "A tide thought it was done"
    case "not_done": "You said not yet"
    default: e.kind
    }
  }

  static func symbol(_ kind: String) -> String {
    switch kind {
    case "merged": "arrow.triangle.merge"
    case "keep": "pin.fill"
    case "dismiss": "xmark"
    case "done": "checkmark"
    case "reopen": "arrow.uturn.backward"
    case "done_suggested": "questionmark.circle"
    case "not_done": "hourglass"
    default: "circle.fill"
    }
  }
}

/// Its content's height, up to `cap`; a scroll view inside scrolls past that.
private struct CappedHeight: Layout {
  let cap: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let child = subviews.first else { return .zero }
    let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
    return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, cap))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(
      at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
  }
}

/// Lays chips out in rows, wrapping at the edge.
private struct FlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var row: CGFloat = 0
    var widest: CGFloat = 0
    for view in subviews {
      let size = view.sizeThatFits(.unspecified)
      if x > 0, x + size.width > width {
        x = 0
        y += row + spacing
        row = 0
      }
      x += size.width + spacing
      row = max(row, size.height)
      widest = max(widest, x - spacing)
    }
    return CGSize(width: min(widest, width), height: y + row)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    var x = bounds.minX
    var y = bounds.minY
    var row: CGFloat = 0
    for view in subviews {
      let size = view.sizeThatFits(.unspecified)
      if x > bounds.minX, x + size.width > bounds.maxX {
        x = bounds.minX
        y += row + spacing
        row = 0
      }
      view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
      x += size.width + spacing
      row = max(row, size.height)
    }
  }
}

/// How each current's items look in the cloud.
struct SourceStyle {
  let symbol: String
  let tint: Color

  init(_ source: String?) {
    switch source {
    case "github":
      symbol = "arrow.triangle.pull"
      tint = Color(red: 0.80, green: 0.84, blue: 0.95)
    case "slack":
      symbol = "number"
      tint = Color(red: 0.93, green: 0.58, blue: 0.82)
    case "discord":
      symbol = "gamecontroller.fill"
      tint = Color(red: 0.70, green: 0.66, blue: 1.0)
    case "signal":
      symbol = "bubble.left.and.bubble.right.fill"
      tint = Color(red: 0.50, green: 0.66, blue: 1.0)
    case "imessage":
      symbol = "message.fill"
      tint = Color(red: 0.55, green: 0.92, blue: 0.62)
    case "jmap":
      symbol = "envelope.fill"
      tint = Color(red: 0.98, green: 0.78, blue: 0.45)
    case "git":
      symbol = "arrow.triangle.branch"
      tint = Color(red: 1.0, green: 0.62, blue: 0.48)
    case nil:
      symbol = "pencil"
      tint = Color(red: 0.55, green: 0.90, blue: 0.75)
    default:
      symbol = "dot.radiowaves.left.and.right"
      tint = Color(red: 0.55, green: 0.90, blue: 0.85)
    }
  }

  /// Names as the daemon gives them, e.g. "jmap" → "Email".
  static func names(_ status: DaemonStatus?) -> [String: String] {
    var out: [String: String] = [:]
    for current in status?.currents ?? [] { out[current.id] = current.name }
    return out
  }

  static func fallbackName(_ id: String) -> String {
    switch id {
    case "github": "GitHub"
    case "jmap": "Email"
    case "git": "Git"
    default: id.prefix(1).uppercased() + id.dropFirst()
    }
  }
}
