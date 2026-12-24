"""Run only on disposable GitHub-hosted desktops, against an unmodified build."""

import argparse
import json
import os
from pathlib import Path
import platform
import secrets
import socket
import subprocess
import time

import psutil

import desktop
from peer import Peer

parser = argparse.ArgumentParser()
parser.add_argument("--app", type=Path, required=True)
parser.add_argument("--output", type=Path, required=True)
args = parser.parse_args()
if os.environ.get("GITHUB_ACTIONS") != "true":
    raise SystemExit("This script writes disposable application settings; run it only in GitHub Actions")
app = args.app.resolve()
output = args.output.resolve()
output.mkdir(parents=True, exist_ok=True)
results = []
password = "Banner-" + secrets.token_urlsafe(24)
peers = []
application_log = Path(os.environ["RUNNER_TEMP"]) / "banner-application.log"


def record(case, status, detail):
    results.append({"case": case, "status": status, "detail": detail})
    print(f"{case}: {status}: {detail}", flush=True)


def stop():
    for peer in peers:
        peer.close()
    peers.clear()
    processes = []
    for proc in psutil.process_iter(["exe"]):
        try:
            if proc.info["exe"] and Path(proc.info["exe"]).resolve() == app:
                processes.append(proc)
                proc.terminate()
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            pass
    _, alive = psutil.wait_procs(processes, timeout=5)
    for proc in alive:
        proc.kill()
    psutil.wait_procs(alive, timeout=3)


def start(banner, approve="click", hide=False):
    stop()
    system = platform.system()
    if system == "Windows":
        config = Path(os.environ["APPDATA"]) / "RustDesk" / "config"
    elif system == "Darwin":
        config = Path.home() / "Library/Preferences/com.carriez.RustDesk"
    else:
        config = Path.home() / ".config/rustdesk"
    config.mkdir(parents=True, exist_ok=True)
    (config / "RustDesk.toml").write_text(f'password = "{password}"\n')
    (config / "RustDesk2.toml").write_text(
        '[options]\n'
        'direct-server = "Y"\n'
        'custom-rendezvous-server = "127.0.0.1"\n'
        'verification-method = "use-permanent-password"\n'
        f'approve-mode = "{approve}"\n'
        f'allow-accept-window-banner = "{"Y" if banner else "N"}"\n'
        f'allow-hide-cm = "{"Y" if hide else "N"}"\n'
    )
    (config / "RustDesk_local.toml").write_text('[options]\nlang = "en"\ntheme = "dark"\n')
    # Application logs stay on the disposable VM; they can contain generated IDs.
    with application_log.open("w") as log_file:
        subprocess.Popen([str(app), "--server"], stdout=log_file, stderr=log_file)
    end = time.monotonic() + 30
    while time.monotonic() < end:
        try:
            with socket.create_connection(("127.0.0.1", 21118), timeout=1):
                return
        except OSError:
            time.sleep(0.2)
    raise RuntimeError("Controlled application did not open its direct listener")


def connect(auth=False, file_transfer=False):
    peer = Peer(password if auth else None, file_transfer)
    peers.append(peer)
    return peer


def folded(window):
    return abs(window.width / window.scale - 36) < 3 and abs(window.height / window.scale - 72) < 3


def expanded(window):
    return abs(window.width / window.scale - 336) < 3


def close_enough(a, b, tolerance=2):
    return all(abs(x - y) <= tolerance for x, y in zip(a, b))


def check(case, condition, detail):
    record(case, "pass" if condition else "fail", detail)
    return condition


def shot(name, window):
    desktop.screenshot(output / f"{name}.png", window)


