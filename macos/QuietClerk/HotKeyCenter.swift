import Carbon.HIToolbox
import Combine
import Foundation

/// System-wide hotkeys through Carbon's `RegisterEventHotKey`, which works inside the App Sandbox
/// without Accessibility access (unlike `NSEvent` global monitors).
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private static let signature: OSType = 0x5143_4C4B  // "QCLK"

    private init() {}

    /// Registers `handler` for `keyCode` + `modifiers` under `id`, replacing any earlier
    /// registration with that id. Returns the Carbon status (`noErr` on success).
    @discardableResult
    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) -> OSStatus {
        unregister(id: id)
        let installed = installEventHandlerIfNeeded()
        guard installed == noErr else { return installed }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(
            keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        if status == noErr, let ref {
            refs[id] = ref
            handlers[id] = handler
        }
        return status
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        handlers.removeValue(forKey: id)
    }

    func unregisterAll() {
        for id in Array(refs.keys) { unregister(id: id) }
    }

    /// Installs the handler that dispatches hotkey presses; returns its status. A hotkey is only
    /// registered once this succeeded, so Settings never reports a shortcut that cannot fire.
    private func installEventHandlerIfNeeded() -> OSStatus {
        guard eventHandler == nil else { return noErr }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                guard status == noErr else { return status }
                // Not ours: let other handlers see it.
                guard hotKeyID.signature == HotKeyCenter.signature else { return OSStatus(eventNotHandledErr) }
                DispatchQueue.main.async { HotKeyCenter.shared.handlers[hotKeyID.id]?() }
                return noErr
            },
            1, &spec, nil, &eventHandler)
    }
}

/// The shortcut that opens the search panel. A small fixed set avoids Spotlight (⌘Space,
/// ⌥⌘Space) and input-source switching (⌃Space, ⌃⌥Space).
enum FindHotKey: String, CaseIterable, Identifiable {
    case shiftCommandSpace
    case optionSpace
    case controlShiftSpace
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shiftCommandSpace: return "⇧⌘Space"
        case .optionSpace: return "⌥Space"
        case .controlShiftSpace: return "⌃⇧Space"
        case .off: return "Off"
        }
    }

    var carbonModifiers: UInt32? {
        switch self {
        case .shiftCommandSpace: return UInt32(shiftKey | cmdKey)
        case .optionSpace: return UInt32(optionKey)
        case .controlShiftSpace: return UInt32(controlKey | shiftKey)
        case .off: return nil
        }
    }
}

/// Holds the chosen search-panel shortcut and whether registering it worked.
final class HotKeyController: ObservableObject {
    static let findID: UInt32 = 1
    private static let defaultsKey = "findHotKey.v1"

    /// The shortcut in use. Setting it (from Settings) saves the choice.
    @Published var findHotKey: FindHotKey {
        didSet {
            guard !isApplyingFallback else { return }
            UserDefaults.standard.set(findHotKey.rawValue, forKey: Self.defaultsKey)
            userChose = true
            registerFindHotKey()
        }
    }
    private var userChose: Bool
    private var isApplyingFallback = false

    /// Tried in order until one registers, while the user has not picked a shortcut.
    private static let defaultOrder: [FindHotKey] = [.shiftCommandSpace, .controlShiftSpace, .optionSpace]
    /// True when macOS refused the last registration.
    @Published private(set) var registrationFailed = false

    var onFind: (() -> Void)?

    init() {
        let stored = UserDefaults.standard.string(forKey: Self.defaultsKey).flatMap(FindHotKey.init(rawValue:))
        findHotKey = stored ?? Self.defaultOrder[0]
        userChose = stored != nil
    }

    /// Registers the shortcut. Without a saved choice, a default taken by another app is skipped
    /// for the next free one in `defaultOrder`; a choice the user made is never replaced.
    func registerFindHotKey() {
        if !userChose {
            for candidate in Self.defaultOrder {
                setWithoutSaving(candidate)
                if register() { return }
            }
            return
        }
        _ = register()
    }

    private func setWithoutSaving(_ key: FindHotKey) {
        isApplyingFallback = true
        findHotKey = key
        isApplyingFallback = false
    }

    @discardableResult
    private func register() -> Bool {
        guard let modifiers = findHotKey.carbonModifiers else {
            HotKeyCenter.shared.unregister(id: Self.findID)
            registrationFailed = false
            return true
        }
        let status = HotKeyCenter.shared.register(
            id: Self.findID, keyCode: UInt32(kVK_Space), modifiers: modifiers
        ) { [weak self] in
            self?.onFind?()
        }
        registrationFailed = status != noErr
        if registrationFailed {
            NSLog("[HotKey] Could not register %@ (status %d)", findHotKey.title, status)
        }
        return !registrationFailed
    }
}
