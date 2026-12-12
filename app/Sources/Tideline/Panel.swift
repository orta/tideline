import AppKit
import SwiftUI

/// A borderless panel that takes keyboard focus without activating the app, so whatever you were
/// in stays frontmost (like Spotlight).
final class LinePanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func cancelOperation(_ sender: Any?) {  // Escape
    orderOut(nil)
  }
}

@MainActor
final class PanelController: NSObject, NSWindowDelegate {
  private let panel: LinePanel
  private let model: AppModel
  private var hiddenAt = Date.distantPast

  init(model: AppModel) {
    self.model = model
    panel = LinePanel(
      contentRect: NSRect(x: 0, y: 0, width: 460, height: 540),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true)
    super.init()

    panel.isFloatingPanel = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.delegate = self

    let root = LineView(model: model)
      .background(VisualEffect())
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    let hosting = NSHostingView(rootView: root)
    panel.contentView = hosting
    panel.setContentSize(hosting.fittingSize)
  }

  /// From the status item: drop down below it. From the hotkey: near the top of the screen.
  func toggle(from button: NSStatusBarButton?) {
    if panel.isVisible {
      hide()
      return
    }
    // Clicking the status item while the panel is open first takes focus from the panel, which
    // hides it; don't let that same click open it again.
    if Date().timeIntervalSince(hiddenAt) < 0.25 { return }
    show(from: button)
  }

  func show(from button: NSStatusBarButton?) {
    let size = panel.frame.size
    if let button, let window = button.window {
      let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
      let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? anchor
      let x = min(max(anchor.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
      panel.setFrameOrigin(NSPoint(x: x, y: anchor.minY - size.height - 6))
    } else if let screen = NSScreen.main?.visibleFrame {
      panel.setFrameOrigin(
        NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - screen.height * 0.12))
    }
    panel.makeKeyAndOrderFront(nil)
    model.panelShown()
  }

  func hide() {
    guard panel.isVisible else { return }
    panel.orderOut(nil)
    hiddenAt = Date()
  }

  func windowDidResignKey(_ notification: Notification) {
    hide()
  }
}
