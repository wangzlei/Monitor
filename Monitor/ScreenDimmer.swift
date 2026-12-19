import SwiftUI

enum ScreenDimmer {
    #if os(iOS)
    private static var savedBrightness: CGFloat?

    static func setDimmed(_ dimmed: Bool) {
        guard let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen else { return }
        if dimmed {
            if savedBrightness == nil { savedBrightness = screen.brightness }
            screen.brightness = 0
        } else if let saved = savedBrightness {
            screen.brightness = saved
            savedBrightness = nil
        }
    }

    static func setKeepAwake(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }

    static func setCursorHidden(_ hidden: Bool) {}
    #else
    private static var cursorHidden = false

    static func setDimmed(_ dimmed: Bool) {}
    static func setKeepAwake(_ awake: Bool) {}

    static func setCursorHidden(_ hidden: Bool) {
        guard hidden != cursorHidden else { return }
        cursorHidden = hidden
        if hidden { NSCursor.hide() } else { NSCursor.unhide() }
    }
    #endif
}
