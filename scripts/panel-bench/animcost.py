"""What do the animations on this page that never end cost, in CPU?

Lists every running animation with an infinite iteration count, then measures
Firefox's CPU with them running and paused, alternating R-P-R-P. Nothing is
reloaded between passes, so the page is its own control: the only difference is
whether those animations advance.

Animations are collected from every shadow root one at a time. A bare
document.getAnimations() returned 0 on a dashboard with two of them running.

Runs against whatever page the kiosk is showing, needs no root and no touch, and
takes about a minute. The animations are set running again at the end.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from marionette import Marionette

WINDOW = 12.0
SETTLE = 2.0
TICKS = os.sysconf("SC_CLK_TCK")

COLLECT = """
const found = new Set();
(function walk(root) {
    if (root.getAnimations) root.getAnimations().forEach(a => found.add(a));
    root.querySelectorAll('*').forEach(e => e.shadowRoot && walk(e.shadowRoot));
})(document);
window.__endless = [...found].filter(a => a.playState === 'running'
    && a.effect && a.effect.getComputedTiming().iterations === Infinity);
return [location.pathname, window.__endless.map(a => {
    const target = a.effect.target;
    const host = target && target.getRootNode().host;
    return (a.animationName || a.constructor.name) + ' on '
        + (host ? host.localName + ' > ' : '') + (target ? target.localName : '?');
})];
"""
PAUSE = "window.__endless.forEach(a => a.pause());"
PLAY = "window.__endless.forEach(a => a.play());"


def firefox_ticks():
    """CPU ticks used so far, per Firefox process. Readable for our own only."""
    ticks = {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            if "firefox" not in os.readlink("/proc/%s/exe" % pid):
                continue
            with open("/proc/%s/stat" % pid) as handle:
                fields = handle.read().rsplit(")", 1)[1].split()
        except OSError:
            continue
        ticks[pid] = int(fields[11]) + int(fields[12])
    return ticks


def machine_ticks():
    with open("/proc/stat") as handle:
        fields = [int(value) for value in handle.readline().split()[1:9]]
    return sum(fields), fields[3] + fields[4]


def measure(label):
    time.sleep(SETTLE)
    before, (total, idle) = firefox_ticks(), machine_ticks()
    started = time.monotonic()
    time.sleep(WINDOW)
    after, (total_after, idle_after) = firefox_ticks(), machine_ticks()
    elapsed = time.monotonic() - started
    used = sum(value - before[pid] for pid, value in after.items() if pid in before)
    print("%-8s firefox %5.1f%% of one core   whole machine %5.1f%%" % (
        label, 100 * used / TICKS / elapsed,
        100 * (1 - (idle_after - idle) / (total_after - total))))


def main():
    client = Marionette()
    try:
        page, endless = client.script(COLLECT)
        print("page:", page)
        print("endless animations running:", len(endless))
        for line in endless:
            print("  ", line)
        if not endless:
            return
        try:
            for _ in range(2):
                client.script(PLAY)
                measure("running")
                client.script(PAUSE)
                measure("paused")
        finally:
            client.script(PLAY)
    finally:
        client.close()


if __name__ == "__main__":
    main()
