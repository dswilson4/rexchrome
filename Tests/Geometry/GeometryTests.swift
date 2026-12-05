import CoreGraphics
import Foundation

// Deterministic unit tests for RexGeometry (compiled directly with Core/Geometry.swift
// and Core/Rex.swift — zero AppKit, zero WebKit, zero CEF required).

var passed = 0
var failed = 0

func assertEq<T: Equatable>(_ actual: T, _ expected: T, _ label: String, file: String = #file, line: Int = #line) {
  if actual == expected {
    passed += 1
  } else {
    failed += 1
    fputs("FAIL [\(label)] \(file):\(line): expected \(expected), got \(actual)\n", stderr)
  }
}

func assertNear(_ actual: Double, _ expected: Double, eps: Double = 0.001, _ label: String, file: String = #file, line: Int = #line) {
  if abs(actual - expected) <= eps {
    passed += 1
  } else {
    failed += 1
    fputs("FAIL [\(label)] \(file):\(line): expected \(expected), got \(actual)\n", stderr)
  }
}

func testTiledSplitBodyAndGap() {
  let ins = Insets(top: 46, left: 8, right: 8, bottom: 8, gap: 8, header: 36, radius: 10)
  let win = CGRect(x: 100, y: 50, width: 1016, height: 854) // usable area: 1000 x 800

  // Left half [0, 0, 0.5, 1.0]: right edge loses gap/2 = 4
  let (leftBody, leftRadius) = RexGeometry.body(CGRect(x: 0, y: 0, width: 0.5, height: 1.0), floating: false, in: win, ins)
  assertNear(leftBody.minX, 108, "left half minX")
  assertNear(leftBody.width, 496, "left half width (500 - gap/2)")
  assertNear(leftBody.minY, 50 + 46 + 36, "left half minY (top + header)")
  assertNear(leftBody.height, 800 - 36, "left half height (area - header)")
  assertNear(leftRadius, 10, "comfortable radius")

  // Right half [0.5, 0, 0.5, 1.0]: left edge shifts +gap/2 = 4
  let (rightBody, _) = RexGeometry.body(CGRect(x: 0.5, y: 0, width: 0.5, height: 1.0), floating: false, in: win, ins)
  assertNear(rightBody.minX, 108 + 500 + 4, "right half minX")
  assertNear(rightBody.width, 496, "right half width")
  assertNear(rightBody.minX - leftBody.maxX, 8, "exact gap between left and right panes")
}

func testCompactNoRadiusAndNoHeader() {
  let ins = Insets(top: 41, left: 0, right: 0, bottom: 0, gap: 2, header: 0, radius: 0)
  let win = CGRect(x: 0, y: 0, width: 1000, height: 641)
  let (body, radius) = RexGeometry.body(CGRect(x: 0, y: 0, width: 1, height: 1), floating: false, in: win, ins)
  assertNear(body.minX, 0, "compact full minX")
  assertNear(body.minY, 41, "compact full minY")
  assertNear(body.width, 1000, "compact full width")
  assertNear(body.height, 600, "compact full height")
  assertNear(radius, 0, "compact radius 0")
}

func testFloatingInsetAndRadius() {
  var ins = Insets(top: 46, left: 8, right: 8, bottom: 8, gap: 8, header: 36, radius: 0)
  ins.floatHeader = 36
  ins.floatTop = 38
  let win = CGRect(x: 0, y: 0, width: 1000, height: 838) // float area: 1000 x 800
  let (body, radius) = RexGeometry.body(CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.5), floating: true, in: win, ins)
  assertNear(body.minX, 100 + 2, "floating minX inset")
  assertNear(body.minY, 38 + 160 + 2 + 36, "floating minY + floatHeader")
  assertNear(body.width, 500 - 4, "floating width inset")
  assertNear(body.height, 400 - 4 - 36, "floating height inset minus header")
  assertNear(radius, 10, "floating always uses radius 10")
}