def banner_pending():
    start(True)
    peer = connect()
    first = desktop.wait_window()
    shot("banner-first-visible", first)
    time.sleep(0.6)
    window = desktop.wait_window(expanded)
    area = desktop.workarea()
    anchored = close_enough([window.right, window.bottom], [area[0] + area[2], area[1] + area[3]])
    check("B01-placement", anchored and expanded(first),
          f"first observed={first.rect}; settled={window.rect}; workarea={area}")
    check("B02-expanded-style", desktop.taskbar_hidden(window), "Native taskbar exclusion flag while expanded; not a taskbar UI assertion")
    time.sleep(4)
    check("B07-pending", any(expanded(w) for w in desktop.windows()), "Pending approval remains visible after four seconds")
    shot("banner-pending", window)
    desktop.taskbar_screenshot(output / "taskbar-expanded.png")
    baseline = window.rect
    cycles = []
    for cycle in range(30):
        desktop.toggle(window)
        dock = desktop.wait_window(folded, timeout=5)
        if cycle == 0:
            check("B02-folded-style", desktop.taskbar_hidden(dock), "Native taskbar exclusion flag while folded; not a taskbar UI assertion")
            shot("banner-folded", dock)
            desktop.taskbar_screenshot(output / "taskbar-folded.png")
        desktop.toggle(dock)
        window = desktop.wait_window(expanded, timeout=5)
        cycles.append(window.rect)
    check("B03-pending", all(close_enough(rect, baseline, 1) for rect in cycles),
          {"cycles": 30, "baseline": baseline, "restored": cycles})
    record("B09-pending", "pass", "Manual folding and restoring work before Accept")

    before = window.rect
    desktop.drag(window, -80, -60)
    window = desktop.wait_window(expanded)
    # Flutter consumes the initial drag threshold before starting the native move.
    check("B05", 30 < before[0] - window.x <= 84 and 20 < before[1] - window.y <= 64,
          f"Native title drag: before={before}, after={window.rect}")
    shot("banner-dragged", window)
    desktop.toggle(window)
    dock = desktop.wait_window(folded)
    desktop.toggle(dock)
    window = desktop.wait_window(expanded)
    clicked_at = time.monotonic()
    desktop.click(window, 110, window.height / window.scale - 26)
    dock = desktop.wait_window(folded, timeout=5)
    fold_latency = time.monotonic() - clicked_at
    if not peer.accepted.wait(15):
        shot("accept-not-completed", desktop.wait_window())
        raise AssertionError("Native Accept click did not produce a successful protocol login")
    check("B08-manual", fold_latency < 2,
          f"Native Accept completed protocol login; fold latency={fold_latency:.3f}s")
    desktop.toggle(dock)
    window = desktop.wait_window(expanded)
    shot("banner-connected", window)
    baseline = window.rect
    cycles = []
    for _ in range(30):
        desktop.toggle(window)
        dock = desktop.wait_window(folded, timeout=5)
        desktop.toggle(dock)
        window = desktop.wait_window(expanded, timeout=5)
        cycles.append(window.rect)
    check("B03-connected", not peer.closed.is_set() and all(close_enough(rect, baseline, 1) for rect in cycles),
          {"cycles": 30, "baseline": baseline, "restored": cycles})
    before = [window.right, window.bottom]
    peer.chat()
    chat = desktop.wait_window(lambda w: w.width / w.scale > 700)
    check("B10-chat", close_enough([chat.right, chat.bottom], before),
          f"Incoming chat opened a side panel: before anchor={before}, after={chat.rect}")
    shot("banner-chat", chat)
    check("B14-stream", peer.frames > 0, f"Received {peer.frames} real video frames; decoding/input/clipboard not asserted")
    peer.close()
    peers.remove(peer)
    time.sleep(3)
    remaining = desktop.windows()
    if remaining:
        shot("banner-after-peer-disconnect", remaining[0])
        desktop.toggle(remaining[0])
        dock = desktop.wait_window(folded)
        desktop.toggle(dock)
        restored = desktop.wait_window(lambda w: w.width / w.scale > 300)
        check("B09-disconnected", close_enough(restored.rect, remaining[0].rect, 1),
              "A retained disconnected tab still folds and restores without moving")
    record("B15-peer-disconnect", "observed", "Transport closed; screenshot records any retained CM tab for status review")


def banner_password():
    start(True, "password")
    peer = connect(auth=True)
    first = desktop.wait_window()
    first_seen_at = time.monotonic()
    window = desktop.wait_window(folded, timeout=10)
    fold_delay = time.monotonic() - first_seen_at
    if not peer.accepted.wait(15):
        raise AssertionError("Permanent-password login failed")
    check("B08-password", expanded(first) and 1 <= fold_delay <= 7,
          f"Password login succeeded; first bounds={first.rect}; automatic fold delay={fold_delay:.3f}s")
    desktop.toggle(window)
    window = desktop.wait_window(expanded)
    shot("banner-password", window)
    desktop.toggle(window)
    window = desktop.wait_window(folded)
    if not desktop.focus_other_application():
        raise RuntimeError("Could not move native keyboard focus to another application")
    desktop.toggle(window)
    time.sleep(1)
    first_click = check("B04-inactive-click", any(expanded(w) for w in desktop.windows()), "One native icon click after another application had keyboard focus")
    if not first_click:
        remaining = desktop.wait_window()
        shot("inactive-first-click", remaining)
        desktop.toggle(remaining)
        time.sleep(1)
        record("B04-second-click", "observed", {"restored": any(expanded(w) for w in desktop.windows())})
        shot("inactive-second-click", desktop.wait_window())


