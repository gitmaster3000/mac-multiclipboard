import Foundation

/// How the picker opens and closes without taking activation away from the app
/// the user is pasting into.
///
/// The picker window is a `.nonactivatingPanel`, so AppKit lets it become key
/// — and receive typing and arrow keys — while another app stays active. That
/// matters because the field with the cursor belongs to the target app. If the
/// picker activated Multiclipboard, the target would lose activation; web-view
/// apps such as opencode restore focus to their default input when they are
/// activated again, so the clip would land in the chat box instead of the field
/// that had the cursor.
struct PickerActivationPolicy: Equatable {
    /// Whether opening the picker should activate this app. Never: activation
    /// is exactly what makes the target lose the cursor.
    let activatesAppOnShow: Bool
    /// Whether closing the picker should hand activation back to the app the
    /// user came from. Only needed when this app is active anyway, for example
    /// when the picker was reopened before focus left it.
    let restoresTargetOnHide: Bool

    static func forPresentation(appWasFrontmost: Bool, hasTarget: Bool) -> PickerActivationPolicy {
        PickerActivationPolicy(
            activatesAppOnShow: false,
            // The target only needs focusing back if it was not frontmost when
            // the picker opened. While the non-activating panel is key this app
            // reports `isActive`, so that flag cannot tell whether activation
            // was ever taken away.
            restoresTargetOnHide: appWasFrontmost && hasTarget
        )
    }
}