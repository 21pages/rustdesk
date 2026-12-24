"""Observe real native CM windows and send native mouse input."""

import ctypes
import platform
import re
import subprocess
import time
from dataclasses import dataclass

import psutil
from PIL import ImageGrab

SYSTEM = platform.system()
if SYSTEM == "Windows":
    from ctypes import wintypes
    user32 = ctypes.windll.user32
    user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
    user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.IsIconic.argtypes = [wintypes.HWND]
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetDpiForWindow.argtypes = [wintypes.HWND]

import pyautogui as mouse


@dataclass
class Window:
    handle: int
    x: float
    y: float
    width: float
    height: float
    scale: float = 1

    @property
    def right(self):
        return self.x + self.width

    @property
    def bottom(self):
        return self.y + self.height

    @property
    def rect(self):
        return [self.x, self.y, self.width, self.height]


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL).strip()


def cm_pids():
    result = set()
    for proc in psutil.process_iter(["pid", "cmdline"]):
        try:
            if "--cm" in (proc.info["cmdline"] or []):
                result.add(proc.pid)
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            pass
    return result


def windows(visible_pixels=True):
    pids = cm_pids()
    result = []
    if SYSTEM == "Linux":
        for line in run("wmctrl", "-lpG").splitlines():
            fields = line.split(maxsplit=8)
            if len(fields) < 8 or int(fields[2]) not in pids:
                continue
            handle = int(fields[0], 16)
            state = run("xprop", "-id", str(handle), "_NET_WM_STATE")
            if "_NET_WM_STATE_HIDDEN" in state:
                continue
            opacity = run("xprop", "-id", str(handle), "_NET_WM_WINDOW_OPACITY")
            if "=" in opacity and int(opacity.split("=", 1)[1].strip(), 0) == 0:
                continue
            geometry = run("xdotool", "getwindowgeometry", "--shell", str(handle))
            values = dict(line.split("=", 1) for line in geometry.splitlines())
            result.append(Window(handle, *[int(values[k]) for k in ("X", "Y", "WIDTH", "HEIGHT")]))
    elif SYSTEM == "Windows":
        callback_type = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

        @callback_type
        def visit(handle, _):
            pid = wintypes.DWORD()
            user32.GetWindowThreadProcessId(handle, ctypes.byref(pid))
            if pid.value in pids and user32.IsWindowVisible(handle) and not user32.IsIconic(handle):
                color, alpha, flags = wintypes.DWORD(), wintypes.BYTE(255), wintypes.DWORD()
                user32.GetLayeredWindowAttributes.argtypes = [
                    wintypes.HWND, ctypes.POINTER(wintypes.DWORD),
                    ctypes.POINTER(wintypes.BYTE), ctypes.POINTER(wintypes.DWORD)]
                if user32.GetLayeredWindowAttributes(handle, ctypes.byref(color), ctypes.byref(alpha), ctypes.byref(flags)):
                    if flags.value & 2 and alpha.value == 0:
                        return True
                bounds = wintypes.RECT()
                user32.GetWindowRect(handle, ctypes.byref(bounds))
                result.append(Window(handle, bounds.left, bounds.top,
                                     bounds.right - bounds.left, bounds.bottom - bounds.top,
                                     user32.GetDpiForWindow(handle) / 96))
            return True

        user32.EnumWindows(visit, 0)
    else:
        import Quartz
        for item in Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, 0):
            if item.get("kCGWindowOwnerPID") not in pids:
                continue
            if item.get("kCGWindowAlpha", 1) == 0:
                continue
            bounds = item["kCGWindowBounds"]
            result.append(Window(item["kCGWindowNumber"], *[bounds[k] for k in ("X", "Y", "Width", "Height")]))
    result = [w for w in result if w.width > 10 and w.height > 10]
    if visible_pixels and SYSTEM in ("Linux", "Darwin") and result:
        # A fully transparent startup surface can be listed as an onscreen native window.
        # The disposable desktop has a fixed #527887 background, so inspect actual pixels.
        frame = ImageGrab.grab().convert("RGB")
        result = [w for w in result if frame.crop((w.x, w.y, w.right, w.bottom)).getextrema()
                  != ((82, 82), (120, 120), (135, 135))]
    return result


def wait_window(predicate=lambda w: True, timeout=15):
    end = time.monotonic() + timeout
    last_bounds = []
    while time.monotonic() < end:
        visible = windows()
        last_bounds = [w.rect for w in visible]
        for window in visible:
            if predicate(window):
                return window
        time.sleep(0.05)
    raise AssertionError(f"Expected native CM window did not appear; last visible bounds={last_bounds}")


