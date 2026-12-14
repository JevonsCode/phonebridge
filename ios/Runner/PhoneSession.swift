import UIKit
import XCTest

struct PhoneFailure: Error {
  let code: String, message: String
  init(_ code: String, _ message: String) {
    self.code = code
    self.message = message
  }
}

/// A session has one owner-selected application. Never follow focus into another app.
@MainActor
final class PhoneSession {
  private let bundle: String
  private let app: XCUIApplication
  private let actions: Bool
  private var snapshotID = "", imageID = "", scope = ""
  private var editingField: (element: XCUIElement, original: Node)?
  private var imageSize = CGSize.zero
  private var observedFrame = CGRect.zero
  private var observedTree = [Node]()
  private let changed = PhoneFailure("WINDOW_CHANGED", "The screen changed. Observe again.")
  private let unsupported = PhoneFailure("UNSUPPORTED", "This operation is unavailable for iOS.")

  init(bundle: String, actions: Bool) {
    self.bundle = bundle
    app = XCUIApplication(bundleIdentifier: bundle)
    self.actions = actions
  }

  private struct Node: Equatable {
    let frame: CGRect, kind: XCUIElement.ElementType, enabled: Bool
    let name: String, label: String, text: String
    @MainActor init(_ item: any XCUIElementSnapshot) {
      frame = item.frame.integral
      kind = item.elementType
      enabled = item.isEnabled
      name = String(item.identifier.prefix(160))
      label = String(item.label.prefix(256))
      text = String(((item.value as? String) ?? item.label).prefix(256))
    }
    var typeName: String {
      switch kind {
      case .button: return "Button"
      case .textField: return "TextField"
      case .searchField: return "SearchField"
      case .textView: return "TextView"
      case .staticText: return "StaticText"
      case .cell: return "Cell"
      case .switch: return "Switch"
      case .link: return "Link"
      case .image: return "Image"
      case .scrollView: return "ScrollView"
      default: return "XCUIElementType\(kind.rawValue)"
      }
    }
    func json(_ id: String) -> [String: Any] {
      [
        "id": id, "className": typeName, "resourceId": name, "text": text,
        "description": label, "enabled": enabled,
        "editable": [.textField, .textView, .searchField].contains(kind),
        "bounds": [Int(frame.minX), Int(frame.minY), Int(frame.maxX), Int(frame.maxY)],
      ]
    }
    func matches(_ query: [String: Any]) -> Bool {
      for (key, source) in [
        ("text", text), ("description", label), ("resourceId", name), ("className", typeName),
      ] {
        if let value = query[key] as? String, source != value { return false }
        if let value = query[key + "Contains"] as? String, !source.contains(value) { return false }
      }
      return true
    }
  }

  private func invalidate() {
    snapshotID = ""
    imageID = ""
    observedTree = []
    observedFrame = .zero
  }
  // UIKit can add an empty container on iPad even before a field becomes
  // first responder. Exclude only bare containers and keyboard subtrees.
  // Unknown controls, sheets and other interactive surfaces remain disallowed.
  private func inputSurface(_ window: any XCUIElementSnapshot) -> Bool {
    var stack = [window]
    var remaining = 200
    while let item = stack.popLast() {
      remaining -= 1
      if remaining < 0 { return false }
      switch item.elementType {
      case .keyboard: continue
      case .window: stack.append(contentsOf: item.children)
      case .other:
        guard item.identifier.isEmpty, item.label.isEmpty, item.value == nil else { return false }
        stack.append(contentsOf: item.children)
      default: return false
      }
    }
    return true
  }

  // Input assistant bars can expose real buttons in an extra system window.
  // Only the field we just tapped can anchor text entry and subsequent state
  // reads. This exception is never used for screenshots, taps, or swipes.
  private func editingWindow(
    _ windows: [any XCUIElementSnapshot], bounds: CGRect
  ) throws -> (any XCUIElementSnapshot)? {
    guard let (field, original) = editingField, field.exists, field.isHittable else { return nil }
    let target = try field.snapshot()
    guard target.elementType == original.kind, target.identifier == original.name,
      !original.name.isEmpty || target.label == original.label else { return nil }
    let frame = target.frame.integral
    var owner: (any XCUIElementSnapshot)?
    var remaining = 1200
    for window in windows {
      var stack = [window]
      while let item = stack.popLast() {
        remaining -= 1
        guard remaining >= 0 else { throw changed }
        if item.elementType == .keyboard { continue }
        if item.elementType == original.kind, item.identifier == original.name,
          item.frame.integral == frame
        {
          guard owner == nil, window.frame.integral == bounds else { throw changed }
          owner = window
        }
        stack.append(contentsOf: item.children)
      }
    }
    return owner
  }

