#!/usr/bin/env python3
"""Validate the ssh-vps-manage skill package.

Checks frontmatter (YAML), Agent Skills size limits, referenced files, and
that every reference document has a When to Use section.
"""
import json
import re
import sys
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover
    print("ERROR: PyYAML is required (pip install pyyaml)")
    sys.exit(2)

SKILL_DIR = Path(__file__).resolve().parent.parent
SKILL_MD = SKILL_DIR / "SKILL.md"
REFS_DIR = SKILL_DIR / "references"

DESCRIPTION_MAX = 1024
DESCRIPTION_TARGET = 700  # repo convention: leave headroom under the spec limit
COMPATIBILITY_MAX = 500
NAME_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
LINK_RE = re.compile(r"(?<![\w.-])((?:references/[A-Za-z0-9_.-]+\.md)|(?:scripts/[A-Za-z0-9_.-]+\.(?:sh|py)))")
ALLOWED_TOP_LEVEL = {"name", "description", "license", "compatibility", "metadata", "allowed-tools"}

errors = []
warnings = []


def error(msg):
    errors.append(msg)


def warn(msg):
    warnings.append(msg)


def main():
    if not SKILL_MD.is_file():
        error(f"missing {SKILL_MD}")
        return finish(0)

    text = SKILL_MD.read_text(encoding="utf-8")
    if not text.startswith("---\n") and not text.startswith("---\r\n"):
        error("SKILL.md must start with '---' as the first bytes")
        return finish(0)

    match = re.match(r"^---\r?\n(.*?)\r?\n---\r?\n", text, re.S)
    if not match:
        error("SKILL.md frontmatter has no closing '---' line")
        return finish(0)

    try:
        fm = yaml.safe_load(match.group(1))
    except yaml.YAMLError as exc:
        error(f"frontmatter is not valid YAML: {exc}")
        return finish(0)
    if not isinstance(fm, dict):
        error("frontmatter must be a YAML mapping")
        return finish(0)

    unexpected = sorted(set(fm) - ALLOWED_TOP_LEVEL)
    if unexpected:
        error(f"unexpected frontmatter key(s): {', '.join(unexpected)}")

    name = fm.get("name")
    if not isinstance(name, str) or not NAME_RE.match(name) or len(name) > 64:
        error(f"invalid name: {name!r} (lowercase letters/digits/hyphens, <=64 chars)")
    else:
        print(f"OK: name = {name}")

    description = fm.get("description")
    if not isinstance(description, str) or not description.strip():
        error("description is missing or empty")
    else:
        n = len(description)
        print(f"OK: description = {n} chars (limit {DESCRIPTION_MAX})")
        if n > DESCRIPTION_MAX:
            error(f"description too long: {n} > {DESCRIPTION_MAX}")
        elif n > DESCRIPTION_TARGET:
            warn(f"description is {n} chars (> {DESCRIPTION_TARGET} target; still under the {DESCRIPTION_MAX} limit)")
        if re.search(r"[<>]", description):
            error("description must not contain '<' or '>' (XML tags)")

    compatibility = fm.get("compatibility")
    if compatibility is not None:
        if not isinstance(compatibility, str):
            error("compatibility must be a string")
        else:
            n = len(compatibility)
            print(f"OK: compatibility = {n} chars (limit {COMPATIBILITY_MAX})")
            if n > COMPATIBILITY_MAX:
                error(f"compatibility too long: {n} > {COMPATIBILITY_MAX}")

    metadata = fm.get("metadata") or {}
    version = metadata.get("version") if isinstance(metadata, dict) else None
    if version is None:
        warn("metadata.version is missing")
    elif not re.match(r"^\d+\.\d+\.\d+$", str(version)):
        warn(f"metadata.version {version!r} is not semver (x.y.z)")

    # Every reference doc must exist and carry a When to Use section.
    docs = [SKILL_MD]
    if not REFS_DIR.is_dir():
        error("references/ directory is missing")
    else:
        for ref in sorted(REFS_DIR.glob("*.md")):
            docs.append(ref)
            body = ref.read_text(encoding="utf-8")
            if not re.search(r"^## When to Use\s*$", body, re.M):
                error(f"{ref.relative_to(SKILL_DIR)}: missing '## When to Use' section")
    print(f"OK: {len(docs) - 1} reference docs checked for When to Use")

    # Every references/*.md and scripts/*.sh|py mentioned in docs must exist.
    missing = set()
    linked = set()
    for doc in docs:
        for rel in LINK_RE.findall(doc.read_text(encoding="utf-8")):
            linked.add(rel)
            if not (SKILL_DIR / rel).is_file():
                missing.add((doc.relative_to(SKILL_DIR).as_posix(), rel))
    for doc, rel in sorted(missing):
        error(f"{doc}: linked file does not exist: {rel}")
    print(f"OK: {len(linked)} linked files checked")

    # Trigger evals, if present, must be a JSON array of {query, should_trigger}.
    triggers = SKILL_DIR / "evals" / "triggers.json"
    if triggers.is_file():
        try:
            data = json.loads(triggers.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            error(f"evals/triggers.json is not valid JSON: {exc}")
        else:
            if not isinstance(data, list) or not data:
                error("evals/triggers.json must be a non-empty JSON array")
            else:
                pos = neg = 0
                for i, item in enumerate(data, 1):
                    if not isinstance(item, dict):
                        error(f"evals/triggers.json[{i}] must be an object")
                        continue
                    if not isinstance(item.get("query"), str) or not item["query"].strip():
                        error(f"evals/triggers.json[{i}] needs a non-empty string 'query'")
                    if not isinstance(item.get("should_trigger"), bool):
                        error(f"evals/triggers.json[{i}] needs a boolean 'should_trigger'")
                    elif item["should_trigger"]:
                        pos += 1
                    else:
                        neg += 1
                print(f"OK: evals/triggers.json = {len(data)} queries ({pos} should_trigger, {neg} should_not_trigger)")

    # Task evals (skill-creator style), if present, must follow the documented schema.
    task_evals = SKILL_DIR / "evals" / "evals.json"
    if task_evals.is_file():
        try:
            edata = json.loads(task_evals.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            error(f"evals/evals.json is not valid JSON: {exc}")
        else:
            if not isinstance(edata, dict) or not isinstance(edata.get("evals"), list) or not edata["evals"]:
                error("evals/evals.json must be an object with a non-empty 'evals' array")
            else:
                if not isinstance(edata.get("skill_name"), str) or not edata["skill_name"].strip():
                    error("evals/evals.json needs a non-empty string 'skill_name'")
                for i, ev in enumerate(edata["evals"], 1):
                    if not isinstance(ev, dict):
                        error(f"evals/evals.json evals[{i}] must be an object")
                        continue
                    if "id" not in ev:
                        error(f"evals/evals.json evals[{i}] needs an 'id'")
                    for field in ("prompt", "expected_output"):
                        if not isinstance(ev.get(field), str) or not ev[field].strip():
                            error(f"evals/evals.json evals[{i}] needs a non-empty string '{field}'")
                    exps = ev.get("expectations")
                    if not isinstance(exps, list) or not exps or not all(isinstance(x, str) and x.strip() for x in exps):
                        error(f"evals/evals.json evals[{i}] needs a non-empty string list 'expectations'")
                    if "files" in ev and (not isinstance(ev["files"], list) or not all(isinstance(x, str) for x in ev["files"])):
                        error(f"evals/evals.json evals[{i}] 'files' must be a list of strings")
                print(f"OK: evals/evals.json = {len(edata['evals'])} task evals")

    return finish(len(docs))


def finish(_count):
    for w in warnings:
        print(f"WARN: {w}")
    if errors:
        for e in errors:
            print(f"FAIL: {e}")
        print(f"\nFAILED: {len(errors)} error(s)")
        return 1
    print("\nPASS: skill validation succeeded")
    return 0


if __name__ == "__main__":
    sys.exit(main())
