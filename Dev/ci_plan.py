"""Read-only Actions history lookup, before starting any macOS runner."""
import json
import os
import subprocess
import sys


def api(path):
    result = subprocess.check_output(["gh", "api", path], text=True)
    return json.loads(result)


def records(url, key, fetch):
    """A partial listing must never authorize a new macOS job."""
    page = 1
    total = None
    while True:
        result = fetch(f"{url}&page={page}")
        batch = result[key]
        if not isinstance(batch, list) or len(batch) > 100:
            raise RuntimeError(f"Invalid Actions {key} page")
        if "total_count" in result:
            count = result["total_count"]
            if type(count) is not int or count < 0 or (total is not None and count != total):
                raise RuntimeError(f"Inconsistent Actions {key} count")
            total = count
        seen = (page - 1) * 100 + len(batch)
        if total is not None and (seen > total or (len(batch) < 100 and seen < total)):
            raise RuntimeError(f"Incomplete Actions {key} page")
        yield from batch
        if len(batch) < 100 or seen == total:
            return
        page += 1


def history(root, workflow, event, sha, fetch, run_id, attempt):
    # A re-run replaces the visible status of its own run with "in_progress".
    # Inspect earlier attempts as well so "Re-run all jobs" reuses a success.
    for number in range(attempt - 1, 0, -1):
        suffix = f"/attempts/{number}"
        yield fetch(f"{root}/runs/{run_id}{suffix}"), suffix
    route = (f"{root}/workflows/{workflow}/runs?event={event}&head_sha={sha}"
             "&status=success&per_page=100")
    for run in records(route, "workflow_runs", fetch):
        yield run, ""


def jobs(url, fetch):
    # filter=all can include hundreds of jobs across attempts.
    return records(url, "jobs", fetch)


def decide(suite, sha, branch, repo, fetch=api, *, run_id=None, attempt=1):
    """Return (work, prior run URL). API failures must not start expensive jobs."""
    workflow = "quick.yml" if suite == "quick" else "macos.yml"
    event = "push" if suite == "quick" else "workflow_dispatch"
    root = f"repos/{repo}/actions"
    previous = None
    for run, attempt_path in history(root, workflow, event, sha, fetch, run_id, attempt):
        if not (run["event"] == event and run["head_sha"] == sha
                and run["conclusion"] == "success"
                and run["path"] == f".github/workflows/{workflow}"
                and (run.get("head_repository") or {}).get("full_name") == repo):
            continue
        # Jobs skipped by a prior gate don't count as a passed test suite.
        url = run["html_url"]
        prior = f"{root}/runs/{run['id']}"
        # A successful run may have ended with a no-op re-run. For a
        # completed run, look for completed work across all its attempts.
        jobs_url = f"{prior}{attempt_path}/jobs?per_page=100"
        if not attempt_path:
            jobs_url += "&filter=all"
        marker = "Build and package offline" if suite == "regression" else "Run checks"
        if not any(j["name"] == suite and j["conclusion"] == "success"
                   and any(s["name"] == marker and s["conclusion"] == "success"
                           for s in (j.get("steps") or [])) for j in jobs(jobs_url, fetch)):
            continue
        if suite != "regression":
            return "skip", url
        previous = url
        # A fast-forward to main can reuse the tests but must issue its
        # own trusted package. Never promote a feature-branch artifact.
        if branch == "main" and run["head_branch"] != "main":
            continue
        artifacts = records(f"{prior}/artifacts?per_page=100", "artifacts", fetch)
        if any(a["name"] == "Tandem-macOS" and not a["expired"] for a in artifacts):
            return "skip", url
    return ("package", previous) if previous else ("run", None)


def main():
    suite = sys.argv[1]
    event = os.environ["GITHUB_EVENT_NAME"]
    if (suite, event) not in {("quick", "push"), ("regression", "workflow_dispatch"),
                              ("performance", "workflow_dispatch")}:
        raise SystemExit("Unexpected CI suite or event")
    work, previous = decide(suite, os.environ["GITHUB_SHA"], os.environ["GITHUB_REF_NAME"],
                            os.environ["GITHUB_REPOSITORY"], run_id=os.environ["GITHUB_RUN_ID"],
                            attempt=int(os.environ["GITHUB_RUN_ATTEMPT"]))
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        print(f"work={work}", file=out)
    if previous:
        note = "Reusing successful checks" if work == "skip" else "Packaging only"
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
            print(f"{note} · [Previous {suite} run]({previous})", file=out)
    print(f"{suite}: {work}")


if __name__ == "__main__":
    main()
