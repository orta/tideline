import AppKit
import ScreenCaptureKit

/// A window caught when the user starts scouring the tides: where it was, and a picture of it if
/// macOS lets the app take one.
struct Flotsam: Identifiable {
  let id: CGWindowID
  /// Where it was in the overlay: points, top-left origin.
  let frame: CGRect
  /// Where it was on the desktop, in global display coordinates, for raising it again.
  let globalFrame: CGRect
  /// Nil without Screen Recording permission: it floats as its app's icon instead.
  let image: CGImage?
  /// Only with Screen Recording permission.
  let title: String?
  let appName: String
  let pid: pid_t
  let icon: NSImage?
}

/// What the screen looked like when scouring began.
struct Shore {
  /// Everything behind the windows that float off. With permission that's the screen itself
  /// (wallpaper, menu bar, Dock); without, just the wallpaper.
  let backdrop: CGImage?
  /// Back to front, as they were stacked.
  let flotsam: [Flotsam]
  /// Whether macOS let the app picture the windows.
  let canCapture: Bool
  /// How long each step took, for --scour-check.
  var timings: [(String, TimeInterval)] = []

  /// Before the windows are pictured.
  static let pending = Shore(backdrop: nil, flotsam: [], canCapture: true)
}

enum WindowCapture {
  /// More than this and the sea gets crowded; these are the frontmost.
  static let maxWindows = 12

  static func shore(of screen: NSScreen) async -> Shore {
    guard let displayID = screen.displayID else {
      return Shore(backdrop: nil, flotsam: [], canCapture: false)
    }
    let display = CGDisplayBounds(displayID)
    let found = windows(on: display)
    // Asking would put the system prompt under the overlay; the overlay offers it instead.
    if CGPreflightScreenCaptureAccess() {
      do {
        return try await capture(found, display: display, displayID: displayID, screen: screen)
      } catch {
        // Permission was revoked since the check, or the capture failed: fall through.
      }
    }
    return Shore(
      backdrop: wallpaper(for: screen),
      flotsam: found.reversed().map { $0.flotsam(in: display, image: nil, title: nil) },
      canCapture: false)
  }

  /// Ordinary windows mostly on this display, front to back. Bounds and owners need no permission.
  private static func windows(on display: CGRect) -> [Found] {
    let own = ProcessInfo.processInfo.processIdentifier
    guard
      let list = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [] }
    var out: [Found] = []
    for info in list {
      guard (info[kCGWindowLayer as String] as? Int) == 0,
        let id = info[kCGWindowNumber as String] as? CGWindowID,
        let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
        (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
        let dict = info[kCGWindowBounds as String] as? NSDictionary,
        let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
        bounds.width >= 120, bounds.height >= 80
      else { continue }
      let onDisplay = bounds.intersection(display)
      guard !onDisplay.isNull, onDisplay.width * onDisplay.height >= 0.5 * bounds.width * bounds.height
      else { continue }
      out.append(
        Found(id: id, bounds: bounds, pid: pid, owner: info[kCGWindowOwnerName as String] as? String))
      if out.count == maxWindows { break }
    }
    return out
  }