def workarea():
    if SYSTEM == "Linux":
        values = run("xprop", "-root", "_NET_WORKAREA").split("=", 1)[1]
        return [int(n) for n in re.findall(r"-?\d+", values)[:4]]
    if SYSTEM == "Windows":
        bounds = wintypes.RECT()
        user32.SystemParametersInfoW(0x30, 0, ctypes.byref(bounds), 0)
        return [bounds.left, bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top]
    from AppKit import NSScreen
    screen = NSScreen.mainScreen()
    bounds, visible = screen.frame(), screen.visibleFrame()
    return [visible.origin.x, bounds.size.height - visible.origin.y - visible.size.height,
            visible.size.width, visible.size.height]


def taskbar_hidden(window):
    if SYSTEM == "Linux":
        return "_NET_WM_STATE_SKIP_TASKBAR" in run("xprop", "-id", str(window.handle), "_NET_WM_STATE")
    if SYSTEM == "Windows":
        style = user32.GetWindowLongW(window.handle, -20)
        return bool(style & 0x80) and not bool(style & 0x40000)
    from AppKit import NSRunningApplication
    policies = [NSRunningApplication.runningApplicationWithProcessIdentifier_(pid).activationPolicy()
                for pid in cm_pids()]
    return bool(policies) and all(policy != 0 for policy in policies)


def click(window, x, y):
    mouse.click(window.x + x * window.scale, window.y + y * window.scale)


def toggle(window):
    folded = window.width / window.scale < 50
    click(window, 18, 20 if folded else window.height / window.scale - 116)
    # Bounds can update before Flutter finishes the corresponding frame.
    time.sleep(0.35)


def drag(window, dx, dy):
    mouse.moveTo(window.x + 250 * window.scale, window.y + 16 * window.scale)
    mouse.dragRel(dx, dy, duration=0.6, button="left")
    time.sleep(0.5)


def focus_other_application():
    if SYSTEM == "Linux":
        subprocess.Popen(["xmessage", "-geometry", "200x100+40+40", "CI focus target"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    elif SYSTEM == "Windows":
        subprocess.Popen(["notepad.exe"])
    else:
        subprocess.run(["open", "-a", "TextEdit"], check=True)
    time.sleep(2)
    if SYSTEM == "Linux":
        active = int(run("xdotool", "getactivewindow"))
        return (active not in {w.handle for w in windows()}
                and "xmessage" in run("xprop", "-id", str(active), "WM_CLASS").lower())
    if SYSTEM == "Windows":
        user32.GetForegroundWindow.restype = wintypes.HWND
        pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(user32.GetForegroundWindow(), ctypes.byref(pid))
        return pid.value not in cm_pids()
    from AppKit import NSWorkspace
    return NSWorkspace.sharedWorkspace().frontmostApplication().processIdentifier() not in cm_pids()


def screenshot(path, window):
    # Crop to the CM so runner desktop/account information is not exported.
    hide_runner_consoles()
    image = ImageGrab.grab()
    screen_width, screen_height = mouse.size()
    ratio_x, ratio_y = image.width / screen_width, image.height / screen_height
    box = [max(0, window.x - 8), max(0, window.y - 8),
           min(screen_width, window.right + 8), min(screen_height, window.bottom + 8)]
    image.crop(tuple(round(v * (ratio_x if i % 2 == 0 else ratio_y))
                     for i, v in enumerate(box))).save(path)


def taskbar_screenshot(path):
    hide_runner_consoles()
    image = ImageGrab.grab()
    logical_height = mouse.size().height
    height = round((140 if SYSTEM == "Darwin" else 60) * image.height / logical_height)
    image.crop((0, image.height - height, image.width, image.height)).save(path)


def hide_runner_consoles():
    # A transparent tab can expose the runner's provisioning console behind it.
    if SYSTEM == "Windows":
        callback_type = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
        user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]

        @callback_type
        def visit(handle, _):
            name = ctypes.create_unicode_buffer(256)
            user32.GetClassNameW(handle, name, len(name))
            if name.value in ("ConsoleWindowClass", "CASCADIA_HOSTING_WINDOW_CLASS"):
                user32.ShowWindow(handle, 0)
            return True

        user32.EnumWindows(visit, 0)
        time.sleep(0.2)
    elif SYSTEM == "Darwin":
        from AppKit import NSWorkspace
        for app in NSWorkspace.sharedWorkspace().runningApplications():
            if app.bundleIdentifier() in ("com.apple.Terminal", "com.googlecode.iterm2"):
                app.hide()
        time.sleep(0.2)
