import Cocoa

let bundleID = Bundle.main.bundleIdentifier ?? "com.local.cmdeikana"
let currentPID = ProcessInfo.processInfo.processIdentifier
let runningInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    .filter { $0.processIdentifier != currentPID && !$0.isTerminated }

if !runningInstances.isEmpty {
    // Tell the already-running instance to refresh its EventTap, then exit cleanly without duplicating
    DistributedNotificationCenter.default().postNotificationName(
        NSNotification.Name("com.local.cmdeikana.pingReconnect"),
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
