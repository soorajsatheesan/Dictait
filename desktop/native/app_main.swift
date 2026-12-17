// Entry point for the native Swift + WKWebView Dictait.app binary (zero Electron runtime).
import AppKit
import Darwin
import Foundation

let kProcessStartNs = DispatchTime.now().uptimeNanoseconds
private var instanceLockFD: Int32 = -1

private func acquireSingleInstanceLock() -> Bool {
    if ProcessInfo.processInfo.environment["DICTAIT_NO_SINGLE_INSTANCE"] == "1" { return true }
    if CommandLine.arguments.contains("--check-hotkeys") { return true }
    AppPaths.ensureDir(AppPaths.support)
    let lockPath = (AppPaths.support as NSString).appendingPathComponent(".instance.lock")
    let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return true }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        close(fd)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("org.dictait.mac.activate"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        return false
    }
    instanceLockFD = fd
    return true
}

@main
enum DictaitMain {
    static func main() {
        _ = kProcessStartNs
        guard acquireSingleInstanceLock() else { exit(0) }
        let app = NSApplication.shared
        let delegate = DictaitAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
