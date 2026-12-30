#!/usr/bin/env python3
"""Wait for the GitHub Actions "Build IPA" workflow and download the unsigned IPA.

Usage (from anywhere inside the repository):
    python scripts/ci_ipa.py --wait
    python scripts/ci_ipa.py --wait --commit <sha>
    python scripts/ci_ipa.py --run-id 1234567890

Authentication: uses GITHUB_TOKEN from the environment, otherwise asks the local
Git Credential Manager via `git credential fill` (the token is never printed).
The IPA is extracted to `artifacts/legado-unsigned.ipa` (ignored by git).
Network calls use the system `curl`, which works on this Windows machine where
Python's own TLS stack fails against the local proxy certificates.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
API = "https://api.github.com"


def git_output(*args: str) -> str:
    result = subprocess.run(
        ["git", *args], cwd=REPO_ROOT, capture_output=True, text=True, check=True
    )
    return result.stdout.strip()


def repo_slug() -> str:
    url = git_output("remote", "get-url", "origin")
    slug = url.removesuffix(".git")
    if "github.com" in slug:
        slug = slug.split("github.com", 1)[1].lstrip(":/")
    return slug.strip("/")


def github_token() -> str:
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        return token
    payload = "protocol=https\nhost=github.com\n\n"
    result = subprocess.run(
        ["git", "credential", "fill"],
        input=payload,
        capture_output=True,
        text=True,
        cwd=REPO_ROOT,
    )
    for line in result.stdout.splitlines():
        if line.startswith("password="):
            return line.split("=", 1)[1].strip()
    raise SystemExit(
        "No GitHub credential found. Run `git push` once to authenticate GCM "
        "or set GITHUB_TOKEN."
    )


def curl_json(url: str, token: str) -> dict:
    result = subprocess.run(
        [
            "curl", "-sS", "-f",
            "-H", f"Authorization: Bearer {token}",
            "-H", "Accept: application/vnd.github+json",
            "-H", "X-GitHub-Api-Version: 2022-11-28",
            "-H", "User-Agent: legado-ios-ci-helper",
            url,
        ],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(f"GitHub API request failed: {result.stderr.strip() or url}")
    return json.loads(result.stdout)


def curl_download(url: str, token: str, target: Path) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    result = subprocess.run(
        [
            "curl", "-sS", "-f", "-L",
            "-H", f"Authorization: Bearer {token}",
            "-H", "Accept: application/vnd.github+json",
            "-H", "X-GitHub-Api-Version: 2022-11-28",
            "-H", "User-Agent: legado-ios-ci-helper",
            "-o", str(target),
            url,
        ],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(f"Download failed: {result.stderr.strip() or url}")


def find_run(slug: str, token: str, workflow: str, branch: str, commit: str | None) -> dict:
    query = f"{API}/repos/{slug}/actions/workflows/{workflow}/runs?branch={branch}&per_page=20"
    runs = curl_json(query, token).get("workflow_runs", [])
    if not runs:
        raise SystemExit(f"No runs found for workflow {workflow} on branch {branch}.")
    if commit:
        matched = [run for run in runs if run.get("head_sha", "").startswith(commit)]
        if not matched:
            raise SystemExit(f"No run found for commit {commit} on branch {branch}.")
        return matched[0]
    return runs[0]


def find_run_by_id(slug: str, token: str, run_id: str) -> dict:
    return curl_json(f"{API}/repos/{slug}/actions/runs/{run_id}", token)


def wait_for_other_runs(
    slug: str, token: str, workflow: str, branch: str, exclude_id, timeout: int
) -> None:
    """Wait for other active runs of the workflow before waiting on the target run.

    The workflow uses `cancel-in-progress: false`, so a new build queues behind
    an active one instead of cancelling it or running in parallel. Waiting here
    reports the earlier build's progress and guarantees only one build is active.
    """
    deadline = time.time() + timeout
    announced: set[int] = set()
    while True:
        query = f"{API}/repos/{slug}/actions/workflows/{workflow}/runs?branch={branch}&per_page=20"
        runs = curl_json(query, token).get("workflow_runs", [])
        others = [
            run for run in runs
            if run.get("id") != exclude_id
            and run.get("status") in ("queued", "in_progress", "waiting", "pending", "requested")
        ]
        if not others:
            return
        for run in others:
            run_id = run.get("id")
            if run_id not in announced:
                announced.add(run_id)
                print(
                    f"waiting for active run #{run.get('run_number')} "
                    f"({run.get('status')}): {run.get('html_url')}",
                    flush=True,
                )
        if time.time() > deadline:
            raise SystemExit("Timed out waiting for other active builds to finish.")
        time.sleep(15)


def wait_for_run(slug: str, token: str, run: dict, timeout: int) -> dict:
    deadline = time.time() + timeout
    last_status = None
    while True:
        line = (
            f"[run {run.get('run_number')}] status={run.get('status')} "
            f"conclusion={run.get('conclusion')} sha={str(run.get('head_sha'))[:8]}"
        )
        if line != last_status:
            print(line, flush=True)
            last_status = line
        if run.get("status") == "completed":
            return run
        if time.time() > deadline:
            raise SystemExit(f"Timed out waiting for run {run.get('html_url')}")
        time.sleep(15)
        run = curl_json(f"{API}/repos/{slug}/actions/runs/{run.get('id')}", token)


def print_failed_steps(slug: str, token: str, run_id: int) -> None:
    data = curl_json(f"{API}/repos/{slug}/actions/runs/{run_id}/jobs", token)
    for job in data.get("jobs", []):
        print(f"job: {job.get('name')} -> {job.get('conclusion')}")
        for step in job.get("steps", []):
            if step.get("conclusion") not in ("success", "skipped", None):
                print(f"  failed step: {step.get('name')} ({step.get('conclusion')})")


def download_artifact(slug: str, token: str, run_id: int, dest_dir: Path) -> Path:
    artifacts = curl_json(f"{API}/repos/{slug}/actions/runs/{run_id}/artifacts", token)
    candidates = [
        a for a in artifacts.get("artifacts", []) if a.get("name") == "legado-unsigned-ipa"
    ]
    if not candidates:
        names = [a.get("name") for a in artifacts.get("artifacts", [])]
        raise SystemExit(f"Artifact legado-unsigned-ipa not found; available: {names}")
    artifact = candidates[0]
    dest_dir.mkdir(parents=True, exist_ok=True)
    zip_path = dest_dir / f"legado-unsigned-ipa-{run_id}.zip"
    curl_download(
        f"{API}/repos/{slug}/actions/artifacts/{artifact['id']}/zip", token, zip_path
    )
    extract_dir = dest_dir / f"run-{run_id}"
    if extract_dir.exists():
        shutil.rmtree(extract_dir)
    extract_dir.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path) as archive:
        archive.extractall(extract_dir)
    ipas = sorted(extract_dir.rglob("*.ipa"))
    if not ipas:
        raise SystemExit(f"No .ipa found inside {zip_path}")
    final_ipa = dest_dir / "legado-unsigned.ipa"
    shutil.copyfile(ipas[0], final_ipa)
    digest = hashlib.sha256(final_ipa.read_bytes()).hexdigest()
    print(f"IPA: {final_ipa}")
    print(f"SHA256: {digest}")
    return final_ipa


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workflow", default="build-ipa.yml")
    parser.add_argument("--branch", default="main")
    parser.add_argument("--commit", help="Use the newest run for this commit (default: branch head run)")
    parser.add_argument("--run-id", help="Use an existing run id instead of querying latest")
    parser.add_argument("--wait", action="store_true", help="Poll until the run completes")
    parser.add_argument("--timeout", type=int, default=3600, help="Seconds to wait (default 3600)")
    parser.add_argument("--output", default=str(REPO_ROOT / "artifacts"), help="Directory to store IPA")
    parser.add_argument("--info-only", action="store_true", help="Print run info only")
    args = parser.parse_args()

    slug = repo_slug()
    token = github_token()
    if args.run_id:
        run = find_run_by_id(slug, token, args.run_id)
    else:
        run = find_run(slug, token, args.workflow, args.branch, args.commit)
    print(f"run: {run.get('html_url')}", flush=True)
    print(
        f"status={run.get('status')} conclusion={run.get('conclusion')} "
        f"sha={run.get('head_sha')}",
        flush=True,
    )
    if args.info_only:
        return 0

    if args.wait and run.get("status") != "completed":
        # 已有任务在打包时先等它结束，避免同时运行两个构建任务。
        wait_for_other_runs(slug, token, args.workflow, args.branch, run.get("id"), args.timeout)
        run = wait_for_run(slug, token, run, args.timeout)
        print(f"run finished: conclusion={run.get('conclusion')}", flush=True)

    if run.get("conclusion") != "success":
        print_failed_steps(slug, token, run.get("id"))
        return 1
    download_artifact(slug, token, run.get("id"), Path(args.output))
    return 0


if __name__ == "__main__":
    sys.exit(main())
