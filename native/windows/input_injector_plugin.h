#ifndef RUNNER_INPUT_INJECTOR_PLUGIN_H_
#define RUNNER_INPUT_INJECTOR_PLUGIN_H_

#include <flutter/binary_messenger.h>

// Registers the "mydesk/input" MethodChannel (method "inject") that turns
// remote mouse/keyboard events into local input via SendInput.
// Called once from FlutterWindow::OnCreate after RegisterPlugins.
// Safe to call more than once; subsequent calls are ignored.
void RegisterInputInjectorPlugin(flutter::BinaryMessenger* messenger);

#endif  // RUNNER_INPUT_INJECTOR_PLUGIN_H_
