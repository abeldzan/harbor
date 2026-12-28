import Foundation
import HarborCore

// Opens drives for desktops, as root: launchd runs it for each request, with the connection as its input (DriveHelper).
guard getuid() == 0 else {
    FileHandle.standardError.write(Data("macOS runs this when a desktop with a drive of its own starts.\n".utf8))
    exit(1)
}
// An administrator allows drives: `DriveHelper.installCommand`.
if CommandLine.arguments.count == 3 { exit(DriveHelper.add(CommandLine.arguments[2], for: CommandLine.arguments[1])) }
// Whoever asked may be gone, or never finish asking.
signal(SIGPIPE, SIG_IGN)
alarm(60)
// What it or macOS prints would be part of its answer.
let connection = dup(0), nowhere = open("/dev/null", O_RDWR)
for fd in 0...2 as ClosedRange<Int32> { dup2(nowhere, fd) }
fcntl(connection, F_SETFD, FD_CLOEXEC)
DriveHelper.serve(connection)
