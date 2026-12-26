import XCTest

final class UI: XCTestCase {
  private let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
  private var port = 0

  private func mark(_ name: String) {
    let done = expectation(description: name)
    let path = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    URLSession.shared.dataTask(with: URL(string: "http://localhost:\(port)/probe-mark/\(path)")!) { _, _, _ in done.fulfill() }.resume()
    wait(for: [done], timeout: 5)
  }
  private func shot(_ name: String) {
    let one = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    one.name = "\(port)-\(name)"; one.lifetime = .keepAlways
    add(one)
  }
  private func at(_ x: Double, _ y: Double) -> XCUICoordinate { safari.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
  private func swipe(_ from: Double, _ to: Double) {
    at(0.5, from).press(forDuration: 0.02, thenDragTo: at(0.5, to), withVelocity: 2500, thenHoldForDuration: 0)
  }

  private func all(_ port: Int) {
    self.port = port
    safari.launch()
    safari.open(URL(string: "http://localhost:\(port)/")!)
    sleep(40)
    shot("1-start")
    for name in ["Close", "Dismiss", "Not Now"] where safari.buttons[name].exists { safari.buttons[name].tap() }
    mark("swipes"); swipe(0.3, 0.7); sleep(2); swipe(0.7, 0.2); sleep(2); swipe(0.7, 0.2); sleep(3)
    for name in ["Close", "Dismiss"] where safari.buttons[name].exists { safari.buttons[name].tap() }
    mark("swipe up at the end"); swipe(0.7, 0.2); sleep(2)
    mark("hold, no field"); at(0.35, 0.4).press(forDuration: 1.3); sleep(1); shot("1-no-field")
    mark("tap: keyboard"); at(0.9, 0.3).tap(); sleep(1); at(0.9, 0.3).tap(); sleep(3); shot("2-keyboard")
    mark("hold, keyboard open"); at(0.35, 0.25).press(forDuration: 1.3); sleep(1); shot("3-open"); sleep(2); shot("4-open-later")
    mark("run it"); at(0.5, 0.72).tap(); sleep(2); shot("5-pressed")
    mark("tap: keyboard"); at(0.9, 0.3).tap(); sleep(1); at(0.9, 0.3).tap(); sleep(3)
    mark("the check mark"); at(0.9, 0.61).tap(); sleep(3); shot("6-closed")
    mark("hold, keyboard closed"); at(0.35, 0.4).press(forDuration: 1.3); sleep(1); shot("7-closed-hold"); sleep(2); shot("8-later")
  }

  func testWas() { all(8090) }
  func testNow() { all(8091) }
}
