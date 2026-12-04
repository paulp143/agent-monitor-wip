import Testing
@testable import AgentMonitorCore

@Suite("ProcessEnvironment")
struct ProcessEnvironmentTests {
    @Test("Copies allowed keys only, PATH always comes from searchPath")
    func filtersByAllowlist() {
        let environment = ProcessEnvironment.make(
            base: ["HOME": "/Users/x", "PATH": "/evil", "CLAUDECODE": "1", "ANTHROPIC_API_KEY": "secret", "LANG": "de_DE.UTF-8"],
            searchPath: ["/a", "", "/b", "/a"]
        )
        #expect(environment == ["HOME": "/Users/x", "LANG": "de_DE.UTF-8", "PATH": "/a:/b"])
    }

    @Test("Passes proxy and CA variables through when set, drops everything else")
    func passesProxyVariables() {
        let proxyKeys = ["HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY",
                         "https_proxy", "http_proxy", "no_proxy", "all_proxy", "NODE_EXTRA_CA_CERTS"]
        var base = Dictionary(uniqueKeysWithValues: proxyKeys.map { ($0, "value-\($0)") })
        base["AWS_SECRET_ACCESS_KEY"] = "secret"
        base["GIT_ASKPASS"] = "/x"
        let environment = ProcessEnvironment.make(base: base, searchPath: ["/a"])
        for key in proxyKeys {
            #expect(environment[key] == "value-\(key)")
        }
        #expect(environment["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(environment["GIT_ASKPASS"] == nil)
        // Unset proxy variables stay absent.
        #expect(ProcessEnvironment.make(base: ["HOME": "/h"], searchPath: ["/a"]) == ["HOME": "/h", "PATH": "/a"])
    }

    @Test("Overrides win, including over PATH")
    func overridesWin() {
        let environment = ProcessEnvironment.make(base: ["HOME": "/h"], searchPath: ["/a"], overrides: ["HOME": "/o", "PATH": "/p", "X": "1"])
        #expect(environment == ["HOME": "/o", "PATH": "/p", "X": "1"])
    }

    @Test("Default search path starts with ~/.local/bin and Homebrew")
    func defaultSearchPath() {
        let path = ProcessEnvironment.defaultSearchPath(home: "/Users/x")
        #expect(path.prefix(3) == ["/Users/x/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
        #expect(path.contains("/usr/bin"))
    }
}
