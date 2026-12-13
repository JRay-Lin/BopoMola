import Foundation
import MachO
import ShanjieInstall

func executablePath() -> String? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
    return buffer.withUnsafeBufferPointer { pointer in
        pointer.baseAddress.flatMap { String(validatingCString: $0) }
    }
}

func emit(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

func finish(_ report: EnableCommand.Report) -> Never {
    report.messages.forEach(emit)
    exit(report.exitCode)
}

guard EnableCommand.acceptsArguments(Array(CommandLine.arguments.dropFirst())) else {
    finish(EnableCommand.report(.usage))
}
guard let executable = executablePath(),
      let host = EnableCommand.host(executablePath: executable, home: FileManager.default.homeDirectoryForCurrentUser.path) else {
    finish(EnableCommand.report(.invalidHost))
}
finish(EnableCommand.run(host: host, emit: emit))
