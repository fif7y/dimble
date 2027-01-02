// MenuBarPolicyTests.swift
// The full systemItem suffix table (including negatives), the exempt set, and
// the Pelmet-extra/unmanaged-Apple predicates.

import CoreGraphics
import Foundation
import Testing
import PelmetCore

struct MenuBarPolicyTests {
    @Test func textInputAgentUsesKeyboardPolicyAcrossSourceNames() {
        for title in ["微信输入法", "ABC", "拼音"] {
            let id = ItemID.status(bundle: "com.apple.TextInputMenuAgent", title: title)
            #expect(MenuBarPolicy.systemItem(for: id) == .keyboard)
            #expect(MenuBarPolicy.isZoneAdoptable(id, pelmetBundleID: PelmetBundle.fallbackID))
        }
        #expect(MenuBarPolicy.systemItem(for: .status(bundle: "com.example.App", title: "微信输入法")) == nil)
    }

    @Test func inputSourceSwitchPreservesSection() {
        let weType = ItemID.status(bundle: "com.apple.TextInputMenuAgent", title: "微信输入法")
        let abc = ItemID.status(bundle: "com.apple.TextInputMenuAgent", title: "ABC")
        let model = SectionModel(assignments: [weType.sectionKey: .hidden])
        #expect(model.section(of: abc) == .hidden)
        #expect(MenuBarPolicy.systemItem(for: weType.sectionKey) == .keyboard)
    }

    private func menuExtra(_ suffix: String) -> ItemID {
        .status(bundle: PelmetBundle.agentID, title: "com.apple.menuextra.\(suffix)")
    }

    @Test func systemItemTableCoversControllableExtras() {
        #expect(MenuBarPolicy.systemItem(for: menuExtra("sound")) == .volume)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("battery")) == .battery)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("wifi")) == .wifi)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("clock")) == .clock)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("bluetooth")) == .bluetooth)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("display")) == .displays)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("displays")) == .displays)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("textinput")) == .keyboard)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("keyboard")) == .keyboard)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("screen-mirroring")) == .screenMirroring)
        #expect(MenuBarPolicy.systemItem(for: menuExtra("controlcenter")) == .primaryBentoBox)
    }

    // The clock and Control Center hide like Sound but never move.
    @Test func pinnedSystemItemsAreTheClockAndControlCenter() {
        #expect(MenuBarPolicy.isPinnedSystemItem(menuExtra("clock")))
        #expect(MenuBarPolicy.isPinnedSystemItem(menuExtra("controlcenter")))
        #expect(MenuBarPolicy.isSectionManageable(menuExtra("controlcenter")))
        #expect(!MenuBarPolicy.isPinnedSystemItem(menuExtra("sound")))
        #expect(!MenuBarPolicy.isPinnedSystemItem(.status(bundle: "com.example.App", title: "clock")))
    }

    @Test func systemItemTableRejectsNonControllableIDs() {
        // The camera pill is a menuextra but NOT individually controllable.
        #expect(MenuBarPolicy.systemItem(for: menuExtra("audiovideo")) == nil)
        // A third-party title that merely ends in a matching suffix is not a
        // system item — the menuextra marker gates the table.
        #expect(MenuBarPolicy.systemItem(for: .status(bundle: "com.example.App", title: "sound")) == nil)
        #expect(MenuBarPolicy.systemItem(for: .bundleKey("com.example.App")) == nil)
    }

