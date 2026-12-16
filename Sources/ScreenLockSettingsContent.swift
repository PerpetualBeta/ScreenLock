import SwiftUI

struct ScreenLockSettingsContent: View {
    let delegate: AppDelegate

    var body: some View {
        Section("Shortcut") {
            JorvikShortcutRecorder(
                label: "Lock Screen",
                keyCode: Binding(
                    get: { delegate.hotkeyCode },
                    set: { delegate.hotkeyCode = $0 }
                ),
                modifiers: Binding(
                    get: { delegate.hotkeyModifiers },
                    set: { delegate.hotkeyModifiers = $0 }
                ),
                displayString: { delegate.shortcutDisplayString() },
                onChanged: nil,
                onClear: {
                    // Both halves. The property setters persist, re-publish and
                    // push the new binding into the tap.
                    delegate.hotkeyCode = 0
                    delegate.hotkeyModifiers = []
                },
                eventTapToDisable: nil
            )
        }

        AccessibilityPermissionSettings(
            appName: "ScreenLock",
            purpose: "listens for the global hotkey that starts the screen saver, so it needs the full grant."
        )

        MenuBarVisibilitySettings()

        MenuBarPillSettings { delegate.updateIcon() }
    }
}
