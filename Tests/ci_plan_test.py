"""Offline fixtures. No token, network, or Actions run required."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Dev"))
from ci_plan import decide, records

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

    def test_job_pagination(self):
        hit = {"name": "performance", "conclusion": "success",
               "steps": [{"name": "Run checks", "conclusion": "success"}]}
        missed = dict(hit, conclusion="skipped")

        def plan(first_page, last_page, *, retry=False):
            pages = []

            def fetch(route):
                if "/workflows/" in route:
                    return {"workflow_runs": [prior("performance")]}
                if route.endswith("/attempts/1"):
                    return prior("performance")
                self.assertEqual("/attempts/1/jobs?" in route, retry)
                self.assertEqual("filter=all" in route, not retry)
                self.assertIn("per_page=100", route)
                page = 2 if "&page=2" in route else 1
                pages.append(page)
                self.assertEqual(pages, list(range(1, len(pages) + 1)))
                if page == 2 and last_page is None:
                    raise OSError("jobs page unavailable")
                return {"total_count": 101, "jobs": first_page if page == 1 else last_page}

            work, _ = decide("performance", SHA, "main", REPO, fetch,
                             run_id=123, attempt=2 if retry else 1)
            return work, pages

        for retry in (False, True):
            with self.subTest(retry=retry):
                self.assertEqual(plan([missed] * 100, [hit], retry=retry), ("skip", [1, 2]))
                self.assertEqual(plan([hit] * 100, None, retry=retry), ("skip", [1]))
        self.assertEqual(plan([missed] * 100, [missed]), ("run", [1, 2]))
        with self.assertRaises(OSError):
            plan([missed] * 100, None)
        with self.assertRaisesRegex(RuntimeError, "Incomplete"):
            plan([missed] * 100, [])

    def test_regression_second_page_and_incomplete_listings(self):
        run = prior("regression")
        job = {"name": "regression", "conclusion": "success",
               "steps": [{"name": "Build and package offline", "conclusion": "success"}]}
        artifact = {"name": "Tandem-macOS", "expired": False}
        rows = {"workflow_runs": (run, dict(run, head_sha="b" * 40)),
                "jobs": (job, dict(job, conclusion="skipped")),
                "artifacts": (artifact, dict(artifact, expired=True))}

        def plan(target, scenario):
            pages = []

            def fetch(route):
                key = ("workflow_runs" if "/workflows/" in route else
                       "artifacts" if "/artifacts?" in route else "jobs")
                match, other = rows[key]
                if key != target:
                    return {key: [match], "total_count": 1}
                self.assertIn("per_page=100", route)
                pages.append(len(pages) + 1)
                self.assertLessEqual(len(pages), 2)
                self.assertTrue(route.endswith(f"&page={len(pages)}"))
                if len(pages) == 1:
                    batch = [other] * (99 if scenario == "short" else 100)
                    if scenario == "early":
                        batch[0] = match
                    return {key: batch, "total_count": 101}
                if scenario == "error":
                    raise OSError("missing second page")
                if scenario == "empty":
                    return {key: []}  # The first page already promised 101 records.
                return {key: [match if scenario == "hit" else other], "total_count": 101}

            work, _ = decide("regression", SHA, "main", REPO, fetch)
            return work, pages

        for target in rows:
            with self.subTest(target=target):
                self.assertEqual(plan(target, "hit"), ("skip", [1, 2]))
                self.assertEqual(plan(target, "early"), ("skip", [1]))
                miss = "package" if target == "artifacts" else "run"
                self.assertEqual(plan(target, "miss"), (miss, [1, 2]))
                with self.assertRaises(OSError):
                    plan(target, "error")
                for case in ["short", "empty"]:
                    with self.assertRaisesRegex(RuntimeError, "Incomplete"):
                        plan(target, case)

    def test_invalid_counts_and_exact_page_boundaries(self):
        def pages(*values):
            responses = iter(values)
            return list(records("fixture?per_page=100", "jobs", lambda _: next(responses)))

        first = {"jobs": [{}] * 100, "total_count": 100}
        self.assertEqual(len(pages(first)), 100)
        self.assertEqual(len(pages({"jobs": first["jobs"]}, {"jobs": [{}]})), 101)
        for count in (-1, False, None, "1", 0):
            with self.assertRaises(RuntimeError):
                pages({"jobs": [{}], "total_count": count})
        with self.assertRaisesRegex(RuntimeError, "Inconsistent"):
            pages(dict(first, total_count=101), {"jobs": [], "total_count": 100})
        for bad in (None, {}, [{}] * 101):
            with self.assertRaisesRegex(RuntimeError, "Invalid"):
                pages({"jobs": bad})

    def test_history_failure_does_not_schedule_mac(self):
        with self.assertRaises(OSError):
            decide("regression", SHA, "main", REPO, lambda _: self.fail_lookup())

    @staticmethod
    def fail_lookup():
        raise OSError("history unavailable")


if __name__ == "__main__":
    unittest.main()
