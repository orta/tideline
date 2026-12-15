import AppKit
import ApplicationServices
import UserNotifications

/// The native features the app offers the daemon (and, through it, currents whose manifests list
/// them). Names match NATIVE_CAPABILITIES in sdk/native.ts.
enum NativeBridge {
  /// Signal, Slack and Discord only when their desktop apps are installed: without them those
  /// currents are unavailable. Messages comes with macOS, so iMessage always is.
  static var capabilities: [String] {
    ["notify", "ax.readWindow", IMessageApp.capability]
      + (SignalDesktop.isInstalled ? [SignalDesktop.capability] : [])
      + (SlackDesktop.isInstalled ? [SlackDesktop.capability] : [])
      + (DiscordDesktop.isInstalled ? [DiscordDesktop.capability] : [])
  }

  static func call(_ params: Any?) async throws -> Any? {
    guard let p = params as? [String: Any], let method = p["method"] as? String else {
      throw RPCError("native.call needs a method")
    }
    let args = p["params"] as? [String: Any] ?? [:]
    switch method {
    case "notify":
      try await Notifications.post(
        title: args["title"] as? String ?? "Tideline",
        body: args["body"] as? String ?? "",
        url: args["url"] as? String)
      return nil
    case SignalDesktop.capability:
      return try await Task.detached { try SignalReader.shared.messages(args) }.value
    case SlackDesktop.capability:
      return try await Task.detached { try SlackReader.shared.messages(args) }.value
    case DiscordDesktop.capability:
      return try await Task.detached { try DiscordReader.shared.messages(args) }.value
    case IMessageApp.capability:
      return try await Task.detached { try IMessageReader.shared.messages(args) }.value
    case "ax.readWindow":
      // Accessibility calls block on the other app; keep them off the main thread.
      return try await Task.detached { try Accessibility.readWindows(args) }.value
    default:
      throw RPCError("\(method) isn't available in this version of the app")
    }
  }
}

enum Accessibility {
  static var isTrusted: Bool { AXIsProcessTrusted() }

  /// Shows the system prompt that sends the user to Privacy & Security → Accessibility.
  static func requestTrust() {
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
  }

  static func openSettings() {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  }

  /// The text in an app's windows: params { bundleId, maxNodes? }.
  /// Returns { app, bundleId, windows: [{ title, texts: [{ role, text }] }], truncated }.
  static func readWindows(_ args: [String: Any]) throws -> [String: Any] {
    guard isTrusted else {
      DispatchQueue.main.async { requestTrust() }
      throw RPCError(
        "Tideline needs Accessibility permission: System Settings → Privacy & Security → Accessibility"
      )
    }
    guard let bundleId = args["bundleId"] as? String else {
      throw RPCError("ax.readWindow needs a bundleId")
    }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first
    else {
      throw RPCError("\(bundleId) isn't running")
    }
    var budget = min(max(args["maxNodes"] as? Int ?? 3000, 1), 20_000)

    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(axApp, 2)
    // Electron apps (Slack, Discord) only build their accessibility tree when asked to.
    AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

    var windows: [[String: Any]] = []
    for window in elements(axApp, kAXWindowsAttribute) {
      var texts: [[String: String]] = []
      walk(window, depth: 0, budget: &budget, into: &texts)
      windows.append(["title": string(window, kAXTitleAttribute) ?? "", "texts": texts])
    }
    return [
      "app": app.localizedName ?? bundleId,
      "bundleId": bundleId,
      "windows": windows,
      "truncated": budget <= 0,
    ]
  }

  private static func walk(
    _ el: AXUIElement, depth: Int, budget: inout Int, into texts: inout [[String: String]]
  ) {
    guard budget > 0, depth < 80 else { return }
    budget -= 1
    let role = string(el, kAXRoleAttribute) ?? ""
    for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
      if let text = string(el, attr), !text.isEmpty {
        texts.append(["role": role, "text": text])
        break
      }
    }
    for child in elements(el, kAXChildrenAttribute) {
      walk(child, depth: depth + 1, budget: &budget, into: &texts)
    }
  }

  private static func string(_ el: AXUIElement, _ attr: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success else { return nil }
    return value as? String
  }

  private static func elements(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success else { return [] }
    return value as? [AXUIElement] ?? []
  }
}

enum Notifications {
  private static let delegate = Delegate()

  static func setUp() {
    guard Bundle.main.bundleIdentifier != nil else { return }
    UNUserNotificationCenter.current().delegate = delegate
  }

  static func post(title: String, body: String, url: String?) async throws {
    guard Bundle.main.bundleIdentifier != nil else {
      throw RPCError("notifications only work from Tideline.app")
    }
    let center = UNUserNotificationCenter.current()
    guard try await center.requestAuthorization(options: [.alert, .sound]) else {
      throw RPCError("notifications are turned off for Tideline")
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    if let url { content.userInfo = ["url": url] }
    try await center.add(
      UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
  }

  private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
      _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
      [.banner, .sound]
    }

    func userNotificationCenter(
      _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
      guard let url = response.notification.request.content.userInfo["url"] as? String else { return }
      await MainActor.run { _ = ItemLink.open(url) }
    }
  }
}