  @discardableResult
  private func verifyWindow(allowEditing: Bool = false) throws -> any XCUIElementSnapshot {
    guard app.state == .runningForeground else {
      invalidate()
      throw PhoneFailure("APP_NOT_FOREGROUND", "Open the selected app on the device first.")
    }
    // Capture all windows in one round trip to XCTest. Querying each separately
    // can race keyboard animations and multiply latency over Wi-Fi.
    let root = try app.snapshot()
    let bounds = root.frame.integral
    let snapshots = root.children.filter { $0.elementType == .window }
    guard bounds.origin == .zero, (1...4).contains(snapshots.count) else {
      invalidate()
      throw PhoneFailure("WINDOW_OBSCURED", "Use the selected app in a single full-screen window.")
    }
    guard !app.alerts.firstMatch.exists, !app.secureTextFields.firstMatch.exists,
      !XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists
    else {
      invalidate()
      throw PhoneFailure(
        "WINDOW_OBSCURED", "Dismiss system prompts or leave the secure screen on the phone.")
    }
    guard snapshots.count != 1 else { return root }
    if allowEditing, let owner = try editingWindow(snapshots, bounds: bounds) {
      guard app.state == .runningForeground else { throw changed }
      return owner
    }
    let content = snapshots.filter { !inputSurface($0) }
    guard content.count == 1, let main = content.first, main.frame.integral == bounds,
      app.state == .runningForeground
    else {
      invalidate()
      #if targetEnvironment(simulator)
        // Include only types, never text, identifiers, or device information.
        let shapes = snapshots.map { w in
          w.children.prefix(8).map { String($0.elementType.rawValue) }.joined(separator: ",")
        }.joined(separator: "/")
        throw PhoneFailure("WINDOW_OBSCURED", "Content windows \(content.count) of \(snapshots.count) (\(shapes)).")
      #else
        throw PhoneFailure("WINDOW_OBSCURED", "Dismiss other windows on the device.")
      #endif
    }
    return main
  }

  private func observe(allowEditing: Bool) throws -> (CGRect, [Node], Bool) {
    // Omit input surfaces from the tree and never resolve a target in them.
    let root = try verifyWindow(allowEditing: allowEditing)
    let bounds = root.frame.integral
    guard !bounds.isEmpty, !bounds.isInfinite, bounds.width <= 16384, bounds.height <= 16384 else {
      throw changed
    }
    var nodes: [Node] = []
    var stack = Array(root.children.reversed())
    var examined = 0
    while !stack.isEmpty, nodes.count < 220, examined < 1200 {
      let item = stack.removeLast()
      examined += 1
      guard item.elementType != .secureTextField else {
        throw PhoneFailure("WINDOW_UNSAFE", "Secure screen.")
      }
      if !item.frame.isEmpty, !item.frame.isInfinite, item.frame.intersects(bounds),
        item.elementType != .window, item.elementType != .keyboard,
        item.elementType != .other || !item.identifier.isEmpty || !item.label.isEmpty
      {
        nodes.append(Node(item))
      }
      if item.elementType != .keyboard { stack.append(contentsOf: item.children.reversed()) }
    }
    guard app.state == .runningForeground else { throw changed }
    return (bounds, nodes, !stack.isEmpty)
  }

