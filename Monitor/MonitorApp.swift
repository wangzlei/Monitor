import SwiftUI

@main
struct MonitorApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    @AppStorage(AppRole.storageKey) private var role = AppRole.camera

    var body: some Scene {
        WindowGroup {
            Group {
                switch role {
                case .camera: ContentView()
                case .controller: ControllerView()
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

#if os(iOS)
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }
}
#endif

enum OrientationControl {
    static func allowRotation(_ allow: Bool) {
        #if os(iOS)
        AppDelegate.orientationMask = allow ? .allButUpsideDown : .portrait
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            if !allow {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
        #endif
    }
}
