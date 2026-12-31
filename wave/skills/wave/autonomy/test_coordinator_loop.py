"""coordinator_loop's tracker updates (INNOV-463): hold and merge reach Jira and ClickUp
through the tick's adapter (jira_tracker.tracker_for), never on an unset tracker, and a
failing tracker never crashes the loop (a crash leaves every worker unsupervised).

Run: python test_coordinator_loop.py
"""
from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import types
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import clickup_tracker  # noqa: E402
import coordinator_loop as cl  # noqa: E402
import jira_tracker  # noqa: E402
import linear_tracker  # noqa: E402

# an empty control folder: a real STOP on this machine must not pause the merges these tests expect
os.environ["WAVE_CONTROL_DIR"] = tempfile.mkdtemp()

CONFIGS = {
    "jira": "WAVE_TRACKER=jira\nWAVE_JIRA_SITE=example.atlassian.net\nWAVE_QUEUE='project = ABC'\n",
    "clickup": "WAVE_TRACKER=clickup\nWAVE_CLICKUP_LIST=901\n",
    "linear": "WAVE_TRACKER=linear\nWAVE_QUEUE='team = ABC'\n",
    "unset":"WAVE_QUEUE='project = ABC'\n",
}
# env beats the file in load_autonomy_config; a developer's shell must not pick the tracker
CLEAR = ("WAVE_TRACKER", "WAVE_QUEUE", "WAVE_JIRA_SITE", "WAVE_CLICKUP_LIST", "WAVE_CLICKUP_SPACE",
         "WAVE_CLICKUP_TEAM", "WAVE_STATE_HELD", "WAVE_STATE_START", "WAVE_STATE_DONE")


class Stub:
    made: list["Stub"] = []
    fail = False

    def __init__(self, **kw):
        self.kw, self.calls = kw, []
        Stub.made.append(self)

    def set_status(self, key, state):
        if Stub.fail:
            raise RuntimeError("transition refused")
        self.calls.append(("status", key, state))

    def comment(self, key, body):
        self.calls.append(("comment", key, body))


def issue(status="done", pr=12):
    return {"tier": "normal", "task": "t1", "dispatch": "d1", "slug": "abc-7", "status": status,
            "pr": pr, "reason": "", "rebased": False}


class CoordinatorTracker(unittest.TestCase):
    def setUp(self):
        Stub.made, Stub.fail = [], False
        self.tmp = Path(tempfile.mkdtemp())
        env = {k: v for k, v in os.environ.items() if k not in CLEAR}
        env["WAVE_STATE_START"] = "In Progress"
        p = mock.patch.dict(os.environ, env, clear=True)
        p.start(); self.addCleanup(p.stop)
        for target in (mock.patch.object(jira_tracker, "JiraTrackerAdapter", Stub),
                       mock.patch.object(clickup_tracker, "ClickUpTrackerAdapter", Stub),
                       mock.patch.object(linear_tracker, "LinearTrackerAdapter", Stub),
                       mock.patch.object(cl, "oj", lambda *a: {}),
                       mock.patch.object(cl, "log", lambda *a: None),
                       mock.patch.object(cl, "gh", self.fake_gh),
                       mock.patch.object(cl.subprocess, "run", lambda *a, **k: types.SimpleNamespace(returncode=0))):
            target.start(); self.addCleanup(target.stop)
        cl._TRACKER.clear()
        self.addCleanup(cl._TRACKER.clear)

    merged = False  # what `gh pr view --json state` reports before the loop merges

    def fake_gh(self, *args):
        if args[:2] == ("pr", "view") and "state" in args:
            return json.dumps({"state": "MERGED" if self.merged else "OPEN"})
        if args[:2] == ("pr", "view") and "mergeCommit" in args:
            return json.dumps({"mergeCommit": {"oid": "abc123def456"}})
        return ""

    def use(self, tracker):
        cfg = self.tmp / f"{tracker}.env"
        cfg.write_text(CONFIGS[tracker], encoding="utf-8")
        cl.CONFIG = str(cfg)

    def settle(self, verdict, v=None):
        d = {"issues": {"ABC-7": v or issue()}}
        with mock.patch.object(cl, "gate", lambda pr: verdict):
            cl.settle(d)
        return d["issues"]["ABC-7"]

    def calls(self):
        return [c for s in Stub.made for c in s.calls]

    def test_hold_moves_status_and_comments_reason_and_pr(self):
        for tracker in ("jira", "clickup", "linear"):
            with self.subTest(tracker=tracker):
                Stub.made = []; cl._TRACKER.clear(); self.use(tracker)
                v = self.settle("HOLD: TIER risk")
                self.assertEqual(v["status"], "held")
                calls = self.calls()
                self.assertIn(("status", "ABC-7", "In Progress"), calls)
                comments = [c[2] for c in calls if c[0] == "comment"]
                self.assertEqual(len(comments), 1, calls)
                self.assertIn("HOLD: TIER risk", comments[0])
                self.assertIn("#12", comments[0])

    def test_stop_hold_comments_but_leaves_the_ticket_in_progress(self):
        # the STOP-ended worker left the ticket In Progress for a later run; WAVE_STATE_HELD must not move it
        os.environ["WAVE_STATE_HELD"] = "On Hold"
        self.use("jira")
        cl.track_hold("ABC-7", dict(issue(status="held", pr=None), reason="stopped by STOP after step test; branch b pushed"))
        self.assertEqual(self.calls(), [("comment", "ABC-7", "wave: held - stopped by STOP after step test; branch b pushed")])

    def test_hold_state_prefers_wave_state_held(self):
        os.environ["WAVE_STATE_HELD"] = "On Hold"
        self.use("jira")
        self.settle("HOLD: MIGRATION: yes")
        self.assertIn(("status", "ABC-7", "On Hold"), self.calls())

    def test_merge_comments_pr_and_sha_without_status_move(self):
        for tracker in ("jira", "clickup"):
            with self.subTest(tracker=tracker):
                Stub.made = []; cl._TRACKER.clear(); self.use(tracker)
                v = self.settle("MERGE")
                self.assertEqual(v["status"], "merged")
                calls = self.calls()
                self.assertEqual([c[0] for c in calls], ["comment"], calls)
                self.assertIn("#12", calls[0][2])
                self.assertIn("abc123def456", calls[0][2])

    def test_pr_merged_outside_the_loop_is_held_without_rewinding_the_ticket(self):
        # a self-merged PR never passed gate.py: it must not count as a clean merge
        # (walked, swept now), and its ticket keeps the worker's done state
        self.use("jira")
        self.merged = True
        for verdict in ("MERGE", "HOLD: TIER risk", "PENDING: mergeable UNKNOWN"):
            with self.subTest(verdict=verdict):
                v = self.settle(verdict, issue())
                self.assertEqual(v["status"], "held")
                self.assertIn("never gated", v["reason"])
        calls = self.calls()
        self.assertNotIn("status", [c[0] for c in calls])
        self.assertEqual(len(calls), 3)

    def test_resume_puts_a_hand_merged_held_ticket_back_to_done_once(self):
        os.environ["WAVE_STATE_DONE"] = "Validate"
        self.use("jira")
        self.merged = True
        d = {"issues": {"ABC-7": issue(status="held")}}
        cl.reconcile(d); cl.reconcile(d)   # a second --resume must not repeat it
        self.assertEqual(d["issues"]["ABC-7"]["status"], "held")
        calls = self.calls()
        self.assertEqual([c[0] for c in calls], ["status", "comment"])
        self.assertEqual(calls[0], ("status", "ABC-7", "Validate"))

    def test_resume_leaves_an_open_held_pr_alone(self):
        self.use("jira")
        d = {"issues": {"ABC-7": issue(status="held")}}
        cl.reconcile(d)
        self.assertEqual(self.calls(), [])

    def test_failed_merge_call_on_a_landed_merge_is_merged(self):
        self.use("jira")
        ran = []

        def run(*a, **k):
            ran.append(a); self.merged = True   # the merge landed, gh still exited non-zero
            return types.SimpleNamespace(returncode=1)
        with mock.patch.object(cl.subprocess, "run", run):
            v = self.settle("MERGE")
        self.assertTrue(ran)
        self.assertEqual(v["status"], "merged")
        self.assertEqual([c[0] for c in self.calls()], ["comment"])

    def test_unset_tracker_makes_no_tracker_call(self):
        self.use("unset")
        self.assertEqual(self.settle("HOLD: TIER risk")["status"], "held")
        self.assertEqual(self.settle("MERGE")["status"], "merged")
        self.assertEqual(Stub.made, [])

    def test_raising_tracker_still_settles_and_still_comments(self):
        Stub.fail = True
        self.use("jira")
        v = self.settle("HOLD: TIER risk")
        self.assertEqual(v["status"], "held")
        self.assertEqual([c[0] for c in self.calls()], ["comment"])

    def test_stop_pauses_a_merge_verdict_and_resume_merges_it(self):
        # INNOV-481: STOP pauses auto-merge; the PR is labelled and commented, the ticket keeps done
        self.use("jira")
        edits, runs = [], []
        real_gh = self.fake_gh
        gh = lambda *a: (edits.append(a), real_gh(*a))[1]
        run = lambda a, **k: (runs.append(a), types.SimpleNamespace(returncode=0))[1]
        with mock.patch.object(cl, "gh", gh), mock.patch.object(cl.subprocess, "run", run):
            with mock.patch.object(cl, "stop_present", lambda: True):
                d = {"issues": {"ABC-7": issue()}}
                with mock.patch.object(cl, "gate", lambda pr: "MERGE"):
                    cl.settle(d)
                v = d["issues"]["ABC-7"]
                self.assertEqual(v["status"], "paused")
                self.assertFalse([a for a in runs if a[:3] == ["gh", "pr", "merge"]])
                self.assertIn(("pr", "edit", "12", "--add-label", "wave-held"), edits)
                self.assertIn(("pr", "comment", "12", "--body", cl.PAUSED), edits)
                self.assertNotIn("status", [c[0] for c in self.calls()])
                out = io.StringIO()
                with redirect_stdout(out): cl.report(dict(d, run="r1"), "skipped")
                self.assertIn("paused by STOP 1 (ABC-7 #12;", out.getvalue())
                self.assertIn("held 0", out.getvalue())
                cl.reconcile(d)   # a --resume while STOP is still there keeps it paused
                self.assertEqual(v["status"], "paused")
            cl.reconcile(d)
            self.assertEqual(v["status"], "done")
            with mock.patch.object(cl, "gate", lambda pr: "MERGE"):
                cl.settle(d)
            self.assertEqual(v["status"], "merged")
            self.assertTrue([a for a in runs if a[:3] == ["gh", "pr", "merge"]])
            self.assertIn(("pr", "edit", "12", "--remove-label", "wave-held"), edits)

    def test_paused_pr_whose_checks_failed_is_held_with_the_check(self):
        self.use("jira")
        edits = []
        real_gh = self.fake_gh
        with mock.patch.object(cl, "gh", lambda *a: (edits.append(a), real_gh(*a))[1]):
            d = {"issues": {"ABC-7": dict(issue(status="paused"), pausedByStop=True)}}
            with mock.patch.object(cl, "stop_present", lambda: False):
                cl.reconcile(d)
            v = self.settle("HOLD: check test fail", d["issues"]["ABC-7"])
        self.assertEqual(v["status"], "held")
        self.assertIn("check test fail", v["reason"])
        self.assertNotIn(("pr", "edit", "12", "--remove-label", "wave-held"), edits)

    def test_no_stop_merges_as_before(self):
        self.use("jira")
        with mock.patch.object(cl, "stop_present", lambda: False):
            self.assertEqual(self.settle("MERGE")["status"], "merged")

    def test_unbuildable_tracker_still_settles(self):
        self.use("jira")
        with mock.patch.object(jira_tracker, "JiraTrackerAdapter", side_effect=jira_tracker.JiraError("no JQL")):
            self.assertEqual(self.settle("MERGE")["status"], "merged")

    def test_hold_without_pr_number_still_reaches_tracker(self):
        self.use("jira")
        with mock.patch.object(cl, "pr_number", lambda v: None):
            v = self.settle("MERGE", issue(pr=None))
        self.assertEqual(v["status"], "held")
        self.assertIn(("status", "ABC-7", "In Progress"), self.calls())

    def test_worker_question_hold_reaches_tracker(self):
        self.use("jira")
        d = {"issues": {"ABC-7": issue(status="running")}}
        msg = {"type": "question", "body": "which table?", "payload": {"dispatchId": "d1", "taskId": "t1"}}
        with mock.patch.object(cl, "oj", lambda *a: {"messages": [msg]}):
            cl.consume(d)
        self.assertEqual(d["issues"]["ABC-7"]["status"], "held")
        calls = self.calls()
        self.assertIn(("status", "ABC-7", "In Progress"), calls)
        self.assertTrue(any("which table?" in c[2] for c in calls if c[0] == "comment"), calls)


