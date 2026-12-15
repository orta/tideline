import AppKit
import SwiftUI

/// The panel: an input on top, kept items and then the line below it, status at the bottom.
struct LineView: View {
  @ObservedObject var model: AppModel
  @FocusState private var inputFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      input
      Divider()
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          if !model.needingSetup.isEmpty {
            SetupRow(names: model.needingSetup.map(\.name), open: model.openSettings)
          }
          if let notice = model.notice {
            NoticeRow(text: notice) { model.notice = nil }
          }
          // What you've kept comes first: it's yours. The line, which fades, follows.
          section("Kept", count: model.visibleKept.count)
          if model.visibleKept.isEmpty && model.draft.isEmpty {
            EmptyRow(text: "Keep something from the line below, or type above and press Return.")
          }
          ForEach(model.visibleKept) { ItemRow(item: $0, model: model) }

          section("The line", count: model.visibleFloating.count).padding(.top, 8)
          if model.visibleFloating.isEmpty {
            EmptyRow(
              text: model.draft.isEmpty
                ? "Nothing floating. The tide will bring things in."
                : "Nothing on the line matches. Press Return to add it.")
          }
          ForEach(model.visibleFloating) { ItemRow(item: $0, model: model) }
        }
        .padding(.vertical, 6)
      }
      .frame(height: 420)
      Divider()
      footer
    }
    .frame(width: 460)
  }

  private var input: some View {
    HStack(spacing: 10) {
      Image(systemName: "water.waves")
        .font(.system(size: 15))
        .foregroundStyle(.secondary)
      TextField("Add a TODO, or type to search the line", text: $model.draft)
        .textFieldStyle(.plain)
        .font(.system(size: 16))
        .focused($inputFocused)
        .onSubmit { model.submit() }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .onChange(of: model.focusRequest) { inputFocused = true }
  }

  private func section(_ title: String, count: Int) -> some View {
    HStack(spacing: 6) {
      Text(title.uppercased())
        .font(.system(size: 10, weight: .semibold))
        .tracking(0.6)
      Text("\(count)")
        .font(.system(size: 10, weight: .medium).monospacedDigit())
    }
    .foregroundStyle(.secondary)
    .padding(.horizontal, 16)
    .padding(.top, 8)
    .padding(.bottom, 4)
  }

  private var footer: some View {
    let (text, healthy) = model.footer
    return HStack(spacing: 8) {
      Circle()
        .fill(healthy ? Color.green.opacity(0.8) : Color.orange)
        .frame(width: 7, height: 7)
      Text(text)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .help(healthy ? text : "\(text)\nClick to open Settings")
        .contentShape(Rectangle())
        .onTapGesture { if !healthy { model.openSettings() } }
      Spacer(minLength: 8)
      Button(action: model.openScour) {
        Image(systemName: "binoculars")
      }
      .buttonStyle(.borderless)
      .help("Scour the tides: everything on the line, full screen")
      Button(action: model.tideNow) {
        Image(systemName: "arrow.clockwise")
      }
      .buttonStyle(.borderless)
      .help("Check sources now and run a tide")
      Menu {
        Button("Scour the Tides", action: model.openScour)
        Button("Settings…", action: model.openSettings)
        Toggle(
          "Open at Login",
          isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
        Divider()
        Button("Open Data Folder") { NSWorkspace.shared.open(Paths.home) }
        Button("Open Daemon Log") { NSWorkspace.shared.open(Paths.daemonLog) }
        Button("Accessibility Settings…") { Accessibility.openSettings() }
        Divider()
        Button("Quit Tideline") { NSApp.terminate(nil) }
      } label: {
        Image(systemName: "gearshape")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
  }
}

struct ItemRow: View {
  let item: LineItem
  @ObservedObject var model: AppModel
  @State private var hovering = false

  private var isKept: Bool { item.status == "kept" }

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      leading.frame(width: 30, alignment: .leading)
      VStack(alignment: .leading, spacing: 3) {
        Text(item.title)
          .font(.system(size: 13))
          .lineLimit(2)
        Text(meta)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        if isKept, let suggestion = item.doneSuggestion { doneQuestion(suggestion) }
      }
      Spacer(minLength: 6)
      if hovering { actions }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 7)
    .contentShape(Rectangle())
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(hovering ? Color.primary.opacity(0.06) : .clear)
        .padding(.horizontal, 6)
    )
    // Floating items fade as they lose visibility: the line washing out.
    .opacity(hovering ? 1 : fade)
    .onHover { hovering = $0 }
    .onTapGesture { model.open(item) }
    .contextMenu {
      if !isKept { Button("Keep") { model.act(item, "keep") } }
      if isKept { Button("Done") { model.act(item, "done") } }
      if isKept, item.doneSuggestion != nil { Button("Not Yet") { model.act(item, "keep") } }
      Button("Dismiss") { model.act(item, "dismiss") }
      if let url = item.url {
        Divider()
        Button("Open") { model.open(item) }
        Button("Copy Link") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(url, forType: .string)
        }
      }
    }
    .help(item.url ?? "")
  }

  @ViewBuilder private var leading: some View {
    if isKept {
      Button {
        model.act(item, "done")
      } label: {
        Image(systemName: hovering ? "checkmark.circle" : "circle")
          .font(.system(size: 14))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("Done")
    } else {
      VisibilityDots(value: item.visibility ?? 0).padding(.top, 6)
    }
  }

  /// A tide thinks this is done, e.g. a push that looks like it finishes it. Keep means not yet.
  private func doneQuestion(_ s: DoneSuggestion) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Image(systemName: "checkmark.circle")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color.accentColor)
        Text("Done? \(s.reason)")
          .font(.system(size: 11.5))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 6) {
        // Not .borderedProminent: the panel doesn't activate the app, and an inactive window
        // draws a prominent button's label white on white.
        Button {
          model.act(item, "done")
        } label: {
          Label("Done", systemImage: "checkmark")
        }
        Button("Not Yet") { model.act(item, "keep") }
        if s.url != nil {
          Button("Show") { model.openDoneEvidence(item) }
            .help(s.url ?? "")
        }
      }
      .controlSize(.small)
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor.opacity(0.08))
    )
    .padding(.top, 4)
  }

  private var actions: some View {
    HStack(spacing: 2) {
      if !isKept { IconButton(symbol: "pin", help: "Keep") { model.act(item, "keep") } }
      IconButton(symbol: "xmark", help: "Dismiss") { model.act(item, "dismiss") }
    }
  }

  private var meta: String {
    let people = item.people
      .filter { $0.role != "should_tell" }
      .map { $0.role == "waiting_on" ? "waiting on \($0.name)" : $0.name }
    var parts = ["#\(item.alias)"]
    if !people.isEmpty { parts.append(Array(Set(people)).sorted().prefix(2).joined(separator: ", ")) }
    parts.append(Ago.short(item.lastActivity))
    return parts.joined(separator: " · ")
  }

  private var fade: Double {
    guard let v = item.visibility else { return 1 }
    return 0.5 + 0.5 * min(1, v / 0.6)
  }
}

