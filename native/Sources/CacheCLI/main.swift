import Darwin
import Foundation
import PlatformIPC
import Security

@main
enum CacheCLI {
    private static let usage = """
        Usage: JCDSAssetCache csr export [--output <file>]
               sudo JCDSAssetCache csr regenerate [--output <file>]

        Without --output, the command writes the request in PEM format to stdout.
        An existing output file is left intact.
        """

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["csr", "--help"] {
            print(usage)
            return
        }
        guard arguments.count == 2 || (arguments.count == 4 && arguments[2] == "--output"),
              arguments[0] == "csr", ["export", "regenerate"].contains(arguments[1]) else {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            exit(64)
        }
        do {
            let regenerate = arguments[1] == "regenerate"
            guard !regenerate || geteuid() == 0 else { throw CacheSettingsError.unauthorized }
            let request = try await CSRClient.request(team: signingTeam(), regenerate: regenerate)
            if arguments.count == 4 {
                try request.pem.write(to: URL(fileURLWithPath: arguments[3]), options: .withoutOverwriting)
            } else {
                try FileHandle.standardOutput.write(contentsOf: request.pem)
            }
        } catch {
            FileHandle.standardError.write(Data("JCDSAssetCache: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func signingTeam() throws -> String {
        var selfCode: SecCode?
        var executable: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, [], &executable) == errSecSuccess, let executable,
              SecCodeCopySigningInformation(executable, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any], let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        else { throw PlatformError.invalidSigningRequirement }
        return team
    }
}