    @Test func exemptBundlesArePelmetItsHelpersAndAgent() {
        #expect(
            MenuBarPolicy.identityExemptBundles(pelmetBundleID: "app.fif7y.Pelmet")
                == PelmetBundle.helperIDs.union(["app.fif7y.Pelmet", PelmetBundle.agentID])
        )
    }

    @Test func pelmetExtraIDMatchesOwnedExtrasNotChevron() {
        #expect(MenuBarPolicy.isPelmetExtraID(.status(bundle: PelmetBundle.fallbackID, title: "Pelmet.Extra.media")))
        #expect(MenuBarPolicy.isPelmetExtraID(.status(bundle: PelmetBundle.fallbackID, title: "Pelmet.Separator.X")))
        #expect(!MenuBarPolicy.isPelmetExtraID(.status(bundle: PelmetBundle.fallbackID, title: "Pelmet.StatusItem")))
        // Dimble's icon at the right end is no extra either: no spec, no tile (#168).
        #expect(!MenuBarPolicy.isPelmetExtraID(.status(bundle: PelmetBundle.fallbackID, title: "Pelmet.Button")))
        #expect(!MenuBarPolicy.isPelmetExtraID(.status(bundle: "com.example.App", title: "Item-0")))
    }

    // Only the hosts whose items are the system's are unmanaged as apps;
    // every other Apple process is an app like any other (2026-09-19).
    @Test func unmanagedAppleBundlesAreTheSystemItemHosts() {
        #expect(MenuBarPolicy.isUnmanagedAppleBundle(PelmetBundle.agentID))
        #expect(MenuBarPolicy.isUnmanagedAppleBundle(PelmetBundle.textInputAgentID))
        #expect(MenuBarPolicy.isUnmanagedAppleBundle("com.apple.controlcenter"))
        #expect(MenuBarPolicy.isUnmanagedAppleBundle("com.apple.screencaptureui"))
        #expect(!MenuBarPolicy.isSectionManageable(.status(bundle: "com.apple.screencaptureui", title: "Item-0")))
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle("com.apple.weather.menu"))
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle("com.apple.systemuiserver"))
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle("com.example.App"))
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle(nil))
    }

    // Agents are classified by where they live, not by name: whatever
    // CoreServices process puts up an item next is the system's too.
    @Test func registeredSystemAgentsAreUnmanagedExceptThePinnedHost() {
        MenuBarPolicy.resetSystemAgentsForTesting()
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle("com.apple.AirPlayUIAgent"))
        MenuBarPolicy.registerSystemAgents(["com.apple.AirPlayUIAgent", "com.apple.systemuiserver"])
        #expect(MenuBarPolicy.isUnmanagedAppleBundle("com.apple.AirPlayUIAgent"))
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle("com.apple.systemuiserver"))
        #expect(!MenuBarPolicy.isSectionManageable(.status(bundle: "com.apple.AirPlayUIAgent", title: "Item-0")))
        #expect(MenuBarPolicy.isSystemAgentLocation("/System/Library/CoreServices/screencaptureui.app"))
        #expect(!MenuBarPolicy.isSystemAgentLocation("/System/Applications/Weather.app/Contents/PlugIns/WeatherMenu.appex"))
        #expect(!MenuBarPolicy.isSystemAgentLocation("/System/Library/PrivateFrameworks/AppSSOKerberos.framework/Support/KerberosMenuExtra.app"))

        // Apple's Script menu lives in CoreServices but its icon is an app's
        // own, switched on in Script Editor's settings. As a system agent it
        // was hidden under the assertion and left out of Settings (#199).
        // Same test as above: the registry is shared, parallel tests race.
        MenuBarPolicy.registerSystemAgents(["com.apple.ScriptMenuApp"])
        #expect(!MenuBarPolicy.isUnmanagedAppleBundle("com.apple.ScriptMenuApp"))
        #expect(MenuBarPolicy.isSectionManageable(.status(bundle: "com.apple.ScriptMenuApp", title: "Item-0")))
        #expect(MenuBarPolicy.isUnmanagedAppleBundle("com.apple.AirPlayUIAgent"))
        MenuBarPolicy.resetSystemAgentsForTesting()
    }

    /// Show in Menu Bar brings an item out on its own only where the engine can:
    /// apps, Apple hosts with items of their own, the allowlisted system items.
    /// Pelmet's own items hide by their own visibility, so their section opens.
    @Test func showInMenuBarRevealsAlonePerBundleExceptPelmetsOwn() {
        #expect(MenuBarPolicy.canRevealAlone(.status(bundle: "com.example.App", title: "Item-0")))
        #expect(MenuBarPolicy.canRevealAlone(.status(bundle: "com.apple.weather.menu", title: "Weather")))
        #expect(MenuBarPolicy.canRevealAlone(menuExtra("sound")))
        #expect(MenuBarPolicy.canRevealAlone(menuExtra("controlcenter")))
        #expect(!MenuBarPolicy.canRevealAlone(.status(bundle: PelmetBundle.fallbackID, title: "Siri")))
        #expect(!MenuBarPolicy.canRevealAlone(.status(bundle: PelmetBundle.hiddenHostID, title: "Separator")))
        #expect(!MenuBarPolicy.canRevealAlone(.status(bundle: PelmetBundle.alwaysHiddenHostID, title: "Separator")))
        // An agent item with no allowlist entry has nothing the engine could bring out.
        #expect(!MenuBarPolicy.canRevealAlone(menuExtra("nothing-known")))
    }

    @Test func kerberosMenuExtraIsSectionManageable() {
        let item = ItemID.status(bundle: "com.apple.KerberosMenuExtra", title: "Item-0")
        #expect(MenuBarPolicy.isSectionManageable(item))
        #expect(MenuBarPolicy.systemItem(for: item) == nil)
    }

    @Test func passwordsMenuBarExtraIsSectionManageable() {
        let item = ItemID.status(bundle: "com.apple.Passwords.MenuBarExtra", title: "Item-0")
        #expect(MenuBarPolicy.isSectionManageable(item))
        #expect(MenuBarPolicy.systemItem(for: item) == nil)
    }

    // #36: any Apple process with an item of its own is hideable AND
    // movable like a third-party app — Weather today, the next login-item
    // extra tomorrow — without a patch per name. Only the known-pinned host
    // (SystemUIServer) is kept out of zone adoption.
    // #227: Weather switched off in System Settings stops WeatherMenu, and
    // its Hidden assignment drew a "Not running" tile that, clicked, put the
    // icon back against the user's choice. Apple hosts get no launcher.
    @Test func appleHostsAreNeverOfferedAsClosedAppLaunchers() {
        #expect(!MenuBarPolicy.offersLauncher("com.apple.weather.menu"))
        #expect(!MenuBarPolicy.offersLauncher("com.apple.Passwords.MenuBarExtra"))
        #expect(!MenuBarPolicy.offersLauncher("com.apple.controlcenter"))
        #expect(MenuBarPolicy.offersLauncher("com.bjango.istatmenus"))
    }

    @Test func appleHostsWithOwnItemsAreManagedLikeAppsByDefault() {
        let weather = ItemID.status(bundle: "com.apple.weather.menu", title: "Weather")
        #expect(MenuBarPolicy.isBundleHideableAppleHost("com.apple.weather.menu"))
        #expect(MenuBarPolicy.isSectionManageable(weather))
        #expect(MenuBarPolicy.systemItem(for: weather) == nil)
        #expect(MenuBarPolicy.isZoneAdoptable(weather, pelmetBundleID: PelmetBundle.fallbackID))
        #expect(!MenuBarPolicy.isPinnedAppleHost("com.apple.weather.menu"))
        #expect(MenuBarPolicy.isBundleHideableAppleHost("com.apple.KerberosMenuExtra"))
        #expect(MenuBarPolicy.isBundleHideableAppleHost("com.apple.Passwords.MenuBarExtra"))
        let siri = ItemID.status(bundle: "com.apple.systemuiserver", title: "Siri")
        #expect(MenuBarPolicy.isBundleHideableAppleHost("com.apple.systemuiserver"))
        #expect(MenuBarPolicy.isPinnedAppleHost("com.apple.systemuiserver"))
        #expect(MenuBarPolicy.isSectionManageable(siri))
        #expect(!MenuBarPolicy.isZoneAdoptable(siri, pelmetBundleID: PelmetBundle.fallbackID))
    }

    // The hosts whose items are the system's stay on the SystemItem path:
    // the agent's menuextras, the input menu, Control Center.
    // No section holds the recording pill: never a stray, never under a
    // held picture (2026-10-22). Sound has a section, an app has one.
    @Test func sectionlessSystemIconsAreTheUnmanagedOffAllowlist() {
        #expect(MenuBarPolicy.isSectionlessSystemIcon(.bundleKey(MenuBarPolicy.screenCaptureUIID)))
        #expect(MenuBarPolicy.isSectionlessSystemIcon(.status(bundle: MenuBarPolicy.screenCaptureUIID, title: "Item-0")))
        #expect(MenuBarPolicy.isSectionlessSystemIcon(menuExtra("audiovideo")))
        #expect(!MenuBarPolicy.isSectionlessSystemIcon(menuExtra("sound")))
        #expect(!MenuBarPolicy.isSectionlessSystemIcon(menuExtra("clock")))
        #expect(!MenuBarPolicy.isSectionlessSystemIcon(.status(bundle: "com.apple.weather.menu", title: "Weather")))
        #expect(!MenuBarPolicy.isSectionlessSystemIcon(.status(bundle: "com.example.App", title: "Item-0")))
    }

    @Test func systemItemHostsAreNotBundleHideable() {
        #expect(!MenuBarPolicy.isBundleHideableAppleHost(PelmetBundle.agentID))
        #expect(!MenuBarPolicy.isBundleHideableAppleHost(PelmetBundle.textInputAgentID))
        #expect(!MenuBarPolicy.isBundleHideableAppleHost("com.apple.controlcenter"))
        #expect(!MenuBarPolicy.isBundleHideableAppleHost("com.example.App"))
        #expect(!MenuBarPolicy.isBundleHideableAppleHost(nil))
        // The camera pill stays unmanageable: a menuextra without a SystemItem.
        #expect(!MenuBarPolicy.isSectionManageable(menuExtra("audiovideo")))
    }

    // Hideable and movable are different questions (PR #38): the pinned
    // set is the system-item hosts plus the host macOS refuses to drag.
    @Test func positionPinnedIsTheSystemItemHostsPlusTheDragRefusingHost() {
        for bundle in [PelmetBundle.agentID, PelmetBundle.textInputAgentID, MenuBarPolicy.controlCenterID, PelmetBundle.systemUIServerID] {
            #expect(MenuBarPolicy.isPositionPinnedAppleBundle(bundle))
        }
        // Real ⌘-drags move these (2026-09-19), so they are not pinned.
        for bundle in ["com.apple.Passwords.MenuBarExtra", "com.apple.weather.menu", "com.example.App"] {
            #expect(!MenuBarPolicy.isPositionPinnedAppleBundle(bundle))
        }
        #expect(!MenuBarPolicy.isPositionPinnedAppleBundle(nil))
    }

    @Test func bandPredicateAcceptsMainBarBandOnly() {
        #expect(MenuBarGeometry.isInBand(CGRect(x: 100, y: 0, width: 30, height: 24)))
        #expect(!MenuBarGeometry.isInBand(CGRect(x: 100, y: 800, width: 30, height: 24)))
        #expect(!MenuBarGeometry.isInBand(CGRect(x: 100, y: -30, width: 30, height: 24)))
    }

    @Test func bandOfASideDisplayCountsItsCopiesNotAParkedRegistration() {
        // Three displays in CG global space: built-in at the origin, a side
        // display whose top sits 113pt above it, one top-aligned to the right.
        let builtIn = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let left = CGRect(x: -2560, y: -113, width: 2560, height: 1440)
        let right = CGRect(x: 1800, y: 0, width: 3440, height: 1440)
        let leftCopy = CGRect(x: -234, y: -113, width: 30, height: 24)
        #expect(MenuBarGeometry.isInBand(leftCopy, ofDisplay: left))
        #expect(!MenuBarGeometry.isInBand(leftCopy, ofDisplay: builtIn))
        #expect(!MenuBarGeometry.isInBand(leftCopy))
        #expect(MenuBarGeometry.isInBand(CGRect(x: 100, y: 0, width: 30, height: 24), ofDisplay: builtIn))
        // A registration parked under a stale assertion is on no display's bar.
        let parked = CGRect(x: 4800, y: -164, width: 30, height: 24)
        for display in [builtIn, left, right] {
            #expect(!MenuBarGeometry.isInBand(parked, ofDisplay: display))
        }
    }

    @Test func aPressFromAnotherDisplayAimsAtTheCopyOnItsBar() {
        // #26 with Gab's three displays: BenQ left (top 113pt higher), the
        // built-in at the origin, the LG right with its top aligned.
        let builtIn = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let benQ = CGRect(x: -2560, y: -113, width: 2560, height: 1440)
        let lg = CGRect(x: 1800, y: 0, width: 3440, height: 1440)
        let mainCopy = CGRect(x: 1300, y: 0, width: 36, height: 39)
        let benQCopy = CGRect(x: -900, y: -113, width: 36, height: 30)
        let lgCopy = CGRect(x: 4600, y: 0, width: 36, height: 30)
        let copies = [mainCopy, benQCopy, lgCopy]
        #expect(MenuBarGeometry.copy(onDisplay: lg, among: copies) == lgCopy)
        #expect(MenuBarGeometry.copy(onDisplay: benQ, among: copies) == benQCopy)
        #expect(MenuBarGeometry.copy(onDisplay: builtIn, among: copies) == mainCopy)
        // A stand-in the walk could not name leaves only the main copy: the
        // press clicks that one, as before.
        #expect(MenuBarGeometry.copy(onDisplay: lg, among: [mainCopy]) == nil)
        // A registration parked off every bar is no display's copy.
        #expect(MenuBarGeometry.copy(onDisplay: lg, among: [CGRect(x: 4800, y: -164, width: 30, height: 24)]) == nil)
    }

    /// macOS only matches an app run from /Applications. A build folder
    /// (#66) and ~/Applications (#195) get the card that says to move it.
    @Test func onlyApplicationsCountsAsApplications() {
        #expect(MenuBarPolicy.runsFromApplications("/Applications/SwiftBar.app"))
        #expect(MenuBarPolicy.runsFromApplications("/Applications/Setapp/Example.app"))
        #expect(MenuBarPolicy.runsFromApplications("/System/Applications/Weather.app"))
        #expect(!MenuBarPolicy.runsFromApplications(NSHomeDirectory() + "/Applications/SwiftBar.app"))
        #expect(!MenuBarPolicy.runsFromApplications("/Users/someone/Library/Developer/Xcode/DerivedData/cmux/Build/Products/Debug/cmux.app"))
    }

    /// Measured on 27.3, 2026-12-24: OpenClip Dev in ~/Applications left the
    /// bar with every icon out, the same kind of app in /Applications stayed.
    @Test func anAppInAHomeFolderIsDroppedWhenHiding() {
        #expect(MenuBarPolicy.isDroppedWhenHiding("/Users/someone/Applications/OpenClip Dev.app"))
        #expect(MenuBarPolicy.isDroppedWhenHiding("/Users/Shared/Example.app"))
        #expect(MenuBarPolicy.isDroppedWhenHiding("/Users/someone/Library/Application Support/iStat Menus/Helper.app"))
        #expect(!MenuBarPolicy.isDroppedWhenHiding("/Applications/Setapp/Example.app"))
        #expect(!MenuBarPolicy.isDroppedWhenHiding("/System/Library/CoreServices/MenuBarAgent.app"))
        // Not measured, so not claimed: Apply still moves its icon.
        #expect(!MenuBarPolicy.isDroppedWhenHiding("/Library/Application Support/Vendor/Agent.app"))
    }

    /// Measured on 27.3, 2027-01-01 (#244): an allowed icon left the bar
    /// under a hide from another volume, an Applications folder there too.
    @Test func anAppOnAnotherVolumeIsDroppedWhenHiding() {
        #expect(MenuBarPolicy.isDroppedWhenHiding("/Volumes/External/Applications G/Example.app"))
        #expect(MenuBarPolicy.isDroppedWhenHiding("/Volumes/External/Applications/Example.app"))
    }

    /// Measured on 27.3, 2026-12-30 (#237): an allowed icon left the bar
    /// under a hide from /opt/homebrew/var and from Homebrew's Python.app.
    @Test func anAppUnderHomebrewIsDroppedWhenHiding() {
        let python = "/opt/homebrew/Cellar/python@3.14/3.14.11/Frameworks/Python.framework/Versions/3.14/Resources/Python.app"
        #expect(MenuBarPolicy.isDroppedWhenHiding(python))
        #expect(MenuBarPolicy.runsFromHomebrew(python))
        #expect(MenuBarPolicy.isDroppedWhenHiding("/opt/homebrew/var/example/Example.app"))
        #expect(!MenuBarPolicy.runsFromHomebrew("/Users/someone/Applications/OpenClip Dev.app"))
        // Intel Homebrew's folder holds other things too, and nobody measured it.
        #expect(!MenuBarPolicy.isDroppedWhenHiding("/usr/local/Cellar/python@3.14/3.14.11/Frameworks/Python.framework/Versions/3.14/Resources/Python.app"))
    }
}
