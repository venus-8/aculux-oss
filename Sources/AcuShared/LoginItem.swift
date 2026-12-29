import Foundation
import ServiceManagement

// Open at login. The checkbox is the intent; this applies it. Callers skip test hooks, flag launches and offscreen render.
// .notFound is the status until the first successful register(); unregister then leaves .notRegistered.
// loginItemPath is the bundle path of the last successful register(). loginItemFailedPath is the path whose register() threw.
// Register and move run only for a bundle under /Applications/. Intent off still unregisters from any path.
public enum LoginItem {
  private static let pathKey = "loginItemPath"
  private static let failedPathKey = "loginItemFailedPath"

  // `launch` is a process start. A checkbox change passes false and retries a register that failed for this path.
  // Intent off unregisters from any path. Intent on registers or moves only under /Applications/.
  public static func sync(intentOn: Bool, launch: Bool) {
    let service = SMAppService.mainApp
    let current = Bundle.main.bundlePath
    if !intentOn {
      switch service.status {
      case .notRegistered, .notFound:
        return
      default:
        unregister(service)
      }
      return
    }
    guard current.hasPrefix("/Applications/") else {
      acuLog("login item: not changed (bundle outside /Applications: \(current))")
      return
    }
    let stored = UserDefaults.standard.string(forKey: pathKey)
    switch service.status {
    case .notRegistered, .notFound:
      if launchSkipsFailedRegister(current, launch: launch) { return }
      register(service, path: current, replacing: nil)
    case .enabled, .requiresApproval:
      // No stored path while .enabled is an old registration: the path was never recorded, so treat it as moved.
      let moved = stored.map { $0 != current } ?? (service.status == .enabled)
      if moved {
        if launchSkipsFailedRegister(current, launch: launch) { return }
        unregister(service)
        register(service, path: current, replacing: stored ?? "(none)")
        return
      }
      if service.status == .requiresApproval {
        acuLog("login item waiting for approval")
      }
    @unknown default:
      acuLog("login item: status \(service.status.rawValue)")
    }
  }

  // A launch does not call register again for the path that threw. The checkbox passes launch: false and tries.
  private static func launchSkipsFailedRegister(_ path: String, launch: Bool) -> Bool {
    guard launch, UserDefaults.standard.string(forKey: failedPathKey) == path else { return false }
    acuLog("login item: register not retried (failed earlier: \(path))")
    return true
  }

  // replacing == nil: first register. Otherwise the previous path, after unregister, including "(none)".
  private static func register(_ service: SMAppService, path: String, replacing: String?) {
    do {
      try service.register()
      UserDefaults.standard.set(path, forKey: pathKey)
      UserDefaults.standard.removeObject(forKey: failedPathKey)
      if let replacing {
        acuLog("login item: re-registered from \(path) (was \(replacing))")
      } else {
        acuLog("login item: registered")
      }
    } catch {
      UserDefaults.standard.set(path, forKey: failedPathKey)
      acuLog("login item: register failed (\(error))")
    }
  }

  private static func unregister(_ service: SMAppService) {
    do {
      try service.unregister()
      acuLog("login item: unregistered")
    } catch {
      acuLog("login item: unregister failed (\(error))")
    }
  }
}