func testPlacementZoomedAndMinimized() {
  let view: [String: Any] = [
    "active_window_id": "w1",
    "windows": [
      [
        "window_id": "w1",
        "focused_block_id": "b2",
        "layers": [
          [
            "kind": "tiled",
            "blocks": [["block_id": "b1"], ["block_id": "b2"]],
            "layout": [
              "children": [
                ["block_id": "b1", "rect": [0.0, 0.0, 0.5, 1.0]],
                ["block_id": "b2", "rect": [0.5, 0.0, 0.5, 1.0]],
              ]
            ],
          ],
          [
            "kind": "floating",
            "state": "minimized",
            "blocks": [["block_id": "b3"]],
            "layout": ["block_id": "b3", "rect": [0.1, 0.1, 0.4, 0.4]],
          ],
        ],
      ],
      [
        "window_id": "w2",
        "layers": [
          [
            "kind": "tiled",
            "blocks": [["block_id": "b4"]],
            "layout": ["block_id": "b4", "rect": [0.0, 0.0, 1.0, 1.0]],
          ],
        ],
      ],
    ],
  ]

  assertEq(Set(RexGeometry.allBlockIDs(view)), Set(["b1", "b2", "b3", "b4"]), "allBlockIDs collects across windows")
  assertEq(RexGeometry.focused(in: view), "b2", "focused block id")

  let p2 = RexGeometry.placement(of: "b2", in: view)
  assertEq(p2?.floating, false, "b2 is tiled")
  assertEq(p2?.rect, CGRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0), "b2 rect")

  assertEq(RexGeometry.placement(of: "b3", in: view) == nil, true, "minimized floating pane returns nil")
  assertEq(RexGeometry.placement(of: "b4", in: view) == nil, true, "inactive window pane returns nil")

  // Zoomed pane covers [0,0,1,1] and hides sibling
  var zoomedView = view
  var wins = zoomedView["windows"] as! [[String: Any]]
  wins[0]["zoomed_block_id"] = "b1"
  zoomedView["windows"] = wins
  let pz1 = RexGeometry.placement(of: "b1", in: zoomedView)
  assertEq(pz1?.rect, CGRect(x: 0, y: 0, width: 1, height: 1), "zoomed pane fills window")
  assertEq(RexGeometry.placement(of: "b2", in: zoomedView) == nil, true, "non-zoomed sibling hidden")
}

func testAppKitYFlip() {
  let frame = RexGeometry.appKitFrame(forBody: CGRect(x: 10.2, y: 100.3, width: 500.6, height: 300.4), primaryScreenHeight: 1000)
  assertEq(frame.minX, 11, "x0 rounded up")
  assertEq(frame.maxX, 510, "x1 rounded down")
  assertEq(frame.minY, 1000 - 400, "AppKit bottom = primaryHeight - y1")
  assertEq(frame.height, 400 - 101, "AppKit height = y1 - y0")
}

func testSanitizeProfile() {
  assertEq(Config.sanitizeProfile(""), "default", "empty profile maps to default")
  assertEq(Config.sanitizeProfile("."), "default", "dot profile maps to default")
  assertEq(Config.sanitizeProfile(".."), "default", "dotdot profile maps to default")
  assertEq(Config.sanitizeProfile("   "), "default", "whitespace profile maps to default")
  assertEq(Config.sanitizeProfile("default/"), "default", "default with slash maps to default")
  assertEq(Config.sanitizeProfile("tenant-a_1.2"), "tenant-a_1.2", "valid named profile preserved")

  // Locked-by-default isolation prevents --automate from attaching to human profiles
  assertEq(
    Config.resolveRegistrationProfile(rawProfile: "default", defaultAutomate: false, requestedAutomate: true),
    "agent",
    "default_automate=false isolates default to agent"
  )
  assertEq(
    Config.resolveRegistrationProfile(rawProfile: "..", defaultAutomate: false, requestedAutomate: true),
    "agent",
    "default_automate=false isolates dotdot to agent"
  )
  assertEq(
    Config.resolveRegistrationProfile(rawProfile: "work", defaultAutomate: false, requestedAutomate: true),
    "agent-work",
    "default_automate=false prefixes named profile under agent-"
  )
  assertEq(
    Config.resolveRegistrationProfile(rawProfile: "agent-ci", defaultAutomate: false, requestedAutomate: true),
    "agent-ci",
    "default_automate=false preserves existing agent- prefix"
  )
  assertEq(
    Config.resolveRegistrationProfile(rawProfile: "work", defaultAutomate: false, requestedAutomate: false),
    "work",
    "locked human pane keeps requested named profile"
  )
  assertEq(
    Config.resolveRegistrationProfile(rawProfile: "work", defaultAutomate: true, requestedAutomate: true),
    "work",
    "default_automate=true keeps named profile unchanged"
  )
}

func testRedactURLForLog() {
  assertEq(Config.redactURLForLog(""), "blank", "empty url logs blank")
  assertEq(
    Config.redactURLForLog("https://user:secret@accounts.google.com/oauth?code=123#frag"),
    "https://accounts.google.com/oauth",
    "strips credentials, query, and fragment"
  )
  assertEq(Config.redactURLForLog("data:text/html,<h1>secret</h1>"), "data:<redacted>", "redacts data urls")
  assertEq(
    Config.redactURLForLog("view-source:https://user:pass@example.com/a?secret=1#frag"),
    "view-source:<redacted>",
    "redacts view-source urls"
  )
  assertEq(Config.redactURLForLog("javascript:alert('secret')"), "javascript:<redacted>", "redacts javascript urls")
  assertEq(Config.redactURLForLog("about:blank"), "about:blank", "preserves about urls")
  assertEq(Config.redactURLForLog("not a valid url"), "<invalid-url>", "fails closed on unparseable url")
}

@main
struct GeometryTests {
  static func main() {
    testTiledSplitBodyAndGap()
    testCompactNoRadiusAndNoHeader()
    testFloatingInsetAndRadius()
    testPlacementZoomedAndMinimized()
    testAppKitYFlip()
    testSanitizeProfile()
    testRedactURLForLog()

    print("GeometryTests: \(passed) passed, \(failed) failed")
    exit(failed == 0 ? 0 : 1)
  }
}
