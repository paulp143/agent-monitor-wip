import Testing
@testable import AgentMonitorCore

@Suite struct CommandShapeTests {
    @Test func pipeAndAndSemicolonSubshellBacktickRedirectionDollarAndNewlineAreCompound() {
        #expect(CommandShape.isCompound("cat x | sh"))
        #expect(CommandShape.isCompound("make && make install"))
        #expect(CommandShape.isCompound("ls; rm x"))
        #expect(CommandShape.isCompound("(ls)"))
        #expect(CommandShape.isCompound("echo `id`"))
        #expect(CommandShape.isCompound("echo hi > out"))
        #expect(CommandShape.isCompound("echo $HOME"))
        #expect(CommandShape.isCompound("ls\nrm x"))
        #expect(CommandShape.isCompound("ls\rrm x"))
    }

    @Test func aQuotedSemicolonIsCompound() {
        #expect(CommandShape.isCompound("echo 'a;b'"))
        #expect(CommandShape.isCompound("echo \"a|b\""))
    }

    @Test func gitStatusIsSimple() {
        #expect(!CommandShape.isCompound("git status"))
        #expect(!CommandShape.isCompound("git log --oneline -n 5"))
    }
}
