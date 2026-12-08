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
}
