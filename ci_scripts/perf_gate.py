#!/usr/bin/env python3
"""Judge KDBX benchmark results against docs/performance-budgets.json.

run_perf_gate.sh builds and runs the benchmark and calls this; run it directly
only for `self-test`.

  check   exit 0 when every tracked phase is within its absolute budget and,
          on a machine class with a stored baseline, within the regression
          limit of that baseline; exit 1 otherwise. Several --report files
          (attempts of one gate run) are judged on each phase's fastest median,
          so only a slowdown that reproduces fails.
  record  store the reports as the baseline for this machine class.
  settings  print the benchmark arguments the budgets were measured with.
"""

from __future__ import annotations
import argparse, json, re, sys
from pathlib import Path

EXIT_FAIL, EXIT_ERROR = 1, 2


class GateError(Exception):
    pass


def load_json(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise GateError(f"cannot read {path}: {error}") from error
    if not isinstance(value, dict):
        raise GateError(f"{path} is not a JSON object")
    return value


def machine_class(report: dict) -> str:
    # Memory size does not change these timings; the CPU and its core layout do.
    machine = report.get("machine")
    if not isinstance(machine, str) or not machine:
        raise GateError("benchmark report has no machine description")
    return re.sub(r",\s*\d+ GiB$", "", machine)


def phase_medians(report: dict) -> dict[str, float]:
    medians: dict[str, float] = {}
    for database in report.get("databases", []):
        for phase in database.get("open", []) + database.get("save", []):
            medians[f"{database['id']}/{phase['id']}"] = float(phase["medianMs"])
    for kdf in report.get("kdf", []):
        if str(kdf.get("label", "")).startswith("Argon2id 64 MiB"):
            medians["kdf.balanced"] = float(kdf["medianMs"])
    return medians


def combined(reports: list[dict]) -> tuple[str, dict[str, float]]:
    if not reports:
        raise GateError("no benchmark report")
    classes = {machine_class(report) for report in reports}
    if len(classes) != 1:
        raise GateError(f"reports come from different machines: {sorted(classes)}")
    fastest: dict[str, float] = {}
    for report in reports:
        for key, value in phase_medians(report).items():
            fastest[key] = min(value, fastest.get(key, value))
    return classes.pop(), fastest


def validate_budgets(budgets: dict) -> None:
    if budgets.get("schemaVersion") != 1:
        raise GateError("budgets schemaVersion must be 1")
    limit, floor = budgets.get("regressionLimit"), budgets.get("noiseFloorMs")
    if not isinstance(limit, (int, float)) or not 0 < limit < 5:
        raise GateError("budgets regressionLimit must be a fraction such as 0.25")
    if not isinstance(floor, (int, float)) or floor < 0:
        raise GateError("budgets noiseFloorMs must be a non-negative number")
    phases = budgets.get("phases")
    if not isinstance(phases, dict) or not phases:
        raise GateError("budgets list no tracked phases")
    for key, phase in phases.items():
        if not isinstance(phase, dict) or not isinstance(phase.get("absoluteBudgetMs"), (int, float)) or phase["absoluteBudgetMs"] <= 0:
            raise GateError(f"tracked phase {key} needs a positive absoluteBudgetMs")
    if not isinstance(budgets.get("baselines"), list):
        raise GateError("budgets baselines must be a list")
    benchmark = budgets.get("benchmark")
    if not isinstance(benchmark, dict) or not all(isinstance(benchmark.get(k), str) for k in ("sizes", "cipher")) or not isinstance(benchmark.get("runs"), int):
        raise GateError("budgets benchmark needs sizes, runs and cipher")


def baseline_for(budgets: dict, klass: str) -> dict | None:
    matches = [b for b in budgets["baselines"] if isinstance(b, dict) and b.get("machineClass") == klass]
    if len(matches) > 1:
        raise GateError(f"more than one baseline for {klass}")
    return matches[0] if matches else None


def fmt(ms: float | None) -> str:
    if ms is None:
        return "-"
    return f"{ms:.0f}" if ms >= 100 else f"{ms:.1f}" if ms >= 10 else f"{ms:.2f}"


def check(budgets: dict, reports: list[dict], context: dict[str, str]) -> tuple[bool, str]:
    validate_budgets(budgets)
    klass, measured = combined(reports)
    baseline = baseline_for(budgets, klass)
    limit, floor = float(budgets["regressionLimit"]), float(budgets["noiseFloorMs"])
    rows, failures = [], []
    for key, phase in budgets["phases"].items():
        now = measured.get(key)
        budget = float(phase["absoluteBudgetMs"])
        base = None
        if baseline is not None:
            base = baseline.get("medianMs", {}).get(key)
            if not isinstance(base, (int, float)):
                raise GateError(f"the {klass} baseline has no {key}; record it again")
        problems = []
        if now is None:
            problems.append("not measured")
        else:
            if now > budget:
                problems.append(f"over the {fmt(budget)} ms budget")
            if base is not None and now > base * (1 + limit) and now - base > floor:
                problems.append(f"{(now / base - 1) * 100:+.0f}% vs baseline")
        change = f"{(now / base - 1) * 100:+.0f}%" if now is not None and base else "-"
        verdict = "FAIL: " + "; ".join(problems) if problems else "ok"
        if problems:
            failures.append(f"{key}: {'; '.join(problems)}")
        rows.append(f"| {phase.get('label', key)} | `{key}` | {fmt(budget)} | {fmt(base)} | {fmt(now)} | {change} | {verdict} |")
    passed = not failures
    lines = [
        "## Performance gate",
        "",
        f"- Verdict: **{'passed' if passed else 'failed'}**",
        f"- Machine class: {klass}",
        (f"- Baseline: {baseline.get('commit', '?')} recorded {baseline.get('date', '?')}; a phase fails when it is more than "
         f"{limit * 100:.0f}% (and {fmt(floor)} ms) slower than the baseline or over its absolute budget"
         if baseline is not None else
         "- Baseline: none for this machine class, so only the absolute budgets are enforced"),
    ]
    lines += [f"- {name}: {value}" for name, value in context.items() if value]
    lines += [
        f"- Attempts: {len(reports)} (each phase judged on its fastest median)",
        "",
        "| phase | id | budget ms | baseline ms | now ms | change | verdict |",
        "|---|---|---:|---:|---:|---:|---|",
        *rows,
        "",
    ]
    if failures:
        lines += ["Failures:", "", *[f"- {failure}" for failure in failures], ""]
    return passed, "\n".join(lines)


def record(budgets: dict, reports: list[dict], commit: str, date: str) -> dict:
    validate_budgets(budgets)
    klass, measured = combined(reports)
    missing = [key for key in budgets["phases"] if key not in measured]
    if missing:
        raise GateError(f"cannot record a baseline without {', '.join(missing)}")
    over = [key for key in budgets["phases"] if measured[key] > budgets["phases"][key]["absoluteBudgetMs"]]
    if over:
        raise GateError(f"refusing to record a baseline over the absolute budget: {', '.join(over)}")
    entry = {
        "machineClass": klass,
        "machine": reports[0]["machine"],
        "os": reports[0].get("os", "?"),
        "commit": commit,
        "date": date,
        "medianMs": {key: round(measured[key], 2) for key in budgets["phases"]},
    }
    budgets["baselines"] = [b for b in budgets["baselines"] if b.get("machineClass") != klass] + [entry]
    budgets["baselines"].sort(key=lambda b: b["machineClass"])
    return budgets


def write_budgets(path: Path, budgets: dict) -> None:
    path.write_text(json.dumps(budgets, indent=2) + "\n", encoding="utf-8")


def self_test() -> None:
    def report(machine: str, scale: float = 1.0, drop: str | None = None) -> dict:
        phases = {"open.total": 800.0, "save.total": 280.0, "open.hmac": 1.0}
        return {
            "machine": machine, "os": "fixture",
            "kdf": [{"label": "Argon2id 64 MiB x10 p4 (new-database Balanced preset)", "medianMs": 80 * scale}],
            "databases": [{"id": "10000", "open": [{"id": k, "medianMs": v * scale} for k, v in phases.items() if k.startswith("open") and k != drop],
                           "save": [{"id": k, "medianMs": v * scale} for k, v in phases.items() if k.startswith("save") and k != drop]}],
        }

    def budgets() -> dict:
        return {
            "schemaVersion": 1, "regressionLimit": 0.25, "noiseFloorMs": 2,
            "benchmark": {"sizes": "10000", "runs": 5, "cipher": "aes"},
            "phases": {"10000/open.total": {"absoluteBudgetMs": 3200}, "10000/save.total": {"absoluteBudgetMs": 1200},
                       "10000/open.hmac": {"absoluteBudgetMs": 10}, "kdf.balanced": {"absoluteBudgetMs": 400}},
            "baselines": [],
        }

    def expect(name: str, value: bool, wanted: bool) -> None:
        if value != wanted:
            raise GateError(f"self-test: {name} gave {value}, expected {wanted}")

    known = "Apple M4, 10 cores (4P+6E), 24 GiB"
    b = record(budgets(), [report(known)], "fixture", "2026-01-01")
    expect("baseline ignores memory size", baseline_for(b, "Apple M4, 10 cores (4P+6E)") is not None, True)
    expect("same speed", check(b, [report(known)], {})[0], True)
    expect("20% slower", check(b, [report(known, 1.2)], {})[0], True)
    expect("30% slower", check(b, [report(known, 1.3)], {})[0], False)
    expect("30% slower once, then normal", check(b, [report(known, 1.3), report(known)], {})[0], True)
    # 1 ms -> 2.5 ms is +150% but under the 2 ms noise floor.
    small = report(known)
    small["databases"][0]["open"][1]["medianMs"] = 2.5
    expect("sub-floor jitter", check(b, [small], {})[0], True)
    expect("same class, other memory", check(b, [report("Apple M4, 10 cores (4P+6E), 16 GiB", 1.3)], {})[0], False)
    expect("unknown machine, 3x slower", check(b, [report("Fixture VM, 3 cores (0P+0E), 7 GiB", 3.0)], {})[0], True)
    expect("unknown machine, over budget", check(b, [report("Fixture VM, 3 cores (0P+0E), 7 GiB", 5.0)], {})[0], False)
    expect("missing phase fails closed", check(b, [report(known, drop="save.total")], {})[0], False)
    passed, summary = check(b, [report(known, 1.3)], {"Commit": "abc"})
    expect("summary names the regression", "+30% vs baseline" in summary and "Commit: abc" in summary, True)
    for name, mutate in (("bad schema", lambda x: x.update(schemaVersion=2)), ("no phases", lambda x: x.update(phases={})),
                         ("bad limit", lambda x: x.update(regressionLimit="25%"))):
        broken = budgets(); mutate(broken)
        try:
            check(broken, [report(known)], {})
        except GateError:
            pass
        else:
            raise GateError(f"self-test: accepted {name}")
    for name, reports in (("mixed machines", [report(known), report("Other, 1 cores (1P+0E), 8 GiB")]), ("no reports", [])):
        try:
            check(b, reports, {})
        except GateError:
            pass
        else:
            raise GateError(f"self-test: accepted {name}")
    try:
        record(budgets(), [report(known, 5.0)], "fixture", "2026-01-01")
    except GateError:
        pass
    else:
        raise GateError("self-test: recorded a baseline over budget")
    rerecorded = record(b, [report(known, 0.5)], "fixture2", "2026-01-02")
    expect("re-record replaces the class baseline", len(rerecorded["baselines"]) == 1 and rerecorded["baselines"][0]["commit"] == "fixture2", True)
    print("self-test: pass, regression, retry, noise floor, machine class, unknown machine, fail-closed, and record checks passed")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("check", "record", "settings"):
        item = sub.add_parser(name)
        item.add_argument("--budgets", required=True, type=Path)
        if name != "settings":
            item.add_argument("--report", action="append", default=[], type=Path)
        if name == "check":
            item.add_argument("--summary", type=Path)
            item.add_argument("--context", action="append", default=[], help="NAME=VALUE line for the summary")
        if name == "record":
            item.add_argument("--commit", required=True)
            item.add_argument("--date", required=True)
    sub.add_parser("self-test")
    args = parser.parse_args()
    try:
        if args.command == "self-test":
            self_test()
            return 0
        budgets = load_json(args.budgets)
        if args.command == "settings":
            validate_budgets(budgets)
            bench = budgets["benchmark"]
            print(f"--sizes {bench['sizes']} --runs {bench['runs']} --cipher {bench['cipher']}")
            return 0
        reports = [load_json(path) for path in args.report]
        if args.command == "record":
            write_budgets(args.budgets, record(budgets, reports, args.commit, args.date))
            print(f"recorded the {machine_class(reports[0])} baseline in {args.budgets}")
            return 0
        context = dict(item.split("=", 1) for item in args.context)
        passed, summary = check(budgets, reports, context)
        print(summary)
        if args.summary:
            args.summary.write_text(summary, encoding="utf-8")
        return 0 if passed else EXIT_FAIL
    except (GateError, KeyError, TypeError, ValueError) as error:
        print(f"perf_gate: {error}", file=sys.stderr)
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
