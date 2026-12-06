import Foundation

/// Agent control CLI (`Sylvr ctl …`, D17): runs before any UI or lock and exits. No effect otherwise.
/// Task 1 spike: prints a fixed probe line. The real command comes in Task 18.
enum ControlCommand {
    static let argument = "ctl"

    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard arguments.count >= 2, arguments[1] == argument else { return }
        FileHandle.standardOutput.write(Data("{\"ok\":true,\"result\":{\"probe\":true},\"v\":1}\n".utf8))
        exit(0)
    }
}
