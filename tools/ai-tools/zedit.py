#!/usr/bin/env python3
"""Exact-text file surgery for an agent that otherwise only has bash.

Prototype companion CLI: not part of the zaif build, nothing is bundled into
the binary or the release archives. Install it on PATH (see install.sh) and
zaif advertises it through extra_tools.

  zedit replace --file F --old-file A --new-file B [--expect N] [--all]
  zedit replace --file F --old "x" --new "y"
  zedit read    --file F [--start N] [--end N]

Every command prints one JSON object on stdout and exits 0 (ok) or 1 (error),
so the agent can branch on it without parsing prose.
"""
import argparse
import json
import sys


def fail(error, **extra):
    out = {"ok": False, "error": error}
    out.update(extra)
    print(json.dumps(out))
    return 1


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def cmd_replace(args):
    try:
        text = read_text(args.file)
    except OSError as exc:
        return fail("unreadable", detail=str(exc))
    if args.old_file:
        try:
            old = read_text(args.old_file)
        except OSError as exc:
            return fail("unreadable", detail=str(exc))
    else:
        old = args.old
    if args.new_file:
        try:
            new = read_text(args.new_file)
        except OSError as exc:
            return fail("unreadable", detail=str(exc))
    else:
        new = args.new
    if old is None or new is None:
        return fail("missing-arguments", detail="give --old/--new or --old-file/--new-file")
    if old == "":
        return fail("empty-old", detail="refusing to replace an empty string")

    found = text.count(old)
    if found == 0:
        return fail("not-found", file=args.file, hint="read the file and copy the exact text")
    if args.expect is not None and found != args.expect:
        return fail("unexpected-count", found=found, expected=args.expect,
                    hint="narrow the snippet so it appears the expected number of times")
    if found > 1 and not args.all:
        return fail("ambiguous", found=found,
                    hint="add surrounding context, or pass --all to replace every occurrence")

    updated = text.replace(old, new) if args.all else text.replace(old, new, 1)
    try:
        with open(args.file, "w", encoding="utf-8") as f:
            f.write(updated)
    except OSError as exc:
        return fail("unwritable", detail=str(exc))
    replaced = found if args.all else 1
    print(json.dumps({"ok": True, "file": args.file, "replacements": replaced,
                      "bytes_before": len(text), "bytes_after": len(updated)}))
    return 0


def cmd_read(args):
    try:
        lines = read_text(args.file).splitlines()
    except OSError as exc:
        return fail("unreadable", detail=str(exc))
    start = max(1, args.start or 1)
    end = args.end or len(lines)
    chunk = lines[start - 1:end]
    for number, line in enumerate(chunk, start=start):
        sys.stdout.write("%d\t%s\n" % (number, line))
    print(json.dumps({"ok": True, "file": args.file, "lines": len(lines),
                      "shown": [start, start + len(chunk) - 1] if chunk else []}))
    return 0


def main():
    parser = argparse.ArgumentParser(prog="zedit", description="exact text replacement for agents")
    sub = parser.add_subparsers(dest="cmd", required=True)
    rep = sub.add_parser("replace", help="replace one exact snippet")
    rep.add_argument("--file", required=True)
    rep.add_argument("--old")
    rep.add_argument("--new")
    rep.add_argument("--old-file")
    rep.add_argument("--new-file")
    rep.add_argument("--expect", type=int)
    rep.add_argument("--all", action="store_true")
    rep.set_defaults(func=cmd_replace)
    rd = sub.add_parser("read", help="read a line range")
    rd.add_argument("--file", required=True)
    rd.add_argument("--start", type=int)
    rd.add_argument("--end", type=int)
    rd.set_defaults(func=cmd_read)
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
