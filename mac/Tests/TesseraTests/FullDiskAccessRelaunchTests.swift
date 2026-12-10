import AppKit
import Testing

@testable import Tessera

@Test func fullDiskAccessRelaunchRequiresSettingsQuitAndPositiveTransition() {
    for settingsQuit in [false, true] {
        for previous in [nil, false, true] as [Bool?] {
            for current in [false, true] {
                #expect(
                    FullDiskAccessRelaunch.shouldReopen(
                        settingsQuit: settingsQuit, previousAccess: previous, currentAccess: current
                    ) == (settingsQuit && previous == false && current))
            }
        }
    }
}

@Test func fullDiskAccessRelaunchRequiresQuitFromSystemPrivacyExtension() {
    let settings =
        "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/MacOS/SecurityPrivacyExtension"
    let dock = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
    let core = AEEventClass(kCoreEventClass)
    let quit = AEEventID(kAEQuitApplication)
    // Menu Quit, Cmd-Q, last-window close and SIGTERM have no external quit from this extension.
    #expect(!FullDiskAccessRelaunch.isPrivacySettingsQuit(nil))
    #expect(!FullDiskAccessRelaunch.isPrivacySettingsQuit(eventClass: core, eventID: quit, senderPath: nil))
    #expect(!FullDiskAccessRelaunch.isPrivacySettingsQuit(eventClass: core, eventID: quit, senderPath: dock))
    #expect(
        !FullDiskAccessRelaunch.isPrivacySettingsQuit(
            eventClass: core, eventID: AEEventID(kAEReopenApplication), senderPath: settings))
    #expect(!FullDiskAccessRelaunch.isPrivacySettingsQuit(eventClass: 0, eventID: quit, senderPath: settings))
    #expect(FullDiskAccessRelaunch.isPrivacySettingsQuit(eventClass: core, eventID: quit, senderPath: settings))
}
