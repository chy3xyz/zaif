#!/usr/bin/env python3
"""Answer a zaif `queue` provider directory.

zaif writes each turn as <id>.request.json and waits for <id>.reply.json. This
script lists what is waiting, shows a request, writes a reply and cleans up old
entries. It is meant for a local agent (or a person) that answers the queue
instead of an API: a turn then costs no tokens.

Usage:
  zaif-queue.py list  DIR
  zaif-queue.py show  DIR ID
  zaif-queue.py reply DIR ID --content TEXT
  zaif-queue.py reply DIR ID --bash COMMAND [--description TEXT]
  zaif-queue.py clean DIR [--older-than MINUTES]
"""
import argparse
import json
import os
import sys
import time

SUFFIX = ".request.json"


def request_path(directory, ident):
    return os.path.join(directory, ident + SUFFIX)


def reply_path(directory, ident):
    return os.path.join(directory, ident + ".reply.json")


def pending(directory):
    """Ids that have a request but no reply yet, oldest first."""
    ids = []
    for name in os.listdir(directory):
        if not name.endswith(SUFFIX):
            continue
        ident = name[: -len(SUFFIX)]
        if not os.path.exists(reply_path(directory, ident)):
            ids.append(ident)
    return sorted(ids, key=lambda i: os.path.getmtime(request_path(directory, i)))


def first_user_text(items):
    for item in items:
        if item.get("role") != "user":
            continue
        content = item.get("content")
        if isinstance(content, list):
            content = " ".join(part.get("text", "") for part in content)
        return str(content)
    return ""


def cmd_list(args):
    ids = pending(args.dir)
    now = time.time()
    rows = []
    for ident in ids:
        path = request_path(args.dir, ident)
        age = now - os.path.getmtime(path)
        try:
            with open(path) as f:
                body = json.load(f)
            text = first_user_text(body.get("items", []))
            model = body.get("model", "")
        except (OSError, ValueError):
            text = "(unreadable request)"
            model = ""
        rows.append({"id": ident, "age_s": round(age), "model": model, "text": text})

    if args.json:
        # One object per waiting request, so a local agent can take them in
        # batch without parsing the text form.
        print(json.dumps(rows, ensure_ascii=False))
        return 0

    if not rows:
        print("no request is waiting")
        return 0
    for row in rows:
        print(f"{row['id']}  {row['age_s']:6d}s  {row['text'][:80]}")
    return 0


def cmd_show(args):
    path = request_path(args.dir, args.id)
    with open(path) as f:
        body = json.load(f)
    if args.json:
        print(json.dumps(body, ensure_ascii=False))
        return 0
    print(f"id:     {body.get('id')}")
    print(f"model:  {body.get('model')}")
    print(f"reply:  {body.get('reply')}")
    print(f"tools:  {[t['function']['name'] for t in body.get('tools', [])]}")
    print("system:")
    print("  " + str(body.get("system", "")).replace("\n", "\n  "))
    print("items:")
    for item in body.get("items", []):
        content = item.get("content")
        if isinstance(content, list):
            content = " ".join(part.get("text", "") for part in content)
        print(f"  [{item.get('role')}] {str(content)[:400]}")
    return 0


def write_atomic(path, text):
    """Write through a temporary name so zaif never reads a partial reply."""
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def cmd_reply(args):
    if args.content is None and args.bash is None:
        print("reply needs --content or --bash", file=sys.stderr)
        return 2
    message = {"content": args.content or ""}
    finish = "stop"
    if args.bash is not None:
        message["tool_calls"] = [{
            "id": "call_1",
            "function": {
                "name": "bash",
                "arguments": json.dumps({
                    "command": args.bash,
                    "description": args.description or "Running a command",
                }),
            },
        }]
        finish = "tool_calls"
    body = {
        "choices": [{"message": message, "finish_reason": finish}],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0},
    }
    path = reply_path(args.dir, args.id)
    write_atomic(path, json.dumps(body, ensure_ascii=False))
    print(f"wrote {path}")
    return 0


def cmd_clean(args):
    cutoff = time.time() - args.older_than * 60
    removed = 0
    for name in os.listdir(args.dir):
        path = os.path.join(args.dir, name)
        if not (name.endswith(SUFFIX) or name.endswith(".reply.json")):
            continue
        if os.path.getmtime(path) < cutoff:
            os.remove(path)
            removed += 1
    print(f"removed {removed} file(s)")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p_list = sub.add_parser("list", help="requests waiting for a reply")
    p_list.add_argument("dir")
    p_list.add_argument("--json", action="store_true", help="one JSON array of the waiting requests")
    p_list.set_defaults(func=cmd_list)

    p_show = sub.add_parser("show", help="print one request")
    p_show.add_argument("dir")
    p_show.add_argument("id")
    p_show.add_argument("--json", action="store_true", help="the request file as JSON")
    p_show.set_defaults(func=cmd_show)

    p_reply = sub.add_parser("reply", help="answer a request")
    p_reply.add_argument("dir")
    p_reply.add_argument("id")
    p_reply.add_argument("--content", help="final answer text")
    p_reply.add_argument("--bash", help="command for zaif to run")
    p_reply.add_argument("--description", help="short label for the bash call")
    p_reply.set_defaults(func=cmd_reply)

    p_clean = sub.add_parser("clean", help="delete old requests and replies")
    p_clean.add_argument("dir")
    p_clean.add_argument("--older-than", type=float, default=60, help="minutes (default 60)")
    p_clean.set_defaults(func=cmd_clean)

    args = parser.parse_args(argv)
    if not os.path.isdir(args.dir):
        print(f"not a directory: {args.dir}", file=sys.stderr)
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