def ordinary():
    start(False)
    peer = connect()
    window = desktop.wait_window()
    time.sleep(0.5)
    window = desktop.wait_window()
    area = desktop.workarea()
    check("B18-size", close_enough([window.width / window.scale, window.height / window.scale], [300, 490], 5),
          f"Ordinary pending CM bounds={window.rect}, scale={window.scale}")
    check("B18-placement", abs(window.right - area[0] - area[2]) < 5 and abs(window.y - area[1]) < 5,
          f"Ordinary CM retains top-right placement; workarea={area}")
    shot("ordinary-pending", window)
    desktop.click(window, 80, window.height / window.scale - 26)
    if not peer.accepted.wait(15):
        raise AssertionError("Ordinary Accept click did not complete login")
    end = time.monotonic() + 5
    remaining = desktop.windows()
    while remaining and time.monotonic() < end:
        time.sleep(0.1)
        remaining = desktop.windows()
    check("B18-minimize", not remaining, "Ordinary Accept minimizes the native CM instead of folding it")
    if remaining:
        shot("ordinary-after-accept", remaining[0])


def hide_ineligible():
    start(True, "password", hide=True)
    peer = connect(auth=True)
    if not peer.accepted.wait(15):
        raise AssertionError("Stock-client hide-option login failed")
    time.sleep(5)
    window = desktop.wait_window(folded)
    check("H07", folded(window), "Stock non-Pro client remains visible with allow-hide-cm=Y; this is NOT positive hiding coverage")
    shot("stock-hide-option", window)


if os.environ.get("TASKBAR"):
    import taskbar
    try:
        taskbar.exercise(start, connect, output)
    finally:
        stop()
    raise SystemExit(0)

try:
    for name, scenario in [("banner-pending", banner_pending), ("banner-password", banner_password),
                           ("ordinary", ordinary), ("hide-ineligible", hide_ineligible)]:
        try:
            scenario()
        except Exception as error:
            record(name, "blocked", str(error))
            log_text = application_log.read_text(errors="replace") if application_log.exists() else ""
            print("Application diagnostic categories:", [phrase for phrase in (
                "GL context", "libGL error", "libEGL warning", "Failed to create",
                "Unable to initialize", "Unhandled Exception", "Failed to load",
                "Permission denied", "Failed to connect to connection manager")
                if phrase in log_text], flush=True)
            if platform.system() == "Darwin":
                import Quartz
                cm = desktop.cm_pids()
                native = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionAll, 0)
                print("CM diagnostics:", {"processes": len(cm), "windows": [
                    {key: w.get(key) for key in ("kCGWindowLayer", "kCGWindowAlpha", "kCGWindowBounds", "kCGWindowIsOnscreen")}
                    for w in native if w.get("kCGWindowOwnerPID") in cm]}, flush=True)
                print("Native input authorized:", bool(Quartz.CGPreflightPostEventAccess()), flush=True)
                print("Screen capture authorized:", bool(Quartz.CGPreflightScreenCaptureAccess()), flush=True)
            try:
                visible = desktop.windows()
                if visible:
                    shot(name + "-blocked", visible[0])
            except Exception:
                pass
        finally:
            stop()
finally:
    report = {
        "source_commit": os.environ.get("BUILD_SHA"),
        "test_commit": os.environ.get("GITHUB_SHA"),
        "runner_image": os.environ.get("ImageOS"),
        "runner_image_version": os.environ.get("ImageVersion"),
        "system": platform.platform(), "results": results,
        "not_covered": ["physical multi-monitor and mixed DPI", "real UAC prompt",
                        "positive allow-hide-cm in an eligible build", "native Wayland without XWayland",
                        "official controlling-client video rendering", "file contents and remote input",
                        "option changes in an existing process", "voice call and tab overflow",
                        "full light/dark theme matrix"],
    }
    (output / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    lines = ["## Native accept-window checks", "", "| Case | Result |", "| --- | --- |"]
    lines += [f"| {r['case']} | {r['status']} |" for r in results]
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write("\n".join(lines) + "\n")
raise SystemExit(any(r["status"] in ("fail", "blocked") for r in results))
