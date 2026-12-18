import SwiftUI

@main
struct KairosApp: App {
    @StateObject private var coordinator = KairosAppCoordinator()

    var body: some Scene {
        WindowGroup {
            KairosHomeView(viewModel: coordinator, initialDrawer: LaunchOptions.initialDrawer,
                           expandDrawerSections: LaunchOptions.expandDrawerSections)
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
