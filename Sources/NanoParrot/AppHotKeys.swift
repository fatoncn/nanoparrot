// Carbon 注册方式改写自 KeyOtter 的 HotKeyManager.swift。
// MIT License, Copyright (c) 2026 fatoncn
import AppKit
import Carbon.HIToolbox

struct KeyCombo: Hashable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
}

@MainActor
protocol CarbonHotKeyBackend: AnyObject {
    /// `onPress` 返回 false 表示该 ID 不归本注册表，事件继续传给其他 handler。
    func installHandler(_ onPress: @escaping @MainActor (UInt32) -> Bool) -> OSStatus
    func removeHandler() -> OSStatus
    func register(_ combo: KeyCombo, id: UInt32, ref: inout EventHotKeyRef?) -> OSStatus
    func unregister(_ ref: EventHotKeyRef)
}

/// 多个系统级快捷键共用一个 handler；没有快捷键时不安装任何东西。
@MainActor
final class AppHotKeys {
    private struct Entry {
        let eventID: UInt32
        let combo: KeyCombo
        let ref: EventHotKeyRef
    }

    var onPress: (UUID) -> Void = { _ in }
    private let backend: CarbonHotKeyBackend
    private var entries: [UUID: Entry] = [:]
    private var lastEventID: UInt32 = 0
    private var handlerInstalled = false

    init(backend: CarbonHotKeyBackend? = nil) { self.backend = backend ?? SystemHotKeyBackend() }

    /// 新增或改键：先注册新组合，成功后才注销旧组合；失败时原有快捷键全部不变。
    func set(_ combo: KeyCombo, for shortcutID: UUID) -> OSStatus {
        guard entries[shortcutID]?.combo != combo else { return noErr }
        if !handlerInstalled {
            let status = backend.installHandler { [weak self] in self?.handle($0) ?? false }
            guard status == noErr else { return status }
            handlerInstalled = true
        }
        lastEventID += 1
        var ref: EventHotKeyRef?
        let status = backend.register(combo, id: lastEventID, ref: &ref)
        guard status == noErr, let ref else {
            removeHandlerIfIdle()
            // 没有引用就无法注销，不能当作成功。
            return status == noErr ? OSStatus(paramErr) : status
        }
        release(shortcutID)
        entries[shortcutID] = Entry(eventID: lastEventID, combo: combo, ref: ref)
        return noErr
    }

    func remove(_ shortcutID: UUID) {
        release(shortcutID)
        removeHandlerIfIdle()
    }

    func removeAll() {
        entries.keys.forEach(release)
        removeHandlerIfIdle()
    }

    private func handle(_ eventID: UInt32) -> Bool {
        guard let shortcutID = entries.first(where: { $0.value.eventID == eventID })?.key else { return false }
        onPress(shortcutID)
        return true
    }

    private func release(_ shortcutID: UUID) {
        guard let entry = entries.removeValue(forKey: shortcutID) else { return }
        backend.unregister(entry.ref)
    }

    /// 移除失败时仍视为已安装，下次直接复用，不会重复安装。
    private func removeHandlerIfIdle() {
        guard entries.isEmpty, handlerInstalled else { return }
        handlerInstalled = backend.removeHandler() != noErr
    }
}

/// `RegisterEventHotKey` 只接收已注册的组合，不监听键盘，因此不需要辅助功能或输入监控权限。
@MainActor
final class SystemHotKeyBackend: CarbonHotKeyBackend {
    private static let signature: OSType = 0x4E50_4854  // "NPHT"
    private var handler: EventHandlerRef?
    private var onPress: @MainActor (UInt32) -> Bool = { _ in false }

    func installHandler(_ onPress: @escaping @MainActor (UInt32) -> Bool) -> OSStatus {
        self.onPress = onPress
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // 持有到 handler 确认移除为止，回调不会访问已释放的对象。
        let context = Unmanaged.passRetained(self)
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let backend = Unmanaged<SystemHotKeyBackend>.fromOpaque(context).takeUnretainedValue()
            // Carbon 在主线程派发应用事件。
            return MainActor.assumeIsolated { backend.handle(event) }
        }, 1, &pressed, context.toOpaque(), &handler)
        if status != noErr {
            handler = nil
            context.release()
        }
        return status
    }

    func removeHandler() -> OSStatus {
        guard let handler else { return noErr }
        let status = RemoveEventHandler(handler)
        guard status == noErr else { return status }
        self.handler = nil
        Unmanaged.passUnretained(self).release()
        return noErr
    }

    func register(_ combo: KeyCombo, id: UInt32, ref: inout EventHotKeyRef?) -> OSStatus {
        RegisterEventHotKey(
            combo.keyCode, combo.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref
        )
    }

    func unregister(_ ref: EventHotKeyRef) { UnregisterEventHotKey(ref) }

    func handle(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &id
        )
        guard status == noErr, id.signature == Self.signature, onPress(id.id) else { return OSStatus(eventNotHandledErr) }
        return noErr
    }
}

