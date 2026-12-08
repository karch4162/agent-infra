"""Workers commit after each completed step (Mason t24u).

Helper invoked from worker prompts / orchestrator after a discrete step
(plan|implement|test|review-fix). Creates an atomic commit in the worktree.
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path


def commit_step(worktree: str, step: str, ticket_id: str, message: str | None = None,
                control: str | None = None) -> dict:
    cwd = str(Path(worktree).resolve())
    msg = message or f"wave({ticket_id}): complete step {step}"
    subprocess.run(["git", "add", "-A"], cwd=cwd, check=True, capture_output=True)
    # Allow empty? No — if nothing to commit, report cleanly.
    st = subprocess.run(["git", "status", "--porcelain"], cwd=cwd, capture_output=True, text=True, check=True)
    if not (st.stdout or "").strip():
        out = {"committed": False, "reason": "clean", "step": step}
    else:
        subprocess.run(["git", "commit", "-m", msg], cwd=cwd, check=True, capture_output=True, text=True)
        sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()
        out = {"committed": True, "sha": sha, "step": step, "message": msg}
    heartbeat(step, out.get("sha"), worktree=cwd, ticket_id=ticket_id)   # a clean step is a step too
    if stop_requested(control):
        out["stop"] = stop_after(cwd, step)
        try:   # the durable proof the coordinator and tick trust once STOP itself is gone (INNOV-478)
            heartbeat(step, out.get("sha"), worktree=cwd, ticket_id=ticket_id, stopped=out["stop"])
        except OSError:
            pass   # the worker still gets its STOP line; without the record it is held as failed
    return out


def stop_requested(control: str | None = None) -> Path | None:
    """The control folder's STOP file if it exists (INNOV-454). An unreadable control folder
    is no STOP: the kill switch must never be what breaks a step commit."""
    try:
        from wave_run import stop_file
        f = stop_file(Path(control) if control else None)
        return f if f.exists() else None
    except Exception:  # noqa: BLE001
        return None


def stop_after(cwd: str, step: str) -> str:
    """STOP is a safe point, not a kill: the step is committed, so push the branch and hand the
    worker the one line it posts on the ticket before it ends. A failed push is said, never hidden."""
    branch = subprocess.run(["git", "rev-parse", "--abbrev-ref", "HEAD"], cwd=cwd,
                            capture_output=True, text=True).stdout.strip() or "HEAD"
    p = subprocess.run(["git", "push", "-u", "origin", "HEAD"], cwd=cwd, capture_output=True, text=True)
    why = " ".join(((p.stderr or "") + (p.stdout or "")).split())[-160:] or f"exit {p.returncode}"
    pushed = "pushed" if p.returncode == 0 else f"NOT pushed ({why})"
    return f"stopped by STOP after step {step}; branch {branch} {pushed}"


def run_dir_for(worktree: str, ticket_id: str, create: bool = False) -> Path | None:
    """<main checkout>/.claude/wave/runs/<ticket>: where the run's status lives, found from
    the worktree, for runtimes (Orca) that cannot hand the worker WAVE_RUN_DIR."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]*", ticket_id or ""):
        return None   # a ticket key is one path component; anything else would write outside runs/
    p = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                       cwd=worktree, capture_output=True, text=True)
    if p.returncode != 0 or not p.stdout.strip():
        return None
    d = Path(p.stdout.strip()).parent / ".claude" / "wave" / "runs" / ticket_id.lower()
    if create:   # a supervised (coordinator) run has no run dir until a STOP is recorded
        d.mkdir(parents=True, exist_ok=True)
    return d if d.is_dir() else None


def heartbeat(step: str, sha: str | None = None, *, worktree: str | None = None, ticket_id: str | None = None,
              stopped: str | None = None) -> None:
    """Record the step in the run's status.json. WAVE_RUN_DIR is set by the direct runtime;
    otherwise the run dir is found from the worktree. Workers already call this per step,
    so it is the liveness signal a status view reads: no new step for N minutes = stuck.
    `stopped` records the STOP line the worker parks on; any later step clears it, so a
    record left by an earlier run never vouches for a later worker's failure (INNOV-478)."""
    import json
    import os
    from datetime import datetime, timezone

    run_dir = os.environ.get("WAVE_RUN_DIR", "").strip() or (
        worktree and ticket_id and run_dir_for(worktree, ticket_id, create=bool(stopped)))
    if not run_dir:
        return
    path = Path(run_dir) / "status.json"
    try:
        st = json.loads(path.read_text(encoding="utf-8-sig")) if path.exists() else {}
    except (OSError, ValueError):
        return  # never replace a status we could not read: it holds the whole run's record
    st["step"] = step
    if sha:
        st["step_sha"] = sha
    st["step_at"] = datetime.now(timezone.utc).isoformat()
    st.pop("stopped", None)
    if stopped:
        st["stopped"] = stopped
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(st, indent=2) + "\n", encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    argv = list(argv or sys.argv[1:])
    control = None   # --control <dir>: a non-default control folder, spelled into the worker prompt
    if "--control" in argv:   # (an env prefix would not run in a PowerShell worker, INNOV-454)
        i = argv.index("--control")
        control = argv[i + 1] if i + 1 < len(argv) else None
        del argv[i:i + 2]
    if len(argv) < 3:
        print("usage: worker_step_commit.py <worktree> <ticket> <step> [message] [--control <dir>]", file=sys.stderr)
        return 2
    wt, ticket, step = argv[0], argv[1], argv[2]
    message = argv[3] if len(argv) > 3 else None
    import json

    out = commit_step(wt, step, ticket, message, control)
    print(json.dumps(out, indent=2))
    if out.get("stop"):   # the line the worker prompt keys on (spawn.sh)
        print("STOP: " + out["stop"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())