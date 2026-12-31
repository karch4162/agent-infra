"""Tests for wave-autonomy modules.

Run: python .claude/wave/test_wave_autonomy.py
"""
from __future__ import annotations

import contextlib
import io
import json
from datetime import datetime, timezone
import os
import subprocess
import time
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

# The STOP kill switch lives in a machine-wide control folder; never read the real one (INNOV-454).
os.environ["WAVE_CONTROL_DIR"] = tempfile.mkdtemp(prefix="wave-control-")

sys.path.insert(0, str(Path(__file__).resolve().parent))

import auto_merge
import backlog_watch
import budget_guard
import daily_cap
import grok_challenge
import merge_policy
import model_roles
import plan_step
import ticket_sufficiency
from autonomy_config import load_autonomy_config


class Sufficiency(unittest.TestCase):
    def test_thin_needs_plan(self):
        r = ticket_sufficiency.assess_ticket(title="x", body="y", tags=["agent-ready"])
        self.assertTrue(r.plan_needed)
        self.assertFalse(r.enough)

    def test_plan_needed_tag(self):
        r = ticket_sufficiency.assess_ticket(
            title="Big feature with lots of text " * 5,
            body="src/a.ts:1\nAcceptance: given x when y then z",
            tags=["agent-ready", "PLAN_NEEDED"],
        )
        self.assertTrue(r.plan_needed)

    def test_rich_enough(self):
        r = ticket_sufficiency.assess_ticket(
            title="Refund lesson",
            body=(
                "Touch src/payments/refunds.ts:42.\n"
                "Acceptance: given paid lesson when cancel then refund price+tax.\n"
                "Expected: refund_application_fee false."
            ),
            tags=["agent-ready", "rating:low"],
        )
        self.assertTrue(r.enough)
        self.assertFalse(r.plan_needed)
        self.assertTrue(r.file_hits)

    def test_cited_prose_without_acceptance_wording_is_enough(self):
        r = ticket_sufficiency.assess_ticket(
            title="Rename the export button",
            body="The label in src/components/Toolbar.tsx:88 says Export; change it to Download. " + "x" * 20,
            tags=["agent-ready", "rating:low"],
        )
        self.assertTrue(r.enough)
        self.assertEqual(r.reasons, ())


class SpawnPreflightLoad(unittest.TestCase):
    def test_dataclass_module_loads_from_file(self):
        """preflight.py is loaded by path; @dataclass with string annotations needs the
        module in sys.modules first (Python 3.14 crashed every direct spawn without it)."""
        import importlib.util
        from unittest import mock

        import worker_runtime

        with tempfile.TemporaryDirectory() as d:
            fake = Path(d) / "preflight.py"
            fake.write_text(
                "from __future__ import annotations\n"
                "from dataclasses import dataclass\n"
                "@dataclass\n"
                "class R:\n"
                "    ok: bool\n"
                "    def to_dict(self):\n"
                "        return {'ok': self.ok, 'checks': []}\n"
                "def run_preflight(repo):\n"
                "    return R(True)\n",
                encoding="utf-8",
            )
            real = importlib.util.spec_from_file_location
            with mock.patch.object(importlib.util, "spec_from_file_location",
                                   lambda name, _path: real(name, fake)):
                self.assertTrue(worker_runtime.run_spawn_preflight(Path(d))["ok"])


class PlanStep(unittest.TestCase):
    def test_parse_decisions(self):
        self.assertEqual(
            plan_step.parse_plan_decision("PLAN_REVIEW_RESULT:\n  decision: PASS\n"),
            "PASS",
        )
        self.assertEqual(plan_step.parse_plan_decision("PLAN VERDICT: REVISE"), "FAIL")

    def test_required_sections(self):
        ok, missing = plan_step.plan_has_required_sections("# x\n## Files\n## Approach\n")
        self.assertFalse(ok)
        self.assertIn("Tests", missing)

    def test_loop_cap(self):
        def planner(_):
            return "## Files\na\n## Approach\nb\n## Tests\nc\n"

        def reviewer(_):
            return "PLAN VERDICT: REVISE"

        out = plan_step.run_plan_loop(
            ticket_id="t",
            title="t",
            body="",
            plan_needed=True,
            max_rounds=2,
            planner=planner,
            reviewer=reviewer,
        )
        self.assertFalse(out.approved)
        self.assertEqual(len(out.rounds), 2)
        self.assertIn("cap", out.hold_reason or "")

    def test_template_plan_fails_without_review(self):
        reviews = []
        seen = []

        def planner(ctx):
            seen.append(ctx)
            return plan_step.scaffold_plan("t", "t") if len(seen) == 1 else (
                "## Files\na.ts:1\n## Approach\nb\n## Tests\nc\n")

        def reviewer(plan):
            reviews.append(plan)
            return "PLAN VERDICT: APPROVE"

        out = plan_step.run_plan_loop(ticket_id="t", title="t", body="", plan_needed=True,
                                      max_rounds=2, planner=planner, reviewer=reviewer)
        self.assertEqual(out.rounds[0].decision, "FAIL")
        self.assertEqual(len(reviews), 1)  # only the filled round-two plan was reviewed
        self.assertIn("placeholder", seen[1])
        self.assertTrue(out.approved)

    def test_round_two_planner_sees_review(self):
        seen = []

        def planner(ctx):
            seen.append(ctx)
            return "## Files\na\n## Approach\nb\n## Tests\nc\n"

        def reviewer(_):
            return "Tests section names no assertion.\nPLAN VERDICT: REVISE"

        plan_step.run_plan_loop(
            ticket_id="t", title="t", body="", plan_needed=True, max_rounds=2,
            planner=planner, reviewer=reviewer,
        )
        self.assertEqual(len(seen), 2)
        self.assertNotIn("Reviewer feedback", seen[0])
        self.assertIn("Reviewer feedback (round 1", seen[1])
        self.assertIn("names no assertion", seen[1])

    def test_skip_when_not_needed(self):
        out = plan_step.run_plan_loop(
            ticket_id="t", title="t", body="", plan_needed=False
        )
        self.assertTrue(out.approved)
        self.assertFalse(out.needed)


class MergePolicy(unittest.TestCase):
    BODY = "## Wave\nRATING: low\nMIGRATION: no\nREVIEWER: codex-terra\n"

    def test_merge(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "low",
                "primary_review": "codex",
                "primary_verdict": "YES",
                "challenge": {
                    "ran": True,
                    "verdict": "PASS",
                    "unresolved_blocker": False,
                },
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
            }
        )
        self.assertEqual(d, "MERGE")

    def test_risky_hold(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "risky",
                "primary_review": "codex",
                "primary_verdict": "YES",
                "challenge": {"ran": True, "unresolved_blocker": False},
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
            }
        )
        self.assertTrue(d.startswith("HOLD"))

    def test_challenge_blocker(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "medium",
                "primary_review": "codex",
                "primary_verdict": "YES",
                "challenge": {
                    "ran": True,
                    "verdict": "FINDINGS",
                    "unresolved_blocker": True,
                    "summary": "x",
                },
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
            }
        )
        self.assertTrue(d.startswith("HOLD"))

    def test_notes_only_findings_may_merge(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "low",
                "primary_review": "codex",
                "primary_verdict": "YES",
                "challenge": {
                    "ran": True,
                    "verdict": "FINDINGS",
                    "unresolved_blocker": False,
                },
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
            }
        )
        self.assertEqual(d, "MERGE")

    def test_second_rebase_hold(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "low",
                "primary_review": "codex",
                "primary_verdict": "YES",
                "challenge": {"ran": True, "unresolved_blocker": False},
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "CONFLICTING",
                "rebase_attempts": 1,
            }
        )
        self.assertTrue(d.startswith("HOLD"))


class Roles(unittest.TestCase):
    def test_low_codex_impl(self):
        a = model_roles.assign_roles("low")
        self.assertEqual(a.implementer, "codex")
        self.assertEqual(a.reviewer, "claude")

    def test_medium_opus_impl(self):
        a = model_roles.assign_roles("medium")
        self.assertEqual(a.implementer, "claude")
        self.assertEqual(a.reviewer, "codex")


class DailyCap(unittest.TestCase):
    def test_cap(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self.assertTrue(daily_cap.can_start("a", 2, p)[0])
            daily_cap.record_start("a", p)
            daily_cap.record_start("b", p)
            ok, why = daily_cap.can_start("c", 2, p)
            self.assertFalse(ok)
            self.assertIn("cap", why)


class Budget(unittest.TestCase):
    def test_claude_threshold(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            with mock.patch.dict(os.environ, {"WAVE_CLAUDE_WEEKLY_PCT": "90"}):
                snap = budget_guard.check_budget(wave_dir=Path(td), require_readable=False)
                self.assertTrue(snap.pause)
                self.assertFalse(snap.ok)


class GrokParse(unittest.TestCase):
    def test_pass(self):
        v, b = grok_challenge.parse_challenge_verdict("CHALLENGE VERDICT: PASS")
        self.assertEqual(v, "PASS")
        self.assertFalse(b)

    def test_findings_blocker(self):
        v, b = grok_challenge.parse_challenge_verdict(
            "BLOCKER: rls\nCHALLENGE VERDICT: FINDINGS"
        )
        self.assertEqual(v, "FINDINGS")
        self.assertTrue(b)


class BacklogWatch(unittest.TestCase):
    def test_off_by_default(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            (p / "config.env").write_text("WAVE_BACKLOG_WATCH=0\n", encoding="utf-8")
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True)
            self.assertFalse(rep.enabled)
            self.assertTrue(rep.ok)

    def test_selects_and_flags(self):
        class T:
            def __init__(self, id, name, tags, text):
                self.id, self.name, self.tags, self.text = id, name, tags, text

        rich = (
            "File src/a.ts:10.\nAcceptance: given a when b then c.\n"
            "Expected: test asserts behavior."
        )
        tickets = [
            T("1", "low rich", ["agent-ready", "rating:low"], rich),
            T("2", "risky", ["agent-ready", "rating:risky"], rich),
            T("3", "thin", ["agent-ready", "rating:medium"], "fix"),
        ]
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            (p / "config.env").write_text(
                "WAVE_BACKLOG_WATCH=1\nWAVE_DAILY_TICKET_CAP=3\n"
                "WAVE_MAX_IMPLEMENT_WORKERS=3\nWAVE_BUDGET_GUARD=0\n"
                "WAVE_CLICKUP_LIST=1\n",
                encoding="utf-8",
            )
            (p / "runs").mkdir()
            rep = backlog_watch.run_watch(
                wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets, trigger="owner"
            )
            self.assertTrue(rep.ok)
            by = {x.ticket_id: x.action for x in rep.picks}
            self.assertEqual(by["1"], "spawn")
            self.assertEqual(by["3"], "plan_first")
            self.assertEqual(rep.flagged_risky[0]["id"], "2")


class JiraPicking(unittest.TestCase):
    """INNOV-440: the picker reads a Jira repo's WAVE_QUEUE through acli."""

    RICH = "File src/a.ts:10.\nAcceptance: given a when b then c.\nExpected: test asserts behavior."

    def _item(self, key, labels, assignee=None):
        doc = {"type": "doc", "content": [{"type": "paragraph", "content": [{"type": "text", "text": line}]}
                                          for line in self.RICH.split("\n")]}
        return {"key": key, "fields": {"summary": key, "status": {"name": "To Do"}, "labels": labels,
                                       "assignee": {"displayName": assignee} if assignee else None,
                                       "description": doc}}

    def test_jira_queue_feeds_the_picker(self):
        import subprocess
        import jira_tracker
        items = [self._item("INNOV-1", ["agent-ready", "rating:low"]),
                 self._item("INNOV-2", ["agent-ready", "rating:low"], assignee="Mike"),
                 self._item("INNOV-3", ["rating:low"])]
        calls = []

        def fake(args):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, json.dumps(items), "")

        with tempfile.TemporaryDirectory() as td, mock.patch.object(jira_tracker, "_run", fake):
            p = Path(td)
            (p / "config.env").write_text(
                "WAVE_BACKLOG_WATCH=1\nWAVE_BUDGET_GUARD=0\nWAVE_TRACKER=jira\n"
                "WAVE_QUEUE='project = INNOV AND labels = agent-ready'\nWAVE_JIRA_SITE=x.atlassian.net\n",
                encoding="utf-8")
            with mock.patch.dict(os.environ, {"WAVE_TRACKER": "", "WAVE_QUEUE": ""}):
                rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True)
        self.assertIn("project = INNOV AND labels = agent-ready", calls[0])
        self.assertEqual([x.ticket_id for x in rep.picks], ["INNOV-1"])        # INNOV-3 lacks agent-ready
        self.assertIn({"id": "INNOV-2", "reason": "assigned to Mike"}, rep.skipped)

    def test_adf_description_becomes_text(self):
        import jira_tracker
        self.assertEqual(jira_tracker.adf_text(self._item("K", [])["fields"]["description"]).strip(), self.RICH)