// MARK: - 录制

enum ShortcutKeyRecorder {
    enum Action: Equatable {
        case ignore, cancel
        case preview([ShortcutModifier])
        case reject(String)
        case record(keyCode: UInt32, modifiers: [ShortcutModifier])
    }

    static func interpret(
        type: NSEvent.EventType, keyCode: UInt16, flags: NSEvent.ModifierFlags, isRepeat: Bool = false
    ) -> Action {
        let modifiers = zip(ShortcutModifier.allCases, [NSEvent.ModifierFlags.control, .option, .shift, .command])
            .filter { flags.contains($1) }.map(\.0)
        if type == .flagsChanged { return .preview(modifiers) }
        guard type == .keyDown, !isRepeat else { return .ignore }
        let candidate = AppShortcut(bundleID: "", displayName: "", keyCode: UInt32(keyCode), modifiers: modifiers)
        guard candidate.hasPrimaryModifier else {
            let cancels = [kVK_Escape, kVK_Delete, kVK_ForwardDelete].contains(Int(keyCode))
            return cancels ? .cancel : .reject(AppShortcut.modifierHint)
        }
        guard candidate.isValid else { return .reject(AppShortcut.keyHint) }
        guard !candidate.isReserved else { return .reject("\(candidate.label) 是系统保留快捷键，请换一个组合") }
        return .record(keyCode: candidate.keyCode, modifiers: modifiers)
    }
}

/// 同一时刻最多录制一行。只在录制期间监听发给本应用的按键，不需要系统权限；期间本应用的全局快捷键全部挂起。
@MainActor
final class ShortcutRecorder: ObservableObject {
    @Published private(set) var target: String?
    @Published private(set) var preview: [ShortcutModifier] = []
    /// 最近一次录制的提示，附在对应的行下面。
    @Published private(set) var notice: (target: String, text: String)?
    var onBegin: () -> Void = {}
    private unowned let manager: AppShortcutManager
    private var draft: AppShortcut?
    private var monitor: Any?

    init(manager: AppShortcutManager) { self.manager = manager }

    /// 再次点击正在录制的行即取消。
    func toggle(_ row: ShortcutRow) {
        let isSame = target == row.id
        cancel()
        guard !isSame else { return }
        onBegin()
        notice = nil
        // 每个应用只有一条记录：选了另一副本时沿用原记录的 ID，保存成功才改指向。
        draft = row.shortcut ?? AppShortcut(
            id: manager.shortcuts.first { $0.bundleID == row.app.bundleID }?.id ?? UUID(),
            bundleID: row.app.bundleID, displayName: row.app.name, appURLPath: row.app.path, keyCode: 0, modifiers: []
        )
        target = row.id
        manager.suspendHotKeys()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            // `isARepeat` 只能对按键事件读取，否则抛异常。
            let action = ShortcutKeyRecorder.interpret(
                type: event.type, keyCode: event.keyCode, flags: event.modifierFlags,
                isRepeat: event.type == .keyDown && event.isARepeat
            )
            let handled = MainActor.assumeIsolated { self?.handle(action) ?? false }
            return handled && event.type == .keyDown ? nil : event
        }
    }

    /// 返回 false 表示不在录制，事件照常分发。
    @discardableResult
    func handle(_ action: ShortcutKeyRecorder.Action) -> Bool {
        guard let target, var draft else { return false }
        switch action {
        case .ignore: break
        case .cancel: cancel()
        case .preview(let modifiers): preview = modifiers
        case .reject(let reason): notice = (target, reason)
        case .record(let keyCode, let modifiers):
            draft.keyCode = keyCode
            draft.modifiers = modifiers
            // 先恢复原有快捷键再保存：冲突时原组合仍然有效。
            cancel()
            notice = manager.save(draft).map { (target, $0) }
        }
        return true
    }

    /// 所有退出路径的共同出口，可重复调用；不在录制时保留上次的提示。
    func cancel() {
        guard target != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        target = nil
        draft = nil
        preview = []
        notice = nil
        manager.resumeHotKeys()
    }

    /// 重试、删除前调用，避免留下过期的提示。
    func reset() {
        cancel()
        notice = nil
    }
}
