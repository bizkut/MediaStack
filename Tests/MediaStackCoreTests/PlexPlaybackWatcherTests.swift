import Foundation
import Synchronization
import Testing
@testable import MediaStackCore

private final class PostSpy: Notifier {
    struct Post: Equatable { var identifier, title, body: String; var image: Data? }
    let posts = Mutex<[Post]>([])
    func post(identifier: String, title: String, body: String, image: Data?) async {
        posts.withLock { $0.append(Post(identifier: identifier, title: title, body: body, image: image)) }
    }
    var titles: [String] { posts.withLock { $0.map(\.title) } }
}

/// A Plex server whose sessions the test changes, with a clock and the Settings toggle.
private final class PlaybackServer: Sendable {
    let sessions = Mutex<[String]>([])
    let status = Mutex(200)
    let posterStatus = Mutex(200)
    let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    let enabled = Mutex(true)
    let spy = PostSpy()

    func watcher() -> PlexPlaybackWatcher {
        PlexPlaybackWatcher(
            http: FakeHTTP { request in
                #expect(request.value(forHTTPHeaderField: "X-Plex-Token") == "secret")
                let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: true) })
                #expect(url.host == "127.0.0.1" && url.port == 32400)
                if url.path == "/photo/:/transcode" {
                    let poster = url.queryItems?.first { $0.name == "url" }?.value ?? ""
                    return HTTPResponse(status: self.posterStatus.withLock { $0 }, body: Data(poster.utf8))
                }
                #expect(url.path == "/status/sessions")
                let list = self.sessions.withLock { $0 }
                let metadata = list.isEmpty ? "" : #","Metadata":[\#(list.joined(separator: ","))]"#
                return HTTPResponse(status: self.status.withLock { $0 },
                                    body: Data(#"{"MediaContainer":{"size":\#(list.count)\#(metadata)}}"#.utf8))
            },
            notifier: spy, token: { "secret" }, isEnabled: { self.enabled.withLock { $0 } },
            now: { self.clock.withLock { $0 } })
    }

    func play(_ list: String...) { sessions.withLock { $0 = list } }
    func advance(_ seconds: TimeInterval) { clock.withLock { $0 += seconds } }
}

private func episode(_ session: String, item: String = "10", number: Int = 1, user: String = "Sam",
                     state: String = "playing") -> String {
    """
    {"sessionKey":"\(session)","ratingKey":"\(item)","type":"episode","title":"Pilot","grandparentTitle":"Example Show",
     "thumb":"/still","grandparentThumb":"/library/show/thumb/1",
     "parentIndex":2,"index":\(number),"User":{"id":"\(user)","title":"\(user)"},
     "Player":{"machineIdentifier":"phone","title":"Living Room","product":"Plex for Android","state":"\(state)"}}
    """
}

private func movie(_ session: String, item: String = "20", type: String = "movie", title: String = "Dune") -> String {
    """
    {"sessionKey":"\(session)","ratingKey":"\(item)","type":"\(type)","title":"\(title)","year":2021,"thumb":"/library/movie/thumb/1",
     "User":{"id":"1","title":"Ali"},"Player":{"machineIdentifier":"tv","title":"","product":"Plex for LG"}}
    """
}

private func event(_ session: String, item: String = "10", state: String = "playing") -> String {
    #"data: {"PlaySessionStateNotification":{"sessionKey":"\#(session)","ratingKey":"\#(item)","state":"\#(state)"}}"#
}

