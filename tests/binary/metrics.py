#!/usr/bin/env python3
"""Derived coverage metrics for the binary installer tests.

usage: metrics.py --coverage-root DIR --repo-root DIR [--json FILE]

kcov's bash engine only records line hits, so this script derives the other
dimensions from those hits plus the source:

* lines      raw (every line kcov attributes) and reachable (here-document
             bodies removed, bash never executes them);
* functions  a function counts as covered when at least one line kcov
             attributes to its *body* was executed (the definition line itself
             is executed when the function is defined, so it is ignored);
* branches   an approximation: every syntactic arm (then / else / case arm /
             loop body) is one branch, and it counts as covered when at least
             one line kcov attributes to it was executed. kcov does not
             instrument bash decisions, so this is arm coverage, not edge
             coverage, and implicit "no else" outcomes are not counted;
* classes    bash has no classes; every script is reported as one unit, with
             "any line covered" and "all reachable lines covered" counts.

A line belongs to the executable set only if kcov attributed it to the script,
so here-document bodies and comments never inflate the denominators.
"""

import argparse
import glob
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

HEREDOC_START = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
FUNC_DEF = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)")
FUNC_DEF_FUNCTION = re.compile(r"^\s*function\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{")
SEGMENT_SPLIT = re.compile(r";|&&|\|\||\||\{|\}|\(|\)")
FIRST_WORD = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)")
CASE_ARM_HEADER = re.compile(r"^[^()#]*\)")


def read_source(path):
    with open(path, encoding="utf-8", errors="replace") as stream:
        return stream.read().splitlines()


def heredoc_body_lines(source):
    """1-based line numbers inside terminated here-document bodies."""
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


def function_regions(source, heredoc):
    """[(name, body_start, body_end, one_line)] with 1-based inclusive lines.

    The body excludes the definition line and the closing brace/parenthesis.
    """
    regions = []
    total = len(source)
    index = 0
    while index < total:
        number = index + 1
        line = source[index]
        if number in heredoc or line.strip().startswith("#"):
            index += 1
            continue
        match = FUNC_DEF.match(line) or FUNC_DEF_FUNCTION.match(line)
        if not match:
            index += 1
            continue
        name = match.group(1)
        tail = line[match.end():]
        opener = "{" if "{" in tail else "(" if "(" in tail else None
        if opener is None and index + 1 < total:
            following = source[index + 1].strip()
            opener = "{" if following.startswith("{") else "(" if following.startswith("(") else None
        closer = "}" if opener == "{" else ")"
        tail_stripped = tail.rstrip()
        if opener and tail_stripped.endswith(closer) and tail_stripped.count(closer) >= 1:
            # one-line function: definition and body share the line
            regions.append((name, number, number, True))
            index += 1
            continue
        end = total
        scan = index + 1
        while scan < total:
            if source[scan].strip() == closer:
                end = scan + 1
                break
            scan += 1
        regions.append((name, number + 1, max(number + 1, end - 1), False))
        index = max(index + 1, end)
    return regions


