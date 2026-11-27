#!/usr/bin/env python3
"""Merge live OMLX model discovery into Pi's models.json.

Only ``providers.omlx`` is rewritten. Every other provider and key in the file
survives with its value and key order intact, and fields inside the omlx block
that this script does not know about are carried over unchanged; the file itself
is re-rendered with two-space indentation. The write is atomic, keeps the
original file mode, and is skipped entirely when the result would be
byte-identical.
"""

import argparse
import json
import os
import shutil
import sys
import tempfile
from datetime import datetime

DEFAULT_API_KEY = (
    "!python3 -c 'import json,os;"
    'print(json.load(open(os.path.expanduser("~/.omlx/settings.json")))["auth"]["api_key"])\''
)
DEFAULT_NAME = "oMLX (local)"
DEFAULT_API = "openai-completions"
MAX_OUTPUT_TOKENS = 32768


def fail(message):
    sys.stderr.write("sync-models: %s\n" % message)
    raise SystemExit(1)


def backup_path(target):
    """A backup name that cannot collide with an earlier one in the same second."""
    stamp = datetime.now().strftime("%Y%m%d%H%M%S-%f")
    candidate = "%s.bak.%s" % (target, stamp)
    counter = 1
    while os.path.exists(candidate):
        counter += 1
        candidate = "%s.bak.%s-%d" % (target, stamp, counter)
    return candidate


def model_entry(model, previous):
    """Build one Pi model entry from an upstream model object.

    The previous entry is the starting point, so curated tuning (name,
    reasoning, or anything hand-written) keeps both its value and its position.
    """
    identifier = model.get("id")
    entry = dict(previous) if isinstance(previous, dict) else {}
    entry["id"] = identifier
    if not entry.get("name"):
        entry["name"] = identifier

    inputs = ["text"]
    if model.get("model_type") == "vlm":
        inputs.append("image")
    entry["input"] = inputs

    context = model.get("max_model_len")
    if isinstance(context, int) and context > 0:
        entry["contextWindow"] = context
        entry["maxTokens"] = min(context, MAX_OUTPUT_TOKENS)

    entry.setdefault("cost", {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0})
    return entry


def load_target(path):
    if not os.path.exists(path):
        return {}, None
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    if not text.strip():
        return {}, text
    try:
        data = json.loads(text)
    except ValueError as exc:
        fail("%s is not valid JSON: %s" % (path, exc))
    if not isinstance(data, dict):
        fail("%s must contain a JSON object at the top level" % path)
    return data, text


def write_atomic(path, text, mode):
    directory = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=directory, prefix=".models.", suffix=".json")
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        if mode is not None:
            os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def main():
    parser = argparse.ArgumentParser(description="Merge OMLX discovery into models.json")
    parser.add_argument("--target", required=True, help="models.json to update")
    parser.add_argument("--models", required=True, help="JSON array written by `omlx models --json`")
    parser.add_argument("--base-url", required=True, help="base URL to record for the provider")
    parser.add_argument("--dry-run", action="store_true", help="report the plan without writing")
    parser.add_argument(
        "--allow-empty",
        action="store_true",
        help="write an empty model list when the server reports no models",
    )
    args = parser.parse_args()

    # Follow symlinks: the link is the user's arrangement, the file is the data.
    args.target = os.path.realpath(args.target)

    with open(args.models, encoding="utf-8") as handle:
        try:
            discovered = json.load(handle)
        except ValueError as exc:
            fail("%s is not valid JSON: %s" % (args.models, exc))
    if not isinstance(discovered, list):
        fail("%s must contain a JSON array of models" % args.models)

    usable = [model for model in discovered if isinstance(model, dict) and model.get("id")]
    if not usable and not args.allow_empty:
        fail(
            "no models reported by the server; refusing to empty providers.omlx "
            "(pass --allow-empty to do it on purpose)"
        )

    data, original_text = load_target(args.target)

    providers = data.setdefault("providers", {})
    if not isinstance(providers, dict):
        fail("%s has a non-object providers key" % args.target)

    previous = providers.get("omlx")
    if not isinstance(previous, dict):
        previous = {}
    previous_models = {}
    for entry in previous.get("models") or []:
        if isinstance(entry, dict) and entry.get("id"):
            previous_models[entry["id"]] = entry

    block = dict(previous)
    block["name"] = previous.get("name") or DEFAULT_NAME
    block["baseUrl"] = args.base_url.rstrip("/")
    block["api"] = previous.get("api") or DEFAULT_API
    block["apiKey"] = previous.get("apiKey") or DEFAULT_API_KEY
    block["models"] = [
        model_entry(model, previous_models.get(model.get("id"))) for model in usable
    ]
    providers["omlx"] = block

    rendered = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    count = len(block["models"])
    changed = rendered != original_text

    new_ids = [model["id"] for model in block["models"]]
    added = [identifier for identifier in new_ids if identifier not in previous_models]
    removed = [identifier for identifier in previous_models if identifier not in new_ids]

    def report_changes():
        if added:
            print("  added:   " + ", ".join(added))
        if removed:
            print("  removed: " + ", ".join(removed))

    if args.dry_run:
        state = "would change" if changed else "no change"
        print("sync-models: dry-run, %d model(s), %s (%s)" % (count, state, args.target))
        return 0

    if not changed:
        print("sync-models: unchanged %s (%d models)" % (args.target, count))
        return 0

    if original_text is not None:
        try:
            shutil.copy2(args.target, backup_path(args.target))
        except OSError as exc:
            fail("cannot back up %s, nothing was written: %s" % (args.target, exc))

    try:
        mode = os.stat(args.target).st_mode & 0o777
    except OSError:
        mode = None

    write_atomic(args.target, rendered, mode)
    print("sync-models: updated %s (%d models)" % (args.target, count))
    report_changes()
    return 0


if __name__ == "__main__":
    sys.exit(main())
