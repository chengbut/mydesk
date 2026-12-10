#!/usr/bin/env python3
"""Placeholder for a future Linux input-injection script. NOT implemented.

Linux input injection is explicitly unsupported (see README.md in this
directory: X11 would need XTest, Wayland needs the RemoteDesktop portal
or uinput, and neither is implemented). This skeleton exists only so
the intended shape is documented in code; it refuses to run so that
wiring it into CI by mistake fails loudly instead of silently
"injecting" nothing.

When Linux support is actually implemented, replace this file with a
real injector following the pattern of native/windows/inject.py:
copy the plugin sources into linux/runner/, register the "mydesk/input"
channel after RegisterPlugins in my_application.cc, add the sources to
linux/runner/CMakeLists.txt, idempotently, failing on missing anchors.
"""

import sys


def main():
    print(
        "inject_linux.py: error: Linux input injection is not "
        "implemented; see native/linux/README.md",
        file=sys.stderr,
    )
    sys.exit(1)


if __name__ == "__main__":
    main()
