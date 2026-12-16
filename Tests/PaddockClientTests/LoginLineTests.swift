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

    /// What login-token and join-token print, pasted whole: the token on its own line, a command
    /// with a `<token>` placeholder, and the control plane's other addresses after it.
    @Test func readsWhatTheTokenCommandsPrint() throws {
        let login = try #require(ControlEnrollment.loginLine("""
            Login token, for one person's CLI or one agent, until 17:00:

              pl1.abc.def

            Anyone with it can use the pool's VMs until then, so pass it on only to whoever logs in. There:

              paddock login https://studio.local:7443 --token <token>

            The control plane also answers at: https://studio:7443, https://10.0.0.2:7443
            """))
        #expect(login.url == "https://studio.local:7443")
        #expect(login.token == "pl1.abc.def")
        let join = try #require(ControlEnrollment.joinLine("""
            Join token, for one Mac, until 17:00:

              pj1.abc.def

            Anyone with it can add a Mac until then, so pass it on only to the Mac you add. On that Mac:

              paddock serve <golden image> --control https://studio.local:7443 --join <token>
            """))
        #expect(join.url == "https://studio.local:7443")
        #expect(join.token == "pj1.abc.def")
        // A login token isn't a join token, and the other way around.
        #expect(ControlEnrollment.joinLine("pl1.abc.def https://studio.local:7443") == nil)
        #expect(ControlEnrollment.loginLine("paddock login https://studio.local:7443 --token <token>") == nil)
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
