import Foundation
import Testing
@testable import MediaStackCore

@Suite struct DockerContainerStateTests {
    @Test func runningContainerWithNanosecondStart() throws {
        let state = try DockerContainerState.parse("""
            {"Status":"running","Running":true,"Paused":false,"Restarting":false,"Pid":2125312,
             "ExitCode":0,"StartedAt":"2026-12-08T17:01:55.031668625Z","FinishedAt":"0001-01-01T00:00:00Z"}
            """)
        #expect(state.running)
        #expect(state.startedAt == Date(timeIntervalSince1970: 1_796_749_315))
    }

    @Test func neverStartedDateIsNil() throws {
        let state = try DockerContainerState.parse(
            #"{"Status":"created","Running":false,"Pid":0,"ExitCode":0,"StartedAt":"0001-01-01T00:00:00Z"}"#)
        #expect(state.startedAt == nil)
        #expect(!state.restarting)
    }
}

@Suite struct ValueExtractionTests {
    @Test func apiKeyFromServarrConfig() {
        let xml = """
            <Config>
              <Port>17878</Port>
              <ApiKey>0123456789abcdef0123456789abcdef</ApiKey>
            </Config>
            """
        #expect(ServarrConfig.apiKey(fromXML: xml) == "0123456789abcdef0123456789abcdef")
        #expect(ServarrConfig.apiKey(fromXML: "<Config><Port>7878</Port></Config>") == nil)
    }

    @Test func jsonDotPath() {
        let body = Data(#"{"MediaContainer":{"version":"1.43.6.11212","size":0},"n":5}"#.utf8)
        #expect(jsonValue(at: "MediaContainer.version", in: body) == "1.43.6.11212")
        #expect(jsonValue(at: "n", in: body) == "5")
        #expect(jsonValue(at: "MediaContainer.missing", in: body) == nil)
        #expect(jsonValue(at: "version", in: Data("not json".utf8)) == nil)
    }
}
