#!/usr/bin/env bash
# =============================================================================
# Aggregate the per-case kcov reports of the binary installer tests.
#
#   tests/binary/coverage.sh [--min <percent>] [--min-raw <percent>]
#                            [--uncovered <script>] [--json <file>]
#
# Coverage is computed from every cobertura.xml kcov produced during the run
# (one kcov output directory per case). Files are keyed by their path below
# binary/, and hits of the same line are merged with max(), so a line covered by
# any case counts as covered.
#
# Two numbers are reported per script:
#   raw        every line kcov attributes to the file;
#   reachable  the same, minus the bodies of here-documents. kcov counts the
#              embedded Python of these installers as executable lines, but bash
#              never executes them and kcov cannot trace them, so they can never
#              be covered by a bash test. --min gates on the reachable number,
#              --min-raw on the raw one.
# =============================================================================
set -uo pipefail

BINARY_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${OPENAN_REPO_ROOT:-$(cd "${BINARY_TEST_DIR}/../.." && pwd)}"
WORK_ROOT="${OPENAN_BINARY_TEST_WORK:-${TMPDIR:-/tmp}/openan-binary-tests}"
COV_ROOT="${WORK_ROOT}/coverage"

MIN_PERCENT=""
MIN_RAW_PERCENT=""
UNCOVERED=""
JSON_OUT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --min) MIN_PERCENT="${2:-}"; shift 2 ;;
        --min-raw) MIN_RAW_PERCENT="${2:-}"; shift 2 ;;
        --uncovered) UNCOVERED="${2:-}"; shift 2 ;;
        --json) JSON_OUT="${2:-}"; shift 2 ;;
        -h|--help)
            sed -n '2,20p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ ! -d "${COV_ROOT}" ]; then
    echo "[ERROR] No coverage data in ${COV_ROOT}; run tests/binary/run.sh first." >&2
    exit 2
fi

python3 - "${COV_ROOT}" "${REPO_ROOT}" "${MIN_PERCENT}" "${MIN_RAW_PERCENT}" "${UNCOVERED}" "${JSON_OUT}" <<'PY'
import glob
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

cov_root, repo_root, min_percent, min_raw_percent, uncovered, json_out = sys.argv[1:7]

HEREDOC_START = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")


