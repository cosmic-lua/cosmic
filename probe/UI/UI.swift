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
    sleep(25)
    shot("1-start")
    mark("swipe down"); swipe(0.3, 0.7); sleep(2); shot("2-up")
    mark("swipe up to the end"); swipe(0.7, 0.2); sleep(1); swipe(0.7, 0.2); sleep(3); shot("3-end")
    mark("swipe up at the end"); swipe(0.7, 0.2); sleep(2)
    mark("hold, no keyboard"); at(0.35, 0.4).press(forDuration: 1.3); sleep(1); shot("4-hold"); sleep(1)
    mark("tap away"); at(0.9, 0.3).tap(); sleep(2); shot("5-tapped")
    mark("tap the prompt"); at(0.6, 0.55).tap(); sleep(3); shot("6-keyboard")
    mark("hold, keyboard"); at(0.35, 0.25).press(forDuration: 1.3); sleep(1); shot("7-hold"); sleep(2); shot("8-later")
    mark("swipe with what is there"); swipe(0.45, 0.15); sleep(2); shot("9-last")
  }

  func testWas() { all(8090) }
  func testNow() { all(8091) }
}
