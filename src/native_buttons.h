// LINE's native (AppKit) controls outside Qt: buttons LINE puts into a window's title bar on macOS
// (the login window's menu and help buttons), which Qt's accessibility never sees.

#pragma once

#include <QtCore/QStringList>

namespace line_a11y {

// Gives unlabelled native buttons in LINE's windows an accessibility label (from their image,
// action or tooltip). Cheap when there is nothing to do; called by the watchdog.
void labelNativeButtons();

// LINE's window can come up with the NSWindow itself as first responder: Qt then gets no key at all
// until a Tab or a click (seen right after LINE opens). Hands the keyboard to Qt's view in the key
// window in that case. Called by the watchdog.
void giveKeyboardToQtView();

// One line per native button (label, image, action, target, frame), for widget-dump.txt.
QStringList nativeButtonReport();

} // namespace line_a11y
