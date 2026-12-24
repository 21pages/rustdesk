"""Observe the desktop panel continuously across a real CM launch and peer disconnect."""

import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import time

from PIL import Image, ImageChops

system = platform.system()
backend = os.environ.get("TASKBAR")
nested = backend.startswith("xwayland")
file_session = backend == "xwayland"


def capture(folder):
    import mss

    frames = []
    seen = {}
    with mss.mss() as screen:
        monitor = screen.monitors[1]
        height = 44 if nested else {"windows": 40, "macos": 88, "x11": 30}[backend]
        bounds = dict(monitor, top=monitor["height"] - height, height=height)
        cutoff = 260 if nested else {"windows": 215, "macos": 0, "x11": 215}[backend]
        end = time.monotonic() + 120
        while time.monotonic() < end and not (folder / "stop").exists():
            stamp = time.monotonic()
            frame = screen.grab(bounds)
            image = Image.frombytes("RGB", frame.size, frame.bgra, "raw", "BGRX")
            key = hashlib.sha256(image.tobytes()).digest()
            if key not in seen:
                if not seen:
                    base = image
                width = image.width - round(cutoff * image.width / monitor["width"])
                diff = ImageChops.difference(image, base).crop((0, 0, width, image.height))
                histogram = diff.convert("L").histogram()
                pixels = sum(histogram[24:])
                name = f"panel-{len(seen):04d}.png"
                image.save(folder / name, compress_level=1)
                seen[key] = (name, pixels)
            frames.append([stamp, *seen[key]])
            if len(frames) == 1:
                (folder / "ready").touch()
            time.sleep(max(0, stamp + 1 / 30 - time.monotonic()))
    (folder / "frames.json").write_text(json.dumps(frames))


