#!/usr/bin/env python3
"""Derived coverage metrics for the binary installer tests.

usage: metrics.py --coverage-root DIR --repo-root DIR [--json FILE]

kcov's bash engine only records line hits, so the other dimensions are derived
from those hits plus the source:

* lines      reachable lines only: every line kcov attributes to the script
             minus the bodies of here-documents, which bash never executes;
* functions  a function counts as covered when at least one line kcov
             attributes to its *body* was executed (the definition line itself
             runs when the function is defined, so it is ignored);
* branches   decision (edge) coverage, derived from kcov's per-line hit counts:
             - an `if` / `elif` is two edges: the true edge is covered when its
               then-arm ran, the false edge when control reached the next
               `elif`, or its `else` arm ran, or - for a chain that ends in
               `fi` - the condition was evaluated more often than the arm was
               entered;
             - a `while` / `until` loop is two edges: the body edge (the body
               ran) and the exit edge (the condition was evaluated more often
               than the body was entered); a `for` loop's "zero iterations"
               edge can only be proven when its body never ran;
             - a `case` has one edge per written arm plus, when no catch-all
               arm exists, an implicit "nothing matched" edge, which is covered
               when the case was evaluated more often than all arms together
               were entered.
             `&&` / `||` short-circuits are not counted, and a decision whose
             lines kcov never attributed is skipped.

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
CASE_ARM_HEADER = re.compile(r"^([^()#]*)\)")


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
        if opener and tail_stripped.endswith(closer):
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


def _close_region(context, lineno, include_closer):
    """Close the region a context currently has open at `lineno`."""
    opened = context.get("open")
    if not opened:
        return
    start = opened["start"]
    if lineno <= start:
        end = start
    else:
        end = lineno if include_closer else lineno - 1
    end = max(start, min(end, len(context["_source"])))
    if context["type"] == "case":
        context["arms"].append((start, end, opened.get("text", "")))
    else:
        context["cur"][opened["kind"]] = (start, end)
    context["open"] = None


def branch_decisions(source, heredoc):
    """Decisions with their arms, for the edge computation."""
    decisions = []
    stack = []

    def top():
        return stack[-1] if stack else None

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
            context = top()
            if word == "if":
                decision = {
                    "kind": "if",
                    "line": number,
                    "header_end": number,
                    "arm": None,
                    "else": None,
                    "next": None,
                }
                stack.append({
                    "type": "if",
                    "decisions": [decision],
                    "cur": decision,
                    "open": None,
                    "_source": source,
                })
            elif word == "elif":
                if context and context["type"] == "if":
                    _close_region(context, number, False)
                    decision = {
                        "kind": "elif",
                        "line": number,
                        "header_end": number,
                        "arm": None,
                        "else": None,
                        "next": None,
                    }
                    context["cur"]["next"] = decision
                    context["decisions"].append(decision)
                    context["cur"] = decision
                else:
                    decision = {
                        "kind": "if",
                        "line": number,
                        "header_end": number,
                        "arm": None,
                        "else": None,
                        "next": None,
                    }
                    stack.append({
                        "type": "if",
                        "decisions": [decision],
                        "cur": decision,
                        "open": None,
                        "_source": source,
                    })
            elif word == "then":
                if context and context["type"] == "if" and context["open"] is None:
                    last = re.search(r"\bthen\s*$", stripped) is not None
                    context["cur"]["header_end"] = number
                    context["open"] = {"kind": "arm", "start": number + 1 if last else number}
            elif word == "else":
                if context and context["type"] == "if":
                    _close_region(context, number, False)
                    last = re.search(r"\belse\s*$", stripped) is not None
                    context["open"] = {"kind": "else", "start": number + 1 if last else number}
            elif word == "fi":
                if context and context["type"] == "if":
                    _close_region(context, number, False)
                    decisions.extend(context["decisions"])
                    stack.pop()
            elif word in ("while", "until", "for"):
                decision = {
                    "kind": "loop",
                    "loop_word": word,
                    "line": number,
                    "header_end": number,
                    "body": None,
                }
                stack.append({
                    "type": "loop",
                    "decisions": [decision],
                    "cur": decision,
                    "open": None,
                    "_source": source,
                })
            elif word == "do":
                if context and context["type"] == "loop" and context["open"] is None:
                    last = re.search(r"\bdo\s*$", stripped) is not None
                    context["cur"]["header_end"] = number
                    context["open"] = {"kind": "body", "start": number + 1 if last else number}
            elif word == "done":
                if context and context["type"] == "loop":
                    _close_region(context, number, False)
                    decisions.extend(context["decisions"])
                    stack.pop()
            elif word == "case":
                stack.append({
                    "type": "case",
                    "line": number,
                    "header_end": number,
                    "arms": [],
                    "open": None,
                    "_source": source,
                })
            elif word == "esac":
                if context and context["type"] == "case":
                    _close_region(context, number, False)
                    has_default = any(
                        any(alternative.strip() == "*"
                            for alternative in text.split("|"))
                        for _start, _end, text in context["arms"]
                    )
                    decisions.append({
                        "kind": "case",
                        "line": context["line"],
                        "header_end": context["header_end"],
                        "arms": context["arms"],
                        "has_default": has_default,
                    })
                    stack.pop()

        context = top()
        if context and context["type"] == "case":
            header_match = CASE_ARM_HEADER.match(stripped)
            is_header = bool(header_match) and "case" not in stripped
            has_terminator = ";;" in stripped
            if is_header:
                _close_region(context, number, False)
                text = header_match.group(1)
                if has_terminator:
                    context["arms"].append((number, number, text))
                    context["open"] = None
                else:
                    context["open"] = {"kind": "arm", "start": number + 1, "text": text}
            elif has_terminator:
                _close_region(context, number, True)

    # contexts left open at end of file: close them at the last line
    while stack:
        context = stack.pop()
        _close_region(context, len(source), False)
        if context["type"] == "case":
            has_default = any(
                any(alternative.strip() == "*" for alternative in text.split("|"))
                for _start, _end, text in context["arms"]
            )
            decisions.append({
                "kind": "case",
                "line": context["line"],
                "header_end": context["header_end"],
                "arms": context["arms"],
                "has_default": has_default,
            })
        else:
            decisions.extend(context["decisions"])
    return decisions


def attributed(lines, region, heredoc):
    if not region:
        return []
    start, end = region
    return [number for number in range(start, end + 1)
            if number in lines and number not in heredoc]
def any_hit(lines, region, heredoc):
    return any(lines[number] > 0 for number in attributed(lines, region, heredoc))


def entry_hits(lines, region, heredoc):
    for number in attributed(lines, region, heredoc):
        return lines[number]
    return 0


def max_hits(lines, region, heredoc):
    values = [lines[number] for number in attributed(lines, region, heredoc)]
    return max(values) if values else 0


def decision_edges(decision, lines, heredoc):
    """[(edge name, covered)] for one decision, or [] when unmeasurable."""
    kind = decision["kind"]
    header = (decision["line"], decision.get("header_end") or decision["line"])

    if kind in ("if", "elif"):
        arm = decision.get("arm")
        else_region = decision.get("else")
        nxt = decision.get("next")
        regions = [header, arm, else_region]
        if nxt:
            regions.append((nxt["line"], nxt.get("header_end") or nxt["line"]))
        if not any(attributed(lines, region, heredoc) for region in regions):
            return []
        true_covered = any_hit(lines, arm, heredoc)
        if nxt:
            next_header = (nxt["line"], nxt.get("header_end") or nxt["line"])
            false_covered = max_hits(lines, next_header, heredoc) > 0
        elif else_region:
            false_covered = any_hit(lines, else_region, heredoc)
        else:
            false_covered = max_hits(lines, header, heredoc) > entry_hits(lines, arm, heredoc)
        return [("true", true_covered), ("false", false_covered)]

    if kind == "loop":
        body = decision.get("body")
        if not any(attributed(lines, region, heredoc) for region in (header, body)):
            return []
        body_covered = any_hit(lines, body, heredoc)
        header_hits = max_hits(lines, header, heredoc)
        entry = entry_hits(lines, body, heredoc)
        if decision["loop_word"] in ("while", "until"):
            exit_covered = header_hits > entry
        else:
            exit_covered = header_hits > 0 and entry == 0
        return [("body", body_covered), ("exit", exit_covered)]

    if kind == "case":
        arms = decision["arms"]
        regions = [header] + [(start, end) for start, end, _text in arms]
        if not any(attributed(lines, region, heredoc) for region in regions):
            return []
        edges = [("arm", any_hit(lines, (start, end), heredoc)) for start, end, _text in arms]
        if not decision["has_default"]:
            entered = sum(entry_hits(lines, (start, end), heredoc) for start, end, _text in arms)
            edges.append(("default", max_hits(lines, header, heredoc) > entered))
        return edges

    return []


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
        "reach_covered": 0,
        "reach_lines": 0,
        "functions": 0,
        "functions_covered": 0,
        "branches": 0,
        "branches_covered": 0,
    }

    for rel in scripts:
        source = read_source(os.path.join(args.repo_root, "binary", rel))
        heredoc = heredoc_body_lines(source)
        lines = hits_by_file.get(rel, {})

        reach = {number: hits for number, hits in lines.items() if number not in heredoc}
        reach_lines = len(reach)
        reach_covered = sum(1 for hits in reach.values() if hits > 0)

        functions = function_regions(source, heredoc)
        measurable = 0
        functions_covered = 0
        for _name, start, end, one_line in functions:
            region = (start, start) if one_line else (start, end)
            body_lines = attributed(lines, region, heredoc)
            if not body_lines:
                continue
            measurable += 1
            if any(lines[number] > 0 for number in body_lines):
                functions_covered += 1

        branches = 0
        branches_covered = 0
        for decision in branch_decisions(source, heredoc):
            edges = decision_edges(decision, lines, heredoc)
            branches += len(edges)
            branches_covered += sum(1 for _name, covered in edges if covered)

        rows.append({
            "script": rel,
            "reach_covered": reach_covered,
            "reach_lines": reach_lines,
            "functions": measurable,
            "functions_covered": functions_covered,
            "branches": branches,
            "branches_covered": branches_covered,
        })

        totals["reach_covered"] += reach_covered
        totals["reach_lines"] += reach_lines
        totals["functions"] += measurable
        totals["functions_covered"] += functions_covered
        totals["branches"] += branches
        totals["branches_covered"] += branches_covered

    def percent(covered, total):
        return 100.0 * covered / total if total else 0.0

    print(f"{'script':<38} {'lines':>18} {'functions':>18} {'branches':>18}")
    for row in rows:
        print(
            f"{row['script']:<38} "
            f"{row['reach_covered']:>7}/{row['reach_lines']:<8}"
            f"{percent(row['reach_covered'], row['reach_lines']):>6.1f}% "
            f"{row['functions_covered']:>7}/{row['functions']:<8}"
            f"{percent(row['functions_covered'], row['functions']):>6.1f}% "
            f"{row['branches_covered']:>7}/{row['branches']:<8}"
            f"{percent(row['branches_covered'], row['branches']):>6.1f}%"
        )
    print(
        f"{'TOTAL':<38} "
        f"{totals['reach_covered']:>7}/{totals['reach_lines']:<8}"
        f"{percent(totals['reach_covered'], totals['reach_lines']):>6.1f}% "
        f"{totals['functions_covered']:>7}/{totals['functions']:<8}"
        f"{percent(totals['functions_covered'], totals['functions']):>6.1f}% "
        f"{totals['branches_covered']:>7}/{totals['branches']:<8}"
        f"{percent(totals['branches_covered'], totals['branches']):>6.1f}%"
    )
    print()
    print("lines     = reachable lines: kcov-attributed lines minus here-document bodies")
    print("functions = at least one attributed body line executed")
    print("branches  = decision edges derived from kcov hit counts "
          "(if/elif, loops, case arms and the implicit no-match edge)")

    if args.json:
        payload = {
            "files": rows,
            "total": {
                **totals,
                "line_percent": round(percent(totals["reach_covered"], totals["reach_lines"]), 2),
                "function_percent": round(
                    percent(totals["functions_covered"], totals["functions"]), 2
                ),
                "branch_percent": round(
                    percent(totals["branches_covered"], totals["branches"]), 2
                ),
            },
        }
        with open(args.json, "w", encoding="utf-8") as stream:
            json.dump(payload, stream, indent=2)
            stream.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
