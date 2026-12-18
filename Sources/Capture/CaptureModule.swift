import CoreGraphics
import Foundation

/// Module entry point owned by `capture-eng` (`Sources/Capture/`).
/// Wires production `ScreenCaptureKit` capture, scrolling stitcher, and on-screen utility services (SPEC §2 & §3).
@MainActor
public enum CaptureModule {
    public static func makeServices(preferencesStore: PreferencesStore) -> CaptureModuleServices {
        let sharedBackend: any ScreenCaptureBackend = HelperProcessSupervisor.shared.isHelperAvailable
            ? HelperProxyCaptureBackend()
            : LiveScreenCaptureBackend()
        return CaptureModuleServices(
            screenCapture: ScreenCaptureService(
                preferencesStore: preferencesStore,
                backend: sharedBackend
            ),
            scrollingCapture: ScrollingCaptureService(
                preferencesStore: preferencesStore,
                backend: sharedBackend
            ),
            screenUtilities: ScreenUtilityService(
                backend: sharedBackend
            )
        )
    }
}
