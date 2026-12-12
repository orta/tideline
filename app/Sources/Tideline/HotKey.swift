import AppKit
import Carbon.HIToolbox

/// A system-wide shortcut. Carbon's RegisterEventHotKey needs no Accessibility permission.
final class HotKey {
  private var ref: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private let action: () -> Void

  /// Nil when the shortcut can't be registered, e.g. another app holds it.
  init?(_ shortcut: Shortcut, action: @escaping () -> Void) {
    self.action = action
    var spec = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let installed = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, _, userData in
        guard let userData else { return OSStatus(eventNotHandledErr) }
        Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue().action()
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    let id = EventHotKeyID(signature: OSType(0x5444_4C4E), id: 1)  // 'TDLN'
    let registered = RegisterEventHotKey(
      shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &ref)
    guard installed == noErr, registered == noErr else { return nil }
  }

  deinit {
    if let ref { UnregisterEventHotKey(ref) }
    if let handler { RemoveEventHandler(handler) }
  }
}

/// A key and its modifiers, in Carbon's terms (what RegisterEventHotKey takes).
struct Shortcut: Equatable {
  var keyCode: UInt32
  var modifiers: UInt32

  /// ⌃Space.
  static let standard = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey))

  private static let defaultsKey = "shortcut"

  /// The shortcut that opens the panel, or nil when the user turned it off in Settings.
  static var saved: Shortcut? {
    get {
      let value = UserDefaults.standard.object(forKey: defaultsKey)
      if value as? String == "off" { return nil }
      guard let dict = value as? [String: Int], let key = dict["keyCode"], let mods = dict["modifiers"]
      else { return .standard }
      return Shortcut(keyCode: UInt32(key), modifiers: UInt32(mods))
    }
    set {
      let value: Any =
        newValue.map { ["keyCode": Int($0.keyCode), "modifiers": Int($0.modifiers)] } ?? "off"
      UserDefaults.standard.set(value, forKey: defaultsKey)
    }
  }

  init(keyCode: UInt32, modifiers: UInt32) {
    self.keyCode = keyCode
    self.modifiers = modifiers
  }

  /// What the user pressed, if it can be a global shortcut: it needs ⌘, ⌃ or ⌥, unless it's an
  /// F-key. ⇧ alone would take a character away from every app.
  init?(event: NSEvent) {
    let flags = event.modifierFlags
    var mods = 0
    if flags.contains(.control) { mods |= controlKey }
    if flags.contains(.option) { mods |= optionKey }
    if flags.contains(.shift) { mods |= shiftKey }
    if flags.contains(.command) { mods |= cmdKey }
    let code = Int(event.keyCode)
    guard mods & (controlKey | optionKey | cmdKey) != 0 || Self.functionKeys.contains(code)
    else { return nil }
    self.init(keyCode: UInt32(code), modifiers: UInt32(mods))
  }

  /// As macOS menus write it, e.g. ⌃Space or ⇧⌘K.
  var display: String {
    let m = Int(modifiers)
    var s = ""
    if m & controlKey != 0 { s += "⌃" }
    if m & optionKey != 0 { s += "⌥" }
    if m & shiftKey != 0 { s += "⇧" }
    if m & cmdKey != 0 { s += "⌘" }
    return s + Self.name(of: Int(keyCode))
  }

  /// Whether macOS has this turned on as one of its own shortcuts (Spotlight, input sources,
  /// Mission Control…). The user can turn those off in System Settings → Keyboard.
  var takenBySystem: Bool {
    var hotKeys: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&hotKeys) == noErr,
      let list = hotKeys?.takeRetainedValue() as? [[String: Any]]
    else { return false }
    return list.contains { hotKey in
      hotKey[kHISymbolicHotKeyEnabled as String] as? Bool == true
        && hotKey[kHISymbolicHotKeyCode as String] as? Int == Int(keyCode)
        && hotKey[kHISymbolicHotKeyModifiers as String] as? Int == Int(modifiers)
    }
  }

  private static let functionKeys = [
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
    kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
  ]

  private static let named: [Int: String] = [
    kVK_Space: "Space", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥",
    kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋", kVK_LeftArrow: "←",
    kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
    kVK_PageUp: "⇞", kVK_PageDown: "⇟",
  ]

  private static func name(of code: Int) -> String {
    if let i = functionKeys.firstIndex(of: code) { return "F\(i + 1)" }
    return named[code] ?? typed(by: code)?.uppercased() ?? "Key \(code)"
  }

  /// The character a key types on the user's keyboard layout. It asks a Latin layout, so ⌘Q reads
  /// as Q even while typing Cyrillic.
  private static func typed(by code: Int) -> String? {
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
      let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
    else { return nil }
    let layout = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    var dead: UInt32 = 0
    var chars = [UniChar](repeating: 0, count: 4)
    var length = 0
    let status = layout.withUnsafeBytes { bytes in
      UCKeyTranslate(
        bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress, UInt16(code),
        UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
        OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &length, &chars)
    }
    guard status == noErr, length > 0 else { return nil }
    return String(utf16CodeUnits: chars, count: length)
  }
}
