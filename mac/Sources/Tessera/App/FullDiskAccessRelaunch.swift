import AppKit
import Darwin
import os

/// One-shot recovery for a Privacy & Security quit immediately following an FDA grant.
enum FullDiskAccessRelaunch {
    private static let privacyExtension =
        "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/MacOS/SecurityPrivacyExtension"

    static func isPrivacySettingsQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event,
            let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
            pid > 0
        else { return false }
        // The sender PID is supplied by Apple Events. Verify the executable in the sealed system volume.
        return isPrivacySettingsQuit(
            eventClass: event.eventClass, eventID: event.eventID, senderPath: senderExecutablePath(pid))
    }

    static func isPrivacySettingsQuit(eventClass: AEEventClass, eventID: AEEventID, senderPath: String?) -> Bool {
        eventClass == kCoreEventClass && eventID == kAEQuitApplication && senderPath == privacyExtension
    }

    private static func senderExecutablePath(_ pid: pid_t) -> String? {
        var path = [UInt8](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        guard length > 0 else { return nil }
        return String(bytes: path.prefix(Int(length)), encoding: .utf8)
    }

    static func shouldReopen(
        settingsQuit: Bool, previousAccess: Bool?, currentAccess: @autoclosure () -> Bool
    ) -> Bool {
        settingsQuit && previousAccess == false && currentAccess()
    }

    static func schedule(bundleURL: URL) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Bound the wait if termination stalls. Give LaunchServices a chance to finish its own reopen.
        // Pass the URL as a separate argument. Normal `open` reuses an already-running instance.
        child.arguments = [
            "-c",
            #"""
            i=0
            while kill -0 "$1" 2>/dev/null; do
                [ "$i" -lt 100 ] || exit 0
                i=$((i+1))
                /bin/sleep 0.1
            done
            /bin/sleep 0.4
            exec /usr/bin/open "$2"
            """#, "tessera-reopen", String(getpid()), bundleURL.path,
        ]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
        } catch {
            Logger(subsystem: "com.b1mango.tessera", category: "lifecycle").error(
                "Could not schedule FDA relaunch: \(error)")
        }
    }
}