  private static func capture(
    _ found: [Found], display: CGRect, displayID: CGDirectDisplayID, screen: NSScreen
  ) async throws -> Shore {
    var timings: [(String, TimeInterval)] = []
    var mark = Date()
    func lap(_ name: String) {
      timings.append((name, Date().timeIntervalSince(mark)))
      mark = Date()
    }
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    lap("shareable content")
    var byID: [CGWindowID: SCWindow] = [:]
    for w in content.windows { byID[w.windowID] = w }
    let scale = screen.backingScaleFactor

    // The screen as it is, minus the windows that float off and the app's own, at the same time
    // as the windows themselves.
    let own = ProcessInfo.processInfo.processIdentifier
    let ids = Set(found.map(\.id))
    let excluded = content.windows.filter {
      ids.contains($0.windowID) || $0.owningApplication?.processID == own
    }
    async let backdrop = picture(
      of: content.displays.first(where: { $0.displayID == displayID }), excluding: excluded,
      scale: scale)

    // ScreenCaptureKit takes these one at a time, about 35 ms each whatever their size: capture
    // time grows with the number of windows, which is why there's a cap.
    let pictures = await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
      for f in found {
        guard let w = byID[f.id] else { continue }
        group.addTask { (f.id, try? await picture(of: w, scale: scale)) }
      }
      var out: [CGWindowID: CGImage] = [:]
      for await (id, image) in group { if let image { out[id] = image } }
      return out
    }
    lap("windows")
    let behind = await backdrop
    lap("backdrop")
    return Shore(
      backdrop: behind ?? wallpaper(for: screen),
      flotsam: found.reversed().map {
        $0.flotsam(in: display, image: pictures[$0.id], title: byID[$0.id]?.title)
      },
      canCapture: true, timings: timings)
  }

  private static func picture(
    of display: SCDisplay?, excluding excluded: [SCWindow], scale: CGFloat
  ) async -> CGImage? {
    guard let display else { return nil }
    let config = SCStreamConfiguration()
    config.width = Int(CGFloat(display.width) * scale)
    config.height = Int(CGFloat(display.height) * scale)
    config.showsCursor = false
    return try? await SCScreenshotManager.captureImage(
      contentFilter: SCContentFilter(display: display, excludingWindows: excluded),
      configuration: config)
  }

  private static func picture(of window: SCWindow, scale: CGFloat) async throws -> CGImage {
    let config = SCStreamConfiguration()
    // Sharp at full size, but capped so a 6K window doesn't cost a hundred megabytes.
    let s = min(scale, 2400 / max(window.frame.width, 1))
    config.width = max(1, Int(window.frame.width * s))
    config.height = max(1, Int(window.frame.height * s))
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    // What the overlay's GPU layer draws in, so nothing converts every pixel on arrival.
    config.colorSpaceName = CGColorSpace.sRGB
    return try await SCScreenshotManager.captureImage(
      contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
  }

  /// Reading the wallpaper needs no permission. Aerial wallpapers have no still image: nil.
  private static func wallpaper(for screen: NSScreen) -> CGImage? {
    guard let url = NSWorkspace.shared.desktopImageURL(for: screen),
      let image = NSImage(contentsOf: url)
    else { return nil }
    var rect = CGRect(origin: .zero, size: screen.frame.size)
    return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
  }

  /// Opens Privacy & Security → Screen Recording, adding Tideline to its list first.
  static func requestPermission() {
    _ = CGRequestScreenCaptureAccess()
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    {
      NSWorkspace.shared.open(url)
    }
  }

  private struct Found {
    let id: CGWindowID
    let bounds: CGRect
    let pid: pid_t
    let owner: String?

    func flotsam(in display: CGRect, image: CGImage?, title: String?) -> Flotsam {
      let app = NSRunningApplication(processIdentifier: pid)
      return Flotsam(
        id: id,
        frame: bounds.offsetBy(dx: -display.minX, dy: -display.minY),
        globalFrame: bounds,
        image: image,
        title: title.flatMap { $0.isEmpty ? nil : $0 },
        appName: app?.localizedName ?? owner ?? "Window",
        pid: pid,
        icon: app?.icon)
    }
  }
}

extension NSScreen {
  var displayID: CGDirectDisplayID? {
    deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
  }
}

extension Accessibility {
  /// Brings one window of an app to the front, found by where it is. Needs Accessibility; without
  /// it, activating the app is the best the caller gets.
  static func raise(pid: pid_t, frame: CGRect) {
    guard isTrusted else { return }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 1)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement]
    else { return }
    for window in windows {
      guard let rect = frameOf(window),
        abs(rect.minX - frame.minX) < 4, abs(rect.minY - frame.minY) < 4,
        abs(rect.width - frame.width) < 4, abs(rect.height - frame.height) < 4
      else { continue }
      AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      return
    }
  }

  private static func frameOf(_ window: AXUIElement) -> CGRect? {
    var pos: CFTypeRef?
    var size: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &pos) == .success,
      AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
      let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    AXValueGetValue(pos as! AXValue, .cgPoint, &origin)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: origin, size: extent)
  }
}
