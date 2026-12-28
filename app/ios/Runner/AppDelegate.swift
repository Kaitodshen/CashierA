import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    prepareTerminalStore()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // Drift stores its device-bound database in Documents. A backup restored on
  // another iPad cannot open it because its key stays in this device's Keychain.
  private func prepareTerminalStore() {
    let manager = FileManager.default
    guard let directory = manager.urls(for: .documentDirectory, in: .userDomainMask).first else {
      return
    }
    for suffix in ["", "-wal", "-shm", "-journal"] {
      var url = directory.appendingPathComponent("cashiera.sqlite" + suffix)
      if !manager.fileExists(atPath: url.path) {
        guard suffix.isEmpty,
              manager.createFile(atPath: url.path, contents: nil) else { continue }
      }
      do {
        try manager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                  ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
      } catch {
        NSLog("CashierA: unable to set terminal file protection or backup exclusion")
      }
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }
}
