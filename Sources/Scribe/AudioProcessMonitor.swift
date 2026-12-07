import AppKit
import Foundation

@MainActor
final class AudioProcessMonitor {
    nonisolated private static let nativeConferenceBundleIDs: Set<String> = [
        "us.zoom.xos",
        "com.microsoft.teams2",
        "com.microsoft.teams",
        "com.apple.FaceTime",
        "com.webex.meetinghost",
        "Cisco-Systems.Spark",
    ]

    /// Apps a recording can target whose quitting ends the call. Slack is left out of
    /// the auto-record signal above because it usually stays open all day.
    nonisolated private static let callAppBundleIDs = nativeConferenceBundleIDs.union(["com.tinyspeck.slackmacgap"])

    nonisolated private static let browserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "app.zen-browser.zen",
        "com.brave.Browser",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
    ]

    private let meteringLock = NSLock()
    nonisolated(unsafe) private var meteringTap: SystemAudioTap?

    var isMetering: Bool {
        meteringLock.lock(); defer { meteringLock.unlock() }
        return meteringTap != nil
    }

    deinit {
        stopMetering()
    }

    func hasConferencingProcess(for event: AutoRecordEvent) -> Bool {
        let runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return Self.hasConferencingProcess(runningBundleIDs: runningBundleIDs, joinURL: event.joinURL)
    }

    func runningCallAppBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)).intersection(Self.callAppBundleIDs)
    }

    nonisolated static func hasConferencingProcess(runningBundleIDs: Set<String>, joinURL: URL?) -> Bool {
        if !conferencingProcessBundleIDs(in: runningBundleIDs).isEmpty {
            return true
        }
        guard eventUsesBrowserConference(joinURL) else { return false }
        return !runningBundleIDs.isDisjoint(with: browserBundleIDs)
    }

    nonisolated static func conferencingProcessBundleIDs(in runningBundleIDs: Set<String>) -> Set<String> {
        runningBundleIDs.intersection(nativeConferenceBundleIDs)
    }

    nonisolated static func isCallApp(_ bundleID: String) -> Bool {
        callAppBundleIDs.contains(bundleID)
    }

    func startMetering(
        onError: (@Sendable (String) -> Void)? = nil,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        guard !isMetering else { return }
        let tap = SystemAudioTap()
        do {
            try tap.startMetering(onError: onError, onLevel: onLevel)
            meteringLock.lock()
            meteringTap = tap
            meteringLock.unlock()
        } catch {
            tap.stop()
            throw error
        }
    }

    nonisolated func stopMetering() {
        meteringLock.lock()
        let tap = meteringTap
        meteringTap = nil
        meteringLock.unlock()
        tap?.stop()
    }

    nonisolated private static func eventUsesBrowserConference(_ joinURL: URL?) -> Bool {
        guard let host = joinURL?.host?.lowercased() else { return false }
        return host == "meet.google.com" ||
            host.hasSuffix(".meet.google.com") ||
            host == "teams.microsoft.com" ||
            host.hasSuffix(".teams.microsoft.com") ||
            host == "teams.cloud.microsoft" ||
            host.hasSuffix(".teams.cloud.microsoft") ||
            host == "teams.live.com" ||
            host.hasSuffix(".teams.live.com")
    }
}
