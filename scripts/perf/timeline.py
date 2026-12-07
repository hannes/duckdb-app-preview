#!/usr/bin/env python3
"""Reads what the app noted with DUCKDB_APP_TEST_TIMELINE=<file> and says what took how long.

    scripts/perf/timeline.py <file>

Three parts, each only when the file has it:
  - the launch: every note up to the first drawing after DuckDB's prompt has arrived
  - key presses (the test line "!keys <n>"): from the key to the drawing of DuckDB's answer,
    stage by stage, median and 95th percentile
  - lines typed by the test (a query with a large result): how much arrived how fast, how
    much of that time the main thread spent taking it in, how often the window drew, and
    how long the main thread was held up at most; for "!ctrl-c", how long until it was quiet
"""
import sys


def read(path):
    notes = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            time, _, what = line.rstrip("\n").partition("\t")
            notes.append((float(time), what))
    return notes


def stats(values):
    if not values:
        return "-"
    ordered = sorted(values)
    def at(fraction):
        return ordered[min(len(ordered) - 1, int(len(ordered) * fraction))]
    return "median %6.2f  p95 %6.2f  max %6.2f" % (at(0.5), at(0.95), ordered[-1])


def launch(notes):
    print("launch (ms since the process was started)")
    prompt_seen = False
    for time, what in notes:
        if what.startswith(("key ", "line ", "stall")):
            break
        print("  %8.1f  %s" % (time, what))
        if what.startswith("chunk") and what.rstrip('"').endswith("D "):
            prompt_seen = True
        if prompt_seen and what == "drawn":
            break
    print()


def keys(notes):
    rows = []
    index = 0
    while index < len(notes):
        time, what = notes[index]
        if what.startswith("key ") and what != "key ctrl-c":
            stages = {"key": time}
            look = index + 1
            while look < len(notes) and not notes[look][1].startswith(("key ", "line ")):
                t, w = notes[look]
                if w.startswith("chunk") and "chunk" not in stages:
                    stages["chunk"] = t
                    stages["bytes"] = int(w.split()[1])
                elif w == "fed" and "chunk" in stages and "fed" not in stages:
                    stages["fed"] = t
                elif w.startswith("invalidate") and "fed" in stages and "invalidate" not in stages:
                    stages["invalidate"] = t
                elif w == "will-draw" and "invalidate" in stages and "will-draw" not in stages:
                    stages["will-draw"] = t
                elif w == "drawn" and "will-draw" in stages and "drawn" not in stages:
                    stages["drawn"] = t
                look += 1
            if "drawn" in stages:
                rows.append(stages)
        index += 1
    if not rows:
        return
    print("key presses: %d, DuckDB's answer %s bytes" % (len(rows), stats([r["bytes"] for r in rows]).split("  ")[0]))
    for name, first, second in [
        ("key -> DuckDB's answer on the main thread", "key", "chunk"),
        ("taking it in (SwiftTerm's feed)", "chunk", "fed"),
        ("until the view is told to draw", "fed", "invalidate"),
        ("until AppKit draws", "invalidate", "will-draw"),
        ("drawing", "will-draw", "drawn"),
        ("key -> drawn, all of it", "key", "drawn"),
    ]:
        print("  %-44s %s ms" % (name, stats([r[second] - r[first] for r in rows])))
    print()


def lines(notes):
    index = 0
    while index < len(notes):
        time, what = notes[index]
        if what.startswith("line ") or what == "key ctrl-c":
            look = index + 1
            chunks, feeding, draws, stalls, last, begun = 0, 0.0, 0, [], None, None
            first = None
            while look < len(notes) and not notes[look][1].startswith(("key ", "line ")):
                t, w = notes[look]
                if w.startswith("chunk"):
                    chunks += int(w.split()[1])
                    begun = t
                    first = first if first is not None else t
                    last = t
                elif w == "fed" and begun is not None:
                    feeding += t - begun
                    last = t
                elif w == "will-draw":
                    draws += 1
                elif w.startswith("stall"):
                    stalls.append(float(w.split()[1]))
                look += 1
            if last is not None and (chunks > 20000 or what == "key ctrl-c"):
                seconds = (last - time) / 1000
                print("%s" % (what if len(what) < 70 else what[:67] + "..."))
                print("  %d bytes in %.2f s (%.2f MB/s); first after %.1f ms; the main thread took them in for %.0f ms; drew %d times; main thread held up at most %.0f ms (%d times over 10 ms)"
                      % (chunks, seconds, chunks / 1e6 / max(seconds, 1e-6), first - time, feeding, draws, max(stalls) if stalls else 0, len(stalls)))
        index += 1


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    all_notes = read(sys.argv[1])
    launch(all_notes)
    keys(all_notes)
    lines(all_notes)
