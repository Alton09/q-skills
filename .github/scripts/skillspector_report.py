#!/usr/bin/env python3
"""Scan every tracked skill with SkillSpector and write a Markdown summary.

Usage: skillspector_report.py <skillspector-binary>

Report-only: findings never change the exit code. Exit 0 means every skill was
scanned. Exit 1 means at least one scan did not finish, so "no findings" cannot
be concluded; the workflow reports that without failing the job.
"""

from __future__ import annotations

import collections
import concurrent.futures
import html
import json
import os
import pathlib
import subprocess
import sys
import tempfile

SCAN_TIMEOUT = 180
SEVERITIES = ("CRITICAL", "HIGH", "MEDIUM", "LOW")


def tracked_skills() -> list[str]:
    result = subprocess.run(
        ["git", "ls-files", "-z", "--", "SKILL.md", "*/SKILL.md"],
        capture_output=True, text=True, check=True,
    )
    return sorted(str(pathlib.PurePosixPath(path).parent) for path in result.stdout.split("\0") if path)


def scan(binary: str, skill: str) -> tuple[dict | None, str]:
    """Return (report, "") for a finished scan, or (None, reason)."""
    with tempfile.TemporaryDirectory() as tmp:
        output = pathlib.Path(tmp).resolve() / "report.json"
        # The scanner needs no credentials, so it gets a minimal environment.
        env = {"PATH": os.environ.get("PATH", os.defpath), "HOME": tmp, "LANG": "C.UTF-8"}
        try:
            result = subprocess.run(
                [binary, "scan", f"./{skill}", "--no-llm", "--format", "json", "--output", str(output)],
                capture_output=True, text=True, errors="replace", timeout=SCAN_TIMEOUT, env=env,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            return None, type(exc).__name__
        # 0 and 1 both mean "scan completed"; 1 adds a high risk score.
        if result.returncode not in (0, 1):
            print(result.stdout, result.stderr, sep="\n", file=sys.stderr)
            return None, f"exit code {result.returncode}"
        try:
            report = json.loads(output.read_text(encoding="utf-8"))
            if report["execution_successful"] is not True:
                return None, "scanner reported an unsuccessful execution"
            # Touch every field the summary needs, so a changed format is a failure.
            for issue in report["issues"]:
                issue["id"], issue["severity"], issue["pattern"], issue["location"]["file"]
            report["analysis_completeness"]["status"]
        except (OSError, ValueError, KeyError, TypeError) as exc:
            print(result.stdout, result.stderr, sep="\n", file=sys.stderr)
            return None, f"unusable report ({type(exc).__name__})"
        return report, ""


def cell(value: object) -> str:
    """Make scanned text inert inside a Markdown table."""
    text = html.escape(" ".join(str(value).split())[:160], quote=False)
    return "".join(f"&#{ord(char)};" if char in "|`*_[]()!\\@#:" else char for char in text)


def render(results: dict[str, tuple[dict | None, str]]) -> str:
    failed = {skill: reason for skill, (report, reason) in results.items() if report is None}
    reports = {skill: report for skill, (report, _) in results.items() if report is not None}
    total = sum(len(report["issues"]) for report in reports.values())
    lines = ["## SkillSpector (report only)", ""]
    if failed:
        lines += [
            "> [!CAUTION]",
            f"> **Scan failed for {len(failed)} of {len(results)} skills.** "
            "Missing findings for those skills do not mean they are clean.",
            "",
        ]
    lines += [
        f"**{total} findings** in {len(reports)} of {len(results)} skills scanned. Static rules only, "
        "no AI analysis. Findings do not fail this check.",
        "",
        "| Skill | Result | " + " | ".join(name.title() for name in SEVERITIES) + " | Coverage |",
        "|---|---|" + "---:|" * len(SEVERITIES) + "---|",
    ]
    for skill, (report, reason) in results.items():
        if report is None:
            lines.append(f"| {cell(skill)} | ❌ scan failed: {cell(reason)} |" + " – |" * (len(SEVERITIES) + 1))
            continue
        counts = collections.Counter(issue["severity"] for issue in report["issues"])
        result = f"{len(report['issues'])} findings" if report["issues"] else "no findings"
        lines.append(
            f"| {cell(skill)} | {result} | "
            + " | ".join(str(counts[name]) for name in SEVERITIES)
            + f" | {cell(report['analysis_completeness']['status'])} |"
        )
    for skill, report in reports.items():
        if not report["issues"]:
            continue
        lines += [
            "", f"<details><summary>{html.escape(skill)}: {len(report['issues'])} findings</summary>", "",
            "| Severity | Rule | Pattern | Location |", "|---|---|---|---|",
        ]
        for issue in report["issues"]:
            location = issue["location"]
            where = f"{location['file']}:{location.get('start_line') or '?'}"
            lines.append(f"| {cell(issue['severity'])} | {cell(issue['id'])} | {cell(issue['pattern'])} | {cell(where)} |")
        lines += ["", "</details>"]
    return "\n".join(lines) + "\n"


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    binary = str(pathlib.Path(sys.argv[1]).absolute())
    skills = tracked_skills()
    if not skills:
        print("no tracked skills found; discovery is broken", file=sys.stderr)
        return 1
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 2) as pool:
        results = dict(zip(skills, pool.map(lambda skill: scan(binary, skill), skills)))
    summary = render(results)
    print(summary)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(summary)
    return 1 if any(report is None for report, _ in results.values()) else 0


if __name__ == "__main__":
    raise SystemExit(main())
