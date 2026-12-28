"""Read-only preflight for manual delivery. Never create or modify a ref."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from release import require, require_release_version


def github(*args: str):
    return json.loads(subprocess.check_output(["gh", *args], timeout=60))


def preflight(version: str, delivery: str, ref: str, sha: str) -> None:
    require_release_version(version)
    require(delivery in ("artifacts", "draft", "publish"), "unknown delivery mode")
    if delivery == "artifacts":
        return
    require(ref == "refs/heads/main", "select main to draft or publish a release")
    runs = github("run", "list", "--workflow", "ci.yml", "--branch", "main", "--event", "push",
                  "--commit", sha, "--limit", "1", "--json", "headSha,conclusion")
    require(runs == [{"headSha": sha, "conclusion": "success"}],
            "the main push CI run must have passed for this commit")
    tag = f"v{version}"
    refs = github("api", "repos/{owner}/{repo}/git/matching-refs/tags/" + tag)
    require(all(item["ref"] != "refs/tags/" + tag for item in refs),
            "version already tagged, choose a new version")


if __name__ == "__main__":
    try:
        preflight(os.environ["VERSION"], os.environ["DELIVERY"],
                  os.environ["GITHUB_REF"], os.environ["GITHUB_SHA"])
    except (KeyError, ValueError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"Release preflight failed: {exc}")