  private func capture(_ bounds: CGRect) throws -> [String: Any] {
    let image = app.screenshot().image
    try verifyWindow()
    guard app.frame.integral == bounds, image.size.width > 0, image.size.height > 0 else {
      throw changed
    }
    let factor = min(1, 1280 / max(image.size.width * image.scale, image.size.height * image.scale))
    let size = CGSize(
      width: floor(image.size.width * image.scale * factor),
      height: floor(image.size.height * image.scale * factor))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    guard let jpg = scaled.jpegData(compressionQuality: 0.78), jpg.count <= 2_097_152 else {
      throw PhoneFailure("SCREENSHOT_FAILED", "Could not encode screen within limits.")
    }
    imageSize = size
    imageID = UUID().uuidString
    return [
      "screenshotId": imageID, "mimeType": "image/jpeg", "data": jpg.base64EncodedString(),
      "width": Int(size.width), "height": Int(size.height), "screenWidth": Int(bounds.width),
      "screenHeight": Int(bounds.height), "cropLeft": 0, "cropTop": 0,
      "cropWidth": Int(bounds.width), "cropHeight": Int(bounds.height),
    ]
  }

  // Accessibility can briefly report a prefix even after typeText returns.
  // Poll only the same field, never type a second time or expose its contents.
  private func confirmInput(
    _ element: XCUIElement, original: Node, expected: String, link: PhoneLink
  ) throws {
    let end = ProcessInfo.processInfo.systemUptime + 2
    let unconfirmed = PhoneFailure(
      "WINDOW_CHANGED", "Input could not be confirmed. Read the field before continuing.")
    while true {
      try link.requireOpen()
      guard app.state == .runningForeground else { throw unconfirmed }
      let field = try element.snapshot()
      guard field.elementType == original.kind, field.identifier == original.name,
        !original.name.isEmpty || field.label == original.label else { throw unconfirmed }
      let value = field.value as? String
      if value == expected || (expected.isEmpty && value == element.placeholderValue) { return }
      guard !expected.isEmpty, expected.hasPrefix(value ?? "") || value == element.placeholderValue,
        ProcessInfo.processInfo.systemUptime < end else { throw unconfirmed }
      Thread.sleep(forTimeInterval: 0.1)
    }
  }

