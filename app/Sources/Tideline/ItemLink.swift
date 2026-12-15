import AppKit

/// Opening an item's link. Links come from other people's messages, so only https ever opens. A
/// Slack or Discord message opens in that app when it's installed, not in a browser tab that then
/// offers to open the app.
enum ItemLink {
  @discardableResult
  static func open(_ string: String) -> Bool {
    guard let url = URL(string: string), url.scheme == "https" else { return false }
    if SlackDesktop.isInstalled, let app = SlackDesktop.appLink(for: url),
      NSWorkspace.shared.open(app)
    {
      return true
    }
    if DiscordDesktop.isInstalled, let app = DiscordDesktop.appLink(for: url),
      NSWorkspace.shared.open(app)
    {
      return true
    }
    return NSWorkspace.shared.open(url)
  }
}
