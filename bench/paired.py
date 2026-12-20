"""Run the same scripts against two local builds, one fresh BEAM at a time."""

import csv
import hashlib
import json
import platform
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SERIES = {
    "sync": (["left_size", "right_size", "layout", "mode"], ["median_us", "p95_us", "median_reductions", "allocated_words", "record_bytes", "token_bytes"]),
    "boundary": (["left", "right", "operation"], ["median_us", "p95_us", "reds", "batch_us", "no_gc_us"]),
    "cost": (["mode", "operation", "n"], ["median_us", "p95_us", "reds", "allocated_words", "shared_words", "flat_words", "bytes"]),
    "compare": (["operation", "mode"], ["median_us", "p95_us", "reds", "record_bytes", "token_bytes"]),
}


def schedule():
    # Cross both build orders with all four combinations of two case switches.
    for i, case in enumerate((1, 4, 2, 3, 4, 1, 3, 2)):
        yield case, ("after", "before") if i % 2 else ("before", "after")


def measure(base, out):
    out.mkdir(parents=True)
    builds = {"before": base.resolve(), "after": ROOT}
    if base.resolve() == ROOT:
        raise ValueError("Provide a separate working-tree copy")
    metadata = {"schedule": list(schedule()), "platform": platform.platform(), "elixir": subprocess.check_output(["elixir", "--version"], text=True)}
    for label, root in builds.items():
        paths = list((root / "lib").rglob("*.ex")) + list((ROOT / "bench").glob("*.exs"))
        metadata[label] = {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
        subprocess.run(["mix", "compile", "--warnings-as-errors"], cwd=root, check=True)
    (out / "metadata.json").write_text(json.dumps(metadata, indent=2))
    for name in SERIES:
        for run, (case, order) in enumerate(schedule(), 1):
            for version in order:
                file = out / f"{name}-{version}-{run}.txt"
                beams = builds[version] / "_build/dev/lib/ditcset/ebin"
                print(file.name, flush=True)
                with file.open("w") as handle:
                    subprocess.run(["elixir", "-pa", str(beams), str(ROOT / "bench" / f"{name}.exs"),
                                    str(case)], check=True, stdout=handle)


def samples(path, name, keys, metrics):
    lines = path.read_text().splitlines()
    if name == "compare":
        return [dict(zip(keys + metrics, [s.strip() for s in line.split("|")[1:-1]]))
                for line in lines if " | exact | " in line or " | sparse | " in line]
    return list(csv.DictReader(lines))


def median(values, count):
    if len(values) != count:
        raise ValueError(f"Expected {count} independent VM runs")
    if all(value in ("limit", "") for value in values):
        return values[0]
    return round(statistics.median(map(float, values)), 4)


def check_cases(keys, expected):
    unique = set(keys)
    if not unique or len(keys) != len(unique):
        raise ValueError("Empty VM output or duplicate case")
    if expected is not None and unique != expected:
        raise ValueError(f"Changed VM case set: {unique ^ expected}")
    return unique


def summarize(out):
    metadata = json.loads((out / "metadata.json").read_text())
    count = len(metadata["schedule"]) if "schedule" in metadata else 7
    for name, (keys, metrics) in SERIES.items():
        rows = {}
        expected = None
        for version in ["before", "after"]:
            for run in range(1, count + 1):
                records = samples(out / f"{name}-{version}-{run}.txt", name, keys, metrics)
                expected = check_cases([tuple(row[k] for k in keys) for row in records], expected)
                for record in records:
                    key = tuple(record[k] for k in keys)
                    rows.setdefault(key, {}).setdefault(version, []).append(record)
        with (out / f"{name}.csv").open("w") as handle:
            writer = csv.writer(handle)
            writer.writerow(keys + [f"{m}_{suffix}" for m in metrics for suffix in ["before", "after", "pct"]])
            for key, versions in rows.items():
                row = list(key)
                for metric in metrics:
                    a, b = [median([r[metric] for r in versions[v]], count) if v in versions else ""
                            for v in ["before", "after"]]
                    pct = round(100 * (b / a - 1), 2) if isinstance(a, float) and a and isinstance(b, float) else ""
                    row.extend([a, b, pct])
                writer.writerow(row)


if __name__ == "__main__":
    _, baseline, destination = sys.argv
    output = Path(destination)
    if baseline != "--summarize":
        measure(Path(baseline), output)
    summarize(output)
