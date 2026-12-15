import Testing
@testable import PaddockClient

/// The menu bar app logs in from the line `paddock-control login-token` prints, pasted as it comes.
@Suite struct LoginLineTests {
    @Test func readsTheWholeLine() throws {
        let line = try #require(ControlEnrollment.loginLine("  paddock login https://studio.local:7443 --token pdk1.abc.def\n"))
        #expect(line.url == "https://studio.local:7443")
        #expect(line.token == "pdk1.abc.def")
    }

    @Test func readsPartsAndQuotes() throws {
        let quoted = try #require(ControlEnrollment.loginLine("https://studio.local:7443 --token \"pdk1.abc\""))
        #expect(quoted.token == "pdk1.abc")
        let equals = try #require(ControlEnrollment.loginLine("paddock login 'https://studio.local:7443' --token=pdk1.abc"))
        #expect(equals.url == "https://studio.local:7443")
        #expect(equals.token == "pdk1.abc")
    }

    @Test func needsBoth() {
        #expect(ControlEnrollment.loginLine("paddock login https://studio.local:7443") == nil)
        #expect(ControlEnrollment.loginLine("--token pdk1.abc") == nil)
        #expect(ControlEnrollment.loginLine("paddock login https://studio.local:7443 --token") == nil)
        #expect(ControlEnrollment.loginLine("") == nil)
    }

    /// Join takes join-token's serve line, or paddock join's, and nothing else as the token.
    @Test func readsAJoinLine() throws {
        let serve = try #require(ControlEnrollment.joinLine("paddock serve <golden image> --control https://studio.local:7443 --join pj1.abc"))
        #expect(serve.url == "https://studio.local:7443")
        #expect(serve.token == "pj1.abc")
        let join = try #require(ControlEnrollment.joinLine("paddock join https://studio.local:7443 --token=pj1.abc"))
        #expect(join.token == "pj1.abc")
        #expect(ControlEnrollment.joinLine("paddock serve golden --control https://studio.local:7443") == nil)
        #expect(ControlEnrollment.loginLine("paddock serve golden --control https://studio.local:7443 --join pj1.abc") == nil)
    }
}
