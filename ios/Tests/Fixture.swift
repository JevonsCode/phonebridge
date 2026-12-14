// This small simulator-only app has no network access or personal data.
#if targetEnvironment(simulator)
import UIKit

@main
final class Fixture: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication,
                   configurationForConnecting session: UISceneSession,
                   options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: "Fixture", sessionRole: session.role)
    configuration.delegateClass = FixtureScene.self
    return configuration
  }
}

final class FixtureScene: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  private let value = UILabel()
  private var count = 0

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
             options connectionOptions: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    let controller = UIViewController()
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    self.window = window
    let view = controller.view!
    view.backgroundColor = .systemBackground
    value.accessibilityIdentifier = "status"
    value.text = "Count 0"
    let add = UIButton(type: .system)
    add.accessibilityIdentifier = "increment"
    add.setTitle("Increment", for: .normal)
    add.addTarget(self, action: #selector(increment), for: .touchUpInside)
    let input = UITextField()
    input.accessibilityIdentifier = "entry"
    input.borderStyle = .roundedRect
    input.autocorrectionType = .no
    input.autocapitalizationType = .none
    let stack = UIStackView(arrangedSubviews: [value, add, input])
    stack.axis = .vertical
    stack.spacing = 20
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.widthAnchor.constraint(equalToConstant: 260),
      stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32),
    ])
    let swipe = UIPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
    view.addGestureRecognizer(swipe)
    window.makeKeyAndVisible()
  }
  @objc private func increment() {
    count += 1
    value.text = "Count \(count)"
  }
  @objc private func swiped(_ gesture: UIPanGestureRecognizer) {
    let movement = gesture.translation(in: gesture.view)
    // Validate direction and travel independently of the speed of the host Mac.
    if gesture.state == .ended, movement.y < -80, abs(movement.x) < 50 {
      value.text = "Swiped"
    }
  }
}
#endif
