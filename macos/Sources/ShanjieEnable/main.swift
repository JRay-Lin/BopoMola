import Foundation
import MachO
import Security
import ShanjieInstall

private let developerIDRequirement =
    #"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "2LJ882GPY8""#

private func selfIsDeveloperID() -> Bool? {
    var code: SecCode?
    var requirement: SecRequirement?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString(developerIDRequirement as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return nil }
    switch SecCodeCheckValidity(code, [], requirement) {
    case errSecSuccess: return true
    case errSecCSReqFailed, errSecCSUnsigned: return false
    default: return nil
    }
}

private func hostSatisfiesRequirement(_ bundle: URL) -> Bool {
    let text = developerIDRequirement + #" and identifier "com.nyanako.inputmethod.shanjie""#
    var code: SecStaticCode?
    var requirement: SecRequirement?
    guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return false }
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
}

private func hasGraphicAccess() -> Bool {
    var attributes = SessionAttributeBits()
    return SessionGetInfo(callerSecuritySession, nil, &attributes) == errSecSuccess && attributes.contains(.sessionHasGraphicAccess)
}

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
let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
guard !home.isEmpty, let executable = executablePath(), let signed = selfIsDeveloperID(),
      let host = EnableCommand.host(executablePath: executable, home: home, selfIsDeveloperID: signed,
                                    hostSatisfiesRequirement: hostSatisfiesRequirement) else {
    finish(EnableCommand.report(.invalidHost))
}
func hostStillTrusted() -> Bool {
    guard signed else { return true }
    return EnableCommand.host(executablePath: executable, home: home, selfIsDeveloperID: signed,
                              hostSatisfiesRequirement: hostSatisfiesRequirement)?.bundleURL == host.bundleURL
}
finish(EnableCommand.run(host: host, macOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                         hasGraphicAccess: hasGraphicAccess(), hostStillTrusted: hostStillTrusted, emit: emit))
