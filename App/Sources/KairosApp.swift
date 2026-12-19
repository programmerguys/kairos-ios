import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
final class KairosAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var onWillTerminate: (() -> Void)?

    func applicationWillTerminate(_ application: UIApplication) {
        MainActor.assumeIsolated {
            Self.onWillTerminate?()
        }
    }
}
#endif

@main
struct KairosApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(KairosAppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coordinator = KairosAppCoordinator()

    var body: some Scene {
        WindowGroup {
            KairosHomeView(viewModel: coordinator, initialDrawer: LaunchOptions.initialDrawer,
                           expandDrawerSections: LaunchOptions.expandDrawerSections)
                #if os(iOS)
                .overlay(alignment: .topLeading) {
                    KairosPiPHostView(displayLayer: coordinator.pipDisplayLayer)
                        .frame(width: 36, height: 14)
                        .opacity(0.01)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #endif
                .task {
                    #if canImport(UIKit)
                    KairosAppDelegate.onWillTerminate = { [weak coordinator] in
                        coordinator?.handleAppWillTerminate()
                    }
                    #endif
                    await coordinator.bootstrap()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    coordinator.handleScenePhaseChange(newPhase)
                }
        }
    }
}

/// Launch arguments for screenshots and UI review (no effect in normal launches):
///   -kairos-drawer medium|large   open the drawer at that detent on launch
///   -kairos-drawer-expanded       open every disclosure group in the drawer
enum LaunchOptions {
    static var initialDrawer: PresentationDetent? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-kairos-drawer"), i + 1 < args.count else { return nil }
        return args[i + 1] == "large" ? .large : .medium
    }
    static var expandDrawerSections: Bool { ProcessInfo.processInfo.arguments.contains("-kairos-drawer-expanded") }
}