def branch_arms(source, heredoc):
    """[(kind, start, end)] — syntactic arms, 1-based inclusive lines."""
    arms = []
    stack = []

    def close_arm(lineno):
        if not stack:
            return
        context = stack[-1]
        start = context.get("arm")
        if start is None:
            return
        end = lineno if lineno >= start else start
        arms.append((context.get("arm_kind", "arm"), start, min(end, len(source))))
        context["arm"] = None

    for number, raw in enumerate(source, start=1):
        if number in heredoc:
            continue
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue

        segments = [segment.strip() for segment in SEGMENT_SPLIT.split(stripped)]
        words = []
        for segment in segments:
            if not segment:
                continue
            found = FIRST_WORD.match(segment)
            words.append(found.group(1) if found else None)

        for word in words:
            if word == "if":
                stack.append({"kind": "if", "arm": None, "arm_kind": "then"})
            elif word == "elif":
                close_arm(number)
                stack.append({"kind": "if", "arm": None, "arm_kind": "then"})
            elif word == "then":
                if stack and stack[-1]["kind"] == "if" and stack[-1]["arm"] is None:
                    last = re.search(r"\bthen\s*$", stripped) is not None
                    stack[-1]["arm_kind"] = "then"
                    stack[-1]["arm"] = number + 1 if last else number
            elif word == "else":
                close_arm(number)
                if stack:
                    last = re.search(r"\belse\s*$", stripped) is not None
                    stack[-1]["arm_kind"] = "else"
                    stack[-1]["arm"] = number + 1 if last else number
            elif word == "fi":
                close_arm(number)
                if stack:
                    stack.pop()
            elif word in ("while", "until", "for"):
                stack.append({"kind": "loop", "arm": None, "arm_kind": "loop-body"})
            elif word == "do":
                if stack and stack[-1]["kind"] == "loop" and stack[-1]["arm"] is None:
                    last = re.search(r"\bdo\s*$", stripped) is not None
                    stack[-1]["arm"] = number + 1 if last else number
            elif word == "done":
                close_arm(number)
                if stack:
                    stack.pop()
            elif word == "case":
                stack.append({"kind": "case", "arm": None, "arm_kind": "case-arm"})
            elif word == "esac":
                close_arm(number)
                if stack:
                    stack.pop()

        if stack and stack[-1]["kind"] == "case":
            context = stack[-1]
            is_header = bool(CASE_ARM_HEADER.match(stripped)) and "case" not in stripped
            has_terminator = ";;" in stripped
            if is_header:
                close_arm(number)
                if has_terminator:
                    arms.append(("case-arm", number, number))
                    context["arm"] = None
                else:
                    context["arm_kind"] = "case-arm"
                    context["arm"] = number + 1
            elif has_terminator:
                close_arm(number)

    for context in stack:
        start = context.get("arm")
        if start is not None:
            arms.append((context.get("arm_kind", "arm"), start, len(source)))
    return arms


def load_hits(coverage_root):
    """{relative path below binary/: {line: hits}} with max() merging."""
    files = {}
    for path in glob.glob(os.path.join(coverage_root, "**", "cobertura.xml"), recursive=True):
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError:
            continue
        sources = [element.text or "" for element in root.iter("source")]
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
    return files


def script_paths(repo_root):
    root = os.path.join(repo_root, "binary")
    found = []
    for dirpath, _dirnames, filenames in os.walk(root):
        for filename in sorted(filenames):
            if filename.endswith(".sh"):
                found.append(os.path.relpath(os.path.join(dirpath, filename), root))
    return sorted(found)


def covered_lines(lines, start, end):
    """Executable lines kcov attributes to [start, end] that were executed."""
    return [number for number in range(start, end + 1) if lines.get(number, 0) > 0]


