// Voice and video calls run in a separate helper app, LINE.app/Contents/Frameworks/LineCall.app
// (bundle id jp.naver.line.mac.LineCall), which LINE launches through LaunchServices
// (-[NSWorkspace openApplicationAtURL:configuration:completionHandler:]) when it starts. Launched
// that way, LineCall does not inherit LINE's environment, so it would never load the bridge.
//
// LaunchServices also drops the environment and the arguments a sandboxed app passes, so what this hook
// adds to the launch does not arrive (kept in case a future macOS passes it on). The launchers
// (packaging/LineMR.swift, tools/line-a11y-launcher.sh) set QT_PLUGIN_PATH in the login session's
// environment instead while LINE starts LineCall: <dir> =
// $(getconf DARWIN_USER_CACHE_DIR)/jp.naver.line.mac.LineCall/a11y, the one place LineCall's sandbox lets
// it map plugins from.

#pragma once

namespace line_a11y {

// Installs the NSWorkspace hook (in LINE only; no-op elsewhere or when called again).
void installCallLaunchHook();

} // namespace line_a11y