TURN_END = ("Worker structworker_1b4769ae ended its turn without sending worker_done for task "
            "task_9ba74bc414cb")   # Orca's wording, from run_634d93c19dcc's state file


class TurnEndEscalation(unittest.TestCase):
    """INNOV-464: Orca escalates every time a Claude worker's turn ends (a background review, an
    advisor call). A live worker is waited on, up to WAVE_TURN_END_GRACE_MIN; a real question or
    any other escalation still holds."""

    def setUp(self):
        self.now = 1_000_000.0
        self.liveness = "live"
        self.inbox = []        # messages the next consume() receives
        self.shown = []        # worker-show calls
        env = {k: v for k, v in os.environ.items() if k not in CLEAR + ("WAVE_TURN_END_GRACE_MIN",)}
        p = mock.patch.dict(os.environ, env, clear=True)
        p.start(); self.addCleanup(p.stop)
        for target in (mock.patch.object(cl, "oj", self.fake_oj),
                       mock.patch.object(cl, "log", lambda *a: None),
                       mock.patch.object(cl, "track", lambda *a, **k: None),
                       mock.patch.object(cl.time, "time", lambda: self.now)):
            target.start(); self.addCleanup(target.stop)
        self.d = {"issues": {"ABC-7": issue(status="running", pr=None)}}

    def fake_oj(self, *args):
        if args[:2] == ("orchestration", "worker-show"):
            self.shown.append(args)
            return {"dispatchId": "d1", "state": "running", "liveness": self.liveness}
        if args[:2] == ("orchestration", "check") and "--wait" in args:
            msgs, self.inbox = self.inbox, []
            return {"messages": msgs}
        return {}

    def send(self, type_, body, **payload):
        self.inbox.append({"type": type_, "body": body,
                           "payload": dict({"dispatchId": "d1", "taskId": "t1"}, **payload)})
        cl.consume(self.d)
        return self.d["issues"]["ABC-7"]

    def test_live_worker_is_not_held_and_its_pr_is_gated_on_worker_done(self):
        v = self.send("escalation", TURN_END)
        self.assertEqual(v["status"], "running")
        self.assertTrue(self.shown)
        self.now += 20 * 60
        v = self.send("worker_done", "DONE - ABC-7 - PR #303", outcome="succeeded")
        self.assertEqual((v["status"], v["pr"]), ("done", 303))
        seen = []
        with mock.patch.object(cl, "gate", lambda pr: seen.append(pr) or "MERGE"), \
                mock.patch.object(cl, "gh", lambda *a: json.dumps({"state": "OPEN"})), \
                mock.patch.object(cl.subprocess, "run", lambda *a, **k: types.SimpleNamespace(returncode=0)):
            cl.settle(self.d)
        self.assertEqual(seen, [303])
        self.assertEqual(v["status"], "merged")

    def test_worker_ended_by_stop_is_held_as_stopped_not_failed(self):
        # INNOV-454/478: a worker that ended at a step boundary on STOP is parked on purpose. The
        # proof is the record worker_step_commit wrote in the run's status.json, not the worker's
        # phrase and not whether STOP still exists when the coordinator polls.
        line = "stopped by STOP after step implement; branch wave/abc-7 NOT pushed (no remote)"
        main = Path(tempfile.mkdtemp())
        mp = mock.patch.object(cl, "MAIN", str(main)); mp.start(); self.addCleanup(mp.stop)
        moves = []
        tp = mock.patch.object(cl, "track", lambda k, status=None, comment=None: moves.append(status))
        tp.start(); self.addCleanup(tp.stop)
        os.environ["WAVE_STATE_HELD"] = "To Do"
        with mock.patch.object(cl, "stop_present", lambda: True):   # STOP still there, but no record
            v = self.send("worker_done", "ABC-7: " + line, outcome="failed")
        self.assertEqual((v["reason"], moves), ("worker failed: ABC-7: " + line, ["To Do"]))   # rewound as before
        run = main / ".claude" / "wave" / "runs" / "abc-7"
        run.mkdir(parents=True)
        at = "2026-12-08T12:00:00+00:00"   # when the worker parked
        t = 1796731200.0                   # the same instant, as the coordinator's clock reads it
        (run / "status.json").write_text("﻿" + json.dumps({"stopped": line, "step_at": at}), encoding="utf-8")
        (main / ".claude" / "wave" / "status.json").write_text(json.dumps({"stopped": line, "step_at": at}), encoding="utf-8")
        self.assertEqual(cl.stop_recorded("..", {}), "")   # runs/../status.json: a key is one path component
        # parked after this dispatch: held with the recorded line (a failed push stays visible), no status move.
        # A park from a previous attempt does not vouch for this one, even when its body echoes the old line.
        for dispatched, want in ((t - 60, ("held", line, [None])), (t + 60, ("held", "worker failed: ABC-7: " + line, ["To Do"]))):
            self.d = {"issues": {"ABC-7": dict(issue(status="running", pr=None), dispatchedAt=dispatched)}}
            moves.clear()
            with mock.patch.object(cl, "stop_present", lambda: False):   # STOP deleted before consume
                v = self.send("worker_done", "ABC-7: " + line, outcome="failed")
            self.assertEqual((v["status"], v["reason"], moves), want)
        # a park whose worker_done was lost (INNOV-480's recovery path) is still a park, not a rewind
        for dispatched, want in ((t - 60, (line, [None])), (t + 60, (cl.NO_DELIVERY + "; no PR", ["To Do"]))):
            self.d = {"issues": {"ABC-7": dict(issue(status="running", pr=None), dispatchedAt=dispatched)}}
            moves.clear()
            with mock.patch.object(cl, "oj", lambda *a: {"stage": "settled", "state": "failed"}):
                cl.recover_settled(self.d)
            self.assertEqual((self.d["issues"]["ABC-7"]["reason"], moves), want)

    def test_worker_no_longer_live_is_held(self):
        self.liveness = "exited"
        v = self.send("escalation", TURN_END)
        self.assertEqual(v["status"], "held")
        self.assertIn("not live", v["reason"])

    def test_unverifiable_or_unreadable_worker_waits_but_only_up_to_the_cap(self):
        # 'unverifiable' is Orca's "no status heartbeat lately" (a long review.sh), not dead; an
        # unreadable worker-show is unknown. Neither holds at once, and neither waits past the cap.
        boom = lambda *a: (_ for _ in ()).throw(ValueError("bad json")) \
            if a[:2] == ("orchestration", "worker-show") else self.fake_oj(*a)  # noqa: E731
        for case in ("unverifiable", "raises", "empty"):
            with self.subTest(case=case):
                self.d = {"issues": {"ABC-7": issue(status="running", pr=None)}}
                self.liveness = None if case == "empty" else case
                with mock.patch.object(cl, "oj", boom if case == "raises" else self.fake_oj):
                    self.assertEqual(self.send("escalation", TURN_END)["status"], "running")
                    self.now += 61 * 60
                    cl.consume(self.d)
                v = self.d["issues"]["ABC-7"]
                self.assertEqual(v["status"], "held")
                self.assertIn("60 min", v["reason"])

    def test_live_worker_past_the_grace_cap_is_held_without_another_message(self):
        self.send("escalation", TURN_END)
        self.now += 59 * 60
        cl.consume(self.d)   # no message: the parked worker is re-checked on the poll
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "running")
        self.now += 2 * 60
        cl.consume(self.d)
        v = self.d["issues"]["ABC-7"]
        self.assertEqual(v["status"], "held")
        self.assertIn("60 min", v["reason"])

    def test_cap_hold_labels_the_pr_and_keeps_the_worktree(self):
        # the worker is usually still working, and its late worker_done is ignored: the
        # wave-held label is what tells a human this PR needs them
        edits, calls = [], []
        oj = lambda *a: calls.append(a) or ({"worktrees": [{"displayName": "abc-7", "linkedPR": {"number": 41}}]}
                                           if a[:2] == ("worktree", "list") else self.fake_oj(*a))  # noqa: E731
        with mock.patch.object(cl, "oj", oj), mock.patch.object(cl, "gh", lambda *a: edits.append(a) or ""):
            self.send("escalation", TURN_END)
            self.assertEqual(edits, [])
            self.now += 61 * 60
            cl.consume(self.d)
        v = self.d["issues"]["ABC-7"]
        self.assertEqual((v["status"], v["pr"]), ("held", 41))
        self.assertIn(("pr", "edit", "41", "--add-label", "wave-held"), edits)
        self.assertIn(("orchestration", "worker-retain", "--dispatch", "d1"), calls)

    def test_later_turn_ends_do_not_reset_the_clock(self):
        self.send("escalation", TURN_END)
        self.now += 40 * 60
        self.assertEqual(self.send("escalation", TURN_END)["status"], "running")
        self.now += 21 * 60
        self.assertEqual(self.send("escalation", TURN_END)["status"], "held")

    def test_parked_worker_that_exits_is_held_on_the_poll(self):
        self.send("escalation", TURN_END)
        self.liveness = "exited"
        cl.consume(self.d)
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "held")

    def test_grace_comes_from_the_env_and_a_bad_value_falls_back(self):
        os.environ["WAVE_TURN_END_GRACE_MIN"] = "5"
        self.send("escalation", TURN_END)
        self.now += 6 * 60
        cl.consume(self.d)
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "held")
        for bad in ("soon", "nan", "inf", "0", "-5"):
            with self.subTest(bad=bad):
                # falls back to 60: still waiting at 30 min, held past 60 (nan/inf never would be)
                os.environ["WAVE_TURN_END_GRACE_MIN"] = bad
                self.d = {"issues": {"ABC-7": issue(status="running", pr=None)}}
                self.send("escalation", TURN_END)
                self.now += 30 * 60
                cl.consume(self.d)
                self.assertEqual(self.d["issues"]["ABC-7"]["status"], "running")
                self.now += 31 * 60
                cl.consume(self.d)
                self.assertEqual(self.d["issues"]["ABC-7"]["status"], "held")

    def test_worker_done_in_the_same_batch_wins_over_its_turn_end(self):
        # the worker yielded, then finished and exited before the coordinator read the queue:
        # the turn-end must not hold it and swallow the worker_done that follows it
        self.liveness = "exited"
        self.inbox.append({"type": "escalation", "body": TURN_END,
                           "payload": {"dispatchId": "d1", "taskId": "t1"}})
        v = self.send("worker_done", "DONE - ABC-7 - PR #303", outcome="succeeded")
        self.assertEqual((v["status"], v["pr"]), ("done", 303))

    def test_unverifiable_with_a_detail_still_waits(self):
        # concise worker-show renders "unverifiable (<detail>)" when the projection has one
        self.liveness = "unverifiable (stale_status)"
        self.assertEqual(self.send("escalation", TURN_END)["status"], "running")
        self.liveness = "exited (process gone)"
        cl.consume(self.d)
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "held")

    def test_questions_and_other_escalations_still_hold_while_live(self):
        # the phrase quoted inside another escalation (a worker's last output) is not Orca's turn-end
        quoted = "Worker hit an error. Last output: ... " + TURN_END
        for type_, body in (("question", "which table?"), ("escalation", "worker reports a blocker"),
                            ("escalation", quoted), ("question", TURN_END)):
            with self.subTest(type=type_):
                self.d = {"issues": {"ABC-7": issue(status="running", pr=None)}}
                v = self.send(type_, body)
                self.assertEqual(v["status"], "held")
                self.assertIn("needs human", v["reason"])