def heredoc_body_lines(path):
    """Line numbers that belong to the body of a terminated here-document."""
    try:
        with open(path, encoding="utf-8", errors="replace") as stream:
            source = stream.read().splitlines()
    except OSError:
        return set()
    pending = []
    bodies = set()
    for number, line in enumerate(source, start=1):
        if pending:
            terminator, strip_tabs, body = pending[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == terminator:
                bodies |= body
                pending.pop(0)
            else:
                body.add(number)
            continue
        for match in HEREDOC_START.finditer(line):
            start = match.start()
            if start > 0 and line[start - 1] == "<":
                continue  # here-string
            pending.append([match.group(2), match.group(0).startswith("<<-"), set()])
    return bodies


files = {}
reports = 0
for path in glob.glob(os.path.join(cov_root, "**", "cobertura.xml"), recursive=True):
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError:
        continue
    reports += 1
    sources = [s.text or "" for s in root.iter("source")]
    for cls in root.iter("class"):
        name = cls.get("filename") or ""
        if not os.path.isabs(name):
            for source in sources:
                candidate = os.path.join(source, name)
                if os.path.exists(candidate):
                    name = candidate
                    break
        if "/binary/" not in name:
            continue
        rel = name.split("/binary/", 1)[1]
        lines = files.setdefault(rel, {})
        for line in cls.iter("line"):
            try:
                number = int(line.get("number"))
                hits = int(line.get("hits"))
            except (TypeError, ValueError):
                continue
            lines[number] = max(lines.get(number, 0), hits)

if not files:
    print("[ERROR] No cobertura data for binary/ scripts found.", file=sys.stderr)
    sys.exit(2)

# Every shell script below binary/ must be exercised by at least one case;
# a script without any coverage data would silently disappear from the totals.
expected = []
for dirpath, _dirnames, filenames in os.walk(os.path.join(repo_root, "binary")):
    for filename in sorted(filenames):
        if filename.endswith(".sh"):
            expected.append(
                os.path.relpath(os.path.join(dirpath, filename), os.path.join(repo_root, "binary"))
            )
missing_data = sorted(name for name in expected if name not in files)

rows = []
totals = {"covered": 0, "lines": 0, "reach_covered": 0, "reach_lines": 0}
heredoc_by_file = {}
for rel in sorted(files):
    lines = files[rel]
    bodies = heredoc_body_lines(os.path.join(repo_root, "binary", rel))
    heredoc_by_file[rel] = bodies
    raw_lines = len(lines)
    raw_covered = sum(1 for hits in lines.values() if hits > 0)
    reach = {number: hits for number, hits in lines.items() if number not in bodies}
    reach_lines = len(reach)
    reach_covered = sum(1 for hits in reach.values() if hits > 0)
    totals["covered"] += raw_covered
    totals["lines"] += raw_lines
    totals["reach_covered"] += reach_covered
    totals["reach_lines"] += reach_lines
    rows.append((rel, raw_covered, raw_lines, reach_covered, reach_lines))


def percent(covered, lines):
    return 100.0 * covered / lines if lines else 0.0


print(f"coverage reports aggregated: {reports}")
header = f"{'script':<40} {'covered':>8} {'lines':>7} {'raw':>7} {'reachable':>10} {'reach-lines':>12} {'reach':>7}"
print(header)
for rel, raw_covered, raw_lines, reach_covered, reach_lines in rows:
    print(
        f"{rel:<40} {raw_covered:>8} {raw_lines:>7} {percent(raw_covered, raw_lines):>6.1f}%"
        f" {reach_covered:>10} {reach_lines:>12} {percent(reach_covered, reach_lines):>6.1f}%"
    )
for rel in missing_data:
    print(f"{rel:<40} {'-':>8} {'-':>7} {'no data':>7}")
raw_total = percent(totals["covered"], totals["lines"])
reach_total = percent(totals["reach_covered"], totals["reach_lines"])
print(
    f"{'TOTAL':<40} {totals['covered']:>8} {totals['lines']:>7} {raw_total:>6.1f}%"
    f" {totals['reach_covered']:>10} {totals['reach_lines']:>12} {reach_total:>6.1f}%"
)
print("raw       = every line kcov attributes to the script, here-document bodies included")
print("reachable = the same without here-document bodies, which bash never executes")

if json_out:
    payload = {
        "files": [
            {
                "script": rel,
                "covered": raw_covered,
                "lines": raw_lines,
                "percent": round(percent(raw_covered, raw_lines), 2),
                "reachable_covered": reach_covered,
                "reachable_lines": reach_lines,
                "reachable_percent": round(percent(reach_covered, reach_lines), 2),
            }
            for rel, raw_covered, raw_lines, reach_covered, reach_lines in rows
        ],
        "total": {
            "covered": totals["covered"],
            "lines": totals["lines"],
            "percent": round(raw_total, 2),
            "reachable_covered": totals["reach_covered"],
            "reachable_lines": totals["reach_lines"],
            "reachable_percent": round(reach_total, 2),
        },
        "no_data": missing_data,
    }
    with open(json_out, "w", encoding="utf-8") as stream:
        json.dump(payload, stream, indent=2)
        stream.write("\n")

if uncovered:
    matches = [rel for rel in files if uncovered in rel]
    if not matches:
        print(f"[ERROR] No script matches: {uncovered}", file=sys.stderr)
        sys.exit(2)
    for rel in matches:
        source_path = os.path.join(repo_root, "binary", rel)
        try:
            source = open(source_path, encoding="utf-8", errors="replace").read().splitlines()
        except OSError:
            source = []
        bodies = heredoc_by_file[rel]
        missing = sorted(
            number for number, hits in files[rel].items() if hits == 0 and number not in bodies
        )
        skipped = sum(1 for number in files[rel] if number in bodies)
        print(f"\nuncovered reachable lines in binary/{rel}: {len(missing)}"
              f" ({skipped} here-document lines ignored)")
        for number in missing:
            text = source[number - 1] if 0 < number <= len(source) else ""
            print(f"  {number:>5}: {text}")


def gate(name, threshold_text, actual):
    try:
        threshold = float(threshold_text)
    except ValueError:
        print(f"[ERROR] {name} expects a number, got {threshold_text!r}", file=sys.stderr)
        sys.exit(2)
    if actual + 1e-9 < threshold:
        print(f"[FAIL] {name}: {actual:.1f}% is below the required {threshold:.1f}%", file=sys.stderr)
        return False
    print(f"[OK] {name}: {actual:.1f}% meets the required {threshold:.1f}%")
    return True


failed = False
if min_percent:
    if missing_data:
        print("[FAIL] no coverage data for: " + ", ".join(missing_data), file=sys.stderr)
        failed = True
    else:
        failed = not gate("--min (reachable)", min_percent, reach_total) or failed
if min_raw_percent:
    if missing_data:
        print("[FAIL] no coverage data for: " + ", ".join(missing_data), file=sys.stderr)
        failed = True
    else:
        failed = not gate("--min-raw", min_raw_percent, raw_total) or failed
sys.exit(1 if failed else 0)
PY
