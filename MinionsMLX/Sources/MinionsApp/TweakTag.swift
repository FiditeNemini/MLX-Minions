import SwiftUI

#if canImport(Tweakbench)
    import Tweakbench
#endif

extension View {
    /// A Tweakbench tag (`page.region.element`) when the app links Tweakbench; a no-op otherwise.
    func tweakTag(_ id: String) -> some View {
        #if canImport(Tweakbench)
            tweakable(id)
        #else
            self
        #endif
    }
}
