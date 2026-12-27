#if os(iOS)
import UIKit
#endif
import SwiftUI

/// Where the shared views lay out differently on an iPhone. The idiom rather than the size
/// class, which changes as an iPad window is resized or a large iPhone is turned.
@MainActor
public enum DeviceIdiom {
    public static var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }
}

extension View {
    /// For hosts, account names and passwords: no capitals or corrections from the
    /// on-screen keyboard.
    func verbatimTextEntry() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }
}
