import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private let cover = UIView()

  override init() {
    super.init()
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(conceal(_:)),
                       name: UIScene.willDeactivateNotification, object: nil)
    center.addObserver(self, selector: #selector(reveal(_:)),
                       name: UIScene.didActivateNotification, object: nil)
  }

  @objc private func conceal(_ notification: Notification) {
    guard let scene = notification.object as? UIWindowScene,
          let window = window, window.windowScene === scene else { return }
    cover.frame = window.bounds
    cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    cover.backgroundColor = .systemBackground
    window.addSubview(cover)
  }

  @objc private func reveal(_ notification: Notification) {
    guard let scene = notification.object as? UIWindowScene,
          scene === window?.windowScene else { return }
    cover.removeFromSuperview()
  }
}
