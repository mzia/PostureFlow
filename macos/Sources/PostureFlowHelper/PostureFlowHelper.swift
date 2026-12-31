import Foundation
import PostureFlowShared

@main
struct PostureFlowHelperDaemon {
    static func main() {
        NSLog("[PostureFlowHelper] Starting com.postureflow.helper daemon...")

        let listener = NSXPCListener(machServiceName: PostureFlowIPCConstants.machServiceName)
        let service = HelperService.shared
        listener.delegate = service

        // Re-apply last persisted posture anchor so firewall state survives reboots
        service.restorePersistedPostureOnBoot()

        listener.resume()
        NSLog("[PostureFlowHelper] Mach service listener running on '%@'", PostureFlowIPCConstants.machServiceName)

        // Keep the daemon running in runloop
        RunLoop.main.run()
    }
}
