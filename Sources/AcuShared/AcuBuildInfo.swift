import BuildInfo
import Foundation

// Version and build come from the app bundle's Info.plist, and so does the git revision (AcuGitRevision), all written
// when the bundle is assembled. A bare `swift build` binary has none of them and shows "?" and "dev".
public func acuBuildInfo(app: String) -> BuildInfo {
  BuildInfo(appName: app, gitRevision: Bundle.main.infoDictionary?["AcuGitRevision"] as? String ?? "dev")
}

// About panel version line of both apps.
public func acuAboutVersionLine(buildNumber: String, gitRevision: String) -> String {
  "build \(buildNumber) · \(gitRevision)"
}