@Suite struct PlexPlaybackWatcherTests {
    @Test func announcesEpisodeOnceThroughRepeatsAndPause() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.play(episode("1"))
        for state in ["buffering", "playing", "playing", "paused", "playing"] {
            await watcher.receive(line: event("1", state: state))
        }
        #expect(plex.spy.posts.withLock { $0 } == [.init(
            identifier: "plex-playback.Sam.phone.10.plex",
            title: "Sam started watching Example Show", body: "S2 E1 · Pilot\nOn Living Room",
            image: Data("/library/show/thumb/1".utf8))])
    }

    @Test func missingPosterStillNotifies() async throws {
        let plex = PlaybackServer()
        plex.posterStatus.withLock { $0 = 404 }
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.play(movie("1"))
        await watcher.receive(line: event("1", item: "20"))
        #expect(plex.spy.posts.withLock { $0 } == [.init(
            identifier: "plex-playback.1.tv.20.plex", title: "Ali started watching Dune (2021)", body: "On Plex for LG")])
        plex.posterStatus.withLock { $0 = 200 }
        plex.play(movie("2", item: "21"))
        await watcher.receive(line: event("2", item: "21"))
        #expect(plex.spy.posts.withLock { $0.last?.image } == Data("/library/movie/thumb/1".utf8))
    }

    @Test func trailerIsSilentAndTheMovieAfterItInTheSameSessionIsAnnounced() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.play(movie("1", item: "19", type: "clip", title: "Trailer"))
        await watcher.receive(line: event("1", item: "19"))
        // The event for the movie arrives before Plex's session list has moved on.
        await watcher.receive(line: event("1", item: "20"))
        #expect(plex.spy.titles.isEmpty)
        plex.play(movie("1"))
        await watcher.receive(line: event("1", item: "20"))
        #expect(plex.spy.posts.withLock { $0.map(\.title) + $0.map(\.body) }
            == ["Ali started watching Dune (2021)", "On Plex for LG"])
    }

    @Test func nextEpisodeAndSecondViewerAreAnnounced() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.play(episode("1"))
        await watcher.receive(line: event("1"))
        plex.play(episode("1", item: "11", number: 2), episode("2", user: "Ali"))
        await watcher.receive(line: event("1", item: "11"))
        await watcher.receive(line: event("2"))
        #expect(plex.spy.titles == ["Sam started watching Example Show", "Sam started watching Example Show",
                                    "Ali started watching Example Show"])
    }

    @Test func newSessionKeyIsAResumeWithinTheGraceAndAStartAfterIt() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.play(episode("1"))
        await watcher.receive(line: event("1"))
        await watcher.receive(line: event("1", state: "stopped"))
        plex.advance(60)
        plex.play(episode("2"))
        await watcher.receive(line: event("2"))
        #expect(plex.spy.titles.count == 1)
        await watcher.receive(line: event("2", state: "stopped"))
        plex.advance(121)
        plex.play(episode("3"))
        await watcher.receive(line: event("3"))
        #expect(plex.spy.titles.count == 2)
    }

    @Test func launchIsSilentAndReconnectAnnouncesOnlyWhatStartedMeanwhile() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        plex.play(episode("7"))
        try await watcher.sync()
        await watcher.receive(line: event("7"))
        #expect(plex.spy.titles.isEmpty)
        // Plex restarted: the same viewer comes back under a new key, and somebody else started.
        plex.play(episode("1"), movie("2"))
        try await watcher.sync()
        #expect(plex.spy.titles == ["Ali started watching Dune (2021)"])
    }

    @Test(arguments: [false, true])
    func bufferingInTheSnapshotIsAnnouncedOnlyOnceItPlays(afterReconnect: Bool) async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        if afterReconnect { try await watcher.sync() }
        plex.play(episode("1", state: "buffering"), episode("2", user: "Ali", state: "buffering"))
        try await watcher.sync()
        #expect(plex.spy.titles.isEmpty)
        // Ali gives up before it plays; Sam's playback starts.
        await watcher.receive(line: event("2", state: "stopped"))
        plex.play(episode("1"))
        await watcher.receive(line: event("1"))
        await watcher.receive(line: event("1"))
        #expect(plex.spy.titles == ["Sam started watching Example Show"])
    }

    @Test func knownSessionRebufferingAcrossAReconnectStaysSilent() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        plex.play(episode("1"))
        try await watcher.sync()
        // Once under its old key, once under a new one (Plex restarted).
        for key in ["1", "2"] {
            plex.play(episode(key, state: "buffering"))
            try await watcher.sync()
            plex.play(episode(key))
            await watcher.receive(line: event(key))
        }
        #expect(plex.spy.titles.isEmpty)
    }

    @Test func failedLookupIsRetriedWithTheNextEvent() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.play(episode("1"))
        plex.status.withLock { $0 = 503 }
        await watcher.receive(line: event("1"))
        await #expect(throws: URLError.self) { try await watcher.sync() }
        #expect(plex.spy.titles.isEmpty)
        plex.status.withLock { $0 = 200 }
        await watcher.receive(line: event("1"))
        #expect(plex.spy.titles.count == 1)
    }

    @Test func switchedOffStaysSilentAndDoesNotAnnounceOldSessionsWhenSwitchedOn() async throws {
        let plex = PlaybackServer()
        let watcher = plex.watcher()
        try await watcher.sync()
        plex.enabled.withLock { $0 = false }
        plex.play(episode("1"))
        await watcher.receive(line: event("1"))
        plex.enabled.withLock { $0 = true }
        await watcher.receive(line: event("1"))
        #expect(plex.spy.titles.isEmpty)
    }
}
