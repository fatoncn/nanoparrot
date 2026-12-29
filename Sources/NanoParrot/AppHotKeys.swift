// Carbon 注册方式改写自 KeyOtter 的 HotKeyManager.swift。
// MIT License, Copyright (c) 2026 fatoncn
import Carbon.HIToolbox

struct KeyCombo: Hashable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
}

enum HotKeyFailure: Error, Equatable {
    /// 另一个应用已独占该组合。
    case occupied
    case system(OSStatus)

    init(_ status: OSStatus) { self = status == OSStatus(eventHotKeyExistsErr) ? .occupied : .system(status) }
}

@MainActor
protocol CarbonHotKeyBackend: AnyObject {
    /// `onPress` 返回 false 表示该 ID 不归本注册表，事件继续传给其他 handler。
    func installHandler(_ onPress: @escaping @MainActor (UInt32) -> Bool) -> OSStatus
    func removeHandler() -> OSStatus
    func register(_ combo: KeyCombo, id: UInt32) -> Result<EventHotKeyRef, HotKeyFailure>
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
    private var owners: [UInt32: UUID] = [:]
    private var lastEventID: UInt32 = 0
    private var handlerInstalled = false

    init(backend: CarbonHotKeyBackend? = nil) { self.backend = backend ?? SystemHotKeyBackend() }

    /// 新增或改键：先注册新组合，成功后才注销旧组合；失败时原有快捷键全部不变。
    func set(_ combo: KeyCombo, for shortcutID: UUID) -> HotKeyFailure? {
        guard entries[shortcutID]?.combo != combo else { return nil }
        if !handlerInstalled {
            let status = backend.installHandler { [weak self] in self?.handle($0) ?? false }
            guard status == noErr else { return .system(status) }
            handlerInstalled = true
        }
        lastEventID += 1
        switch backend.register(combo, id: lastEventID) {
        case .failure(let failure):
            removeHandlerIfIdle()
            return failure
        case .success(let ref):
            release(shortcutID)
            entries[shortcutID] = Entry(eventID: lastEventID, combo: combo, ref: ref)
            owners[lastEventID] = shortcutID
            return nil
        }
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
        guard let shortcutID = owners[eventID] else { return false }
        onPress(shortcutID)
        return true
    }

    private func release(_ shortcutID: UUID) {
        guard let entry = entries.removeValue(forKey: shortcutID) else { return }
        owners[entry.eventID] = nil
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

    func register(_ combo: KeyCombo, id: UInt32) -> Result<EventHotKeyRef, HotKeyFailure> {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode, combo.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref
        )
        guard status == noErr, let ref else { return .failure(HotKeyFailure(status)) }
        return .success(ref)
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
