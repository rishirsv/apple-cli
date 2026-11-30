import AppleCore
import Darwin
import Foundation

/// A shell launcher gets command status from the signed app; open(1) only
/// reports whether LaunchServices succeeded. Only a new file in a private
/// per-invocation directory under the user's temp directory can be written.
func statusFile(in directory: String) -> Int32? {
    let url = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
    let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    guard url.deletingLastPathComponent().standardizedFileURL.path == temp.standardizedFileURL.path,
          url.lastPathComponent.hasPrefix("apple-cli.") else { return nil }
    let fd = open(directory, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var state = stat()
    guard fstat(fd, &state) == 0, state.st_uid == geteuid(),
          (state.st_mode & 0o777) == 0o700 else { return nil }
    let result = openat(fd, "status", O_WRONLY | O_NOFOLLOW | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    return result >= 0 ? result : nil
}

let env = ProcessInfo.processInfo.environment
let args = Array(CommandLine.arguments.dropFirst())
if let directory = env["APPLE_CLI_LAUNCH_DIR"] {
    guard let status = statusFile(in: directory) else {
        FileHandle.standardError.write(Data("Cannot establish private command channel.\n".utf8))
        exit(1)
    }
    let result: Int32
    if let cwd = env["APPLE_CLI_CALLER_CWD"], chdir(cwd) == 0 {
        result = runCommand(args)
    } else {
        FileHandle.standardError.write(Data("Cannot access the caller’s working directory.\n".utf8))
        result = 1
    }
    let statusHandle = FileHandle(fileDescriptor: status, closeOnDealloc: true)
    try statusHandle.write(contentsOf: Data(String(result).utf8))
    try statusHandle.close()
    exit(result)
}
exit(runCommand(args))
