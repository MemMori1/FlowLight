import AppKit
import Carbon.HIToolbox
import FlowLightKit
import Foundation

/// 全局热键（Carbon RegisterEventHotKey）：App 在后台也能触发，不需要辅助功能权限。
/// 注册失败（被别的 App 占）返回失败的 action 列表，设置里如实显示，不假装成功。
@MainActor
final class GlobalHotkeys {
    static let shared = GlobalHotkeys()
    var onAction: ((String) -> Void)?
    private var refs: [String: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private static let actions = ["interp", "record", "screenshot", "fullscreen", "replay"]

    /// 按绑定表重新注册全部；返回注册失败的 action。
    @discardableResult
    func register(bindings: [String: HotkeyBinding], enabled: Bool) -> [String] {
        unregisterAll()
        guard enabled else { return [] }
        installHandlerIfNeeded()
        var failed: [String] = []
        for (index, action) in Self.actions.enumerated() {
            guard let b = bindings[action] else { continue }
            let hotKeyID = EventHotKeyID(signature: OSType(0x464C_4854), id: UInt32(index + 1)) // 'FLHT'
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(b.keyCode), UInt32(b.modifiers),
                                             hotKeyID, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                refs[action] = ref
            } else {
                failed.append(action)
                NSLog("FlowLight: 全局热键注册失败 %@ %@ status=%d", action, b.display, status)
            }
        }
        return failed
    }

    func unregisterAll() {
        for (_, ref) in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let owner = Unmanaged<GlobalHotkeys>.fromOpaque(userData).takeUnretainedValue()
            let actions = ["interp", "record", "screenshot", "fullscreen", "replay"]
            let idx = Int(hotKeyID.id) - 1
            guard actions.indices.contains(idx) else { return OSStatus(eventNotHandledErr) }
            let action = actions[idx]
            DispatchQueue.main.async { owner.onAction?(action) }
            return noErr
        }, 1, &spec, selfPtr, &handler)
    }
}

/// 热键显示串：修饰键按 ⌃⌥⇧⌘ 顺序（HIG）+ 键名。
enum HotkeyDisplay {
    static func string(keyCode: Int, modifiers: Int, characters: String?) -> String {
        var s = ""
        if modifiers & HotkeyBinding.control != 0 { s += "⌃" }
        if modifiers & HotkeyBinding.option != 0 { s += "⌥" }
        if modifiers & HotkeyBinding.shift != 0 { s += "⇧" }
        if modifiers & HotkeyBinding.cmd != 0 { s += "⌘" }
        s += keyName(keyCode: keyCode, characters: characters)
        return s
    }

    static func keyName(keyCode: Int, characters: String?) -> String {
        switch keyCode {
        case 36: return "↩"
        case 48: return "⇥"
        case 49: return "Space"
        case 51: return "⌫"
        case 53: return "⎋"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            let c = (characters ?? "").uppercased()
            return c.isEmpty ? "Key\(keyCode)" : c
        }
    }

    /// NSEvent 修饰键 → Carbon 位掩码
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if flags.contains(.command) { m |= HotkeyBinding.cmd }
        if flags.contains(.shift) { m |= HotkeyBinding.shift }
        if flags.contains(.option) { m |= HotkeyBinding.option }
        if flags.contains(.control) { m |= HotkeyBinding.control }
        return m
    }
}