class SettledRecovery(unittest.TestCase):
    """INNOV-480: a wedged or dead loop consumed worker_done, so the dispatch settled and its
    message will never come again. --resume and every poll gate it from worker-show instead."""

    send = TurnEndEscalation.send   # its fixtures, not its tests

    def setUp(self):
        TurnEndEscalation.setUp(self)
        self.show = {"state": "succeeded", "stage": "settled", "liveness": "exited",
                     "workspace": "r1::/w/abc-7"}
        self.rows = [{"id": "r2::/x/abc-7", "displayName": "abc-7", "branch": "refs/heads/other"},
                     {"id": "r1::/w/abc-7", "displayName": "abc-7", "branch": "refs/heads/wave/abc-7"}]
        self.prs = {"wave/abc-7": [{"number": 329}]}
        self.gh_calls, self.gated = [], []
        for target in (mock.patch.object(cl, "gh", self.fake_gh),
                       mock.patch.object(cl, "gate", lambda pr: self.gated.append(pr) or "MERGE"),
                       mock.patch.object(cl.subprocess, "run", lambda *a, **k: types.SimpleNamespace(returncode=0))):
            target.start(); self.addCleanup(target.stop)

    def fake_oj(self, *args):
        if args[:2] == ("orchestration", "worker-show"):
            self.shown.append(args); return dict(self.show)
        if args[:2] == ("worktree", "list"):
            return {"worktrees": self.rows}
        return TurnEndEscalation.fake_oj(self, *args)

    def fake_gh(self, *args):
        self.gh_calls.append(args)
        if args[:2] == ("pr", "list"):
            return json.dumps(self.prs.get(args[args.index("--head") + 1], []))
        if args[:2] == ("pr", "view") and "state" in args:
            return json.dumps({"state": "OPEN"})
        return ""

    def resume(self):
        tmp = Path(tempfile.mkdtemp())
        polls, consume = [], cl.consume

        def bounded(d):   # the bug is a loop that waits forever: fail instead of hanging the suite
            polls.append(1)
            if len(polls) > 3: raise AssertionError("still waiting for a worker_done that never comes")
            consume(d)
        with mock.patch.object(cl, "STATE", str(tmp / "s.json")), mock.patch.object(cl, "LOCK", str(tmp / "s.json.lock")), \
                mock.patch.object(cl, "consume", bounded), mock.patch.object(cl.time, "sleep", lambda s: None):
            cl.save(self.d); cl.main(); return cl.load()["issues"]["ABC-7"]

    def test_resume_gates_a_settled_dispatch_without_any_worker_done(self):
        v = self.resume()
        self.assertEqual((v["status"], v["pr"]), ("merged", 329))
        self.assertEqual(self.gated, [329])
        # its own worktree's branch (by identity, not the same-named row of another repo), any PR state
        self.assertIn(("pr", "list", "--head", "wave/abc-7", "--state", "all", "--json", "number,state"), self.gh_calls)

    def test_settled_without_a_pr_is_held_with_the_reason(self):
        self.prs = {}
        v = self.resume()
        self.assertEqual((v["status"], v["reason"]), ("held", "worker settled without worker_done delivery; no PR"))
        self.assertEqual(self.gated, [])

    def test_settled_failed_dispatch_is_held_not_gated(self):
        self.show["state"] = "failed"
        v = self.resume()
        self.assertEqual(v["status"], "held")
        self.assertIn("worker settled without worker_done delivery", v["reason"])
        self.assertEqual(self.gated, [])

    def test_every_poll_recovers_a_settled_dispatch_even_one_parked_on_a_turn_end(self):
        self.show = {"state": "running", "liveness": "live"}
        self.send("escalation", TURN_END)
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "running")
        self.show = {"state": "succeeded", "stage": "settled", "liveness": "exited", "workspace": "r1::/w/abc-7"}
        cl.consume(self.d)   # no message; exited would hold a parked worker, settled gates it instead
        v = self.d["issues"]["ABC-7"]
        self.assertEqual((v["status"], v["pr"]), ("done", 329))

    def test_a_name_match_never_asks_gh_by_branch(self):
        # names collide across repos; only worker-show's workspace identity reaches gh
        self.assertIsNone(cl.pr_number(issue(status="running", pr=None)))
        self.assertFalse([c for c in self.gh_calls if c[:2] == ("pr", "list")])

    def test_the_open_pr_on_a_reused_branch_wins_over_an_older_merged_one(self):
        self.prs = {"wave/abc-7": [{"number": 300, "state": "MERGED"}, {"number": 329, "state": "OPEN"}]}
        cl.consume(self.d)
        self.assertEqual(self.d["issues"]["ABC-7"]["pr"], 329)

    def test_settled_without_a_workspace_never_matches_by_name(self):
        # the same-named row below has a linkedPR; without worker-show's identity it may be another repo's
        self.show.pop("workspace")
        self.rows = [{"id": "r2::/x/abc-7", "displayName": "abc-7", "linkedPR": {"number": 7}}]
        cl.consume(self.d)
        v = self.d["issues"]["ABC-7"]
        self.assertEqual((v["status"], v["pr"], v["reason"]), ("held", None, "worker settled without worker_done delivery; no PR"))
        self.assertFalse([c for c in self.gh_calls if c[:2] == ("pr", "edit")])

    def test_a_worker_done_in_the_batch_wins_over_the_settled_lookup(self):
        v = self.send("worker_done", "DONE - ABC-7 - PR #303", outcome="succeeded")
        self.assertEqual((v["status"], v["pr"]), ("done", 303))
        self.assertFalse([c for c in self.gh_calls if c[:2] == ("pr", "list")])

    def test_unreadable_worker_show_or_gh_never_crashes_the_poll(self):
        boom = lambda *a: (_ for _ in ()).throw(ValueError("bad json"))             if a[:2] == ("orchestration", "worker-show") else self.fake_oj(*a)  # noqa: E731
        with mock.patch.object(cl, "oj", boom):
            cl.consume(self.d)
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "running")
        with mock.patch.object(cl, "gh", lambda *a: ""):
            cl.consume(self.d)
        self.assertEqual(self.d["issues"]["ABC-7"]["status"], "held")   # settled, PR unreadable: no PR