class SpendCap(unittest.TestCase):
    """INNOV-441: per-day spend from worker.log (direct) and priced session logs (Orca)."""

    def test_price_table(self):
        import run_spend
        u = {"output_tokens": 1_000_000, "cache_creation_input_tokens": 1_000_000,
             "cache_creation": {"ephemeral_1h_input_tokens": 1_000_000}}
        self.assertEqual(run_spend.claude_usd("claude-opus-5-5", u), 28)   # $20 output + $8 1-hour write
        self.assertIsNone(run_spend.claude_usd("gpt-9", u))

    def _setup(self, p, home):
        import daily_cap
        direct = p / "runs" / "innov-1"
        direct.mkdir(parents=True)
        (direct / "status.json").write_text(json.dumps({"agent": "claude", "runtime": "direct"}), encoding="utf-8")
        (direct / "worker.log").write_text('{"type":"result","total_cost_usd":3.5}\n', encoding="utf-8")
        orca = p / "runs" / "innov-2"
        orca.mkdir(parents=True)
        wt = "C:/wt/innov-2"
        (orca / "status.json").write_text(json.dumps({"agent": "claude", "runtime": "orca", "path": wt}), encoding="utf-8")
        proj = home / ".claude" / "projects" / "C--wt-innov-2"
        proj.mkdir(parents=True)
        msg = {"type": "assistant", "requestId": "r1", "message": {"id": "m1", "model": "claude-opus-5-5",
                                                                   "usage": {"output_tokens": 50_000}}}
        (proj / "s.jsonl").write_text(json.dumps(msg) + "\n" + json.dumps(msg) + "\n", encoding="utf-8")  # repeated: count once
        daily_cap.record_start("INNOV-1", p)
        daily_cap.record_start("INNOV-2", p)

    def test_spend_today_and_the_gate(self):
        import run_spend
        with tempfile.TemporaryDirectory() as td:
            p, home = Path(td) / "wave", Path(td) / "home"
            self._setup(p, home)
            with mock.patch.object(Path, "home", return_value=home), mock.patch.dict(os.environ, {"USERPROFILE": str(home), "HOME": str(home)}):
                self.assertEqual(run_spend.spend_today(p), 4.5)   # 3.5 from worker.log + 1.0 (50k out at $20/M)
                self.assertEqual(json.loads((p / "runs" / "innov-2" / "usage.json").read_text())["cost_source"], "session logs")
                (p / "config.env").write_text("WAVE_BACKLOG_WATCH=1\nWAVE_BUDGET_GUARD=0\nWAVE_DAILY_TICKET_CAP=9\n"
                                              "WAVE_BUDGET_PER_DAY_USD=6\n", encoding="utf-8")
                tickets = [{"id": f"t{i}", "name": "x", "tags": ["agent-ready", "rating:low"],
                            "text": "File src/a.ts:10.\nAcceptance: given a when b then c.\nExpected: test asserts behavior."}
                           for i in range(3)]
                rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets)
        self.assertEqual(len(rep.picks), 0)   # $4.50 spent + ~$2.25/run would cross $6
        self.assertTrue(any(n.startswith("spend cap: $4.50 of $6.00") for n in rep.notices), rep.notices)

    def test_tick_reprices_a_run_when_it_settles(self):
        # INNOV-495: innov-469/472 kept cost_usd_last null and innov-429 kept day-one's $4.56;
        # only the start-day spend check priced runs. The tick prices each final state once.
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td:
            home, repo = Path(td) / "home", Path(td) / "repo"
            runs = repo / ".claude" / "wave" / "runs"
            run = runs / "innov-2"
            run.mkdir(parents=True)
            (runs.parent / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            wt = "C:/wt/innov-2"
            (run / "usage.json").write_text(json.dumps({"cost_usd_last": None, "cost_source": "session logs"}), encoding="utf-8")
            proj = home / ".claude" / "projects" / "C--wt-innov-2"
            proj.mkdir(parents=True)

            def say(n):   # n distinct turns of 50k output at $20/M: $1 each
                (proj / "s.jsonl").write_text("".join(json.dumps(
                    {"type": "assistant", "requestId": f"r{i}", "message": {"id": f"m{i}", "model": "claude-opus-5-5",
                                                                           "usage": {"output_tokens": 50_000}}}) + "\n"
                    for i in range(n)), encoding="utf-8")

            def tick(state, execute=True):
                (run / "status.json").write_text(json.dumps({**({} if not (run / "status.json").exists() else
                                                               json.loads((run / "status.json").read_text(encoding="utf-8"))),
                                                            "ticket_id": "INNOV-2", "agent": "claude", "runtime": "orca",
                                                            "path": wt, "state": state, "pr_number": 2, "pr_closed": True}),
                                                 encoding="utf-8")
                t = autonomy_tick.Tick(repo=repo, execute=execute, log=lambda m: None)
                t.reconcile()
                return json.loads((run / "usage.json").read_text(encoding="utf-8"))["cost_usd_last"]

            with mock.patch.object(Path, "home", return_value=home), \
                    mock.patch.dict(os.environ, {"USERPROFILE": str(home), "HOME": str(home)}):
                proj.rmdir()
                self.assertIsNone(tick("done_held"))   # no session logs yet: not marked priced
                proj.mkdir()
                say(2)
                self.assertIsNone(tick("done_held", execute=False))   # a dry run writes nothing
                self.assertEqual(tick("done_held"), 2.0)
                say(3)
                self.assertEqual(tick("done_held"), 2.0)   # same final state: priced once, not every tick
                self.assertEqual(tick("done_merged"), 3.0)  # held, then merged by a human: priced again
                (home / ".claude" / "projects" / "top.jsonl").write_bytes((proj / "s.jsonl").read_bytes())
                import run_spend
                self.assertIsNone(run_spend.session_usd("", home))   # no path: not the whole projects folder


class WaveRun(unittest.TestCase):
    """INNOV-443: one firing = one tick per allowlisted repo under machine-wide caps."""

    def _control(self, td, extra=""):
        import daily_cap
        root = Path(td)
        repos = []
        for name, spent in (("a", 30.0), ("b", 0.0)):
            r = root / name
            (r / ".claude" / "wave" / "runs").mkdir(parents=True)
            (r / ".claude" / "wave" / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            if spent:   # repo a: one live direct worker, started today, that has cost $30
                run = r / ".claude" / "wave" / "runs" / "t1"
                run.mkdir()
                (run / "status.json").write_text(json.dumps({"state": "running", "pid": os.getpid(), "agent": "claude"}), encoding="utf-8")
                (run / "worker.log").write_text(json.dumps({"total_cost_usd": spent}) + "\n", encoding="utf-8")
                daily_cap.record_start("T1", r / ".claude" / "wave")
            repos.append(r)
        control = root / "control"
        control.mkdir()
        (control / "config.env").write_text(
            f"WAVE_CONTROL_REPOS={repos[0]};{repos[1]};{root / 'missing'}\nMAX_WORKERS=3\nDAILY_TICKET_CAP=3\n"
            "BUDGET_PER_DAY=100\nCLAUDE_PAUSE_PCT=70\n" + extra, encoding="utf-8")
        return control, repos

    def _ctl(self, control, tick):
        import wave_run
        return wave_run.Control(wave_run.Config(control), tick=tick)

    def test_gates(self):
        with tempfile.TemporaryDirectory() as td, contextlib.redirect_stdout(io.StringIO()):
            control, _ = self._control(td)
            ctl = self._ctl(control, lambda *a: self.fail("must not tick"))
            self.assertEqual(ctl.run("scheduled"), 3)        # SCHEDULE_WAVE empty
            self.assertEqual(ctl.run("bogus"), 2)
            for bad in ("x", "-1", "\u00b2"):   # a bad MAX_WAVE_SIZE is a config error, not a traceback
                with open(control / "config.env", "a", encoding="utf-8") as f:
                    f.write(f"MAX_WAVE_SIZE={bad}\n")
                self.assertEqual(self._ctl(control, ctl.tick).run("owner"), 2)
            (control / "STOP").write_text("", encoding="utf-8")
            self.assertEqual(ctl.precheck("owner"), 3)

    def test_each_repo_gets_what_the_machine_has_left(self):
        seen = {}

        def tick(repo, trigger, env):
            seen[repo.name] = env
            if repo.name == "a":   # repo a's tick starts a worker: this firing is a wave
                (repo / ".claude" / "wave" / "autonomy").mkdir(exist_ok=True)
                (repo / ".claude" / "wave" / "autonomy" / "tick-last.json").write_text(json.dumps(
                    {"ts": datetime.now(timezone.utc).isoformat(), "events": [{"ticket": "X", "event": "spawned"}]}), encoding="utf-8")
            return 0, [], ""

        with tempfile.TemporaryDirectory() as td, contextlib.redirect_stdout(io.StringIO()):
            control, _ = self._control(td, "SCHEDULE_WAVE=0 10 * * *\nMAX_WAVES_PER_DAY=1\n")
            ctl = self._ctl(control, tick)
            self.assertEqual(ctl.run("scheduled"), 0)
            self.assertEqual(ctl.run("scheduled"), 3)        # MAX_WAVES_PER_DAY=1 used up
            audit = [json.loads(l) for l in (control / "state" / "audit.jsonl").read_text(encoding="utf-8").splitlines()]
        # 1 live worker of 3, 1 start of 3 and $30 of $100 used machine-wide.
        self.assertEqual((seen["a"]["WAVE_MAX_IMPLEMENT_WORKERS"], seen["b"]["WAVE_MAX_IMPLEMENT_WORKERS"]), ("3", "2"))
        self.assertEqual((seen["a"]["WAVE_DAILY_TICKET_CAP"], seen["b"]["WAVE_DAILY_TICKET_CAP"]), ("3", "2"))
        self.assertEqual((float(seen["a"]["WAVE_BUDGET_PER_DAY_USD"]), float(seen["b"]["WAVE_BUDGET_PER_DAY_USD"])), (100.0, 70.0))
        self.assertEqual(seen["a"]["WAVE_CLAUDE_PAUSE_PCT"], "70")
        self.assertEqual([r["stage"] for r in audit][:5], ["start", "tick", "tick", "repo", "end"])

    def test_max_wave_size_caps_a_firing_mid_repo_list(self):
        # INNOV-453: MAX_WORKERS caps live workers, not starts per firing.
        seen = {}

        def tick(repo, trigger, env):
            seen[repo.name] = env
            if repo.name == "a":   # a starts one worker this firing
                (repo / ".claude" / "wave" / "autonomy").mkdir(exist_ok=True)
                (repo / ".claude" / "wave" / "autonomy" / "tick-last.json").write_text(json.dumps(
                    {"ts": datetime.now(timezone.utc).isoformat(), "events": [{"ticket": "X", "event": "spawned"}]}), encoding="utf-8")
            return 0, [], ""

        for size, b_cap in (("1", "0"), ("2", "1"), ("", "2")):   # "" = no wave cap: only the daily cap (2 left)
            with self.subTest(size=size), tempfile.TemporaryDirectory() as td, contextlib.redirect_stdout(io.StringIO()):
                seen.clear()
                control, _ = self._control(td, f"MAX_WAVE_SIZE={size}\n")
                self.assertEqual(self._ctl(control, tick).run("owner"), 0)
                # b is still ticked at zero allowance: its CI, merges and closeout live in the tick
                self.assertEqual(sorted(seen), ["a", "b"])
                self.assertEqual(seen["b"]["WAVE_DAILY_TICKET_CAP"], b_cap)
                self.assertEqual(seen["a"]["WAVE_DAILY_TICKET_CAP"], "2" if size == "1" else "3")   # a: 1 started today, + its allowance

    def test_disallowed_model_skipped_with_a_notice(self):
        # INNOV-453: a low pick is Codex (Terra) implementing, Opus reviewing; never swapped to fit.
        import autonomy_tick
        import backlog_watch
        ticket = {"id": "ENT-9", "name": "x", "tags": ["agent-ready", "rating:low"],
                  "text": "File src/a.ts:10.\nAcceptance: given a when b then c.\nExpected: test asserts behavior."}
        real_watch = backlog_watch.run_watch
        ticks = {}

        def tick(repo, trigger, env):   # the real tick's picker, fed one ticket
            if repo.name != "b":
                return 0, [], ""
            with mock.patch.dict(os.environ, env), \
                 mock.patch.object(autonomy_tick, "run_watch", lambda **kw: real_watch(**kw, force_enabled=True, tickets=[ticket])):
                t = autonomy_tick.Tick(repo=repo, execute=False, log=lambda m: None)
                t.spawn(None)
            ticks[env.get("WAVE_ALLOWED_MODELS")] = t.report
            return 0, t.report["notices"], ""

        for allowed in ("opus", " opus , gpt-6.1-terra", ""):
            with self.subTest(allowed=allowed), tempfile.TemporaryDirectory() as td, \
                 contextlib.redirect_stdout(io.StringIO()) as out, mock.patch.dict(os.environ, {"WAVE_ALLOWED_MODELS": ""}):
                control, repos = self._control(td, f"ALLOWED_MODELS={allowed}\n")
                (repos[1] / ".claude" / "wave" / "config.env").write_text(
                    "WAVE_TRACKER=jira\nWAVE_BUDGET_GUARD=0\nWAVE_RUNTIME=direct\n", encoding="utf-8")
                self.assertEqual(self._ctl(control, tick).run("owner"), 0)
                rep = ticks[allowed.replace(" ", "") or None]
                spawns = [e for e in rep["events"] if e["event"] == "would_spawn"]
                if allowed == "opus":
                    self.assertEqual(spawns, [])
                    self.assertIn("notice: ALLOWED_MODELS (opus) skipped ENT-9 (model not allowed: gpt-6.1-terra)", out.getvalue())
                else:
                    self.assertEqual(rep["notices"], [])
                    # an allowlist pins Codex to the model it checked; no allowlist leaves Codex's own default
                    self.assertEqual([(e["agent"], e["model"]) for e in spawns],
                                     [("codex", "gpt-6.1-terra" if allowed else None)])

    def test_ticks_that_start_nothing_are_not_waves(self):
        with tempfile.TemporaryDirectory() as td, contextlib.redirect_stdout(io.StringIO()):
            control, _ = self._control(td, "MAX_WAVES_PER_DAY=1\n")
            ctl = self._ctl(control, lambda *a: (0, [], ""))
            for _ in range(3):   # CI/merge-only ticks: no worker started, no wave used
                self.assertEqual(ctl.run("owner"), 0)
            self.assertEqual(ctl.waves_today(), [])

    def test_failed_tick_escalates_and_cools_down(self):
        with tempfile.TemporaryDirectory() as td, contextlib.redirect_stdout(io.StringIO()):
            control, _ = self._control(td, "SCHEDULE_WAVE=0 10 * * *\n")
            ctl = self._ctl(control, lambda repo, t, e: (0, ["closeout failed (rc=1)"] if repo.name == "a" else [], ""))
            self.assertEqual(ctl.run("scheduled"), 1)
            self.assertIn("closeout failed", (control / "state" / "escalations.md").read_text(encoding="utf-8"))
            ticked = []
            ctl.tick = lambda repo, t, e: ticked.append(repo.name) or (0, [], "")
            ctl.run("scheduled")
        self.assertEqual(ticked, ["b"])                      # a is cooling down

    def test_every_spawn_failing_fails_the_firing(self):
        # Hub demo 2026-11-16: an hour of firings picked tickets, spawned none, and said ok.
        import wave_run
        fail = "ENT-1: spawn failed: spawn.sh DRY_RUN failed: line 27: Beard: command not found\n"
        with tempfile.TemporaryDirectory() as td, contextlib.redirect_stdout(io.StringIO()):
            control, _ = self._control(td, "")
            ctl = self._ctl(control, lambda repo, t, e: (0, [fail] if repo.name == "a" else [], ""))
            self.assertEqual(ctl.run("owner"), 1)
            esc = (control / "state" / "escalations.md").read_text(encoding="utf-8")
            self.assertIn("no worker started; ENT-1: spawn failed", esc)
            # one failure beside a started worker is a notice, not a failed firing
            with mock.patch.object(wave_run, "spawned_since", lambda repo, t0: ["ENT-2"]):
                self.assertEqual(ctl.run("owner"), 0)

    def test_statusline_weekly_pct(self):
        import budget_guard
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "rate-limits.json"
            f.write_text(json.dumps({"ts": time.time() * 1000, "rate_limits": {"seven_day": {"used_percentage": 72}}}), encoding="utf-8")
            self.assertEqual(budget_guard._claude_weekly_from_statusline(f), "72")
            f.write_text(json.dumps({"ts": (time.time() - 7 * 3600) * 1000, "rate_limits": {"seven_day": {"used_percentage": 72}}}), encoding="utf-8")
            self.assertEqual(budget_guard._claude_weekly_from_statusline(f), "")   # stale is not headroom


class TickPausesMergesUnderStop(unittest.TestCase):
    """INNOV-481: STOP pauses the tick's auto-merges; the first tick after STOP re-gates them."""

    def _tick(self, td, control, decision="MERGE"):
        import autonomy_tick
        wave = Path(td) / ".claude" / "wave"
        run = wave / "runs" / "ent-1"
        if not run.exists():
            run.mkdir(parents=True)
            (wave / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            (run / "status.json").write_text(json.dumps({
                "ticket_id": "ENT-1", "state": "challenged", "pr": "u/1", "pr_number": 1}), encoding="utf-8")
        calls, dry = [], []

        def evaluate(**kw):
            dry.append(kw["dry_run"])
            if decision != "MERGE":
                return auto_merge.MergeResult("held", decision, 1, {})
            return auto_merge.MergeResult("dry_run" if kw["dry_run"] else "merged", "MERGE", 1, {})
        sh = lambda args, cwd, **kw: (calls.append(args), subprocess.CompletedProcess(args, 0, "", ""))[1]
        with mock.patch.dict(os.environ, {"WAVE_CONTROL_DIR": str(control)}),              mock.patch.object(autonomy_tick, "_sh", sh),              mock.patch.object(autonomy_tick, "evaluate_and_maybe_merge", evaluate):
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick._slug = "o/r"
            tick.track = lambda *a, **k: None
            tick.merge()
        return tick, calls, dry, json.loads((run / "status.json").read_text(encoding="utf-8"))

    def test_stop_pauses_then_the_next_tick_merges_and_unlabels(self):
        with tempfile.TemporaryDirectory() as td, tempfile.TemporaryDirectory() as control:
            (Path(control) / "STOP").write_text("", encoding="utf-8")
            tick, calls, dry, st = self._tick(td, control)
            self.assertEqual(dry, [True])   # never asked to merge for real
            self.assertEqual(st["state"], "challenged")
            self.assertTrue(st["paused_by_stop"])
            self.assertIn(["gh", "pr", "edit", "1", "--repo", "o/r", "--add-label", "wave-held"], calls)
            self.assertIn(["gh", "pr", "comment", "1", "--repo", "o/r", "--body", "auto-merge paused by STOP; gate passed"], calls)
            self.assertEqual(tick.report["paused"], ["ent-1 u/1"])
            _, calls, _, _ = self._tick(td, control)   # still STOP: reported again, not re-commented
            self.assertFalse([c for c in calls if c[:3] == ["gh", "pr", "comment"]])
            (Path(control) / "STOP").unlink()
            tick, calls, dry, st = self._tick(td, control)
            self.assertEqual(dry, [False])
            self.assertEqual(st["state"], "done_merged")
            self.assertNotIn("paused_by_stop", st)
            self.assertIn(["gh", "pr", "edit", "1", "--repo", "o/r", "--remove-label", "wave-held"], calls)
            self.assertEqual(tick.report["paused"], [])

    def test_a_paused_pr_whose_check_failed_is_held_with_the_check(self):
        with tempfile.TemporaryDirectory() as td, tempfile.TemporaryDirectory() as control:
            (Path(control) / "STOP").write_text("", encoding="utf-8")
            self._tick(td, control)
            (Path(control) / "STOP").unlink()
            _, calls, _, st = self._tick(td, control, decision="HOLD: check Unit fail")
            self.assertEqual(st["state"], "done_held")
            self.assertIn("check Unit fail", st["hold_reason"])
            self.assertFalse([c for c in calls if "--remove-label" in c])

    def test_stop_created_mid_tick_pauses_the_later_prs(self):
        # STOP is read per PR: one that appears while an earlier PR is gated still pauses the rest
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, tempfile.TemporaryDirectory() as control:
            wave = Path(td) / ".claude" / "wave"
            (wave / "runs").mkdir(parents=True)
            (wave / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            for n in (1, 2):
                (wave / "runs" / f"ent-{n}").mkdir()
                (wave / "runs" / f"ent-{n}" / "status.json").write_text(json.dumps({
                    "ticket_id": f"ENT-{n}", "state": "challenged", "pr": f"u/{n}", "pr_number": n}), encoding="utf-8")
            dry = []

            def evaluate(**kw):
                dry.append(kw["dry_run"])
                (Path(control) / "STOP").write_text("", encoding="utf-8")   # STOP lands during the first gate
                return auto_merge.MergeResult("dry_run" if kw["dry_run"] else "merged", "MERGE", kw["pr"], {})
            sh = lambda args, cwd, **kw: subprocess.CompletedProcess(args, 0, "", "")
            with mock.patch.dict(os.environ, {"WAVE_CONTROL_DIR": control}), \
                 mock.patch.object(autonomy_tick, "_sh", sh), \
                 mock.patch.object(autonomy_tick, "evaluate_and_maybe_merge", evaluate):
                tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
                tick._slug = "o/r"
                tick.track = lambda *a, **k: None
                tick.merge()
            self.assertEqual(dry, [False, True])
            self.assertEqual(tick.report["paused"], ["ent-2 u/2"])

    def test_no_stop_merges_as_before(self):
        with tempfile.TemporaryDirectory() as td, tempfile.TemporaryDirectory() as control:
            _, calls, dry, st = self._tick(td, control)
            self.assertEqual((dry, st["state"]), ([False], "done_merged"))
            self.assertFalse([c for c in calls if "wave-held" in c])


class TickIgnoresWalkers(unittest.TestCase):
    def test_walk_runs_are_not_tickets(self):
        # INNOV-446: walker runs share runs/ but have no PR; the tick reported each as "exited without a PR".
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            runs = Path(td) / ".claude" / "wave" / "runs"
            for name in ("innov-1", "walk-2026-11-11"):
                (runs / name).mkdir(parents=True)
                (runs / name / "status.json").write_text(json.dumps({"state": "running"}), encoding="utf-8")
            (runs.parent / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            tick = autonomy_tick.Tick(repo=Path(td), execute=False, log=lambda m: None)
            self.assertEqual([p.parent.name for p, _ in tick.statuses()], ["innov-1"])


    def test_a_live_worker_does_not_hold_back_another_tickets_sweep(self):
        # 2026-11-18 17:00: INNOV-422 was merged, but its worktree stayed because INNOV-457 was still running.
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            runs = Path(td) / ".claude" / "wave" / "runs"
            (runs.parent).mkdir(parents=True)
            (runs.parent / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            wt = Path(td) / "wt" / "ent-1"
            wt.mkdir(parents=True)
            (runs / "ent-1").mkdir(parents=True)
            (runs / "ent-1" / "status.json").write_text(json.dumps({
                "ticket_id": "ENT-1", "state": "done_merged", "runtime": "orca", "path": str(wt)}), encoding="utf-8")
            (runs / "ent-2").mkdir(parents=True)
            (runs / "ent-2" / "status.json").write_text(json.dumps({
                "ticket_id": "ENT-2", "state": "running", "runtime": "direct", "pid": os.getpid()}), encoding="utf-8")
            removed = []
            with mock.patch.object(autonomy_tick, "_sh", lambda args, cwd, **kw: subprocess.CompletedProcess(args, 0, "", "")), \
                 mock.patch.object(autonomy_tick, "_orca", lambda args: removed.append(args[3]) or subprocess.CompletedProcess(args, 0, "{}", "")):
                tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
                tick.sweep()
            self.assertEqual(removed, ["name:ent-1"])
            self.assertTrue(json.loads((runs / "ent-1" / "status.json").read_text(encoding="utf-8")).get("swept"))

    def test_held_pr_merged_by_a_human_is_closed_out_and_swept(self):
        # Hub demo 2026-11-17: three held PRs merged by hand stayed done_held forever;
        # nothing ran closeout or removed their worktrees.
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            runs = Path(td) / ".claude" / "wave" / "runs"
            (runs.parent / "config.env").parent.mkdir(parents=True)
            (runs.parent / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            wts = {}
            for name, n in (("ent-1", 1), ("ent-2", 2)):
                (runs / name).mkdir(parents=True)
                wts[name] = Path(td) / "wt" / name
                wts[name].mkdir(parents=True)
                (runs / name / "status.json").write_text(json.dumps({
                    "ticket_id": name.upper(), "state": "done_held", "pr": f"u/{n}", "pr_number": n,
                    "runtime": "orca", "path": str(wts[name])}), encoding="utf-8")
            removed = []

            def sh(args, cwd, **kw):
                out = ""
                if args[:3] == ["gh", "pr", "view"]:
                    out = json.dumps({"state": "MERGED", "mergeCommit": {"oid": "abc" + args[3]}})
                elif args[:2] == ["git", "status"] and Path(cwd).name == "ent-2":
                    out = " M dirty.ts"
                return subprocess.CompletedProcess(args, 0, out, "")

            def orca(args):
                removed.append(args[3])
                return subprocess.CompletedProcess(args, 0, "{}", "")

            with mock.patch.object(autonomy_tick, "_sh", sh), mock.patch.object(autonomy_tick, "_orca", orca):
                tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
                tick._slug = "o/r"
                tick.track = lambda *a, **k: None
                tick.reconcile()
                tick.sweep()
            self.assertEqual(tick.merged_this_tick, ["ENT-1", "ENT-2"])
            self.assertEqual(tick.merged_shas, ["abc1", "abc2"])
            self.assertEqual(removed, ["name:ent-1"])  # the dirty worktree stays
            st1 = json.loads((runs / "ent-1" / "status.json").read_text(encoding="utf-8"))
            st2 = json.loads((runs / "ent-2" / "status.json").read_text(encoding="utf-8"))
            self.assertEqual(st1["state"], "done_merged")
            self.assertTrue(st1.get("swept"))
            self.assertTrue(st2.get("sweep_blocked"))
            self.assertIn("uncommitted", tick.report["notices"][0])


class TickWalksHeldPrs(unittest.TestCase):
    """INNOV-515: the tick walks a held, open PR once per head sha, for the human who merges it."""

    ROUTE = "NOT VERIFIED IN BROWSER: /admin/users"

    def setUp(self):
        import autonomy_tick
        import coordinator_loop
        self.at, self.cl = autonomy_tick, coordinator_loop
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.repo = Path(td.name) / "repo"
        self.wave = self.repo / ".claude" / "wave"
        (self.wave / "runs").mkdir(parents=True)
        (self.wave / "config.env").write_text("WAVE_TRACKER=jira\nWAVE_BUDGET_GUARD=0\n", encoding="utf-8")
        (self.wave / "walk.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        self.control = Path(td.name) / "control"
        self.control.mkdir()
        self.prs = {1: {"state": "OPEN", "headRefOid": "a" * 40, "body": f"x\r\n{self.ROUTE}\r\n"}}
        self.held("ent-1", 1)
        self.started, self.comments, self.calls = [], [], []
        self.mail = {}             # dispatch -> (outcome, body): the walker's worker_done, once sent
        self.show = {"stage": "input_accepted", "liveness": "live", "workspace": "r1::/wt/walk"}
        self.comment_rc = self.stop_rc = self.db_rc = 0
        self.at_restore = []       # the walker's state while the database was being restored
        self.orca_up = True
        # fail closed: nothing here may reach the real gh, orca, git or bash
        for target in (mock.patch.dict(os.environ, {"WAVE_CONTROL_DIR": str(self.control)}),
                       mock.patch.object(self.at, "_sh", self.fake_sh),
                       mock.patch.object(self.at, "_orca", self.fake_orca),
                       mock.patch.object(self.at, "_bash", lambda: "bash"),
                       mock.patch.object(self.at.OrcaWorkerRuntime, "repo_id", self.fake_repo_id),
                       mock.patch.object(backlog_watch, "run_alive", self.fake_alive),
                       mock.patch.object(self.at, "run_alive", self.fake_alive),
                       mock.patch.object(self.cl, "gh", self.fake_gh),
                       mock.patch.object(self.cl, "oj", self.fake_oj),
                       mock.patch.object(self.cl, "log", lambda *a: None),
                       mock.patch.object(self.cl.subprocess, "run", self.fake_run),
                       *(mock.patch.object(self.cl, k, "") for k in ("MAIN", "WALK_SH", "RUN", "BASH")),
                       mock.patch.object(self.cl, "WALKERS", [])):
            target.start()
            self.addCleanup(target.stop)

    def fake_alive(self, st, d, orca=None):
        return True   # a worker's PID; the walker rule itself is WalkerLiveness

    def held(self, name, pr, **kw):
        d = self.wave / "runs" / name
        d.mkdir(parents=True, exist_ok=True)
        (d / "status.json").write_text(json.dumps({
            "ticket_id": name.upper(), "state": "done_held", "pr": f"u/{pr}", "pr_number": pr, **kw}), encoding="utf-8")

    def st(self, name="ent-1"):
        return json.loads((self.wave / "runs" / name / "status.json").read_text(encoding="utf-8"))

    def fake_repo_id(self):
        if not self.orca_up:
            raise self.at.WorkerError("orca is not running")
        return "r1"

    def fake_run(self, args, **kw):   # walk.sh's DRY_RUN prompt and db:start are all that runs here
        self.calls.append(args)
        if args == "npm run db:start --if-present":
            p = self.wave / "runs" / f"walk-1-{self.prs[1]['headRefOid'][:7]}" / "status.json"
            self.at_restore.append(json.loads(p.read_text(encoding="utf-8"))["state"])
            if self.db_rc == "hang":
                raise subprocess.TimeoutExpired(args, kw["timeout"])
            return subprocess.CompletedProcess(args, self.db_rc, "", "")
        self.assertEqual(args[0], "bash")
        return subprocess.CompletedProcess(args, 0, "WALK PROMPT\n" + kw["input"], "")

    def fake_gh(self, *args):
        return json.dumps({"body": self.prs[int(args[2])]["body"]})

    def fake_sh(self, args, cwd, input_text=None, **kw):
        self.calls.append(args)
        rc, out = 0, ""
        if args[:3] == ["gh", "pr", "view"]:
            out = json.dumps(self.prs[int(args[3])])
        elif args[:3] == ["gh", "pr", "comment"]:
            rc = self.comment_rc
            if not rc:
                self.comments.append((int(args[3]), input_text))
        elif args[:2] == ["git", "rev-parse"]:
            out = self.prs[int(args[-1].split("walk-base-")[1].split("-")[0])]["headRefOid"] + "\n"
        elif args[0] == "gh":
            self.fail(f"unexpected {args}")
        return subprocess.CompletedProcess(args, rc, out, "")

    def fake_orca(self, args):
        self.calls.append(["orca", *args])
        return subprocess.CompletedProcess(args, self.stop_rc if "worker-stop" in args else 0, "{}", "")

    def fake_oj(self, *args):
        self.calls.append(["orca", *args])
        if args[1] == "run-create":
            return {"run": {"id": f"run_{len(self.started) + 1}"}}
        if args[1] == "worker-start":
            self.started.append(args)
            return {"dispatchId": f"ctx_{len(self.started)}"}
        if args[1] == "worker-show":
            return self.show
        if args[1] == "worker-list":
            return {"workers": [{"dispatchId": f"ctx_{len(self.started)}"}]}
        if args[1] == "inbox":        # Orca's shape: --full gives the payload as a JSON string
            return {"messages": [{"type": "worker_done", "body": b, "payload": json.dumps({"dispatchId": d, "outcome": o})}
                                 for d, (o, b) in self.mail.items()]}
        self.fail(f"unexpected orca {args}")   # check: Orca refuses it to any session but the Run's own

    def tick(self, execute=True):
        t = self.at.Tick(repo=self.repo, execute=execute, log=lambda m: None)
        t._slug = "o/r"
        t.track = lambda *a, **k: None
        t.walk()
        return t

    def finish(self, body, outcome="succeeded"):
        self.mail[f"ctx_{len(self.started)}"] = (outcome, body)

    def held_md(self):
        p = self.wave / "autonomy" / "human_held.md"
        return p.read_text(encoding="utf-8") if p.exists() else ""

    def test_a_held_pr_is_walked_once_per_head(self):
        self.tick()
        self.assertEqual(len(self.started), 1)
        spec = self.started[0][self.started[0].index("--spec") + 1]
        self.assertIn("PR #1: " + self.ROUTE, spec)
        self.assertEqual(self.started[0][self.started[0].index("--base-branch") + 1], "wave/walk-base-1-aaaaaaa")
        self.assertEqual((self.st()["walk"]["sha"], self.st()["walk"]["outcome"]), ("a" * 40, "running"))
        self.tick()                                   # still walking: neither reported nor started again
        self.assertEqual((len(self.started), self.comments), (1, []))
        self.finish("OK: /admin/users")
        self.tick()
        self.tick()                                   # same head: no second walk, no second comment
        self.assertEqual(len(self.started), 1)
        self.assertEqual(len(self.comments), 1)
        self.assertIn("OK: /admin/users", self.comments[0][1])
        self.assertEqual(self.st()["walk"]["outcome"], "ok")
        self.assertEqual(self.st()["state"], "done_held")   # information only: the hold stands
        self.assertFalse([c for c in self.calls if "merge" in c])
        self.assertEqual(self.held_md(), "")
        self.assertEqual(self.at_restore, ["running"])   # once, and before anything else is let back in

    def test_a_database_that_does_not_come_back_keeps_the_machine_until_it_does(self):
        self.tick()
        self.finish("OK: /admin/users")
        self.db_rc = 1
        t = self.tick()
        self.assertIn("db:start failed", t.report["notices"][0])
        self.assertTrue(t.walker_running())           # no worker or closeout gets in
        self.mail.clear()                             # the report is kept, not read a second time
        self.db_rc = "hang"
        t = self.tick()
        self.assertEqual((t.report["notices"], t.walker_running(), self.comments), ([], True, []))
        self.db_rc = 0
        self.assertFalse(self.tick().walker_running())
        self.assertIn("OK: /admin/users", self.comments[0][1])

    def test_a_gh_timeout_does_not_abort_the_tick(self):
        with mock.patch.object(self.at, "_sh", side_effect=subprocess.TimeoutExpired("gh", 180)):
            self.tick()
        self.assertEqual(self.started, [])
        self.tick()                                   # and the walk is only put off
        self.assertEqual(len(self.started), 1)

    def test_a_new_head_is_walked_again(self):
        self.tick()
        self.finish("OK: /admin/users")
        self.tick()
        self.prs[1]["headRefOid"] = "b" * 40
        self.tick()
        self.assertEqual(len(self.started), 2)
        self.assertEqual(self.st()["walk"]["sha"], "b" * 40)

    def test_findings_and_unwalked_routes_reach_the_pr_and_the_human(self):
        self.prs[1]["body"] += "MIGRATION: yes\nNOT VERIFIED IN BROWSER: /orgs\n"
        self.tick()
        self.finish("OK: /orgs\nFINDING: /admin/users - save; observed: 500; expected: 200\nFINDING: /other - broken")
        self.tick()
        body = self.comments[0][1]
        for line in ("OK: /orgs", "FINDING: /admin/users - save", "NOT WALKED: MIGRATION: yes", "FINDING: /other - broken"):
            self.assertIn(line, body)
        self.assertEqual(self.st()["walk"]["outcome"], "finding")
        self.assertIn("ENT-1: walk of u/1", self.held_md())

    def test_a_blocked_or_silent_walker_is_not_walked_never_ok(self):
        self.tick()
        self.finish("DONE - WALK - BLOCKED - no browser\nOK: /admin/users", outcome="failed")
        self.tick()
        self.assertEqual(self.st()["walk"]["outcome"], "not walked")
        self.assertIn("BLOCKED - no browser", self.comments[0][1])
        self.prs[1]["headRefOid"] = "b" * 40
        self.tick()
        self.show = {"stage": "settled"}              # it ended and no worker_done is in the mail
        self.tick()
        self.assertEqual(self.st()["walk"]["outcome"], "not walked")
        self.assertIn("NOT WALKED: /admin/users", self.comments[1][1])
        self.assertEqual(self.held_md().count("not walked"), 2)

    def test_a_walker_past_the_cap_is_stopped_and_reported(self):
        self.tick()
        p = self.wave / "runs" / "walk-1-aaaaaaa" / "status.json"
        st = json.loads(p.read_text(encoding="utf-8"))
        p.write_text(json.dumps({**st, "started_at": time.time() - self.at.WALK_CAP_S - 1}), encoding="utf-8")
        self.show, up = {}, self.show                 # Orca cannot be asked: not proof the walker is gone
        self.tick()
        self.assertEqual(self.comments, [])
        self.show, self.stop_rc = up, 1               # a stop Orca did not confirm frees nothing
        self.assertEqual(len(self.tick().report["notices"]), 1)
        self.assertEqual(self.tick().report["notices"], [])
        self.assertEqual((self.comments, backlog_watch._active_worker_count(self.wave / "runs")), ([], 1))
        self.stop_rc = 0
        self.tick()
        self.assertIn(["orca", "orchestration", "worker-stop", "--dispatch", "ctx_1", "--json"], self.calls)
        self.assertEqual(self.st()["walk"]["outcome"], "not walked")

    def test_a_failed_comment_is_retried_not_lost(self):
        self.tick()
        self.finish("OK: /admin/users")
        self.comment_rc = 1
        self.tick()
        self.mail.clear()                             # the report is on disk: Orca is not asked again
        self.comment_rc = 0
        self.tick()
        self.assertEqual(len(self.comments), 1)
        self.assertIn("OK: /admin/users", self.comments[0][1])

    def test_no_walk_sh_or_no_walk_lines_does_nothing(self):
        (self.wave / "walk.sh").unlink()
        self.tick()
        self.assertEqual(self.calls, [])
        (self.wave / "walk.sh").write_text("", encoding="utf-8")
        self.prs[1]["body"] = "MIGRATION: no"
        self.tick()
        self.assertEqual(self.started, [])
        self.assertNotIn("walk", self.st())

    def test_a_pr_that_is_not_open_is_not_walked(self):
        self.prs[1]["state"] = "MERGED"
        self.tick()
        self.assertEqual(self.started, [])

    def test_no_walk_while_a_worker_is_live_here_or_in_another_control_repo(self):
        other = self.repo.parent / "other"
        (self.control / "config.env").write_text(f"WAVE_CONTROL_REPOS={other}\n", encoding="utf-8")
        for runs in (self.wave / "runs", other / ".claude" / "wave" / "runs"):
            with self.subTest(runs=str(runs)):
                p = runs / "ent-9" / "status.json"
                p.parent.mkdir(parents=True)
                p.write_text(json.dumps({"state": "running"}), encoding="utf-8")
                self.tick()
                self.assertEqual(self.started, [])
                p.unlink()
        self.tick()                                   # negative control: only the live worker held it back
        self.assertEqual(len(self.started), 1)

    def test_one_walker_at_a_time_and_it_takes_a_worker_slot(self):
        self.prs[2] = {**self.prs[1], "headRefOid": "c" * 40}
        self.held("ent-2", 2)
        self.tick()
        self.tick()
        self.assertEqual(len(self.started), 1)
        self.assertEqual(backlog_watch._active_worker_count(self.wave / "runs"), 1)
        self.finish("OK: /admin/users")
        self.tick()                                   # collected: the queue goes first this tick
        self.assertEqual(len(self.started), 1)
        self.tick()
        self.assertEqual(len(self.started), 2)

    def full_tick(self, spawn):
        t = self.at.Tick(repo=self.repo, execute=True, log=lambda m: None)
        t._slug = "o/r"
        for stage in ("reconcile", "ci", "challenge", "merge", "closeout", "sweep"):
            setattr(t, stage, lambda: None)
        with mock.patch.object(self.at, "run_watch", spawn):
            t.run()

    def test_no_worker_starts_beside_a_walker_and_the_queue_goes_first_after_one(self):
        self.prs[2] = {**self.prs[1], "headRefOid": "c" * 40}
        self.held("ent-2", 2)
        asked = []

        def spawn(**kw):
            asked.append(len(self.started))
            return backlog_watch.WatchReport(ts="", enabled=True, dry_run=False, execute=True)
        self.full_tick(spawn)
        self.assertEqual((len(self.started), asked), (1, []))      # a walk started, so no worker did
        self.full_tick(spawn)
        self.assertEqual((len(self.started), asked), (1, []))
        self.finish("OK: /admin/users")
        self.full_tick(spawn)
        self.assertEqual((len(self.started), asked), (2, [1]))     # queue asked first, then the next walk

    def test_a_walker_whose_dispatch_was_never_recorded_is_found_through_its_run(self):
        self.tick()
        p = self.wave / "runs" / "walk-1-aaaaaaa" / "status.json"
        st = json.loads(p.read_text(encoding="utf-8"))
        st.pop("dispatch")                            # killed between Orca's answer and the write
        p.write_text(json.dumps({**st, "state": "starting", "started_at": time.time() - self.at.WALK_CAP_S - 1}),
                     encoding="utf-8")
        self.tick()
        self.assertIn(["orca", "orchestration", "worker-stop", "--dispatch", "ctx_1", "--json"], self.calls)
        self.assertEqual((len(self.started), self.st()["walk"]["outcome"]), (1, "not walked"))

    def test_no_walk_beside_a_closeout_left_running_in_another_repo(self):
        other = self.repo.parent / "other"
        (self.control / "config.env").write_text(f"WAVE_CONTROL_REPOS={other}\n", encoding="utf-8")
        p = other / ".claude" / "wave" / "autonomy" / "closeout-pending.json"
        p.parent.mkdir(parents=True)
        p.write_text(json.dumps({"pid": os.getpid()}), encoding="utf-8")
        self.tick()
        self.assertEqual(self.started, [])

    def test_no_free_slot_or_stop_starts_nothing(self):
        with mock.patch.dict(os.environ, {"WAVE_MAX_IMPLEMENT_WORKERS": "0"}):
            self.tick()
        (self.control / "STOP").write_text("", encoding="utf-8")
        self.tick()
        self.assertEqual(self.started, [])

    def test_dry_run_reports_would_walk_and_changes_nothing(self):
        before = self.st()
        t = self.tick(execute=False)
        self.assertEqual([(e["ticket"], e["pr"]) for e in t.report["events"] if e["event"] == "would_walk"], [("ENT-1", 1)])
        self.assertEqual((self.started, self.comments, self.st()), ([], [], before))
        self.assertFalse([c for c in self.calls if c[0] in ("orca", "git")])

    def test_an_unreachable_orca_is_noticed_once_and_retried(self):
        self.orca_up = False
        self.assertEqual(len(self.tick().report["notices"]), 1)
        self.assertEqual(self.tick().report["notices"], [])
        self.orca_up = True
        self.tick()
        self.assertEqual(len(self.started), 1)

    def test_closeout_waits_for_a_live_walker(self):
        # the walker resets the database the closeout tests against
        self.tick()
        t = self.at.Tick(repo=self.repo, execute=False, log=lambda m: None)
        t.cfg = mock.Mock(closeout_cmd="echo hi")
        t.merged_this_tick = ["ENT-3"]
        t.closeout()
        self.assertEqual(t.report["events"], [])
        self.finish("OK: /admin/users")
        self.tick()
        t.closeout()
        self.assertEqual([e["event"] for e in t.report["events"]], ["would_closeout"])


class WalkerLiveness(unittest.TestCase):
    def test_a_walker_is_live_until_its_tick_collects_it(self):
        # not until its dispatch settles: the repo ticked first would use a database nobody restored yet
        import worker_runtime
        settled = lambda args: subprocess.CompletedProcess(args, 0, '{"result":{"stage":"settled","terminals":[]}}', "")
        with tempfile.TemporaryDirectory() as td:
            run = Path(td) / "walk-1-aaaaaaa"
            run.mkdir()
            (run / "summary.md").write_text("DONE", encoding="utf-8")   # walk.sh has it write this before it reports
            for state, live in (("running", 1), ("exited", 0)):
                (run / "status.json").write_text(json.dumps(
                    {"runtime": "orca", "walker": True, "dispatch": "ctx_1", "state": state}), encoding="utf-8")
                self.assertEqual(backlog_watch._active_worker_count(Path(td), settled), live)


class CloseoutSurvivesTickDeath(unittest.TestCase):
    """INNOV-447: sportify 2026-11-16 merged #489, then the tick was killed before closeout
    finished; no later tick merged anything, so closeout never ran."""

    def _repo(self, td: str) -> Path:
        wave = Path(td) / ".claude" / "wave"
        (wave / "runs").mkdir(parents=True)
        (wave / "config.env").write_text("WAVE_TRACKER=jira\nWAVE_CLOSEOUT_CMD=echo closeout\n", encoding="utf-8")
        return wave

    def _merging_tick(self, td: str):
        """A tick that takes a human-merged held PR back (reconcile), then dies: no closeout()."""
        import autonomy_tick
        wave = self._repo(td)
        (wave / "runs" / "ent-1").mkdir()
        (wave / "runs" / "ent-1" / "status.json").write_text(json.dumps({
            "ticket_id": "ENT-1", "state": "done_held", "pr": "u/1", "pr_number": 1}), encoding="utf-8")

        def sh(args, cwd, **kw):
            out = json.dumps({"state": "MERGED", "mergeCommit": {"oid": "abc1"}}) if args[:3] == ["gh", "pr", "view"] else ""
            return subprocess.CompletedProcess(args, 0, out, "")

        with mock.patch.object(autonomy_tick, "_sh", sh):
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick._slug = "o/r"
            tick.track = lambda *a, **k: None
            tick.reconcile()
        return wave

    def _closeout(self, td: str, rc=0, raises=None, not_ready=None, gh_sha=""):
        import autonomy_tick
        ran = []

        class Popen:
            pid = 0  # never alive: a finished fake must not look like a running closeout

            def __init__(self, args, **kw):
                ran.append(args)
                self.returncode = rc

            def communicate(self, timeout=None):
                if raises:
                    raise raises
                return "out", ""

            def kill(self):
                pass

        synced = []
        sh = lambda args, cwd, **kw: subprocess.CompletedProcess(args, 0, gh_sha, "")
        with mock.patch.object(autonomy_tick, "sync_base", lambda repo, base, shas: synced.append(shas) or not_ready), \
             mock.patch.object(autonomy_tick, "_sh", sh), \
             mock.patch.object(autonomy_tick.subprocess, "Popen", Popen):
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick._slug = "o/r"
            tick.closeout()
        return tick, ran, synced

    def _pending(self, td: str) -> dict:
        return json.loads((Path(td) / ".claude" / "wave" / "autonomy" / "closeout-pending.json").read_text(encoding="utf-8"))

    def test_a_running_earlier_closeout_is_not_started_twice(self):
        # Killing a tick does not kill the closeout it started.
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            self._merging_tick(td)
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            dead = subprocess.Popen([sys.executable, "-c", "pass"])
            dead.wait()
            now = time.time()
            for pid, started, runs in ((os.getpid(), now, False),  # still running: hold
                                       (0, now, False),            # killed between launch and pid write
                                       (dead.pid, now, True)):     # it finished: retry now
                tick._write_pending({**self._pending(td), "pid": pid, "started_at": started})
                t, ran, _ = self._closeout(td)
                self.assertEqual(len(ran), int(runs), (pid, runs))
                if not runs:
                    self.assertFalse(t.closeout_ok)

    def test_a_closeout_alive_past_its_timeout_still_holds_and_is_noticed_once(self):
        # Never two closeouts on one checkout; a stuck (or recycled) pid goes to the human instead.
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            self._merging_tick(td)
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick._write_pending({**self._pending(td), "pid": os.getpid(),
                                 "started_at": time.time() - autonomy_tick.CLOSEOUT_TIMEOUT_S - 1})
            t1, ran1, _ = self._closeout(td)
            t2, ran2, _ = self._closeout(td)
            self.assertEqual((ran1, ran2), ([], []))
            self.assertTrue(any("still alive past" in n for n in t1.report["notices"]))
            self.assertEqual(t2.report["notices"], [])

    def test_a_timed_out_closeout_keeps_its_pid_so_a_failed_kill_still_holds(self):
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            self._merging_tick(td)
            with mock.patch.object(autonomy_tick, "_kill_tree", lambda p: None), \
                 self.assertRaises(subprocess.TimeoutExpired):
                self._closeout(td, raises=subprocess.TimeoutExpired("bash", 3600))
            pend = self._pending(td)
            self.assertIn("pid", pend)
            self.assertNotIn("started_at", pend)

    def test_an_unknown_merge_sha_is_looked_up_again_before_closeout(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            self._auto_merge_tick(td, "")
            _, ran, synced = self._closeout(td, gh_sha="")  # still unknown: never run unverified
            self.assertEqual((ran, synced), ([], []))
            self.assertEqual(self._pending(td)["unresolved_prs"], [1])
            _, ran, synced = self._closeout(td, gh_sha="fed3\n")
            self.assertEqual(synced, [["fed3"]])
            self.assertEqual(len(ran), 1)

    def test_next_tick_runs_the_closeout_a_dead_tick_owed(self):
        import auto_merge
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._merging_tick(td)
            self.assertTrue((wave / "autonomy" / "closeout-pending.json").exists())
            tick, ran, synced = self._closeout(td)
            self.assertEqual(len(ran), 1)
            self.assertEqual(synced, [["abc1"]])  # the next tick checks the base holds the merged sha
            self.assertTrue(tick.closeout_ok)
            self.assertEqual(auto_merge.clean_streak(wave), 1)
            self.assertFalse((wave / "autonomy" / "closeout-pending.json").exists())

    def test_a_failed_closeout_also_clears_the_marker(self):
        import auto_merge
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._merging_tick(td)
            tick, ran, _ = self._closeout(td, rc=1)
            self.assertEqual(len(ran), 1)
            self.assertFalse(tick.closeout_ok)
            self.assertEqual(auto_merge.clean_streak(wave), 0)
            self.assertIn("ENT-1", tick.report["notices"][0])
            self.assertFalse((wave / "autonomy" / "closeout-pending.json").exists())

    def test_a_crash_mid_closeout_leaves_the_marker_for_a_retry(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._merging_tick(td)
            with self.assertRaises(subprocess.TimeoutExpired):
                self._closeout(td, raises=subprocess.TimeoutExpired("bash", 3600))
            self.assertTrue((wave / "autonomy" / "closeout-pending.json").exists())
            _, ran, _ = self._closeout(td)
            self.assertEqual(len(ran), 1)
            self.assertFalse((wave / "autonomy" / "closeout-pending.json").exists())

    def test_nothing_merged_and_no_marker_runs_no_closeout(self):
        # Negative control: the marker, not every tick, is what triggers closeout.
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            self._repo(td)
            _, ran, _ = self._closeout(td)
            self.assertEqual(ran, [])

    def test_a_live_worker_defers_closeout_and_keeps_the_marker(self):
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._merging_tick(td)
            (wave / "runs" / "ent-2").mkdir()
            (wave / "runs" / "ent-2" / "status.json").write_text(json.dumps({
                "ticket_id": "ENT-2", "state": "running", "runtime": "direct", "pid": os.getpid()}), encoding="utf-8")
            _, ran, _ = self._closeout(td)
            self.assertEqual(ran, [])
            self.assertTrue((wave / "autonomy" / "closeout-pending.json").exists())
            (wave / "runs" / "ent-2" / "status.json").write_text(json.dumps({
                "ticket_id": "ENT-2", "state": "done_held"}), encoding="utf-8")
            _, ran, _ = self._closeout(td)
            self.assertEqual(len(ran), 1)

    def _auto_merge_tick(self, td: str, sha: str, sh=None):
        """The incident path: merge() itself merges a challenged PR (sportify #489)."""
        import autonomy_tick
        wave = self._repo(td)
        (wave / "runs" / "ent-1").mkdir()
        (wave / "runs" / "ent-1" / "status.json").write_text(json.dumps({
            "ticket_id": "ENT-1", "state": "challenged", "pr": "u/1", "pr_number": 1}), encoding="utf-8")
        res = auto_merge.MergeResult(action="merged", decision="auto_merge_low", pr=1, detail={})
        sh = sh or (lambda args, cwd, **kw: subprocess.CompletedProcess(args, 0, sha, ""))
        with mock.patch.object(autonomy_tick, "_sh", sh), \
             mock.patch.object(autonomy_tick, "evaluate_and_maybe_merge", lambda **kw: res):
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick._slug = "o/r"
            tick.track = lambda *a, **k: None
            tick.merge()
        return json.loads((wave / "autonomy" / "closeout-pending.json").read_text(encoding="utf-8"))

    def test_an_auto_merge_writes_the_marker_before_closeout(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            pend = self._auto_merge_tick(td, "def2\n")
            self.assertEqual((pend["tickets"], pend["shas"]), (["ent-1"], ["def2"]))  # merge() names a ticket by its run dir
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            pend = self._auto_merge_tick(td, "")  # gh returned no merge sha: still owed a closeout
            self.assertEqual((pend["tickets"], pend["shas"], pend["unresolved_prs"]), (["ent-1"], [], [1]))

    def test_a_tick_dying_on_the_sha_lookup_still_owes_the_closeout(self):
        # The PR is merged before `gh pr view` runs; a crash there must not lose the debt.
        def boom(args, cwd, **kw):
            raise subprocess.TimeoutExpired(args, 60)

        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            with self.assertRaises(subprocess.TimeoutExpired):
                self._auto_merge_tick(td, "", sh=boom)
            self.assertEqual(self._pending(td)["unresolved_prs"], [1])
            st = json.loads((Path(td) / ".claude" / "wave" / "runs" / "ent-1" / "status.json").read_text(encoding="utf-8"))
            self.assertEqual(st["state"], "done_merged")  # not left "challenged" for a merge retry

    def test_no_closeout_cmd_writes_no_marker(self):
        # Nothing would ever clear it.
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._repo(td)
            (wave / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick.closeout_pending("ENT-1", "abc1")
            self.assertFalse((wave / "autonomy" / "closeout-pending.json").exists())

    def test_a_base_not_ready_keeps_the_marker_and_notices_once(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._merging_tick(td)
            why = "closeout needs main checked out; it has feature"
            t1, ran1, _ = self._closeout(td, not_ready=why)
            t2, ran2, _ = self._closeout(td, not_ready=why)
            self.assertEqual((ran1, ran2), ([], []))
            self.assertFalse(t2.closeout_ok)  # sweep stays held while the merged base is unverified
            self.assertEqual(len(t1.report["notices"]), 1)
            self.assertEqual(t2.report["notices"], [])
            self.assertTrue((wave / "autonomy" / "closeout-pending.json").exists())
            t3, ran3, _ = self._closeout(td)
            self.assertEqual(len(ran3), 1)
            self.assertEqual(t3.report["notices"], [])  # a skip is not a killed attempt
            self.assertFalse((wave / "autonomy" / "closeout-pending.json").exists())

    def test_a_retry_after_a_killed_closeout_is_noticed(self):
        # A closeout that always outlives the harness must not loop silently.
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            self._merging_tick(td)
            with self.assertRaises(subprocess.TimeoutExpired):
                self._closeout(td, raises=subprocess.TimeoutExpired("bash", 3600))
            tick, _, _ = self._closeout(td)
            self.assertIn("1 earlier attempt(s) never finished", tick.report["notices"][0])

    def test_a_dry_run_tick_writes_no_marker(self):
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {}):
            wave = self._repo(td)
            tick = autonomy_tick.Tick(repo=Path(td), execute=False, log=lambda m: None)
            tick.closeout_pending("ENT-1", "abc1")
            self.assertFalse((wave / "autonomy" / "closeout-pending.json").exists())


class Config(unittest.TestCase):
    def test_state_names_come_from_config_env(self):
        # The tick runs from a scheduler: an env-only read left every tracker
        # status transition as None. The loader must carry them.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "config.env"
            p.write_text(
                "WAVE_STATE_START='in progress'\nWAVE_STATE_DONE=completed\nWAVE_QUEUE_STATUS=todo\n",
                encoding="utf-8",
            )
            cfg = load_autonomy_config(p)
            self.assertEqual(cfg.state_start, "in progress")
            self.assertEqual(cfg.state_done, "completed")
            self.assertEqual(cfg.queue_status, "todo")
            self.assertEqual(cfg.clickup_list, "")  # no repo ids baked into the plugin

    def test_config_local_env_overrides_config_env(self):
        # INNOV-487: per-person keys live in a gitignored config.local.env next to
        # config.env; local wins, a local-only key is read, and absence changes nothing.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "config.env"
            p.write_text("WAVE_DAILY_TICKET_CAP=3\nWAVE_STATE_DONE=Validate\n", encoding="utf-8")
            with mock.patch.dict(os.environ, {}, clear=False):
                for k in ("WAVE_DAILY_TICKET_CAP", "WAVE_SELF", "WAVE_STATE_DONE"):
                    os.environ.pop(k, None)
                self.assertEqual(load_autonomy_config(p).daily_ticket_cap, 3)   # absent: unchanged
                (Path(td) / "config.local.env").write_text(
                    "﻿WAVE_DAILY_TICKET_CAP=9\nWAVE_SELF=me\r\n", encoding="utf-8")
                cfg = load_autonomy_config(p)
            self.assertEqual(cfg.daily_ticket_cap, 9)          # override (BOM-prefixed first key)
            self.assertEqual(cfg.self_names, ("me",))          # local-only key (CRLF)
            self.assertEqual(cfg.state_done, "Validate")       # untouched committed key

    def test_config_local_env_worktree_reads_main_checkout(self):
        # The gitignored file exists only in the main checkout; a linked worktree's
        # config.env must still pick it up (lib.sh does the same).
        with tempfile.TemporaryDirectory() as td:
            main, wt = Path(td) / "main", Path(td) / "wt"
            git = lambda *a: subprocess.run(["git", *a], check=True, capture_output=True)
            git("init", "-q", str(main))
            git("-C", str(main), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i")
            git("-C", str(main), "worktree", "add", "-q", "-b", "wt", str(wt))
            for d in (main, wt):
                (d / ".claude" / "wave").mkdir(parents=True)
                (d / ".claude" / "wave" / "config.env").write_text("WAVE_DAILY_TICKET_CAP=3\n", encoding="utf-8")
            cfg_path = wt / ".claude" / "wave" / "config.env"
            with mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("WAVE_DAILY_TICKET_CAP", None)
                self.assertEqual(load_autonomy_config(cfg_path).daily_ticket_cap, 3)
                (main / ".claude" / "wave" / "config.local.env").write_text("WAVE_DAILY_TICKET_CAP=5\n", encoding="utf-8")
                self.assertEqual(load_autonomy_config(cfg_path).daily_ticket_cap, 5)

    def test_repo_cap_reads_config_local_env(self):
        # wave_run.caps_for exports the repo cap as env to the tick, so the local
        # value must be read there too or the committed one beats it every firing.
        import wave_run
        with tempfile.TemporaryDirectory() as td:
            wave = Path(td) / ".claude" / "wave"
            wave.mkdir(parents=True)
            (wave / "config.env").write_text("WAVE_DAILY_TICKET_CAP=3\n", encoding="utf-8")
            (wave / "config.local.env").write_text("WAVE_DAILY_TICKET_CAP=7\n", encoding="utf-8")
            runner = wave_run.Control.__new__(wave_run.Control)
            self.assertEqual(runner.repo_cap(Path(td), "WAVE_DAILY_TICKET_CAP", 1), 7)

    def test_defaults_off(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = load_autonomy_config(Path(td) / "missing.env")
            self.assertFalse(cfg.backlog_watch)
            self.assertEqual(cfg.daily_ticket_cap, 3)


class AutoMergeDry(unittest.TestCase):
    def test_dry_merge(self):
        body = "## Wave\nRATING: low\nMIGRATION: no\nREVIEWER: codex\n"
        mr = auto_merge.evaluate_and_maybe_merge(
            repo="karch4162/sports-management",
            pr=1,
            rating="low",
            primary_review="codex",
            primary_verdict="YES",
            challenge={"ran": True, "verdict": "PASS", "unresolved_blocker": False},
            dry_run=True,
            snapshot={
                "body": body,
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
                "number": 1,
            },
        )
        self.assertEqual(mr.action, "dry_run")
        self.assertEqual(mr.decision, "MERGE")

    def _medium(self, td, env):
        body = "## Wave\nRATING: medium\nMIGRATION: no\nREVIEWER: codex\n"
        with mock.patch.dict(os.environ, {"WAVE_REPO": td, **env}):
            return auto_merge.evaluate_and_maybe_merge(
                repo="r/r", pr=1, rating="medium", primary_review="codex", primary_verdict="YES",
                challenge={"ran": True, "verdict": "PASS", "unresolved_blocker": False}, dry_run=True,
                snapshot={"body": body, "checks": [{"name": "Unit", "bucket": "pass"}], "mergeable": "MERGEABLE", "number": 1})

    def test_medium_needs_switch_and_streak(self):
        # INNOV-439: medium auto-merges only with the owner's switch AND N clean waves; a red closeout resets it.
        with tempfile.TemporaryDirectory() as td:
            wd = Path(td) / ".claude" / "wave"
            on = {"WAVE_AUTO_MERGE_MEDIUM": "1", "WAVE_CLEAN_WAVES_FOR_MEDIUM": "2"}
            self.assertEqual(self._medium(td, {}).action, "held")
            auto_merge.record_closeout(wd, True)
            self.assertEqual(self._medium(td, on).action, "held")   # streak 1 < 2
            auto_merge.record_closeout(wd, True)
            self.assertEqual(self._medium(td, on).decision, "MERGE")
            auto_merge.record_closeout(wd, False)
            self.assertEqual(auto_merge.clean_streak(wd), 0)
            self.assertEqual(self._medium(td, on).action, "held")




class FailClosedR1(unittest.TestCase):
    BODY = "## Wave\nRATING: low\nMIGRATION: no\nREVIEWER: codex-terra\n"

    def test_empty_primary_verdict_holds(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "low",
                "primary_review": "codex",
                "primary_verdict": "",
                "challenge": {"ran": True, "verdict": "PASS", "unresolved_blocker": False},
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
            }
        )
        self.assertTrue(d.startswith("HOLD"))

    def test_challenge_timeout_holds(self):
        d = merge_policy.decide(
            {
                "body": self.BODY,
                "rating": "low",
                "primary_review": "codex",
                "primary_verdict": "YES",
                "challenge": {
                    "ran": True,
                    "verdict": "TIMEOUT",
                    "timed_out": True,
                    "unresolved_blocker": False,
                },
                "checks": [{"name": "Unit", "bucket": "pass"}],
                "mergeable": "MERGEABLE",
                "require_challenge": True,
            }
        )
        self.assertTrue(d.startswith("HOLD"))

    def test_plan_rounds_clamped(self):
        n = {"i": 0}

        def planner(_):
            n["i"] += 1
            return "## Files\na\n## Approach\nb\n## Tests\nc\n"

        def reviewer(_):
            return "PLAN VERDICT: REVISE"

        out = plan_step.run_plan_loop(
            ticket_id="t",
            title="t",
            body="",
            plan_needed=True,
            max_rounds=99,
            planner=planner,
            reviewer=reviewer,
        )
        self.assertEqual(len(out.rounds), 2)

    def test_execute_refused_when_watch_off(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            (p / "config.env").write_text("WAVE_BACKLOG_WATCH=0\n", encoding="utf-8")
            rep = backlog_watch.run_watch(
                wave_dir=p, dry_run=False, execute=True, force_enabled=True
            )
            self.assertFalse(rep.execute)
            self.assertFalse(rep.ok)


class RunLockAtomic(unittest.TestCase):
    def test_second_acquire_fails(self):
        from daily_cap import RunLock
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            a = RunLock(d)
            ok, _ = a.acquire("a")
            self.assertTrue(ok)
            b = RunLock(d)
            ok2, reason = b.acquire("b")
            self.assertFalse(ok2)
            self.assertIn("held", reason)
            a.release("a")
            ok3, _ = b.acquire("b")
            self.assertTrue(ok3)
            b.release("b")

    def test_release_allows_reacquire(self):
        from daily_cap import RunLock
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            a = RunLock(d)
            self.assertTrue(a.acquire("a")[0])
            a.release("a")
            b = RunLock(d)
            ok, reason = b.acquire("b")
            self.assertTrue(ok, reason)
            b.release("b")

    def test_same_process_double_acquire_rejected(self):
        from daily_cap import RunLock
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            a = RunLock(d)
            self.assertTrue(a.acquire("a")[0])
            ok2, reason = a.acquire("a2")
            self.assertFalse(ok2)
            self.assertIn("already held", reason)
            a.release("a")



    def test_multiprocess_contention(self):
        """Two processes: exactly one holds the advisory lock (Windows byte-0 fix)."""
        import subprocess
        import sys
        from daily_cap import RunLock
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            a = RunLock(d)
            ok, _ = a.acquire("parent")
            self.assertTrue(ok)
            helper = Path(__file__).resolve().parent / "_mp_lock_child.py"
            proc = subprocess.run(
                [sys.executable, str(helper), str(d)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            out = (proc.stdout or "").strip().splitlines()
            self.assertGreaterEqual(len(out), 1, proc.stdout)
            self.assertEqual(out[0], "HELD", proc.stdout)
            a.release("parent")
            proc2 = subprocess.run(
                [sys.executable, str(helper), str(d)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            out2 = (proc2.stdout or "").strip().splitlines()
            self.assertEqual(out2[0], "OK", proc2.stdout)





class Phase1Fixes(unittest.TestCase):
    """Regressions from the 2026-11-02 review of the autonomy branch."""

    RICH = "File src/a.ts:10.\nAcceptance: given a when b then c.\n"

    def _tickets(self, n):
        return [
            {"id": f"t{i}", "name": "x", "tags": ["agent-ready", "rating:low"], "text": self.RICH}
            for i in range(n)
        ]

    def _cfg(self, p, extra=""):
        (p / "config.env").write_text(
            "WAVE_BACKLOG_WATCH=1\nWAVE_DAILY_TICKET_CAP=3\nWAVE_MAX_IMPLEMENT_WORKERS=3\n"
            "WAVE_BUDGET_GUARD=0\nWAVE_CLICKUP_LIST=1\n" + extra,
            encoding="utf-8",
        )

    def test_scheduled_takes_low_only_and_never_guesses_a_rating(self):
        # INNOV-439: unrated is not READY; medium waits for an owner wave.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p)
            t = self._tickets(3)
            t[1]["tags"] = ["agent-ready", "rating:medium"]
            t[2]["tags"] = ["agent-ready"]
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=t)
            self.assertEqual([x.ticket_id for x in rep.picks], ["t0"])
            reasons = {x["id"]: x["reason"] for x in rep.skipped}
            self.assertEqual(reasons["t1"], "medium: owner waves only")
            self.assertTrue(reasons["t2"].startswith("unrated"))
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=t, trigger="owner")
            self.assertEqual(sorted(x.ticket_id for x in rep.picks), ["t0", "t1"])

    def test_scheduled_firing_takes_up_to_n_medium_tickets(self):
        tickets = [{"id": f"m{i}", "name": "x", "tags": ["agent-ready", "rating:medium"], "text": self.RICH} for i in range(2)]
        tickets += self._tickets(1)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p)
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets)
            self.assertEqual([x.ticket_id for x in rep.picks], ["t0"])            # default: low only
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p, "WAVE_SCHEDULED_MEDIUM=1\n")
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets)
            self.assertEqual([x.ticket_id for x in rep.picks], ["m0", "t0"])      # one medium per firing
            self.assertIn({"id": "m1", "reason": "medium: 1 per scheduled firing already picked"}, rep.skipped)
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets, trigger="owner")
            self.assertEqual([x.ticket_id for x in rep.picks], ["m0", "m1", "t0"])  # owner: no medium limit

    def test_tick_passes_the_firing_trigger_to_the_picker(self):
        import autonomy_tick
        seen = {}

        def fake_watch(**kw):
            seen["trigger"] = kw.get("trigger")
            raise RuntimeError("stop")

        with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {"WAVE_TRIGGER": "owner"}):
            (Path(td) / ".claude" / "wave").mkdir(parents=True)
            (Path(td) / ".claude" / "wave" / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            tick = autonomy_tick.Tick(repo=Path(td), execute=False, log=lambda m: None)
            with mock.patch.object(autonomy_tick, "run_watch", fake_watch), self.assertRaises(RuntimeError):
                tick.spawn(None)
        self.assertEqual(seen["trigger"], "owner")

    def test_tick_starts_no_worker_while_stop_exists(self):
        # INNOV-454: a tick run outside wave_run (the /wave autonomy tick) honours the kill switch too
        import autonomy_tick
        with tempfile.TemporaryDirectory() as td:
            control = Path(td) / "control"
            control.mkdir()
            (Path(td) / ".claude" / "wave").mkdir(parents=True)
            (Path(td) / ".claude" / "wave" / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
            watched = []

            def watch(**kw):
                watched.append(kw)
                raise RuntimeError("picked")

            with mock.patch.dict(os.environ, {"WAVE_CONTROL_DIR": str(control)}), \
                    mock.patch.object(autonomy_tick, "run_watch", watch):
                tick = autonomy_tick.Tick(repo=Path(td), execute=False, log=lambda m: None)
                with self.assertRaises(RuntimeError):   # no STOP: the picker runs
                    tick.spawn(None)
                (control / "STOP").write_text("", encoding="utf-8")
                tick.spawn(None)
            self.assertEqual(len(watched), 1)
            self.assertTrue(any("STOP file present" in n for n in tick.report["notices"]), tick.report["notices"])

    def test_stop_appearing_mid_tick_starts_no_further_worker(self):
        # a plan loop can run 15 min per pick: STOP created meanwhile must still stop the launch
        import types
        import autonomy_tick
        pick = types.SimpleNamespace(ticket_id="ENT-1", rating="low", roles=None, action="spawn", title="t")
        rep = types.SimpleNamespace(notices=[], flagged_risky=[], picks=[pick], to_dict=lambda: {})
        for appears in (False, True):
            with self.subTest(appears=appears), tempfile.TemporaryDirectory() as td:
                control = Path(td) / "control"
                control.mkdir()
                (Path(td) / ".claude" / "wave").mkdir(parents=True)
                (Path(td) / ".claude" / "wave" / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
                launched = []

                class Rt:
                    def spawn(self, **kw):
                        launched.append(kw["ticket_id"])
                        raise autonomy_tick.WorkerError("test stops here")

                def prompt(ticket, tier):
                    if appears:
                        (control / "STOP").write_text("", encoding="utf-8")
                    return "p"

                with mock.patch.dict(os.environ, {"WAVE_CONTROL_DIR": str(control)}), \
                        mock.patch.object(autonomy_tick, "run_watch", lambda **kw: rep):
                    tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
                    with mock.patch.object(tick, "runtime", Rt), mock.patch.object(tick, "_prompt_for", prompt):
                        tick.spawn(None)
                self.assertEqual(launched, [] if appears else ["ENT-1"])

    def test_wave_run_hands_its_control_folder_to_the_tick(self):
        import wave_run
        seen = {}
        with tempfile.TemporaryDirectory() as td:
            ctl = wave_run.Control(wave_run.Config(Path(td)))
            with mock.patch.object(wave_run.subprocess, "run", lambda args, **kw: seen.update(kw["env"]) or
                                   subprocess.CompletedProcess(args, 0, "", "")):
                ctl._tick(Path(td), "owner", {})
        self.assertEqual(seen["WAVE_CONTROL_DIR"], str(Path(td)))

    def test_worker_that_ended_on_stop_is_held_as_stopped(self):
        import autonomy_tick
        # INNOV-478: worker_step_commit's record in status.json is the proof, not the worker's summary text
        line = "stopped by STOP after step test; branch wave/ent-1 NOT pushed (x)"
        for text, rec, why in (("TIER: normal\n" + line + "\n", {"stopped": line}, line),
                               ("TIER: normal\n" + line + "\n", {}, "worker exited without a PR"),
                               ("DONE - ENT-1 - NO PR (review NO)\n", {}, "worker ended with NO PR (see summary.md)")):
            with self.subTest(why=why), tempfile.TemporaryDirectory() as td:
                runs = Path(td) / ".claude" / "wave" / "runs"
                (runs / "ent-1").mkdir(parents=True)
                (runs.parent / "config.env").write_text("WAVE_TRACKER=jira\n", encoding="utf-8")
                (runs / "ent-1" / "status.json").write_text(json.dumps(dict(
                    {"ticket_id": "ENT-1", "state": "exited", "branch": "wave/ent-1"}, **rec)), encoding="utf-8")
                (runs / "ent-1" / "summary.md").write_text(text, encoding="utf-8")
                tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
                with mock.patch.object(tick, "find_pr", lambda b: None), mock.patch.object(tick, "track", lambda *a, **k: None):
                    tick.reconcile()
                st = json.loads((runs / "ent-1" / "status.json").read_text(encoding="utf-8"))
                self.assertEqual((st["state"], st["hold_reason"]), ("done_held", why))

    def test_codex_implements_every_nth_start_of_the_day(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p, "WAVE_CODEX_IMPLEMENT_EVERY=3\nWAVE_MAX_IMPLEMENT_WORKERS=4\nWAVE_DAILY_TICKET_CAP=10\n")
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=self._tickets(4))
            self.assertEqual([x.roles["implementer"] for x in rep.picks], ["claude", "claude", "codex", "claude"])
            # the count carries across firings: two starts already today makes the next pick the 3rd
            from daily_cap import record_start
            record_start("x1", p)
            record_start("x2", p)
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=self._tickets(1))
            self.assertEqual(rep.picks[0].roles["implementer"], "codex")

    def test_tickets_assigned_to_the_wave_owner_stay_pickable(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p, "WAVE_SELF=Mason Beard\nWAVE_CODEX_IMPLEMENTS_LOW=0\n")
            tickets = self._tickets(2)
            tickets[0]["assignees"] = ["mason beard"]
            tickets[1]["assignees"] = ["Pomesh"]
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets)
            self.assertEqual([x.ticket_id for x in rep.picks], ["t0"])
            self.assertEqual(rep.picks[0].roles["implementer"], "claude")   # Claude implements low too
            self.assertIn({"id": "t1", "reason": "assigned to Pomesh"}, rep.skipped)

    def test_assigned_ticket_is_never_picked(self):
        # INNOV-438: agent-ready does not override a human owner.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p)
            tickets = self._tickets(2)
            tickets[0]["assignees"] = ["mike"]
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=tickets)
            self.assertEqual([x.ticket_id for x in rep.picks], ["t1"])
            self.assertIn({"id": "t0", "reason": "assigned to mike"}, rep.skipped)

    def test_one_pass_never_picks_past_daily_cap(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p)
            daily_cap.record_start("a1", p)
            daily_cap.record_start("a2", p)
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=self._tickets(5))
            self.assertEqual(len(rep.picks), 1, [x.ticket_id for x in rep.picks])

    def test_dead_running_worker_does_not_hold_a_slot(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p, "WAVE_MAX_IMPLEMENT_WORKERS=1\n")
            run = p / "runs" / "dead"
            run.mkdir(parents=True)
            (run / "status.json").write_text(json.dumps({"state": "running", "pid": 999999}), encoding="utf-8")
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=self._tickets(1))
            self.assertEqual(len(rep.picks), 1)
            import os

            (run / "status.json").write_text(json.dumps({"state": "running", "pid": os.getpid()}), encoding="utf-8")
            rep = backlog_watch.run_watch(wave_dir=p, dry_run=True, force_enabled=True, tickets=self._tickets(1))
            self.assertEqual(len(rep.picks), 0)

    def test_record_starts_false_leaves_cap_untouched(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self._cfg(p)
            rep = backlog_watch.run_watch(
                wave_dir=p, dry_run=False, execute=True, tickets=self._tickets(2), record_starts=False
            )
            self.assertTrue(rep.execute)
            self.assertEqual(daily_cap.load_daily(p).started, [])
            self.assertTrue((p / "autonomy" / "pending_spawns.jsonl").exists())

    def test_pid_alive_is_not_a_substring_match(self):
        import os
        from worker_runtime import pid_alive

        self.assertTrue(pid_alive(os.getpid()))
        self.assertFalse(pid_alive(999999))
        self.assertFalse(pid_alive(0))

    def test_sufficiency_ignores_abbreviations_domains_versions(self):
        r = ticket_sufficiency.assess_ticket(
            title="Tweak copy",
            body="Change the wording, e.g. friendlier; see sportify-360.com and v2.0. "
            "It should show a nicer message. " + "x" * 20,
        )
        self.assertEqual(r.file_hits, ())
        self.assertTrue(r.plan_needed)
        r = ticket_sufficiency.assess_ticket(
            title="Fix", body="See app/api/foo/route.ts:12 and calendar-grid.tsx. Expected: 404. " + "x" * 20
        )
        self.assertEqual(r.file_hits, ("app/api/foo/route.ts", "calendar-grid.tsx"))
        self.assertTrue(r.enough)

    def test_ci_classify_counts_every_reported_check(self):
        import ci_wait

        self.assertEqual(ci_wait.classify({}), "pending")
        self.assertEqual(ci_wait.classify({"Unit Tests": "SUCCESS", "RLS Regression Tests": "FAILURE"}), "failed")
        self.assertEqual(ci_wait.classify({"Unit Tests": "SUCCESS", "Vercel": "SUCCESS"}), "green")
        self.assertEqual(ci_wait.classify({"Unit Tests": "IN_PROGRESS"}), "pending")

    def test_merge_policy_reads_review_verdict_with_space(self):
        body = "## Wave\nTIER: quick\nREVIEWER: codex-terra\nREVIEW VERDICT: YES\nMIGRATION: no\n"
        d = {"body": body, "rating": "low", "checks": [{"name": "Unit Tests", "bucket": "pass"}],
             "mergeable": "MERGEABLE", "challenge": {"ran": True, "verdict": "PASS", "unresolved_blocker": False},
             "require_challenge": True}
        self.assertEqual(merge_policy.decide(d), "MERGE")
        d2 = dict(d, body=body + "TIE-BREAKER: astra (diff)\n")
        self.assertTrue(merge_policy.decide(d2).startswith("HOLD: TIE-BREAKER"))
        d3 = dict(d, body=body.replace("REVIEWER: codex-terra", "REVIEWER: grok-fallback (codex quota exhausted)"))
        self.assertTrue(merge_policy.decide(d3).startswith("HOLD: primary reviewer was a fallback"))

    def test_budget_check_writes_nothing(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            with mock.patch.dict(os.environ, {"WAVE_CLAUDE_WEEKLY_PCT": "90"}):
                snap = budget_guard.check_budget(wave_dir=p, require_readable=False)
            self.assertTrue(snap.pause)
            self.assertFalse((p / "autonomy" / "daily_cap.json").exists())
            self.assertFalse((p / "autonomy" / "mason_notice.md").exists())

    def test_grok_double_timeout_blocks(self):
        import subprocess
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            with mock.patch.object(grok_challenge, "_resolve_grok_bin", return_value="grok"), \
                 mock.patch.object(grok_challenge, "write_review_diff", return_value=p / "d"), \
                 mock.patch.object(grok_challenge, "worktree_fingerprint", return_value="same"), \
                 mock.patch.object(grok_challenge.subprocess, "run",
                                   side_effect=subprocess.TimeoutExpired(cmd="grok", timeout=1)):
                r = grok_challenge.run_grok_challenge(worktree=p, wave_dir=p, ticket_id="t", timeout_s=1)
            self.assertTrue(r.timed_out)
            self.assertFalse(r.ok)
            self.assertTrue(r.unresolved_blocker)
            self.assertTrue(merge_policy.decide({
                "body": "## Wave\nREVIEWER: codex-terra\nREVIEW VERDICT: YES\nMIGRATION: no\n",
                "rating": "low", "checks": [{"name": "u", "bucket": "pass"}], "mergeable": "MERGEABLE",
                "challenge": r.to_challenge_dict(), "require_challenge": True,
            }).startswith("HOLD: challenge review timed out"))


class PlanReviewerAllowedModels(unittest.TestCase):
    """INNOV-469: the Codex plan reviewer is gated by ALLOWED_MODELS like the implementer and diff reviewer."""

    def _spawn(self, td: str, allowed: str | None):
        import types
        import autonomy_tick
        wave = Path(td) / ".claude" / "wave"
        (wave / "runs" / "ent-5").mkdir(parents=True)
        (wave / "config.env").write_text("WAVE_TRACKER=jira\nWAVE_RUNTIME=direct\n", encoding="utf-8")
        status = wave / "runs" / "ent-5" / "status.json"
        pick = backlog_watch.Pick(ticket_id="ENT-5", title="t", rating="medium", action="plan_first",
                                  reason="plan needed", roles=model_roles.assign_roles("medium").to_dict())
        watch = types.SimpleNamespace(picks=[pick], notices=[], flagged_risky=[], to_dict=lambda: {})
        allow = wave / "runs" / "ent-5" / "allowed_models"
        allow.write_text("stale\n", encoding="utf-8")   # an earlier run's list must not outlive a cleared one
        calls, loops, at_launch = [], [], []

        def sh(args, cwd, **kw):
            calls.append(list(args))
            return subprocess.CompletedProcess(args, 0, "PLAN_REVIEW_RESULT:\n  decision: PASS\n  summary: ok\n", "")

        def plan_loop(**kw):
            loops.append(kw["reviewer"]("the plan"))
            return types.SimpleNamespace(approved=True, hold_reason=None, plan_md="the plan")

        def spawn(**kw):   # what review.sh in the launched worker will read
            at_launch.append(allow.read_text(encoding="utf-8") if allow.exists() else None)
            status.write_text(json.dumps({"ticket_id": "ENT-5", "state": "running"}), encoding="utf-8")
            return types.SimpleNamespace(status_path=str(status), pid=1, branch="b", mode="direct")

        env = {} if allowed is None else {"WAVE_ALLOWED_MODELS": allowed}
        with mock.patch.dict(os.environ, env), \
             mock.patch.object(autonomy_tick, "run_watch", lambda **kw: watch), \
             mock.patch.object(autonomy_tick, "_sh", sh), \
             mock.patch.object(autonomy_tick, "_resolve_agent_bin", lambda n: n), \
             mock.patch.object(autonomy_tick, "run_plan_loop", plan_loop), \
             mock.patch.object(autonomy_tick, "write_plan_artifacts", lambda *a: None), \
             mock.patch.object(autonomy_tick, "record_start", lambda *a: None):
            if allowed is None:
                os.environ.pop("WAVE_ALLOWED_MODELS", None)
            tick = autonomy_tick.Tick(repo=Path(td), execute=True, log=lambda m: None)
            tick._prompt_for = lambda *a: "prompt"
            tick.tracker = lambda: None
            tick.runtime = lambda: types.SimpleNamespace(spawn=spawn)
            tick.spawn(None)
        codex = [c for c in calls if c[0] == "codex"]
        return tick.report, codex, loops, at_launch

    def test_plan_reviewer_outside_the_list_holds_the_pick(self):
        with tempfile.TemporaryDirectory() as td:
            rep, codex, loops, _ = self._spawn(td, "opus")
        self.assertEqual((codex, loops), ([], []))   # the reviewer never ran on a disallowed model
        held = [e for e in rep["events"] if e["event"] == "plan_held"]
        self.assertEqual([e["reason"] for e in held], ["plan reviewer model not allowed: gpt-6.1-terra"])
        self.assertNotIn("spawned", [e["event"] for e in rep["events"]])

    def test_plan_reviewer_is_pinned_to_the_checked_model(self):
        with tempfile.TemporaryDirectory() as td:
            rep, codex, loops, at_launch = self._spawn(td, "opus,gpt-6.1-terra")
        self.assertEqual(len(codex), 1)
        self.assertEqual(codex[0][codex[0].index("--model") + 1], "gpt-6.1-terra")
        self.assertEqual(at_launch, ["opus,gpt-6.1-terra\n"])   # on disk before the worker exists

    def test_no_list_leaves_the_plan_reviewer_unchanged(self):
        with tempfile.TemporaryDirectory() as td:
            rep, codex, loops, at_launch = self._spawn(td, None)
        self.assertEqual(codex, [["codex", "exec", "-s", "read-only", "-"]])
        self.assertEqual(at_launch, [None])


if __name__ == "__main__":
    unittest.main(verbosity=2)
