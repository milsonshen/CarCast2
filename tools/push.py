#!/usr/bin/env python3
"""Push the CarCast2 working tree to GitHub via the Git Data API.

git push to github.com:443 is blocked on this network; api.github.com works.
First run on an empty repo: the blob/tree APIs need the repo to have at least
one commit, so we PUT a README.md through the contents API first.
"""
import base64
import json
import os
import plistlib
import sys
import time
import urllib.error
import urllib.request

REPO = "milsonshen/CarCast2"
BRANCH = "main"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOKEN = open(os.path.join(os.path.dirname(ROOT), ".ghtok")).read().strip()

SKIP_DIRS = {".git", "__pycache__", "build", "DerivedData",
             "CarCast2.xcodeproj", "Payload", "payload", "dist"}
SKIP_EXT = {".pyc", ".ipa", ".zip", ".apk", ".png", ".jpg"}
SKIP_FILES = {".DS_Store"}


def api(path, method="GET", payload=None, raw=False):
    url = "https://api.github.com" + path
    data = json.dumps(payload).encode() if payload is not None else None
    # 大 JSON 的 POST 偶发被中间设备掐掉连接（SSL: UNEXPECTED_EOF）。
    # 每次请求都可重放，所以退避重试几次，别让一次抖动毁掉整轮发布。
    last = None
    for attempt in range(4):
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", "token " + TOKEN)
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("User-Agent", "carcast2-push")
        if data:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                body = r.read()
                return body if raw else json.loads(body or b"{}")
        except urllib.error.HTTPError as e:
            print("HTTP", e.code, path, e.read().decode()[:400])
            raise
        except (urllib.error.URLError, OSError) as e:
            last = e
            wait = 2.0 * (attempt + 1)
            print(f"retry {attempt + 1}/4 {path}: {e} (sleep {wait:.0f}s)")
            time.sleep(wait)
    raise last


def collect():
    out = {}
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for name in filenames:
            if name in SKIP_FILES:
                continue
            ext = os.path.splitext(name)[1].lower()
            if ext in SKIP_EXT:
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, ROOT).replace("\\", "/")
            with open(full, "rb") as f:
                out[rel] = f.read()
    return out


def seed():
    """Ensure the branch exists: the tree API refuses an empty repository."""
    try:
        return api(f"/repos/{REPO}/git/ref/heads/{BRANCH}")["object"]["sha"]
    except urllib.error.HTTPError:
        pass
    readme = b"# CarCast2\n"
    api(f"/repos/{REPO}/contents/README.md", "PUT", {
        "message": "chore: seed repository",
        "content": base64.b64encode(readme).decode(),
        "branch": BRANCH,
    })
    time.sleep(2.5)
    return api(f"/repos/{REPO}/git/ref/heads/{BRANCH}")["object"]["sha"]


def check_plists(files):
    """Refuse to upload a plist that Xcode cannot parse.

    Info.plist edits are frequent and one bad byte sequence in a Chinese
    description breaks the whole build with a bare `error 2`, twenty minutes
    after the push. Catch it here instead.
    """
    bad = []
    for rel, data in files.items():
        if not rel.endswith(".plist"):
            continue
        try:
            plistlib.loads(data)
        except Exception as e:  # noqa: BLE001 - report whatever the parser says
            bad.append(f"{rel}: {e}")
    if bad:
        print("REFUSING TO PUSH — plist does not parse:")
        for line in bad:
            print("  " + line)
        raise SystemExit(1)


def main():
    parent = seed()
    print("remote head:", parent)

    files = collect()
    print("files:", len(files))
    check_plists(files)

    entries = []
    for rel, blob in sorted(files.items()):
        res = api(f"/repos/{REPO}/git/blobs", "POST", {
            "content": base64.b64encode(blob).decode(),
            "encoding": "base64",
        })
        entries.append({
            "path": rel,
            "mode": "100755" if rel.endswith(".sh") else "100644",
            "type": "blob",
            "sha": res["sha"],
        })
        print("  blob", rel, len(blob), res["sha"][:8])

    tree = api(f"/repos/{REPO}/git/trees", "POST", {"tree": entries})
    print("tree:", tree["sha"])

    msg = sys.argv[1] if len(sys.argv) > 1 else "feat: CarCast2"
    commit = api(f"/repos/{REPO}/git/commits", "POST", {
        "message": msg,
        "tree": tree["sha"],
        "parents": [parent],
    })
    print("commit:", commit["sha"])

    api(f"/repos/{REPO}/git/refs/heads/{BRANCH}", "PATCH", {
        "sha": commit["sha"],
        "force": True,
    })
    print("PUSHED", commit["sha"])
    print("https://github.com/%s/actions" % REPO)


if __name__ == "__main__":
    main()