class LogFile(CoordinatorTracker):
    """INNOV-480: the loop logs to a file next to the state, never to the pipe of the job that
    launched it. At the 2h job cap that pipe's reader died and the loop wedged on a write."""

    def test_a_loop_whose_stdout_is_closed_keeps_consuming_and_gating(self):
        self.use("unset")
        tmp = Path(tempfile.mkdtemp())
        dead = io.StringIO(); dead.close()
        msg = {"type": "worker_done", "body": "DONE - ABC-7 - PR #12",
               "payload": {"dispatchId": "d1", "taskId": "t1", "outcome": "succeeded"}}
        oj = lambda *a: {"messages": [msg]} if a[:2] == ("orchestration", "check") and "--wait" in a else {}  # noqa: E731
        d = {"issues": {"ABC-7": issue(status="running", pr=None)}}
        log = mock.patch.object(cl, "log", LogFile.real_log)
        with mock.patch.object(cl, "STATE", str(tmp / ".wave-run.run_x.json")), mock.patch.object(cl, "oj", oj), \
                log, mock.patch.object(cl.sys, "stdout", dead), mock.patch.object(cl, "gate", lambda pr: "MERGE"):
            cl.consume(d); cl.settle(d)
        self.assertEqual(d["issues"]["ABC-7"]["status"], "merged")
        text = (tmp / ".wave-run.run_x.log").read_text(encoding="utf-8")
        self.assertIn("ABC-7 PR #12 MERGE", text)


