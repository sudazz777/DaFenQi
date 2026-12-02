"""Integrate the assistant window with the macOS desktop."""

from __future__ import annotations

import ctypes as ffi
import logging
import os
import sys

from PySide6.QtCore import QTimer
from PySide6.QtGui import QGuiApplication

RESOLVE_BUNDLES = {"com.blackmagic-design.DaVinciResolve", "com.blackmagic-design.DaVinciResolveStudio"}
ACCESSORY_ACTIVATION_POLICY = 1


def _objc_messages():
    objc = ffi.CDLL("/usr/lib/libobjc.A.dylib")
    selector = objc.sel_registerName
    selector.argtypes, selector.restype = (ffi.c_char_p,), ffi.c_void_p
    get_class = objc.objc_getClass
    get_class.argtypes, get_class.restype = (ffi.c_char_p,), ffi.c_void_p

    def message(result, *args):
        signature = ffi.CFUNCTYPE(result, ffi.c_void_p, ffi.c_void_p, *args)
        return signature(("objc_msgSend", objc))

    return get_class, selector, message


def hide_dock_icon():
    if sys.platform != "darwin" or QGuiApplication.platformName() != "cocoa":
        return
    get_class, selector, message = _objc_messages()
    get = message(ffi.c_void_p)
    application = get(get_class(b"NSApplication"), selector(b"sharedApplication"))
    set_policy = message(ffi.c_bool, ffi.c_long)
    if not set_policy(application, selector(b"setActivationPolicy:"), ACCESSORY_ACTIVATION_POLICY):
        logging.getLogger("autobeat").warning("Unable to use the macOS accessory activation policy")


def follow_resolve_window(window):
    if sys.platform != "darwin" or QGuiApplication.platformName() != "cocoa":
        return
    try:
        appkit = ffi.CDLL("/System/Library/Frameworks/AppKit.framework/AppKit")
        graphics = ffi.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        get_class, selector, message = _objc_messages()
        get = message(ffi.c_void_p)
        pid = message(ffi.c_int)
        text = message(ffi.c_char_p)
        set_level = message(None, ffi.c_long)
        workspace = get(get_class(b"NSWorkspace"), selector(b"sharedWorkspace"))
        frontmost = selector(b"frontmostApplication")
        process_id = selector(b"processIdentifier")
        bundle_id = selector(b"bundleIdentifier")
        utf8 = selector(b"UTF8String")
        window_selector = selector(b"window")
        set_level_selector = selector(b"setLevel:")
        graphics.CGWindowLevelForKey.argtypes, graphics.CGWindowLevelForKey.restype = (ffi.c_int,), ffi.c_int
        normal, floating = (graphics.CGWindowLevelForKey(key) for key in (4, 5))
    except (OSError, AttributeError) as exc:
        logging.getLogger("autobeat").warning("Unable to set Resolve window level: %s", exc)
        return

    last = None
    own_pid = os.getpid()
    timer = QTimer(window)
    timer.setInterval(350)

    def sync():
        nonlocal last
        # Keep AppKit loaded for the life of the Qt window.
        if not appkit or not window.isVisible():
            return
        active = get(workspace, frontmost)
        identifier = text(get(active, bundle_id), utf8) or b""
        editing = pid(active, process_id) == own_pid or identifier.decode(errors="replace") in RESOLVE_BUNDLES
        native = get(int(window.winId()), window_selector)
        state = (native, floating if editing else normal)
        if native and state != last:
            set_level(native, set_level_selector, state[1])
            last = state

    timer.timeout.connect(sync)
    sync()
    timer.start()