def exercise(start, connect, output):
    import desktop
    from PIL import ImageGrab

    if system == "Darwin":
        # Dock can still be initializing while the runner accepts jobs. Wait for
        # the test wallpaper to replace the black startup background.
        for _ in range(65):
            r, g, b = ImageGrab.grab().getpixel((10, 120))[:3]
            if g > 70 and b > 90 and r < g:
                break
            time.sleep(1)
        time.sleep(5)
    start(True)
    desktop.hide_runner_consoles()
    if desktop.cm_pids():
        raise RuntimeError("Expected a fresh CM process")
    host = dict(os.environ)
    if nested:
        host.update(DISPLAY=host["BANNER_HOST_DISPLAY"], XAUTHORITY=host["BANNER_HOST_AUTH"])
    time.sleep(2)
    folder = output / "panel"
    folder.mkdir()
    monitor = subprocess.Popen([sys.executable, __file__, str(folder)], env=host)
    phases = []
    styles = []
    native = []
    report = dict(platform=backend, image=os.environ.get("ImageVersion"),
                  system=platform.platform(), source=os.environ["BUILD_SHA"],
                  harness=os.environ["GITHUB_SHA"], phases=phases, native=native, styles=styles)

    def mark(name):
        phases.append([time.monotonic(), name])
        print("Phase", name, flush=True)

    def get_window(predicate, timeout=12):
        end = time.monotonic() + timeout
        last = None
        while time.monotonic() < end:
            for window in desktop.windows(visible_pixels=False):
                last = window
                state = [window.rect, desktop.taskbar_hidden(window)]
                if not native or native[-1][1:] != state:
                    native.append([time.monotonic(), *state])
                if predicate(window):
                    return window
            time.sleep(0.025)
        raise RuntimeError(f"CM timeout in {phases[-1][1]}, last bounds={last.rect if last else None}")

    def snapshot(name, predicate):
        time.sleep(0.85)
        w = get_window(predicate)
        hidden = desktop.taskbar_hidden(w)
        styles.append([name, w.rect, hidden])
        print("Window", name, w.rect, "taskbar exclusion", hidden, flush=True)
        if nested:
            # Use the composited KWin output, never the rootless Xwayland framebuffer.
            frame = ImageGrab.grab(xdisplay=host["DISPLAY"])
            frame.crop((w.x, w.y, w.right, w.bottom)).save(output / (name + ".png"))
        else:
            desktop.screenshot(output / (name + ".png"), w)
        return w

    def click(w, x, y):
        if nested:
            subprocess.run(["xdotool", "mousemove", str(w.x+x), str(w.y+y),
                            "click", "1"], env=host, check=True)
        else:
            desktop.click(w, x, y)

    def wide(w):
        return w.width >= 290 and 260 <= w.height < 400

    def folded(w):
        return abs(w.width - 36) < 3 and abs(w.height - 72) < 3

    try:
        for _ in range(100):
            if (folder / "ready").exists():
                break
            if monitor.poll() is not None:
                raise RuntimeError("Panel capture failed")
            time.sleep(0.1)
        else:
            raise RuntimeError("No baseline panel image")
        mark("baseline")
        time.sleep(1)
        mark("startup")
        peer = connect(file_transfer=file_session)
        get_window(wide)
        time.sleep(2)
        mark("pending")
        w = snapshot("pending", wide)
        mark("accept")
        click(w, w.width - 222, w.height - 26)
        if not peer.accepted.wait(15):
            raise RuntimeError("Peer did not receive login confirmation")
        report["authenticated"] = True
        dock = get_window(folded)
        mark("folded")
        snapshot("folded", folded)
        mark("restore")
        click(dock, 18, 20)
        get_window(wide)
        mark("connected")
        snapshot("connected", wide)
        if file_session:
            fixture = Path("/tmp/banner-panel-test.txt")
            fixture.write_bytes(b"Panel test\n")
            report["fixture_received"] = peer.request_fixture(fixture)
        else:
            peer.chat()
        time.sleep(1.8)
        report["frames_received"] = peer.frames
        if peer.closed.is_set():
            raise RuntimeError("Lost the session before disconnect")
        mark("disconnect")
        peer.close()
        time.sleep(3)
        mark("close")
        w = snapshot("close", wide)
        mark("close-fold")
        click(w, 18, w.height - 116)
        dock = get_window(folded)
        snapshot("close-folded", folded)
        mark("close-restore")
        click(dock, 18, 20)
        get_window(wide)
        snapshot("close-restored", wide)
        time.sleep(1)
        report["completed"] = True
    finally:
        mark("control")
        if system == "Windows":
            subprocess.Popen(["notepad.exe"])
        elif system == "Darwin":
            control = subprocess.Popen([sys.executable, "-c", """
from AppKit import NSApplication, NSWindow, NSImage, NSApplicationActivationPolicyRegular
app = NSApplication.sharedApplication()
app.setActivationPolicy_(NSApplicationActivationPolicyRegular)
app.setApplicationIconImage_(NSImage.imageNamed_("NSColorPanel"))
win = NSWindow.alloc().initWithContentRect_styleMask_backing_defer_(((100,300),(250,140)),1,2,False)
win.setTitle_("Panel control")
win.makeKeyAndOrderFront_(None)
app.activateIgnoringOtherApps_(True)
print("Control activation policy", app.activationPolicy(), flush=True)
app.run()
"""])
            time.sleep(15)
            desktop.taskbar_screenshot(output / "control-snapshot.png")
        else:
            subprocess.Popen(["xmessage", "-geometry", "200x100+40+40", "Panel control"])
        time.sleep(3)
        (folder / "stop").touch()
        if system == "Darwin":
            control.kill()
            control.wait()
        if monitor.wait(15) != 0:
            raise RuntimeError("Panel capture stopped unexpectedly")
        frames = json.loads((folder / "frames.json").read_text())
        (output / "control-last.png").write_bytes((folder / frames[-1][1]).read_bytes())
        summary = {}
        for (t, name), (until, _) in zip(phases, phases[1:] + [(time.monotonic(), "end")]):
            items = [f for f in frames if t <= f[0] < until]
            if not items:
                continue
            peak = max(items, key=lambda f: f[2])
            summary[name] = dict(count=len(items), peak=peak[2], frame=peak[1])
            (output / (name + "-panel.png")).write_bytes((folder / peak[1]).read_bytes())
        origin = phases[0][0]
        for sequence in [frames, phases, native]:
            for entry in sequence:
                entry[0] = round((entry[0] - origin) * 1000)
        report["panel"] = summary
        report["max_gap_ms"] = max((b[0] - a[0] for a, b in zip(frames, frames[1:])), default=0)
        (output / "timeline.json").write_text(json.dumps(frames))
        for file in ["ready", "stop", "frames.json"]:
            (folder / file).unlink(missing_ok=True)
        (output / "taskbar.json").write_text(json.dumps(report, indent=2))
        print("Panel comparison", summary, flush=True)
        print("Native transitions (ms)", native[:20], flush=True)
    if file_session and not report["fixture_received"]:
        raise AssertionError("Peer did not receive the test file")
    if not file_session and not report["frames_received"]:
        raise AssertionError("Peer did not receive video")
    if not all(s[-1] for s in styles):
        raise AssertionError("Taskbar exclusion lost at a stable checkpoint")
    if any(k not in summary for k in ["baseline", "startup", "close", "control"]):
        raise AssertionError("Missing panel samples")
    if summary["control"]["peak"] < 50:
        raise AssertionError("The positive control did not change the panel")
    if any(data["peak"] >= 50 for name, data in summary.items() if name != "control"):
        raise AssertionError("Review the captured taskbar changes")


if __name__ == "__main__":
    capture(Path(sys.argv[1]))
