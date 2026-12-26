"""Offline fixtures. No token, network, or Actions run required."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Dev"))
from ci_plan import decide

SHA = "a" * 40
REPO = "owner/tandem"


def prior(suite, **changes):
    quick = suite == "quick"
    return dict({
        "id": 123, "path": ".github/workflows/" + ("quick.yml" if quick else "macos.yml"),
        "event": "push" if quick else "workflow_dispatch", "head_sha": SHA,
        "head_branch": "main", "head_repository": {"full_name": REPO},
        "conclusion": "success", "html_url": "https://github.com/owner/tandem/actions/runs/123",
    }, **changes)


class Plan(unittest.TestCase):
    def action(self, suite, runs, *, branch="main", completed=None, skipped=False, expired=False):
        def fetch(route):
            if "/workflows/" in route:
                self.assertIn(f"head_sha={SHA}", route)
                return {"workflow_runs": runs}
            if "/jobs?" in route:
                job = completed or suite
                marker = "Build and package offline" if job == "regression" else "Run checks"
                step = {"name": marker, "conclusion": "skipped" if skipped else "success"}
                return {"jobs": [{"name": job, "conclusion": "success", "steps": [step]}]}
            self.assertIn("/artifacts?", route)
            return {"artifacts": [{"name": "Tandem-macOS", "expired": expired}]}
        return decide(suite, SHA, branch, REPO, fetch)[0]

    def test_reuse_only_matching_success(self):
        for suite in ["quick", "regression", "performance"]:
            run = prior(suite)
            self.assertEqual(self.action(suite, []), "run")
            self.assertEqual(self.action(suite, [run]), "skip")
            self.assertEqual(self.action(suite, [run], skipped=True), "run")
            for change in [{"conclusion": "failure"}, {"conclusion": "cancelled"},
                           {"head_sha": "b" * 40}, {"head_repository": {"full_name": "fork/repo"}},
                           {"path": "other.yml"}, {"event": "pull_request"}]:
                self.assertEqual(self.action(suite, [prior(suite, **change)]), "run")

    def test_regression_and_performance_are_independent(self):
        for want, done in [("regression", "performance"), ("performance", "regression")]:
            self.assertEqual(self.action(want, [prior(done)], completed=done), "run")

    def test_fast_forward_and_expired_package(self):
        for suite in ["quick", "regression", "performance"]:
            runs = [prior(suite, head_branch="codex/dev")]
            self.assertEqual(self.action(suite, runs, branch="codex/next"), "skip")
            self.assertEqual(self.action(suite, runs), "package" if suite == "regression" else "skip")
        self.assertEqual(self.action("regression", [prior("regression")], expired=True), "package")

    def test_rerun_only_reuses_successful_attempts(self):
        def fetch(route):
            if route.endswith("/attempts/2"):
                return prior("performance", conclusion="failure")
            if route.endswith("/attempts/1"):
                return prior("performance")
            self.assertIn("/runs/123/attempts/1/jobs?", route)
            step = {"name": "Run checks", "conclusion": "success"}
            return {"jobs": [{"name": "performance", "conclusion": "success", "steps": [step]}]}
        work, _ = decide("performance", SHA, "main", REPO, fetch, run_id=123, attempt=3)
        self.assertEqual(work, "skip")

    def test_new_dispatch_after_skipped_rerun(self):
        def fetch(route):
            if "/workflows/" in route:
                return {"workflow_runs": [prior("performance", run_attempt=2)]}
            self.assertIn("filter=all", route)
            return {"jobs": [
                {"name": "performance", "conclusion": "skipped"},
                {"name": "performance", "conclusion": "success",
                 "steps": [{"name": "Run checks", "conclusion": "success"}]},
            ]}
        self.assertEqual(decide("performance", SHA, "main", REPO, fetch)[0], "skip")

    def test_history_failure_does_not_schedule_mac(self):
        with self.assertRaises(OSError):
            decide("regression", SHA, "main", REPO, lambda _: self.fail_lookup())

    @staticmethod
    def fail_lookup():
        raise OSError("history unavailable")


if __name__ == "__main__":
    unittest.main()