  func run(_ request: [String: Any], on link: PhoneLink) throws -> [String: Any] {
    guard let method = request["method"] as? String, let p = request["params"] as? [String: Any],
      let newScope = request["scope"] as? String, let deadline = request["deadline"] as? Double
    else { throw unsupported }
    if scope != newScope {
      invalidate()
      editingField = nil
      scope = newScope
    }
    func inTime(_ limit: Double? = nil) throws {
      // A connection can close while XCTest focuses the field.
      try link.requireOpen()
      guard Date().timeIntervalSince1970 * 1000 < min(deadline, limit ?? deadline) else {
        throw PhoneFailure("TIMEOUT", "iOS command expired. Observe the app before continuing.")
      }
    }
    let focusDeadline = request["focusDeadline"] as? Double
    try inTime(focusDeadline)
    let reading = method == "state" || method == "screenshot"
    guard reading || (actions && !scope.isEmpty) else {
      throw PhoneFailure("READ_ONLY", "This session is read-only.")
    }
    if method == "launch_app" {
      guard (p["packageName"] as? String) == bundle else { throw unsupported }
      invalidate()
      editingField = nil
      app.activate()
      try verifyWindow()
      return ["packageName": bundle, "activated": true]
    }
    let (bounds, nodes, truncated) = try observe(allowEditing: method == "state")
    if reading {
      if observedFrame != bounds || observedTree != nodes { invalidate() }
      observedTree = nodes
      observedFrame = bounds
      if method == "screenshot" { return try capture(bounds) }
      snapshotID = UUID().uuidString
      return [
        "snapshotId": snapshotID, "packageName": bundle, "platform": "ios",
        "coordinateUnit": "point",
        "screenWidth": Int(bounds.width), "screenHeight": Int(bounds.height),
        "truncated": truncated,
        "nodes": nodes.enumerated().map { $0.element.json(snapshotID + "." + String($0.offset)) },
      ]
    }
    defer { invalidate() }
    guard observedFrame == bounds, observedTree == nodes else { throw changed }
    func point(_ x: CGFloat, _ y: CGFloat) throws -> XCUICoordinate {
      guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else { throw changed }
      return app.coordinate(
        withNormalizedOffset: CGVector(dx: x / bounds.width, dy: y / bounds.height))
    }
    func position(_ x: String, _ y: String) throws -> CGPoint {
      guard let left = p[x] as? Int, let top = p[y] as? Int else { throw unsupported }
      return CGPoint(x: left, y: top)
    }
    func target() throws -> Node {
      if let key = p["nodeId"] as? String, !snapshotID.isEmpty,
        let i = nodes.indices.first(where: { key == snapshotID + "." + String($0) })
      {
        return nodes[i]
      }
      if let selector = p["selector"] as? [String: Any] {
        let matches = nodes.filter { $0.matches(selector) }
        let i = selector["index"] as? Int ?? 0
        guard matches.indices.contains(i),
          selector["index"] != nil || (matches.count == 1 && !truncated)
        else {
          throw PhoneFailure("AMBIGUOUS_SELECTOR", "Select a unique visible node.")
        }
        return matches[i]
      }
      throw changed
    }
    func ready(allowEditing: Bool = false) throws {
      let latest = try verifyWindow(allowEditing: allowEditing)
      guard latest.frame.integral == bounds else { throw changed }
      try inTime()
    }
    switch method {
    case "tap" where p["selector"] != nil, "node_action", "set_text":
      let node = try target()
      guard node.enabled else { throw changed }
      let candidates = app.descendants(matching: node.kind).allElementsBoundByIndex
      guard candidates.count <= 80 else {
        throw PhoneFailure("UNSUPPORTED", "Use a coordinate on this screen.")
      }
      let matches = try candidates.filter {
        let item = try $0.snapshot()
        return item.frame.integral == node.frame && item.identifier == node.name && item.label == node.label
      }
      guard matches.count == 1, let element = matches.first, element.isHittable else {
        throw changed
      }
      try ready()
      if method == "set_text" {
        guard [.textField, .searchField, .textView].contains(node.kind),
          let text = p["text"] as? String,
          (element.value as? String ?? "").isEmpty
            || element.value as? String == element.placeholderValue
        else {
          throw PhoneFailure("UNSUPPORTED", "Select an empty, non-secure text field.")
        }
        // Late delivery must not focus a field. Only the wait for the
        // keyboard and the verified original field get the extra time.
        try inTime(focusDeadline)
        element.tap()
        editingField = (element, node)
        // Wait briefly for a software keyboard. A hardware keyboard may have
        // no visible surface, so always revalidate the field independently.
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 1.5)
        try ready(allowEditing: true)
        let focused = try element.snapshot()
        guard element.isHittable, focused.elementType == node.kind,
          focused.identifier == node.name, focused.label == node.label,
          (focused.value as? String ?? "").isEmpty || focused.value as? String == element.placeholderValue
        else {
          throw PhoneFailure("WINDOW_CHANGED", "The selected field changed before typing.")
        }
        try inTime()
        if !text.isEmpty { element.typeText(text) }
        try confirmInput(element, original: node, expected: text, link: link)
      } else {
        switch p["action"] as? String ?? "click" {
        case "click": element.tap()
        case "long_click": element.press(forDuration: 0.6)
        default: throw unsupported
        }
      }
    case "tap", "long_press":
      let c: XCUICoordinate
      if let id = p["screenshotId"] as? String {
        let pos = try position("imageX", "imageY")
        guard !imageID.isEmpty, id == imageID, pos.x < imageSize.width, pos.y < imageSize.height
        else { throw changed }
        c = try point(
          pos.x * bounds.width / imageSize.width, pos.y * bounds.height / imageSize.height)
      } else {
        let pos = try position("x", "y")
        c = try point(pos.x, pos.y)
      }
      try ready()
      if method == "tap" {
        c.tap()
      } else {
        c.press(forDuration: (p["durationMs"] as? Double ?? 600) / 1000)
      }
    case "swipe":
      let a = try position("x1", "y1")
      let b = try position("x2", "y2")
      let start = try point(a.x, a.y)
      let end = try point(b.x, b.y)
      let speed = max(1, hypot(a.x - b.x, a.y - b.y) * 1000 / (p["durationMs"] as? Double ?? 350))
      try ready()
      start.press(
        forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: speed),
        thenHoldForDuration: 0)
    default: throw unsupported
    }
    return ["performed": true, "packageName": bundle]
  }
}
