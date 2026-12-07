import AppKit
import XCTest
@testable import Scribe

final class MeetingDetectionTests: XCTestCase {
    func testExtractsConferenceURLsFromEachEventField() {
        XCTAssertEqual(
            MeetingDetector.firstConferenceURL(url: "https://zoom.us/j/12345", location: nil, notes: nil)?.host,
            "zoom.us"
        )
        XCTAssertEqual(
            MeetingDetector.firstConferenceURL(url: nil, location: "meet.google.com/abc-defg-hij", notes: nil)?.host,
            "meet.google.com"
        )
        XCTAssertEqual(
            MeetingDetector.firstConferenceURL(url: nil, location: nil, notes: "Join https://teams.microsoft.com/l/meetup-join/abc")?.host,
            "teams.microsoft.com"
        )
    }

    func testExtractsOtherSupportedProviders() {
        XCTAssertEqual(MeetingDetector.firstConferenceURL(in: ["https://teams.live.com/meet/123"])?.host, "teams.live.com")
        XCTAssertEqual(MeetingDetector.firstConferenceURL(in: ["https://acme.webex.com/meet/team"])?.host, "acme.webex.com")
        XCTAssertEqual(MeetingDetector.firstConferenceURL(in: ["facetime://person@example.com"])?.scheme, "facetime")
        XCTAssertEqual(MeetingDetector.firstConferenceURL(in: ["facetime-audio://person@example.com"])?.scheme, "facetime-audio")
    }

    func testRejectsSpoofedDomainsInsecureHTTPAndGarbage() {
        XCTAssertNil(MeetingDetector.firstConferenceURL(in: ["Call me at 555-0100", "https://example.com/call"]))
        XCTAssertNil(MeetingDetector.firstConferenceURL(in: ["https://zoom.us.evil.com/x"]))
        XCTAssertNil(MeetingDetector.firstConferenceURL(in: ["https://notzoom.us/j/123"]))
        XCTAssertNil(MeetingDetector.firstConferenceURL(in: ["https://zoom.us@evil.com/x"]))
        XCTAssertNil(MeetingDetector.firstConferenceURL(in: ["http://zoom.us/j/12345"]))
        XCTAssertNil(MeetingDetector.firstConferenceURL(in: ["file:///zoom.us/j/12345"]))
        XCTAssertEqual(
            MeetingDetector.firstConferenceURL(in: ["https://zoom.us.evil.com/x https://meet.google.com/second"])?.host,
            "meet.google.com"
        )
        XCTAssertEqual(
            MeetingDetector.firstConferenceURL(in: ["https://zoom.us/j/first https://meet.google.com/second"])?.host,
            "zoom.us"
        )
    }

    func testAllowedJoinURLValidatesSchemeAndDomainBoundaries() {
        XCTAssertTrue(MeetingDetector.isAllowedJoinURL(URL(string: "https://zoom.us/j/123")!))
        XCTAssertTrue(MeetingDetector.isAllowedJoinURL(URL(string: "https://us02web.zoom.us/j/123")!))
        XCTAssertTrue(MeetingDetector.isAllowedJoinURL(URL(string: "facetime://person@example.com")!))
        XCTAssertTrue(MeetingDetector.isAllowedJoinURL(URL(string: "facetime-audio://person@example.com")!))

        XCTAssertFalse(MeetingDetector.isAllowedJoinURL(URL(string: "https://zoom.us.evil.com/x")!))
        XCTAssertFalse(MeetingDetector.isAllowedJoinURL(URL(string: "http://zoom.us/j/123")!))
        XCTAssertFalse(MeetingDetector.isAllowedJoinURL(URL(string: "file:///Applications/Calculator.app")!))
        XCTAssertFalse(MeetingDetector.isAllowedJoinURL(URL(string: "kleio://record/start")!))
    }

    func testMeetingEqualityIncludesIsMeeting() {
        let now = Date()
        let base = Meeting(
            eventID: "evt-1",
            title: "Sync",
            start: now,
            end: now.addingTimeInterval(1800),
            calendarIdentifier: "cal-1",
            calendarTitle: "Work",
            calendarColor: .systemBlue,
            joinURL: nil,
            attendeeCount: 1,
            notes: nil,
            location: nil,
            isMeeting: false
        )
        let asMeeting = Meeting(
            eventID: base.eventID,
            title: base.title,
            start: base.start,
            end: base.end,
            calendarIdentifier: base.calendarIdentifier,
            calendarTitle: base.calendarTitle,
            calendarColor: base.calendarColor,
            joinURL: base.joinURL,
            attendeeCount: base.attendeeCount,
            notes: base.notes,
            location: base.location,
            isMeeting: true
        )
        XCTAssertNotEqual(base, asMeeting)
    }

    func testQualificationRules() {
        let link = URL(string: "https://zoom.us/j/123")
        XCTAssertTrue(MeetingDetector.qualifies(joinURL: link, attendeeCount: 0, onlyWithLinks: true))
        XCTAssertTrue(MeetingDetector.qualifies(joinURL: nil, attendeeCount: 2, onlyWithLinks: false))
        XCTAssertFalse(MeetingDetector.qualifies(joinURL: nil, attendeeCount: 1, onlyWithLinks: false))
        XCTAssertFalse(MeetingDetector.qualifies(joinURL: nil, attendeeCount: 4, onlyWithLinks: true))
    }
}
