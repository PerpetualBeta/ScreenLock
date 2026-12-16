import AppKit
import ApplicationServices

// MARK: - Module-level state for C-compatible CGEvent tap callback

/// Whether a shortcut is bound at all.
///
/// The shortcut can be cleared from Settings, and a cleared one is stored as
/// key code 0 with no modifiers. **Key code 0 is the letter A**, and the match
/// below uses `flags.contains(requiredFlags)` where `contains([])` is true for
/// every keystroke. Without this, clearing the shortcut would lock the screen
/// on every A typed anywhere on the Mac, and consume the keystroke while doing
/// it, because the match returns nil.
///
/// The loose `contains` is deliberate and must stay: it is what lets a
/// HyperCaps hyper-key press still trigger the lock. See the comment at the
/// match itself.
private func isBound(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> Bool {
    keyCode != 0 || !modifiers.intersection(.deviceIndependentFlagsMask).isEmpty
}

/// Whether the modifiers held satisfy the ones the shortcut needs.
///
/// A function key can be recorded with no modifier, and for that binding the
/// loose `contains` below is wrong: `contains([])` is true for every set, so a
/// bare F5 would also fire on command-F5, which is the VoiceOver toggle. A bare
/// binding therefore needs no modifier held. A binding with modifiers keeps
/// `contains`, for the HyperCaps reason given at the match.
private func modifiersMatch(_ held: NSEvent.ModifierFlags, _ required: NSEvent.ModifierFlags) -> Bool {
    let four: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    let needed = required.intersection(four)
    return needed.isEmpty ? held.intersection(four).isEmpty : held.contains(needed)
}

private var _hotkeyCode: UInt16 = 7  // X key
private var _hotkeyModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]  // Hyper
private var _screenLockTap: CFMachPort?
private var _onTriggered: (() -> Void)?

// MARK: - CGEvent tap callback

private func screenLockCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // Auto-re-enable if macOS disabled the tap
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = _screenLockTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }

    guard type == .keyDown else {
        return Unmanaged.passUnretained(event)
    }

    let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        .intersection(.deviceIndependentFlagsMask)

    // Check if the pressed key matches our hotkey (use contains, not ==,
    // because HyperCaps unions modifiers onto existing flags)
    let requiredFlags = _hotkeyModifiers.intersection(.deviceIndependentFlagsMask)
    if isBound(_hotkeyCode, _hotkeyModifiers)
        && keyCode == _hotkeyCode && modifiersMatch(flags, requiredFlags) {
        DispatchQueue.main.async { _onTriggered?() }
        return nil // consume the event
    }

    return Unmanaged.passUnretained(event)
}

// MARK: - ScreenLockEngine

@MainActor
@Observable
final class ScreenLockEngine {
    var isActive: Bool = false
    var permissionGranted: Bool = false
    var triggerCount: Int = 0

    private var eventTap: CFMachPort?
    private var permissionTimer: Timer?

    // MARK: - Public API

    func start(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        guard !isActive else { return }

        _hotkeyCode = keyCode
        _hotkeyModifiers = modifiers
        _onTriggered = { [weak self] in
            Task { @MainActor in
                self?.activateScreenSaver()
            }
        }

        // Version-gated: system prompt below macOS 27.3; on 27.3+ a silent
        // registration that puts the app under Recently Requested in the pane.
        let trusted = JorvikPermissionWatcher.promptForAccessibility()
        permissionGranted = trusted

        if trusted {
            if tryCreateEventTap() {
                isActive = true
            }
        } else {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                if AXIsProcessTrusted() {
                    Task { @MainActor in
                        guard let self else { return }
                        self.permissionGranted = true
                        if self.tryCreateEventTap() {
                            self.isActive = true
                        }
                    }
                    timer.invalidate()
                }
            }
        }
    }

    func stop() {
        isActive = false
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        eventTap = nil
        _screenLockTap = nil
    }

    func updateHotkey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        _hotkeyCode = keyCode
        _hotkeyModifiers = modifiers
    }

    // MARK: - Screen saver activation

    private func activateScreenSaver() {
        triggerCount += 1
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", "ScreenSaverEngine"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }
    }

    // MARK: - CGEvent tap

    private func tryCreateEventTap() -> Bool {
        if eventTap != nil { return true }

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: screenLockCallback,
            userInfo: nil
        ) else {
            return false
        }

        eventTap = tap
        _screenLockTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
}
