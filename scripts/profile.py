#!/usr/bin/env python3
"""Summarizes an Instruments recording of jig.

  profile.py spans TRACE              each signpost span and its text: count, total, p50, p95, max
  profile.py frames TRACE [MS]        the TUI frames over MS (default 8), and the spans in the worst five
  profile.py samples TRACE [N]        the N functions with the most samples
  profile.py callers TRACE NAME...    who calls each function whose name holds NAME
  profile.py children TRACE NAME      what each function whose name holds NAME spends its samples in

The samples are those of the processes named jig. Set JIG_PIDS to a list of process IDs, such as
"123,124", to keep only those processes.
"""
import collections, os, subprocess, sys, xml.etree.ElementTree as ET

PIDS = {p for p in os.environ.get("JIG_PIDS", "").split(",") if p}


def export(trace, xpath):
    out = subprocess.run(["xcrun", "xctrace", "export", "--input", trace, "--xpath", xpath], check=True, capture_output=True).stdout
    return ET.fromstring(out)


def rows(root):
    """Yields each row as a map from column to cell, with references resolved."""
    cols = [c.findtext("mnemonic") for c in root.iter("col")]
    ids = {}

    def resolve(e):
        if "id" in e.attrib:
            ids[e.attrib["id"]] = e
        for child in e:
            resolve(child)
        return ids.get(e.attrib["ref"], e) if "ref" in e.attrib else e

    for row in root.iter("row"):
        yield {col: resolve(cell) for col, cell in zip(cols, list(row))}, ids


def signposts(trace):
    """Returns each ended span as (name, begin ns, end ns, process), and each mark's messages by name."""
    # Each instrument that records signposts has its own copy of the table.
    root = export(trace, '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost" and @category="PointsOfInterest"]').find("node")
    begun, done, marks = {}, [], collections.defaultdict(list)
    for cells, _ in rows(root):
        if cells["name"].tag == "sentinel":
            continue
        kind, name = cells["event-type"].attrib.get("fmt"), cells["name"].attrib.get("fmt")
        at, process = int(cells["time"].text), cells["process"].attrib.get("fmt")
        ident = (process, cells["identifier"].text)
        if kind == "Begin":
            message = cells.get("message")
            text = message.attrib.get("fmt") if message is not None and message.tag != "sentinel" else None
            begun[ident] = (f"{name} {text}" if text else name, at)
        elif kind == "End" and ident in begun:
            name, start = begun.pop(ident)
            done.append((name, start, at, process))
        elif kind == "Event":
            message = cells.get("message")
            marks[name].append(message.attrib.get("fmt") if message is not None and message.tag != "sentinel" else "")
    return done, marks


def spans(trace):
    done, marks = signposts(trace)
    took_by_name = collections.defaultdict(list)
    for name, start, end, _ in done:
        took_by_name[name].append(end - start)
    width = max([24, *map(len, took_by_name), *map(len, marks)])
    print(f"{'span':{width}} {'count':>7} {'total ms':>10} {'p50 ms':>9} {'p95 ms':>9} {'max ms':>9}")
    for name, took in sorted(took_by_name.items(), key=lambda kv: -sum(kv[1])):
        took.sort()
        ms = lambda ns: f"{ns / 1e6:9.3f}"
        print(f"{name:{width}} {len(took):7d} {sum(took) / 1e6:10.3f} {ms(took[len(took) // 2])} {ms(took[int(len(took) * 0.95)])} {ms(took[-1])}")
    for name, values in sorted(marks.items()):
        shown = ", ".join(v for v in values[:5] if v)
        print(f"{name:{width}} {len(values):7d} marks {shown}")


def slow_frames(done, budget_ns, worst=5):
    """Returns the frame count and the slowest frames over the budget, each with the spans inside it."""
    frames = [(start, end, process) for name, start, end, process in done if name == "tui.frame"]
    slow = sorted((f for f in frames if f[1] - f[0] > budget_ns), key=lambda f: f[0] - f[1])
    result = []
    for start, end, process in slow[:worst]:
        inside = collections.defaultdict(int)
        for name, s, e, p in done:
            if name != "tui.frame" and p == process and start <= s and e <= end:
                inside[name] += e - s
        result.append((end - start, sorted(inside.items(), key=lambda kv: -kv[1])))
    return len(frames), len(slow), result


def frames(trace, budget_ms):
    done, _ = signposts(trace)
    total, over, worst = slow_frames(done, budget_ms * 1e6)
    print(f"{total} frames, {over} over {budget_ms:g} ms")
    for took, inside in worst:
        parts = ", ".join(f"{name} {ns / 1e6:.3f}" for name, ns in inside)
        print(f"{took / 1e6:9.3f} ms  {parts}")


def stacks(trace, processes=None):
    """Each sample of a jig process as its frames, innermost first."""
    root = export(trace, '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]')
    for cells, ids in rows(root):
        process = cells.get("process")
        name = process.attrib.get("fmt", "") if process is not None else "jig"
        backtrace = cells.get("stack") or cells.get("backtrace")
        if backtrace is None or not name.startswith("jig"):
            continue
        if PIDS and name.rsplit("(", 1)[-1].rstrip(")") not in PIDS:
            continue
        if processes is not None:
            processes[name] += 1
        yield [(ids.get(f.attrib["ref"], f) if "ref" in f.attrib else f).attrib.get("name", "?") for f in backtrace.iter("frame")]


def samples(trace, top):
    own, under, count, processes = collections.Counter(), collections.Counter(), 0, collections.Counter()
    for frames in stacks(trace, processes):
        count += 1
        if frames:
            own[frames[0]] += 1
        under.update(set(frames))
    print(f"{count} samples")
    for name, n in processes.most_common():
        print(f"{n:6d} {name}")
    for title, counter in (("in the function itself", own), ("in the function or below it", under)):
        print(f"-- {title}")
        for name, n in counter.most_common(top):
            print(f"{n:6d} {name[:120]}")


def callers(trace, names):
    all_stacks = list(stacks(trace))
    for wanted in names:
        found = collections.Counter()
        for frames in all_stacks:
            for at, name in enumerate(frames):
                if wanted in name:
                    found[" < ".join(frames[at + 1 : at + 4])] += 1
                    break
        print(f"== {wanted}: {sum(found.values())} samples")
        for chain, n in found.most_common(8):
            print(f"{n:6d}  {chain[:160]}")


def children(trace, wanted):
    found, total = collections.Counter(), 0
    for frames in stacks(trace):
        for at in range(len(frames) - 1, -1, -1):
            if wanted in frames[at]:
                total += 1
                found[frames[at - 1] if at > 0 else "(itself)"] += 1
                break
    print(f"== {wanted}: {total} samples")
    for name, n in found.most_common(15):
        print(f"{n:6d}  {name[:140]}")


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    command, trace = sys.argv[1], sys.argv[2]
    if command == "spans":
        spans(trace)
    elif command == "frames":
        frames(trace, float(sys.argv[3]) if len(sys.argv) > 3 else 8)
    elif command == "samples":
        samples(trace, int(sys.argv[3]) if len(sys.argv) > 3 else 25)
    elif command == "callers":
        callers(trace, sys.argv[3:])
    elif command == "children":
        children(trace, sys.argv[3])
    else:
        sys.exit(__doc__)