def attributed_lines(lines, start, end):
    return [number for number in range(start, end + 1) if number in lines]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--coverage-root", required=True)
    parser.add_argument("--repo-root", required=True)
    parser.add_argument("--json")
    args = parser.parse_args()

    hits_by_file = load_hits(args.coverage_root)
    scripts = script_paths(args.repo_root)
    if not scripts:
        print("[ERROR] no scripts below binary/", file=sys.stderr)
        return 2

    rows = []
    totals = {
        "raw_covered": 0,
        "raw_lines": 0,
        "reach_covered": 0,
        "reach_lines": 0,
        "functions": 0,
        "functions_covered": 0,
        "arms": 0,
        "arms_covered": 0,
        "files": 0,
        "files_any": 0,
        "files_full": 0,
    }

    for rel in scripts:
        source = read_source(os.path.join(args.repo_root, "binary", rel))
        heredoc = heredoc_body_lines(source)
        lines = hits_by_file.get(rel, {})

        raw_lines = len(lines)
        raw_covered = sum(1 for hits in lines.values() if hits > 0)
        reach = {number: hits for number, hits in lines.items() if number not in heredoc}
        reach_lines = len(reach)
        reach_covered = sum(1 for hits in reach.values() if hits > 0)

        functions = function_regions(source, heredoc)
        measurable = 0
        functions_covered = 0
        for _name, start, end, one_line in functions:
            if one_line:
                attributed = attributed_lines(lines, start, start)
                if not attributed:
                    continue
                measurable += 1
                if any(lines.get(number, 0) > 0 for number in attributed):
                    functions_covered += 1
                continue
            attributed = [number for number in attributed_lines(lines, start, end)
                          if number not in heredoc]
            if not attributed:
                continue
            measurable += 1
            if any(lines.get(number, 0) > 0 for number in attributed):
                functions_covered += 1

        arms = branch_arms(source, heredoc)
        arms_total = 0
        arms_covered = 0
        for _kind, start, end in arms:
            attributed = [number for number in attributed_lines(lines, start, end)
                          if number not in heredoc]
            if not attributed:
                continue
            arms_total += 1
            if any(lines.get(number, 0) > 0 for number in attributed):
                arms_covered += 1

        rows.append({
            "script": rel,
            "raw_covered": raw_covered,
            "raw_lines": raw_lines,
            "reach_covered": reach_covered,
            "reach_lines": reach_lines,
            "functions": measurable,
            "functions_covered": functions_covered,
            "arms": arms_total,
            "arms_covered": arms_covered,
            "any_covered": raw_covered > 0,
            "fully_covered": reach_lines > 0 and reach_covered == reach_lines,
        })

        totals["raw_covered"] += raw_covered
        totals["raw_lines"] += raw_lines
        totals["reach_covered"] += reach_covered
        totals["reach_lines"] += reach_lines
        totals["functions"] += measurable
        totals["functions_covered"] += functions_covered
        totals["arms"] += arms_total
        totals["arms_covered"] += arms_covered
        totals["files"] += 1
        totals["files_any"] += 1 if raw_covered > 0 else 0
        totals["files_full"] += 1 if reach_lines > 0 and reach_covered == reach_lines else 0

    def percent(covered, total):
        return 100.0 * covered / total if total else 0.0

    header = (
        f"{'script':<38} {'lines':>16} {'reachable':>16} "
        f"{'functions':>16} {'branch arms':>16}"
    )
    print(header)
    for row in rows:
        print(
            f"{row['script']:<38} "
            f"{row['raw_covered']:>7}/{row['raw_lines']:<8}"
            f"{percent(row['raw_covered'], row['raw_lines']):>6.1f}% "
            f"{row['reach_covered']:>7}/{row['reach_lines']:<8}"
            f"{percent(row['reach_covered'], row['reach_lines']):>6.1f}% "
            f"{row['functions_covered']:>7}/{row['functions']:<8}"
            f"{percent(row['functions_covered'], row['functions']):>6.1f}% "
            f"{row['arms_covered']:>7}/{row['arms']:<8}"
            f"{percent(row['arms_covered'], row['arms']):>6.1f}%"
        )
    print(
        f"{'TOTAL':<38} "
        f"{totals['raw_covered']:>7}/{totals['raw_lines']:<8}"
        f"{percent(totals['raw_covered'], totals['raw_lines']):>6.1f}% "
        f"{totals['reach_covered']:>7}/{totals['reach_lines']:<8}"
        f"{percent(totals['reach_covered'], totals['reach_lines']):>6.1f}% "
        f"{totals['functions_covered']:>7}/{totals['functions']:<8}"
        f"{percent(totals['functions_covered'], totals['functions']):>6.1f}% "
        f"{totals['arms_covered']:>7}/{totals['arms']:<8}"
        f"{percent(totals['arms_covered'], totals['arms']):>6.1f}%"
    )
    print()
    print(
        f"classes (bash has none; one unit per script): "
        f"{totals['files_any']}/{totals['files']} scripts with any covered line "
        f"({percent(totals['files_any'], totals['files']):.1f}%), "
        f"{totals['files_full']}/{totals['files']} with every reachable line covered "
        f"({percent(totals['files_full'], totals['files']):.1f}%)"
    )
    print("branch arms are an approximation: then/else/case-arm/loop-body arms, "
          "not instrumented decisions")

    if args.json:
        payload = {
            "files": rows,
            "total": {
                **totals,
                "raw_percent": round(percent(totals["raw_covered"], totals["raw_lines"]), 2),
                "reach_percent": round(percent(totals["reach_covered"], totals["reach_lines"]), 2),
                "function_percent": round(
                    percent(totals["functions_covered"], totals["functions"]), 2
                ),
                "branch_percent": round(percent(totals["arms_covered"], totals["arms"]), 2),
                "class_any_percent": round(percent(totals["files_any"], totals["files"]), 2),
                "class_full_percent": round(percent(totals["files_full"], totals["files"]), 2),
            },
        }
        with open(args.json, "w", encoding="utf-8") as stream:
            json.dump(payload, stream, indent=2)
            stream.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
