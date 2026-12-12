import Carbon.HIToolbox

/// A system-wide shortcut. Carbon's RegisterEventHotKey needs no Accessibility permission.
final class HotKey {
  private var ref: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private let action: () -> Void

  init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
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
      keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    guard installed == noErr, registered == noErr else { return nil }
  }

  deinit {
    if let ref { UnregisterEventHotKey(ref) }
    if let handler { RemoveEventHandler(handler) }
  }
}
