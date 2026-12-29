#!/bin/bash
# Launch the packaged app and check what macOS actually shows on screen. In-app captures read the
# renderer's own frame, so they pass even when the window is blank. Needs an active, unlocked
# desktop and Screen Recording permission for the terminal.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/dist/Deadeye.app}"
[[ -x "$app/Contents/MacOS/Deadeye" ]] || { echo "Build the app first with scripts/package.sh." >&2; exit 2; }
scratch=$(mktemp -d); pid=""
trap '[[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true; rm -rf "$scratch"' EXIT

cat > "$scratch/window.swift" <<'SWIFT'
import AppKit
let args = CommandLine.arguments
if args[1] == "id" {
    let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
    let mine = windows.filter { ($0["kCGWindowOwnerPID"] as? Int32) == Int32(args[2]) }
    func area(_ w: [String: Any]) -> Double { let b = w["kCGWindowBounds"] as! [String: Double]; return b["Width"]! * b["Height"]! }
    if let w = mine.max(by: { area($0) < area($1) }) { print(w["kCGWindowNumber"]!) }
} else if args[1] == "hide" || args[1] == "show" {
    let app = NSRunningApplication(processIdentifier: Int32(args[2])!)!
    if args[1] == "hide" { app.hide() } else { app.unhide(); app.activate() }
} else {
    // Count distinct colors below the title bar. A blank window has one.
    let image = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: args[2])))!
    var colors = Set<String>()
    for y in stride(from: image.pixelsHigh / 8, to: image.pixelsHigh * 7 / 8, by: 5) {
        for x in stride(from: image.pixelsWide / 20, to: image.pixelsWide * 19 / 20, by: 5) {
            let c = image.colorAt(x: x, y: y)!
            colors.insert("\(Int(c.redComponent * 255)),\(Int(c.greenComponent * 255)),\(Int(c.blueComponent * 255))")
        }
    }
    print(colors.count)
}
SWIFT
swiftc "$scratch/window.swift" -o "$scratch/window"

expect_drawn() {
    local id colors
    id=$("$scratch/window" id "$pid")
    [[ -n "$id" ]] || { echo "The app has no window $1." >&2; exit 1; }
    screencapture -x -o -l"$id" "$scratch/shot.png"
    colors=$("$scratch/window" colors "$scratch/shot.png")
    (( colors >= 8 )) || { echo "The window is blank $1 ($colors colors)." >&2; exit 1; }
}

mkdir "$scratch/home"
open -n --env DEADEYE_HOME="$scratch/home" "$app" --args --no-external-packs --no-restore
sleep 3
pid=$(pgrep -n -f "$app/Contents/MacOS/Deadeye")
expect_drawn "after launch"
"$scratch/window" hide "$pid"; sleep 1
"$scratch/window" show "$pid"; sleep 1
expect_drawn "after hiding and showing"
echo "The window draws after launch and after hiding and showing."