LogFile.real_log = cl.log   # captured before any test patches it


class GateEncoding(unittest.TestCase):
    """INNOV-480: a PR body with non-ASCII text crashed gating under Windows' cp1252 default."""

    def test_non_ascii_body_is_gated_and_echoed_intact_under_a_cp1252_locale(self):
        body = "summary — box ──\n## Wave\nTIER: normal\nMIGRATION: no\nREVIEWER: grok ─ fallback — x\n"
        view = json.dumps({"body": body, "mergeable": "MERGEABLE"}, ensure_ascii=False)
        checks = json.dumps([{"name": "ci", "bucket": "pass"}])
        fake = lambda *a: view if a[:2] == ("pr", "view") else checks  # noqa: E731
        # what a Windows console gives a child python; PYTHONIOENCODING outranks PYTHONUTF8 for stdio
        with mock.patch.object(cl, "gh", fake), mock.patch.object(cl, "WAVE", str(Path(__file__).resolve().parent.parent)),                 mock.patch.dict(os.environ, {"PYTHONIOENCODING": "cp1252"}):
            verdict = cl.gate(12)
        self.assertEqual(verdict, "HOLD: REVIEWER is 'grok ─ fallback — x', not codex-terra")


class ConflictRedispatch(CoordinatorTracker):
    """INNOV-465: worker-show returns "terminal" as a plain string; the CONFLICT rebase must use it."""

    def conflict(self, terminal, tracker="unset"):
        started = []

        def fake_oj(*a):
            if a[:2] == ("orchestration", "worker-show"):
                return {} if terminal is None else {"terminal": terminal}
            if a[:2] == ("orchestration", "worker-start"):
                started.append(a[a.index("--terminal") + 1])
                return {"dispatchId": "d2", "taskId": "t2"}
            return {}
        self.use(tracker)
        with mock.patch.object(cl, "oj", fake_oj):
            v = self.settle("CONFLICT")
        return v, started

    def test_string_terminal_redispatches_with_that_handle(self):
        v, started = self.conflict("structworker_abc")
        self.assertEqual(started, ["structworker_abc"])
        self.assertEqual((v["status"], v["rebased"], v["dispatch"]), ("running", True, "d2"))

    def test_dict_terminal_still_works(self):
        v, started = self.conflict({"handle": "term_1"})
        self.assertEqual(started, ["term_1"])
        self.assertEqual(v["status"], "running")

    def test_no_handle_holds_with_the_wave_held_label(self):
        edits = []
        with mock.patch.object(cl, "gh", lambda *a: edits.append(a) or self.fake_gh(*a)):
            v, started = self.conflict(None)
        self.assertEqual(started, [])
        self.assertEqual((v["status"], v["reason"]), ("held", "CONFLICT and no terminal handle to redispatch"))
        self.assertIn(("pr", "edit", "12", "--add-label", "wave-held"), edits)

    def test_stop_holds_a_conflict_instead_of_redispatching(self):
        # INNOV-477: the rebase worker bypasses spawn.sh's STOP check, so settle must not start it
        os.environ["WAVE_STATE_HELD"] = "On Hold"
        edits = []
        with mock.patch.object(cl, "gh", lambda *a: edits.append(a) or self.fake_gh(*a)), \
                mock.patch.object(cl, "stop_present", lambda: True):
            v, started = self.conflict("structworker_abc", "jira")
        self.assertEqual(started, [])
        self.assertEqual((v["status"], v["reason"], v["rebased"]), ("held", cl.CONFLICT_STOPPED, False))
        self.assertIn(("pr", "edit", "12", "--add-label", "wave-held"), edits)
        self.assertEqual(self.calls(), [("comment", "ABC-7", f"wave: held (PR #12) - {cl.CONFLICT_STOPPED}")])

    def test_no_stop_redispatches_a_conflict_once(self):
        with mock.patch.object(cl, "stop_present", lambda: False):
            v, started = self.conflict("structworker_abc")
        self.assertEqual(started, ["structworker_abc"])
        self.assertEqual(v["status"], "running")


