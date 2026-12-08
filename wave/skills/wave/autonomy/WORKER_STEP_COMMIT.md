# Worker contract: commit after each completed step

After each discrete step (`plan`, `implement`, `test`, `review-fix`), create a git
commit in the worktree:

```bash
python "$WAVE_HOME/autonomy/worker_step_commit.py" "$PWD" "$WAVE_TICKET_ID" <step>
```

`WAVE_HOME`, `WAVE_TICKET_ID` and `WAVE_RUN_DIR` are set by the direct runtime at
spawn. The commit also records the step in the run's `status.json`, which is the
heartbeat `wave_status.py` and the tick read. Do not batch unrelated steps into one
commit. Push when the ticket prompt says to push.

After the commit it checks the wave control folder's `STOP` file (INNOV-454). When it
exists, it pushes the branch and prints `STOP: stopped by STOP after step <step>; branch
<branch> pushed` (or `NOT pushed (<why>)`). That line is the worker's cue to stop at this
safe point: post it on the ticket, open no PR, leave the status, and end.
It also records the line as `stopped` in the run's `status.json` (creating the run dir
for a supervised run); the coordinator and tick trust that record, not the worker's text
or whether `STOP` still exists when they look (INNOV-478). Any later step clears it.