struct VisibilityDots: View {
  let value: Double

  var body: some View {
    let filled = max(1, Int((value * 5).rounded()))
    HStack(spacing: 2) {
      ForEach(0..<5, id: \.self) { i in
        Circle()
          .fill(i < filled ? Color.accentColor : Color.secondary.opacity(0.25))
          .frame(width: 4, height: 4)
      }
    }
    .help(String(format: "Visibility %.2f", value))
  }
}

struct IconButton: View {
  let symbol: String
  let help: String
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .frame(width: 22, height: 22)
        .background(Circle().fill(hovering ? Color.primary.opacity(0.1) : .clear))
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .help(help)
    .onHover { hovering = $0 }
  }
}

struct NoticeRow: View {
  let text: String
  let dismiss: () -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "info.circle").foregroundStyle(.secondary)
      Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 4)
      IconButton(symbol: "xmark", help: "Close", action: dismiss)
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06))
    )
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
  }
}

/// Shown until every source has what it needs, e.g. GitHub without a token.
struct SetupRow: View {
  let names: [String]
  let open: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "link.badge.plus")
        .font(.system(size: 15))
        .foregroundStyle(Color.accentColor)
      VStack(alignment: .leading, spacing: 2) {
        Text("Connect \(names.formatted(.list(type: .and)))")
          .font(.system(size: 13, weight: .medium))
        Text("The tide has nothing to read until you do.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 6)
      Button("Set Up…", action: open)
        .controlSize(.small)
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08))
    )
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
  }
}

struct EmptyRow: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.system(size: 12))
      .foregroundStyle(.tertiary)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
  }
}

/// The blurred popover material behind the panel.
struct VisualEffect: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .popover
    view.blendingMode = .behindWindow
    view.state = .active
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