class Sweep(unittest.TestCase):
    """finish() sweeps by the state file (INNOV-472): Orca's linkedPR state lags the merge,
    so the old `status.sh --sweep` kept the coordinator's own merged worktrees, silently."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.rm, self.rm_fail = [], {}   # identity -> (exit, stdout) for `orca worktree rm`
        self.ps = [wt("r1", "abc-1"), wt("r1", "abc-2"), wt("r1", "abc-9")]
        self.ps_out = None            # (exit, stdout) override for `orca worktree ps`
        self.heads = {"11": "wave/abc-1", "21": "wave/abc-1", "22": "wave/abc-2"}   # PR -> headRefName
        for target in (mock.patch.object(cl, "log", lambda *a: None),
                       mock.patch.object(cl, "track", lambda *a, **k: None),
                       mock.patch.object(cl, "REPO", "r1"),
                       mock.patch.object(cl, "STATE", str(self.tmp / "state.json")),
                       mock.patch.object(cl, "LOCK", str(self.tmp / "state.json.lock")),
                       mock.patch.object(cl, "gh", self.fake_gh),
                       mock.patch.object(cl.subprocess, "run", self.fake_run)):
            target.start(); self.addCleanup(target.stop)

    def fake_gh(self, *args):
        if args[:2] == ("pr", "view") and "headRefName" in args:
            return json.dumps({"headRefName": self.heads.get(args[2], "")})
        if args[:2] == ("pr", "view") and "state" in args:   # PR 21 was merged by hand
            return json.dumps({"state": "MERGED" if args[2] == "21" else "OPEN"})
        raise AssertionError(f"unexpected gh {args}")

    def fake_run(self, args, **_):
        if args[:3] == ["orca", "worktree", "ps"]:   # Orca still calls every PR open
            ok = (0, "noise\n" + json.dumps({"ok": True, "result": {"worktrees": self.ps}}))
            rc, out = self.ps_out if self.ps_out is not None else ok
            return types.SimpleNamespace(returncode=rc, stdout=out, stderr="")
        if args[:3] == ["orca", "worktree", "rm"]:
            self.rm.append(args)
            rc, out = self.rm_fail.get(args[4], (0, '{"ok": true}'))
            return types.SimpleNamespace(returncode=rc, stdout=out, stderr="")
        raise AssertionError(f"unexpected command {args}")

    def finish(self, issues, walk="skipped (no .claude/wave/walk.sh)"):
        cl.save({"run": "run_1", "issues": issues})
        buf = io.StringIO()
        with redirect_stdout(buf):
            cl.finish(walk)
        return cl.load()["issues"], buf.getvalue()

    def entry(self, n, status, pr, **kw):
        v = {"tier": "quick", "task": f"t{n}", "dispatch": f"d{n}", "slug": f"abc-{n}", "status": status,
             "pr": pr, "reason": "" if status != "held" else "HOLD: TIER risk", "rebased": False}
        v.update(kw); return v

    def removed(self):
        return [a[4] for a in self.rm]

    def test_merged_worktree_is_removed_by_identity_although_orca_says_open(self):
        issues, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertEqual(self.rm, [["orca", "worktree", "rm", "--worktree", "identity:r1-abc-1", "--force",
                                    "--delete-branch", "--json"]])
        self.assertTrue(issues["ABC-1"]["swept"])
        self.assertIn("WAVE run_1: merged 1 (ABC-1 #11)", out)
        self.assertIn("walk: skipped (no .claude/wave/walk.sh)", out)   # no walk.sh: still swept
        self.assertNotIn("NOT SWEPT", out)
        self.assertIsNone(cl._lock)          # finish released the lock

    def test_another_repos_worktree_with_the_same_name_is_never_touched(self):
        self.ps = [wt("other", "abc-1"), wt("r1", "abc-1", main=True)]
        issues, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertEqual(self.rm, [])
        self.assertTrue(issues["ABC-1"]["swept"])   # ps answered, none of this repo's: already gone

    def test_a_row_on_another_host_is_kept_and_named_not_latched_swept(self):
        self.ps = [wt("r1", "abc-1", host="paired-box")]
        issues, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertEqual(self.rm, [])
        self.assertNotIn("swept", issues["ABC-1"])
        self.assertIn("NOT SWEPT 1: ABC-1 (worktree is on host paired-box, not this machine)", out)

    def test_a_respawned_worktree_on_another_branch_is_kept_and_named(self):
        # the old checkout went by hand and the issue was spawned again: same name, no PR yet
        self.ps = [wt("r1", "abc-1", branch="wave/abc-1-2")]
        issues, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertEqual(self.rm, [])
        self.assertIn("NOT SWEPT 1: ABC-1 (worktree is on wave/abc-1-2, PR #11 is wave/abc-1)", out)

    def test_unreadable_pr_head_keeps_the_worktree(self):
        self.heads = {}
        _, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertEqual(self.rm, [])
        self.assertIn("NOT SWEPT 1: ABC-1 (could not read PR #11's head branch)", out)

    def test_a_row_without_identity_is_named_not_fatal(self):
        bad = wt("r1", "abc-1"); bad["identity"] = None
        self.ps = [bad, wt("r1", "abc-2")]
        _, out = self.finish({"ABC-1": self.entry(1, "merged", 11), "ABC-2": self.entry(2, "merged", 22)})
        self.assertEqual(self.removed(), ["identity:r1-abc-2"])
        self.assertIn("NOT SWEPT 1: ABC-1 (worktree has no Orca identity)", out)

    def test_unreadable_ps_sweeps_nothing_and_says_so(self):
        empty = json.dumps({"ok": True, "result": {"worktrees": []}})
        for ps in ((0, ""), (0, "orca: not running"), (1, empty),
                   (0, '{"ok": false, "error": {"code": "runtime_unavailable"}}'),
                   (0, json.dumps({"ok": True, "result": {"worktrees": [], "truncated": True}})),
                   (0, json.dumps({"ok": True, "result": {"worktrees": [], "hostScope": {"omittedHostIds": ["box"]}}}))):
            with self.subTest(ps=ps):
                self.rm, self.ps_out = [], ps
                issues, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
                self.assertEqual(self.rm, [])
                self.assertNotIn("swept", issues["ABC-1"])
                self.assertIn("NOT SWEPT 1: ABC-1 (orca worktree ps unreadable", out)

    def test_failed_removal_is_named_in_the_wave_line_and_retried_on_resume(self):
        self.rm_fail["identity:r1-abc-1"] = (1, 'crashpad noise\n{"ok": false, "error": {"code": "worktree_busy"}}')
        issues, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertIn("NOT SWEPT 1: ABC-1 (worktree_busy)", out)
        self.assertNotIn("swept", issues["ABC-1"])
        del self.rm_fail["identity:r1-abc-1"]
        issues, out = self.finish(issues)          # --resume: the next finish retries it
        self.assertEqual(len(self.rm), 2)
        self.assertTrue(issues["ABC-1"]["swept"])
        self.assertNotIn("NOT SWEPT", out)

    def test_failure_without_json_still_names_a_reason(self):
        self.rm_fail["identity:r1-abc-1"] = (2, "")
        _, out = self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertIn("NOT SWEPT 1: ABC-1 (exit 2)", out)

    def test_resume_sweeps_a_held_pr_merged_since_and_keeps_a_held_open_one(self):
        d = {"run": "run_1", "issues": {"ABC-1": self.entry(1, "held", 21), "ABC-2": self.entry(2, "held", 22)}}
        cl.reconcile(d)                             # what --resume runs first
        issues, out = self.finish(d["issues"])
        self.assertEqual(self.removed(), ["identity:r1-abc-1"])
        self.assertTrue(issues["ABC-1"]["swept"])
        self.assertNotIn("swept", issues["ABC-2"])
        self.assertIn("merged 0 (-); held 2", out)  # hand-merged: swept, still not a wave merge

    def test_swept_worktree_is_not_removed_twice(self):
        self.finish({"ABC-1": self.entry(1, "merged", 11, swept=True), "ABC-2": self.entry(2, "running", None)})
        self.assertEqual(self.rm, [])

    def test_resume_keeps_a_self_merged_held_prs_worktree(self):
        # the worker's PR merged before the gate ran: held, never gated, the human reads it first
        held = self.entry(1, "held", 21, reason="PR merged outside the coordinator; never gated")
        d = {"run": "run_1", "issues": {"ABC-1": held}}
        with mock.patch.dict(os.environ, {"WAVE_STATE_DONE": "Done"}):
            cl.reconcile(d)
        issues, out = self.finish(d["issues"])
        self.assertEqual(self.rm, [])
        self.assertNotIn("swept", issues["ABC-1"])
        self.assertNotIn("NOT SWEPT", out)

    def hold_lock_elsewhere(self):
        # a second handle conflicts like a second process: msvcrt locks are per handle, flock per open file
        cl.take_lock(); other, cl._lock = cl._lock, None
        self.addCleanup(other.close)
        return other

    def test_finish_refuses_while_another_loop_holds_the_lock(self):
        self.hold_lock_elsewhere()
        err = io.StringIO()
        with self.assertRaises(SystemExit) as e, mock.patch.object(cl.sys, "stderr", err):
            self.finish({"ABC-1": self.entry(1, "merged", 11)})
        self.assertEqual(self.rm, [])
        self.assertEqual(e.exception.code, cl.REFUSED)   # not 1: coordinator.sh must not call it a crash
        self.assertIn(f"pid {os.getpid()}", err.getvalue())   # names the live holder

    def test_a_dead_loops_lock_file_is_no_lock_and_drop_hands_it_on(self):
        Path(cl.LOCK).write_text("4242")    # crashed loop: its file stays, its OS lock went with it
        cl.take_lock()
        self.assertEqual(Path(cl.LOCK).read_text(), str(os.getpid()))
        cl.drop_lock()
        cl.take_lock(); cl.drop_lock()      # released: the next loop takes it
        self.assertTrue(Path(cl.LOCK).exists())

class WalkPhase(unittest.TestCase):
    """INNOV-473: a gated PR that asks for a walk merges only after a clean pre-merge walk, done
    once for the whole wave on an integration branch (Mason's 2026-11-30 decision on the ticket,
    which replaces one walk per PR, serialized)."""

    BODIES = {12: "## Wave\nTIER: normal\nNOT VERIFIED IN BROWSER: /admin/users\r\n",
              13: "## Wave\nTIER: normal\nNOT VERIFIED IN BROWSER: /orgs\nNOT VERIFIED IN BROWSER: /admin/users\n",
              14: "## Wave\nTIER: normal\n"}

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        walk_sh = self.tmp / "walk.sh"; walk_sh.write_text("#!/bin/sh\n", encoding="utf-8")
        self.summaries = {}        # walker worktree place ("integration" or identity key) -> (outcome, body)
        self.started, self.gh_calls, self.git_calls, self.tracked, self.ran = [], [], [], [], []
        self.conflict = set()      # PRs whose merge onto the integration branch conflicts
        self.heads = {}            # PR -> headRefOid override (default sha<PR>, what was walked)
        self.bodies = dict(self.BODIES)
        for target in (mock.patch.object(cl, "STATE", str(self.tmp / "state.json")),
                       mock.patch.object(cl, "LOCK", str(self.tmp / "state.json.lock")),mock.patch.object(cl, "WALK_SH", str(walk_sh)),
                       mock.patch.object(cl, "RUN", "run_abc"),
                       mock.patch.object(cl, "BASE", "main"),
                       mock.patch.object(cl, "REPO", "r1"),
                       mock.patch.object(cl, "oj", self.fake_oj),
                       mock.patch.object(cl, "gh", self.fake_gh),
                       mock.patch.object(cl, "git", self.fake_git),
                       mock.patch.object(cl, "repo_worktrees", lambda: [wt("r1", "abc-12"), wt("r1", "abc-13")]),
                       mock.patch.object(cl, "log", lambda *a: None),
                       mock.patch.object(cl, "track", lambda k, **kw: self.tracked.append((k, kw))),
                       mock.patch.object(cl.subprocess, "run", self.fake_run),
                       mock.patch.object(cl.time, "sleep", lambda s: None)):
            target.start(); self.addCleanup(target.stop)
        cl.WALKERS.clear(); self.addCleanup(cl.WALKERS.clear)

    def fake_run(self, args, **kw):
        self.ran.append(args)
        if args[:2] == ["bash", cl.WALK_SH]:
            return types.SimpleNamespace(returncode=0, stdout="WALK PROMPT\n" + kw["input"], stderr="")
        return types.SimpleNamespace(returncode=0, stdout="", stderr="")   # gh pr review / merge, npm

    def fake_gh(self, *args):
        self.gh_calls.append(args)
        if args[:2] == ("pr", "view") and "body" in args:
            body = self.bodies[int(args[2])]
            return "" if body is None else json.dumps({"body": body})
        if args[:2] == ("pr", "view") and "headRefOid" in args:
            return json.dumps({"headRefOid": self.heads.get(int(args[2]), f"sha{args[2]}")})
        if args[:2] == ("pr", "view") and "state" in args:
            return json.dumps({"state": "OPEN"})
        return ""

    def fake_git(self, *args, cwd=None):
        self.git_calls.append(args)
        out, rc = "", 0
        if args[0] == "fetch" and args[-1].startswith("pull/"):
            self.fetched = int(args[-1].split("/")[1])
        if args[0] == "merge" and args[1] == "--no-ff" and self.fetched in self.conflict:
            rc = 1
        if args[0] == "diff":
            out = "app/page.tsx\n"
        if args[0] == "rev-parse":
            out = f"sha{self.fetched}\n"
        return types.SimpleNamespace(returncode=rc, stdout=out, stderr="")

    def fake_oj(self, *args):
        if args[:2] == ("orchestration", "worker-start"):
            wt_ = args[args.index("--worktree") + 1]
            place = "integration" if wt_ == "new-top-level" else wt_.split(":", 1)[1]
            self.started.append((place, args[args.index("--spec") + 1],
                                 args[args.index("--base-branch") + 1] if "--base-branch" in args else None))
            self.pending = (f"wd{len(self.started)}", place)
            return {"dispatchId": self.pending[0]}
        if args[:2] == ("orchestration", "check") and "--wait" in args:
            dispatch, place = self.pending
            outcome, body = self.summaries[place]
            noise = {"type": "worker_done", "body": "late", "payload": {"dispatchId": "someone-else", "outcome": "succeeded"}}
            return {"deliveryId": "dl", "messages": [noise, {"type": "worker_done", "body": body,
                                                             "payload": {"dispatchId": dispatch, "outcome": outcome}}]}
        return {}

    def state(self, *prs):
        return {"run": "run_abc", "issues": {f"ABC-{p}": dict(issue(pr=p), dispatch=f"d{p}", task=f"t{p}", slug=f"abc-{p}")
                                             for p in prs}}

    def settle(self, d, verdict="MERGE"):
        with mock.patch.object(cl, "gate", lambda pr: verdict):
            cl.settle(d)
        return {k: v["status"] for k, v in d["issues"].items()}

    def gated(self, *prs):
        d = self.state(*prs)
        self.assertEqual(set(self.settle(d).values()) - {"merged"}, {"walk"})
        return d

    def comments(self, pr):
        return [a[a.index("--body") + 1] for a in self.gh_calls if a[:2] == ("pr", "comment") and a[2] == str(pr)] \
            + [a[a.index("--body") + 1] for a in self.ran if a[:3] == ["gh", "pr", "review"] and a[3] == str(pr)]

    def labelled(self, pr):
        return ("pr", "edit", str(pr), "--add-label", "wave-held") in self.gh_calls

    def test_gate_parks_walk_prs_and_merges_the_rest_at_once(self):
        d = self.state(12, 14)
        self.assertEqual(self.settle(d), {"ABC-12": "walk", "ABC-14": "merged"})
        self.assertEqual(d["issues"]["ABC-12"]["walkLines"], ["NOT VERIFIED IN BROWSER: /admin/users"])
        self.assertFalse([a for a in self.ran if a[:3] == ["gh", "pr", "merge"] and a[3] == "12"])

    def test_without_walk_sh_a_walk_line_merges_on_the_gate(self):
        with mock.patch.object(cl, "WALK_SH", str(self.tmp / "missing.sh")):
            self.assertEqual(self.settle(self.state(12)), {"ABC-12": "merged"})

    def test_no_walk_pr_is_a_no_op(self):
        d = self.state(14); d["issues"]["ABC-14"]["status"] = "merged"
        self.assertEqual(cl.walk_phase(d), "")
        self.assertEqual((self.git_calls, self.started), ([], []))

    def test_clean_walk_is_one_walker_on_one_integration_branch_then_merges(self):
        d = self.gated(12, 13)
        self.summaries["integration"] = ("succeeded", "DONE - WALK - 2 routes, 0 findings\nOK: /admin/users\nOK: /orgs")
        result = cl.walk_phase(d)
        self.assertEqual(len(self.started), 1)                  # combined, not one walker per PR
        place, spec, base = self.started[0]
        self.assertEqual(base, "wave/integrate-abc")
        self.assertIn("PR #12: NOT VERIFIED IN BROWSER: /admin/users", spec)
        self.assertIn("PR #13: NOT VERIFIED IN BROWSER: /orgs", spec)
        self.assertIn("PRE-MERGE WALK", spec)
        self.assertIn(("worktree", "add", "-f", "-B", "wave/integrate-abc"), [a[:5] for a in self.git_calls])
        self.assertEqual({k: v["status"] for k, v in d["issues"].items()}, {"ABC-12": "done", "ABC-13": "done"})
        self.assertIn("walked 2 routes on the integration branch wave/integrate-abc, 0 findings", self.comments(12)[0])
        self.assertIn("2 clean, 0 held", result)
        self.assertEqual(self.settle(d), {"ABC-12": "merged", "ABC-13": "merged"})   # walked: no second park

    def test_walked_pr_gets_a_fresh_pending_clock(self):
        # B's mergeable reads UNKNOWN right after A merges; an old doneAt would hold B at once
        d = self.gated(12)
        d["issues"]["ABC-12"]["doneAt"] = 0
        self.summaries["integration"] = ("succeeded", "OK: /admin/users")
        cl.walk_phase(d)
        self.assertEqual(self.settle(d, "PENDING: mergeable UNKNOWN"), {"ABC-12": "done"})
        self.assertEqual(self.settle(d), {"ABC-12": "merged"})

    def test_finding_on_one_prs_route_holds_that_pr_with_a_review_and_merges_the_other(self):
        d = self.gated(12, 13)
        self.summaries["integration"] = ("succeeded", "OK: /admin/users\n"
                                         "FINDING: /orgs - open the list; observed: 500; expected: the org table")
        cl.walk_phase(d)
        v = d["issues"]["ABC-13"]
        self.assertEqual((v["status"], d["issues"]["ABC-12"]["status"]), ("held", "done"))
        self.assertIn("observed: 500", v["reason"])
        self.assertTrue(self.labelled(13)); self.assertFalse(self.labelled(12))
        self.assertTrue([a for a in self.ran if a[:4] == ["gh", "pr", "review", "13"]])
        self.assertIn(("ABC-13", {"status": None, "comment": f"wave: held (PR #13) - {v['reason']}"}), self.tracked)
        self.assertEqual(len(self.started), 1)                  # one PR listed it: no re-walk

    def test_blocked_walk_holds_every_walk_pr_with_the_blocked_line(self):
        d = self.gated(12, 13)
        self.summaries["integration"] = ("failed", "DONE - WALK - BLOCKED - no browser: tab create refused")
        result = cl.walk_phase(d)
        for pr in (12, 13):
            self.assertEqual(d["issues"][f"ABC-{pr}"]["status"], "held")
            self.assertIn("BLOCKED - no browser", self.comments(pr)[0])
            self.assertTrue(self.labelled(pr))
        self.assertIn("BLOCKED", result)

    def test_unreported_route_fails_closed(self):
        # negative control: a "succeeded" walker that names no route never clears a PR
        for body in ("", "DONE - WALK - 2 routes, 0 findings", "OK: /admin/users"):
            with self.subTest(body=body):
                d = self.gated(12, 13)
                self.summaries["integration"] = ("succeeded", body)
                cl.walk_phase(d)
                self.assertEqual(d["issues"]["ABC-13"]["status"], "held")
                self.assertIn("NOT WALKED: /orgs", self.comments(13)[-1])
                self.assertEqual(d["issues"]["ABC-12"]["status"], "done" if body.startswith("OK") else "held")

    def test_shared_route_finding_is_rewalked_on_each_branch_and_held_where_it_reproduces(self):
        d = self.gated(12, 13)
        self.summaries["integration"] = ("succeeded", "OK: /orgs\nFINDING: /admin/users - save; observed: 403; expected: saved")
        self.summaries["r1-abc-12"] = ("succeeded", "FINDING: /admin/users - save; observed: 403; expected: saved")
        self.summaries["r1-abc-13"] = ("succeeded", "OK: /admin/users")
        cl.walk_phase(d)
        self.assertEqual([s[0] for s in self.started], ["integration", "r1-abc-12", "r1-abc-13"])
        self.assertIn("PR #12: NOT VERIFIED IN BROWSER: /admin/users", self.started[1][1])
        self.assertEqual({k: v["status"] for k, v in d["issues"].items()}, {"ABC-12": "held", "ABC-13": "done"})

    def test_unattributable_finding_holds_every_candidate(self):
        d = self.gated(12, 13)
        self.summaries["integration"] = ("succeeded", "OK: /orgs\nOK: /admin/users\n"
                                         "FINDING: /settings - open; observed: blank; expected: the form")
        self.summaries["r1-abc-12"] = self.summaries["r1-abc-13"] = ("succeeded", "OK: /settings")
        cl.walk_phase(d)
        self.assertEqual(len(self.started), 3)                  # a route no PR listed: both re-walked
        self.assertEqual({v["status"] for v in d["issues"].values()}, {"held"})

    def test_integration_conflict_holds_that_pr_with_its_paths_and_walks_the_rest(self):
        d = self.gated(12, 13)
        self.conflict = {13}
        self.summaries["integration"] = ("succeeded", "OK: /admin/users")
        cl.walk_phase(d)
        self.assertEqual({k: v["status"] for k, v in d["issues"].items()}, {"ABC-12": "done", "ABC-13": "held"})
        self.assertIn("app/page.tsx", self.comments(13)[0])
        self.assertIn(("merge", "--abort"), [a[:2] for a in self.git_calls])
        self.assertNotIn("PR #13", self.started[0][1])

    def test_head_moved_after_the_walk_is_held_not_merged(self):
        # a push, or the CONFLICT rebase, after the walk: what lands would not be what was walked
        d = self.gated(12)
        self.summaries["integration"] = ("succeeded", "OK: /admin/users")
        cl.walk_phase(d)
        self.assertEqual(d["issues"]["ABC-12"]["walkedHead"], "sha12")
        self.heads[12] = "sha-rebased"
        self.assertEqual(self.settle(d), {"ABC-12": "held"})
        self.assertIn("head moved", d["issues"]["ABC-12"]["reason"])

    def test_unreadable_body_holds_the_pr(self):
        # gh failed (empty stdout): neither merged unwalked nor walked on a route it never named
        self.bodies[14] = None
        d = self.state(14)
        self.assertEqual(self.settle(d), {"ABC-14": "held"})
        self.assertIn("body unreadable", d["issues"]["ABC-14"]["reason"])
        self.assertTrue(self.labelled(14))

    def test_a_blocked_rewalk_never_lets_an_ok_sibling_clear_an_unexplained_finding(self):
        d = self.gated(12, 13)
        self.summaries["integration"] = ("succeeded", "OK: /orgs\nFINDING: /admin/users - save; observed: 403; expected: saved")
        self.summaries["r1-abc-12"] = ("failed", "DONE - WALK - BLOCKED - db:reset: refused")
        self.summaries["r1-abc-13"] = ("succeeded", "OK: /admin/users")
        cl.walk_phase(d)
        self.assertEqual({v["status"] for v in d["issues"].values()}, {"held"})

    def test_a_hold_is_saved_before_the_walker_starts(self):
        d = self.gated(12, 13)
        self.conflict = {12}
        seen = []

        def walker(*a):
            seen.append(cl.load()["issues"]["ABC-12"]["status"])
            return "succeeded", "OK: /orgs\nOK: /admin/users"
        with mock.patch.object(cl, "run_walker", walker):
            cl.walk_phase(d)
        self.assertEqual(seen, ["held"])
        self.assertEqual(d["issues"]["ABC-13"]["status"], "done")

    def test_walk_records_the_result_and_restarts_the_database_only_after_a_walker(self):
        cl.save(self.state(14))
        cl.walk()
        self.assertNotIn("npm run db:start --if-present", self.ran)
        self.assertNotIn("walk", cl.load())
        d = self.gated(12); cl.save(d)
        self.summaries["integration"] = ("succeeded", "OK: /admin/users")
        cl.walk()
        self.assertIn("npm run db:start --if-present", self.ran)
        self.assertIn("db:start back up", cl.load()["walk"])


def wt(repo, name, main=False, branch=None, host="local"):
    return {"worktreeId": f"{repo}::/w/{name}", "displayName": name, "isMainWorktree": main, "hostId": host,
            "branch": f"refs/heads/{branch or 'wave/' + name}", "identity": {"key": f"{repo}-{name}"},
            "linkedPR": {"number": 1, "state": "open"}}


class LinearAdapterCommands(unittest.TestCase):
    def test_writes_go_through_orca_linear(self):
        seen = []

        def ok(args):
            seen.append(args)
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")
        a = linear_tracker.LinearTrackerAdapter(run=ok)
        a.set_status("SPO-1", "In Progress"); a.comment("SPO-1", "wave: held")
        self.assertEqual(seen, [["linear", "status", "set", "SPO-1", "--to", "In Progress", "--json"],
                                ["linear", "comment", "add", "SPO-1", "--body", "wave: held", "--json"]])

    def test_a_failed_write_raises(self):
        bad = lambda args: types.SimpleNamespace(returncode=1, stdout="", stderr="no auth")  # noqa: E731
        with self.assertRaises(linear_tracker.LinearError):
            linear_tracker.LinearTrackerAdapter(run=bad).comment("SPO-1", "x")


if __name__ == "__main__":
    unittest.main()
