"""The supervised wave's wait / gate / merge loop (SPO-640), run by coordinator.sh.

Lifted out of coordinator.sh's inline heredoc (INNOV-463) so its settle paths can be
driven by a test. coordinator.sh owns spawn; `--walk` walks the gated PRs on one
integration branch before they merge (INNOV-473); `--finish` sweeps and reports
(INNOV-472). This file only moves data between orca, gh, git and the state file. Importing it has no side effects:
the env is read here, the loop runs in main().
"""
import json, math, os, re, shutil, subprocess, sys, tempfile, time
RUN, STATE, WAVE, MAIN = (os.environ.get(k, '') for k in ('RUN','STATE','WAVE_HOME','MAIN_CHECKOUT'))
BASE = os.environ.get('BASE_BRANCH', '')
WALK_SH = os.environ.get('WALK_SH', '')   # the repo's .claude/wave/walk.sh; absent = no walks
REPO = os.environ.get('REPO_ID', '')   # Orca repo id, scopes the sweep
BASH = 'bash'   # the tick sets Git's bash: a scheduler's PATH may find WSL's first
CONFIG = os.environ.get('WAVE_CONFIG', '')   # the repo's config.env, as lib.sh resolved it
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# gh and orca print UTF-8; Windows' locale default (cp1252) failed on a PR body's em dash (INNOV-480)
TEXT = dict(text=True, encoding='utf-8', errors='replace')

def sh(*args, check=False, cwd=None):
    r = subprocess.run(args, capture_output=True, cwd=cwd, **TEXT)
    if check and r.returncode: raise RuntimeError(f"{args[:3]} -> {r.stderr.strip()[:300]}")
    return r.stdout
def oj(*args):  # orca --json -> result
    out = sh('orca', *args, '--json')
    out = out[out.index('{'):] if '{' in out else '{}'   # crashpad noise precedes the JSON on Windows
    return json.loads(out).get('result', {})
def gh(*args): return sh('gh', *args, cwd=MAIN)
def load(): return json.load(open(STATE))
LOCK = STATE + '.lock'
_lock = None
REFUSED = 3   # take_lock's exit code when a live loop owns the run
def _lock_byte(fh, op):   # msvcrt locks from the current offset: a byte far past the pid text
    import msvcrt; fh.seek(1 << 20); msvcrt.locking(fh.fileno(), op, 1)
def take_lock():
    # Killing the bash wrapper orphans this python loop (2026-10-22: two loops on one Run,
    # the stale one overwrote the state file every tick). One writer per Run, enforced by an
    # OS lock (daily_cap.RunLock's scheme): the kernel drops it when the holder dies, so a
    # crashed loop leaves no stale lock to take over and two --resume calls cannot both win.
    global _lock
    fh = open(LOCK, 'a+b')
    try:
        if os.name == 'nt': _lock_byte(fh, __import__('msvcrt').LK_NBLCK)
        else: import fcntl; fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fh.seek(0); other = fh.read(32).decode(errors='replace').strip() or '?'; fh.close()
        # exit 3, not 1: coordinator.sh says supervision continues there, not "crashed"
        print(f"another coordinator loop (pid {other}) is alive on {RUN} and still supervising it; "
              f"resume again after it exits. Lock: {LOCK}", file=sys.stderr); sys.exit(REFUSED)
    fh.seek(0); fh.truncate(); fh.write(str(os.getpid()).encode()); fh.flush()   # for that message
    _lock = fh
def drop_lock():   # the file stays: unlocking, not deleting, hands it on
    global _lock
    if not _lock: return
    if os.name == 'nt':
        try: _lock_byte(_lock, __import__('msvcrt').LK_UNLCK)
        except OSError: pass
    _lock.close(); _lock = None
def reconcile(d):
    # --resume trusts GitHub, not the file: a merge that happened under a lost loop is still a merge.
    for k, v in d['issues'].items():
        if v['status'] in ('running', 'done', 'paused'):
            pr = pr_number(v)
            if pr and json.loads(gh('pr', 'view', str(pr), '--json', 'state')).get('state') == 'MERGED':
                v.update(status='merged', pr=pr); log(k, f'PR #{pr} already merged; reconciled')
        elif v['status'] == 'held' and v.get('pr') and pr_merged(v['pr']) and not v.get('mergedByHand'):
            # a human merged a held PR: undo the hold's ticket rewind, but it stays held here
            # (never walked or counted as a clean wave merge; the gate never passed it). Its
            # worktree is swept by finish() (INNOV-472).
            v['mergedByHand'] = True; log(k, f"held PR #{v['pr']} merged by hand; ticket back to done")
            track(k, status=os.environ.get('WAVE_STATE_DONE'), comment=f"wave: held PR #{v['pr']} merged by hand")
        if v['status'] == 'paused' and not stop_present():
            # STOP is gone: settle re-gates the PR it paused (INNOV-481), with a fresh PENDING clock
            v.update(status='done', doneAt=time.time()); log(k, f"PR #{v['pr']} unpaused; STOP removed, re-gating")
def repo_worktrees():
    # name: selectors match every repo Orca manages (status.sh's cross-repo incident), so the
    # sweep reads this repo's own rows (any host) and removes by identity. Raises unless ps answered.
    r = subprocess.run(['orca', 'worktree', 'ps', '--limit', '10000', '--json'], capture_output=True, **TEXT)
    out = r.stdout or ''
    res = json.loads(out[out.index('{'):]) if '{' in out else {}
    if r.returncode or res.get('ok') is False or 'result' not in res:
        raise ValueError(f"exit {r.returncode}: {' '.join(out.split())[-100:] or (r.stderr or '').strip()[-100:]}")
    if res['result'].get('truncated') or (res['result'].get('hostScope') or {}).get('omittedHostIds'):
        raise ValueError('partial list (truncated or a host omitted)')   # absent is not gone
    return [w for w in res['result']['worktrees'] if not w.get('isMainWorktree')
            and (w.get('worktreeId') or w.get('id') or '').startswith(REPO + '::')]
def pr_branch(pr):
    try: return json.loads(gh('pr', 'view', str(pr), '--json', 'headRefName') or '{}').get('headRefName') or ''
    except ValueError: return ''
def sweep(d):
    """Remove each merged issue's worktree (INNOV-472). The state file says what merged: Orca's
    linkedPR state (status.sh --sweep) lags `gh pr merge`, so that sweep kept the just-merged
    worktrees. A held PR merged by hand is swept too; a held, open one, or one the worker merged before the gate, keeps its checkout for
    the human. Only a local worktree on the PR's own head branch is removed, so a later re-spawn of
    the same issue is never taken. A failure stays in the state file (sweepError) until a
    --resume removes it."""
    todo = [(k, v) for k, v in d['issues'].items() if not v.get('swept') and (v['status'] == 'merged'
            or v.get('mergedByHand') and v.get('reason') != SELF_MERGED)]   # never gated: keep it for the human
    if not todo: return
    try:
        if not REPO: raise ValueError('REPO_ID unset')
        wts = repo_worktrees()
    except (ValueError, KeyError, TypeError) as e:
        for k, v in todo: v['sweepError'] = f'orca worktree ps unreadable: {e}'[:160]
        log('sweep skipped:', todo[0][1]['sweepError']); return
    for k, v in todo:
        match = [w for w in wts if w.get('displayName') == v['slug']]
        if not match:   # ps answered and this repo has none: removed earlier, by hand or a previous finish
            v['swept'] = True; v.pop('sweepError', None); log(k, f"worktree {v['slug']} already gone"); continue
        w = match[0]
        branch = (w.get('branch') or '').replace('refs/heads/', '', 1)
        head = pr_branch(v['pr']) if v.get('pr') else ''
        key = (w.get('identity') or {}).get('key')
        away = [w.get('hostId') for w in match if w.get('hostId', 'local') != 'local']
        if away: why = f"worktree is on host {away[0]}, not this machine"
        elif len(match) > 1: why = f"{len(match)} worktrees named {v['slug']}"
        elif not head: why = f"could not read PR #{v.get('pr')}'s head branch"
        elif branch != head: why = f"worktree is on {branch or 'no branch'}, PR #{v['pr']} is {head}"
        elif not key: why = 'worktree has no Orca identity'
        else:
            r = subprocess.run(['orca', 'worktree', 'rm', '--worktree', f"identity:{key}",
                                '--force', '--delete-branch', '--json'], capture_output=True, **TEXT)
            if r.returncode == 0:
                v['swept'] = True; v.pop('sweepError', None); log(k, f"worktree {v['slug']} removed"); continue
            out = r.stdout or ''
            try: code = (json.loads(out[out.index('{'):]).get('error') or {}).get('code', '')
            except ValueError: code = ''
            why = code or ' '.join(((r.stderr or '') + out).split())[-160:] or f'exit {r.returncode}'
        v['sweepError'] = why; log(k, f"worktree {v['slug']} NOT removed: {why}")
def report(d, walk):
    I = d['issues']
    merged = [f"{k} #{v['pr']}" for k, v in I.items() if v['status'] == 'merged']
    held = [f"{k}" + (f" #{v['pr']}" if v['pr'] else '') + f" - {v['reason']}" for k, v in I.items() if v['status'] == 'held']
    paused = [f"{k} #{v['pr']}" for k, v in I.items() if v['status'] == 'paused']
    kept = [f"{k} ({v['sweepError']})" for k, v in I.items() if v.get('sweepError')]
    print(f"WAVE {d['run']}: merged {len(merged)} ({', '.join(merged) or '-'}); held {len(held)}"
          + (": " + '; '.join(held) if held else '')
          + (f"; paused by STOP {len(paused)} ({', '.join(paused)}; remove STOP, then --resume)" if paused else '')
          + f"; walk: {walk}"
          + (f"; NOT SWEPT {len(kept)}: " + '; '.join(kept) if kept else ''))
    print("Now: review the wave-held PRs (walk findings are review comments on them), and run /brain:save once.")
def finish(walk=''):
    # main() dropped the lock before the walk; a --resume started meanwhile must not have its
    # reconcile overwritten by this older snapshot, so finish holds the same one-writer lock.
    take_lock()
    try:
        d = load(); sweep(d); save(d)
        report(d, walk or d.get('walk') or ('skipped (no .claude/wave/walk.sh)' if not walk_enabled()
                                            else 'skipped (no PR asked for a walk)'))
    finally:
        drop_lock()
SELF_MERGED = 'PR merged outside the coordinator; never gated'
def save(d): json.dump(d, open(STATE, 'w'), indent=1)
def log_path(): return re.sub(r'\.json$', '', STATE) + '.log' if STATE else ''
def log(*a):
    # To a file next to the state, never stdout (INNOV-480): /wave runs this under a background
    # job capped at 2h, and when that job died the loop wedged writing to its dead pipe while
    # still holding the run lock. coordinator.sh tails the file.
    line = ' '.join([time.strftime('%H:%M:%S'), *map(str, a)])
    if not log_path(): print(line, flush=True); return
    with open(log_path(), 'a', encoding='utf-8') as f: f.write(line + '\n')

def by_dispatch(d, dispatch, task):
    for k, v in d['issues'].items():
        if v['dispatch'] == dispatch or v['task'] == task: return k
def pr_number(v, workspace=None):
    """The issue's PR: the state's, else Orca's linkedPR (which lags). Given a workspace id
    (worker-show's), the worktree is picked by identity and, failing linkedPR, gh is asked by
    its branch; a name match never reaches gh (names collide across repos)."""
    if v['pr']: return v['pr']
    for w in oj('worktree', 'list').get('worktrees', []):
        if (w.get('id') == workspace) if workspace else (w.get('displayName') == v['slug']):
            if (w.get('linkedPR') or {}).get('number'): return w['linkedPR']['number']
            branch = (w.get('branch') or '').replace('refs/heads/', '', 1)
            if not (workspace and branch): continue
            try: rows = json.loads(gh('pr', 'list', '--head', branch, '--state', 'all', '--json', 'number,state') or '[]')
            except ValueError: rows = []
            rows = [r for r in rows if r.get('state') == 'OPEN'] or rows   # an older merged PR on a reused branch is not it
            if rows: return rows[0]['number']
_TRACKER = []   # memo: [adapter or None]
def tracker():
    # The tick's adapter (jira_tracker.tracker_for), picked by WAVE_TRACKER: Jira via acli,
    # ClickUp via REST; linear gets the write-only linear_tracker (not in tracker_for, so
    # the tick is unchanged); unset gets None. Never raises: a crash here leaves every
    # worker unsupervised, and the ticket is a courtesy copy of state that lives on GitHub.
    if not _TRACKER:
        t = None
        try:
            from pathlib import Path
            from autonomy_config import load_autonomy_config
            from jira_tracker import tracker_for
            cfg = load_autonomy_config(Path(CONFIG) if CONFIG else None)
            if cfg.tracker == 'linear':
                from linear_tracker import LinearTrackerAdapter
                t = LinearTrackerAdapter()
            else:
                t = tracker_for(cfg)
            if t is None:
                log(f"tracker: no adapter for WAVE_TRACKER={cfg.tracker or '(unset)'}; tickets are not updated")
        except Exception as e:  # noqa: BLE001
            log('tracker: unavailable, tickets are not updated:', str(e)[:200])
        _TRACKER.append(t)
    return _TRACKER[0]
def track(k, status=None, comment=None):
    t = tracker()
    if t is None: return
    # separately: a refused transition must not swallow the comment that says why
    for what, arg in (('set_status', status), ('comment', comment)):
        if not arg: continue
        try: getattr(t, what)(k, arg)
        except Exception as e: log(k, f'tracker {what} failed:', str(e)[:200])  # noqa: BLE001
STOPPED = 'stopped by STOP'
PAUSED = 'auto-merge paused by STOP; gate passed'
CONFLICT_STOPPED = 'CONFLICT; not redispatched while STOP exists'
def stop_recorded(k, v):
    # the worker's phrase alone is not proof, and neither is STOP still existing at poll time
    # (INNOV-478): worker_step_commit records the STOP line in the run's status.json as it parks.
    # A supervised dispatch never rewrites that file, so only a record made since this dispatch counts.
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_-]*', k or ''): return ''   # one path component, as worker_step_commit
    try:
        p = os.path.join(MAIN, '.claude', 'wave', 'runs', k.lower(), 'status.json')
        with open(p, encoding='utf-8-sig') as f: st = json.load(f)
        if not isinstance(st.get('stopped'), str): return ''
        from datetime import datetime
        if datetime.fromisoformat(st['step_at']).timestamp() < (v.get('dispatchedAt') or 0): return ''
        return st['stopped']
    except (OSError, ValueError, KeyError, TypeError, AttributeError): return ''
def stop_present():
    try:
        from wave_run import stop_file
        return stop_file().exists()
    except Exception: return False  # noqa: BLE001
def track_hold(k, v):
    # the worker already set the done state (step 5); a held PR is not done. A STOP-ended worker
    # never got there: it left the ticket In Progress for a later run to resume, so comment only.
    pr = f" (PR #{v['pr']})" if v.get('pr') else ''
    track(k, status=None if (v.get('reason') or '').startswith((STOPPED, CONFLICT_STOPPED)) else os.environ.get('WAVE_STATE_HELD') or os.environ.get('WAVE_STATE_START'),
          comment=f"wave: held{pr} - {v['reason']}")
def pr_merged(pr):
    # A PR merged outside this loop (by hand, or the merge landed but gh exited non-zero)
    # is merged, not held: a hold would rewind its ticket from done.
    try: return json.loads(gh('pr', 'view', str(pr), '--json', 'state') or '{}').get('state') == 'MERGED'
    except ValueError: return False
def merge_sha(pr):
    try: return (json.loads(gh('pr', 'view', str(pr), '--json', 'mergeCommit') or '{}').get('mergeCommit') or {}).get('oid') or ''
    except ValueError: return ''

def gate(pr):
    view = json.loads(gh('pr', 'view', str(pr), '--json', 'body,mergeable'))
    # not --required: repos without required checks (sports-management) get a text
    # error there, not JSON. gate.py treats an empty list as PENDING, never MERGE.
    out = gh('pr', 'checks', str(pr), '--json', 'name,bucket')
    checks = json.loads(out) if out.lstrip().startswith('[') else []
    inp = json.dumps({'body': view.get('body', ''), 'checks': checks, 'mergeable': view.get('mergeable')})
    return subprocess.run([sys.executable, os.path.join(WAVE, 'gate.py')], input=inp, capture_output=True, **TEXT).stdout.strip()

# Orca escalates whenever a worker's turn ends without worker_done, which includes a Claude
# worker handing off to a background review or an advisor call (INNOV-464: all three workers of
# run_634d93c19dcc were held this way while still live, then sent worker_done to nobody).
# Anchored to the start of Orca's own message: the body goes on to quote the worker's last
# output, and the phrase quoted there must not turn a real escalation into a grace wait.
TURN_END = re.compile(r'Worker \S+ ended its turn without sending worker_done\b')
def turn_end_grace_s():
    try: m = float(os.environ.get('WAVE_TURN_END_GRACE_MIN') or 60)
    except ValueError: m = 60
    return m * 60 if math.isfinite(m) and m > 0 else 60 * 60   # nan/inf/0 would never (or always) hold
def parked_why_not(v):
    """'' while a turn-ended worker may keep running; otherwise why it is held. The clock starts
    at the first turn-end and later ones never reset it, or a looping worker never hits the cap.
    Only a definite non-live state holds at once: 'unverifiable' (no status heartbeat for a while,
    e.g. a long review.sh) or an unreadable worker-show is waited on, bounded by the same cap."""
    v.setdefault('turnEndAt', time.time())
    try: show = oj('orchestration', 'worker-show', '--dispatch', v['dispatch'])
    except Exception: show = {}   # noqa: BLE001 - unknown, not dead; the cap still bounds the wait
    if show.get('stage') == 'settled': return ''   # exited because it finished: recover_settled gates it
    liveness = (str(show.get('liveness') or '').split() or [None])[0]
    # the concise view renders "unverifiable (<detail>)"; the state is the first word
    if liveness and liveness not in ('live', 'unverifiable'): return f'worker not live ({liveness})'
    cap = turn_end_grace_s()
    if time.time() - v['turnEndAt'] > cap:
        return f"{liveness or 'unreadable'} {cap / 60:g} min after its turn ended, no worker_done"
    return ''
NO_DELIVERY = 'worker settled without worker_done delivery'
def recover_settled(d):
    """A dispatch that settled while its worker_done went to another loop (orphaned, wedged, then
    killed: run_b6e19acb7e6d) never sends it again, so --resume and every poll read worker-show
    and gate it as if worker_done had just arrived (INNOV-480). Never raises."""
    for k, v in d['issues'].items():
        if v['status'] != 'running': continue
        try:
            show = oj('orchestration', 'worker-show', '--dispatch', v['dispatch'])
            if show.get('stage') != 'settled': continue
            ws = show.get('workspace')   # identity only: a name match may be another repo's worktree
            pr = pr_number(v, ws) if ws else v['pr']
        except Exception as e:  # noqa: BLE001 - unreadable now; the next poll asks again
            log(k, 'worker-show unreadable:', str(e)[:200]); continue
        if show.get('state') == 'succeeded' and pr:
            v.update(status='done', pr=pr, doneAt=time.time())
            log(k, f'{NO_DELIVERY}; gating PR #{pr}'); continue
        v['pr'] = pr or v['pr']
        v['status'], v['reason'] = 'held', stop_recorded(k, v)[:200] or (   # a park whose worker_done was lost is still a park
            f"{NO_DELIVERY}; " + ('no PR' if not pr else f"dispatch {show.get('state')}"))
        log(k, '->', v['status'], v['reason']); hold_pr(k, v, ws or ''); track_hold(k, v)   # '' = no name lookup
def recheck_parked(d):
    # escalations are events: a parked worker that goes quiet is only caught by this poll
    for k, v in d['issues'].items():
        if v['status'] != 'running' or not v.get('turnEndAt'): continue
        why = parked_why_not(v)
        if why:
            v['status'], v['reason'] = 'held', f'escalation needs human ({why})'
            log(k, '->', v['status'], v['reason']); hold_pr(k, v); track_hold(k, v)
def hold_pr(k, v, workspace=None):
    # a hold from consume/recheck gets what settle's holds get: the wave-held label and a kept
    # worktree. A worker held at the cap is often still working, and its late worker_done is
    # ignored, so the label is what tells a human the PR needs them. Best effort, never raises.
    try:
        pr = v['pr'] if workspace == '' else pr_number(v, workspace)
        if pr: v['pr'] = pr; gh('pr', 'edit', str(pr), '--add-label', 'wave-held')
        oj('orchestration', 'worker-retain', '--dispatch', v['dispatch'])
    except Exception as e: log(k, 'labelling the hold failed:', str(e)[:200])  # noqa: BLE001

def payload(m):
    p = m.get('payload') or {}
    return json.loads(p) if isinstance(p, str) else p   # older Orca builds sent a JSON string
def consume(d):
    r = oj('orchestration', 'check', '--run', RUN, '--wait', '--types', 'worker_done,escalation,question', '--timeout-ms', '120000')
    # a worker that yielded, then finished and exited, has its turn-end ahead of its worker_done
    # in one batch: the worker_done settles it, the turn-end must not hold it first
    finished = {payload(m).get('dispatchId') for m in r.get('messages', []) if m.get('type') == 'worker_done'}
    for m in r.get('messages', []):
        p = payload(m)
        if m.get('type') not in ('worker_done', 'question', 'escalation'):
            continue   # heartbeats ride in the same FIFO batch (--types is only the wake condition)
        k = by_dispatch(d, p.get('dispatchId'), p.get('taskId'))
        if not k: log('message for unknown dispatch', m.get('type'), p); continue
        v = d['issues'][k]
        if v['status'] != 'running':
            log('ignoring', m['type'], 'for', k, 'already', v['status']); continue   # replay-safe
        if m['type'] == 'worker_done':
            n = re.search(r'PR #(\d+)', m.get('body') or '')
            v['pr'] = int(n.group(1)) if n else v['pr']
            v['status'] = 'done' if p.get('outcome') == 'succeeded' else 'held'
            v['doneAt'] = time.time()
            if v['status'] == 'held':   # a STOP-ended worker is parked on purpose, not failed (INNOV-454)
                body = (m.get('body') or '')[:160]   # the STOP line says whether the branch was pushed
                stopped = stop_recorded(k, v)
                v['reason'] = stopped[:200] if stopped else 'worker failed: ' + body
        elif m['type'] == 'escalation' and TURN_END.match((m.get('body') or '').lstrip()):
            if p.get('dispatchId') in finished:
                log(k, 'turn ended, worker_done follows in this batch'); continue
            why = parked_why_not(v)
            if not why:
                log(k, 'turn ended, worker still live; waiting for worker_done'); continue
            v['status'] = 'held'; v['reason'] = f"escalation needs human ({why}): " + (m.get('body') or '')[:160]
        else:  # a question or any other escalation: the coordinator never guesses for a worker
            v['status'] = 'held'; v['reason'] = f"{m['type']} needs human: " + (m.get('body') or '')[:160]
        log(k, '->', v['status'], v['reason'])
        if v['status'] == 'held': hold_pr(k, v); track_hold(k, v)
    if r.get('deliveryId'):
        oj('orchestration', 'check', '--run', RUN, '--ack', r['deliveryId'], '--timeout-ms', '1')
    recover_settled(d)   # after the batch: a worker_done in it carries the PR and the reason
    recheck_parked(d)

def settle(d):
    for k, v in d['issues'].items():
        if v['status'] != 'done': continue
        pr = pr_number(v)
        if not pr:
            v['status'], v['reason'] = 'held', 'worker_done without a PR number'; track_hold(k, v); continue
        v['pr'] = pr
        if pr_merged(pr):
            # merged before the gate passed it (a self-merge, or a human): hold for a person,
            # never walk or sweep it as a clean merge; the ticket keeps the worker's done state
            v['status'], v['reason'] = 'held', SELF_MERGED
            gh('pr', 'edit', str(pr), '--add-label', 'wave-held')
            oj('orchestration', 'worker-retain', '--dispatch', v['dispatch'])
            track(k, comment=f"wave: held (PR #{pr}) - {v['reason']}"); continue
        verdict = gate(pr)
        log(k, f'PR #{pr}', verdict)
        if verdict == 'MERGE' and v.get('walked') and pr_head(pr) != v.get('walkedHead'):
            verdict = 'HOLD: head moved after the pre-merge walk (a push or rebase); walk it again'
        lines = walk_lines(pr) if verdict == 'MERGE' and not v.get('walked') else []
        if lines is None:   # cannot tell whether it asks for a walk: never merge it unwalked
            verdict, lines = 'HOLD: PR body unreadable for the pre-merge walk check', []
        if lines:
            # asks for a walk: merge only after a clean pre-merge walk (INNOV-473). Retained so
            # the walk's CONFLICT rebase still has the worker's terminal.
            v.update(status='walk', walkLines=lines); log(k, f'PR #{pr} waits for the pre-merge walk')
            oj('orchestration', 'worker-retain', '--dispatch', v['dispatch']); continue
        if verdict == 'MERGE' and stop_present():
            # STOP pauses auto-merges too (INNOV-481): the PR waits, ticket stays done, and a
            # --resume after STOP is removed re-gates and merges it
            v.update(status='paused', pausedByStop=True); log(k, f'PR #{pr}', PAUSED)
            gh('pr', 'edit', str(pr), '--add-label', 'wave-held')
            gh('pr', 'comment', str(pr), '--body', PAUSED)
            oj('orchestration', 'worker-retain', '--dispatch', v['dispatch'])
            track(k, comment=f"wave: PR #{pr} {PAUSED}"); continue
        if verdict == 'MERGE':
            if subprocess.run(['gh', 'pr', 'merge', str(pr), '--merge'], cwd=MAIN, capture_output=True).returncode == 0 \
                    or pr_merged(pr):
                v['status'] = 'merged'; oj('orchestration', 'worker-release', '--dispatch', v['dispatch'])
                if v.pop('pausedByStop', None): gh('pr', 'edit', str(pr), '--remove-label', 'wave-held')
                sha = merge_sha(pr)
                track(k, comment=f"wave: PR #{pr} merged" + (f" as {sha}" if sha else ''))
            else:
                v['status'], v['reason'] = 'held', 'gh pr merge failed'
        elif verdict == 'CONFLICT' and not v['rebased'] and stop_present():
            # the rebase worker skips spawn.sh's STOP check (INNOV-477); the worker already set done
            v['status'], v['reason'] = 'held', CONFLICT_STOPPED
        elif verdict == 'CONFLICT' and not v['rebased']:
            # one rebase on the same proven terminal; a second conflict is held
            # Orca returns "terminal" as a plain string handle; older builds sent {"handle": ...} (INNOV-465).
            show = oj('orchestration', 'worker-show', '--dispatch', v['dispatch'])
            t = show.get('terminal')
            handle = (t if isinstance(t, str) else (t or {}).get('handle')) or show.get('agentTerminalHandle')
            if not handle:
                v['status'], v['reason'] = 'held', 'CONFLICT and no terminal handle to redispatch'; hold_pr(k, v); track_hold(k, v); continue
            spec = (f"PR #{pr} conflicts with {BASE} after a sibling merged. Rebase this worktree on origin/{BASE}, "
                    "resolve conflicts, rerun /preflight, push with --force-with-lease, then send worker_done "
                    f"--outcome succeeded with PR #{pr} in the summary. Change nothing else.")
            t0 = time.time()   # before the start: a fast park must not predate its own dispatch (INNOV-478)
            r = oj('orchestration', 'worker-start', '--run', RUN, '--terminal', handle, '--worktree', f"name:{v['slug']}", '--spec', spec)
            if r.get('dispatchId'):
                v.update(status='running', rebased=True, task=r.get('taskId', v['task']), dispatch=r['dispatchId'],
                         dispatchedAt=t0)
                v.pop('turnEndAt', None)   # a new dispatch gets its own turn-end clock
            else:
                v['status'], v['reason'] = 'held', 'CONFLICT; rebase redispatch failed'
        elif verdict.startswith('PENDING'):
            if time.time() - v.get('doneAt', time.time()) > 30 * 60:
                v['status'], v['reason'] = 'held', verdict + ' for 30 min'
        else:
            v['status'], v['reason'] = 'held', verdict.replace('CONFLICT', 'CONFLICT after one rebase')
        if v['status'] == 'held':
            gh('pr', 'edit', str(pr), '--add-label', 'wave-held')
            oj('orchestration', 'worker-retain', '--dispatch', v['dispatch'])
            track_hold(k, v)

# --- pre-merge walk (INNOV-473) -----------------------------------------------
# Every PR the gate passed that asks for a walk is merged onto one local integration branch and
# walked once there: a walk's cost is mostly fixed (db reset, dev server, browser), and a combined
# walk also sees what breaks only when siblings land together. A finding holds the PR it belongs
# to; a route several PRs (or none) listed is re-walked on each candidate's own branch to find
# it. Fails closed: a PR merges only when the walker reported every route it listed as OK.
WALK_PREFIX = 'NOT VERIFIED IN BROWSER:'
WALK_SUFFIX = """

PRE-MERGE WALK (wave coordinator, INNOV-473). This overrides anything above that says the PRs
are merged or that findings become tracker follow-ups: the PRs are NOT merged, {where}, and you
file nothing. In your worker_done summary give one line per checklist route, where <route> is
the checklist text after "NOT VERIFIED IN BROWSER:" (or the whole "MIGRATION: yes" line), copied exactly:
  OK: <route>
  FINDING: <route> - <step>; observed: <what happened>; expected: <what should happen>
  NOT WALKED: <route> - <why>
After the DONE - WALK line, send worker_done exactly once per your preamble: --outcome succeeded
with every line above in the summary, or --outcome failed with the whole BLOCKED line (and every
NOT WALKED line) as the summary when you walked nothing."""
WALKERS = []   # walkers started this process: db:start runs only after one did

def walk_enabled(): return bool(WALK_SH) and os.path.isfile(WALK_SH)
def walk_lines(pr):
    """The PR body's NOT VERIFIED IN BROWSER / MIGRATION: yes lines; [] in a repo with no walk.sh,
    None when the body cannot be read (settle holds it)."""
    if not walk_enabled(): return []
    out = gh('pr', 'view', str(pr), '--json', 'body')
    try: body = json.loads(out)['body'] or ''
    except (ValueError, KeyError, TypeError): return None
    return [l.strip() for l in body.splitlines() if l.strip().startswith((WALK_PREFIX, 'MIGRATION: yes'))]
def route_of(line): return line[len(WALK_PREFIX):].strip() if line.startswith(WALK_PREFIX) else line.strip()
def pr_head(pr):
    try: return json.loads(gh('pr', 'view', str(pr), '--json', 'headRefOid') or '{}').get('headRefOid') or ''
    except ValueError: return ''
def git(*a, cwd=None): return subprocess.run(['git', *a], capture_output=True, cwd=cwd or MAIN, **TEXT)

def build_integration(prs):
    """Merge each PR's head onto origin/<base>, in order, on the local branch wave/integrate-<run>.
    Returns (branch or None, {included pr: head sha walked}, {pr: why left out}). INNOV-442 can run integrated CI on
    the same branch. Built in a throwaway worktree: the main checkout never moves."""
    branch = f"wave/integrate-{RUN.replace('run_', '', 1)}"
    tmp = tempfile.mkdtemp(prefix='wave-integrate-')
    if git('fetch', 'origin', BASE).returncode or git('worktree', 'add', '-f', '-B', branch, tmp, f'origin/{BASE}').returncode:
        shutil.rmtree(tmp, ignore_errors=True); return None, [], {}
    included, left = {}, {}
    try:
        for pr in prs:
            if git('fetch', 'origin', f'pull/{pr}/head', cwd=tmp).returncode:
                left[pr] = 'its head could not be fetched'; continue
            if git('merge', '--no-ff', '--no-edit', '-m', f'wave: integrate PR #{pr}', 'FETCH_HEAD', cwd=tmp).returncode:
                paths = git('diff', '--name-only', '--diff-filter=U', cwd=tmp).stdout.split()
                git('merge', '--abort', cwd=tmp)
                left[pr] = f"it does not merge cleanly onto {branch} (with PRs {', '.join(f'#{p}' for p in included) or 'none'}): " \
                           + (', '.join(paths) or 'no conflicting path reported'); continue
            included[pr] = git('rev-parse', 'FETCH_HEAD', cwd=tmp).stdout.strip()
    finally:
        git('worktree', 'remove', '--force', tmp); shutil.rmtree(tmp, ignore_errors=True)
    return branch, included, left

def start_walker(name, checklist, place, where):
    """(dispatch id, '') of a started walker, or (None, why it did not start)."""
    p = subprocess.run([BASH, WALK_SH, name], input=checklist, capture_output=True, cwd=MAIN, **TEXT,
                       env=dict(os.environ, DRY_RUN='1'))
    if p.returncode or not p.stdout.strip():
        return None, f'BLOCKED - walk.sh printed no prompt (exit {p.returncode})'
    r = oj('orchestration', 'worker-start', '--run', RUN, '--spec', p.stdout + WALK_SUFFIX.format(where=where),
           '--agent', 'claude', *place)
    dispatch = r.get('dispatchId')
    if not dispatch: return None, f'BLOCKED - walker {name} failed to start'
    WALKERS.append(name); log(f'walker {name} started on {where}; waiting')
    return dispatch, ''

def walker_report(messages, dispatch):
    """The walker's (outcome, summary) among a Run's messages, or None when it has not reported."""
    done = [m for m in messages if m.get('type') == 'worker_done' and payload(m).get('dispatchId') == dispatch]
    return (payload(done[0]).get('outcome') or 'failed', done[0].get('body') or '') if done else None

def restore_db():   # a walker resets the shared database; bring it back for the main checkout
    try:   # no pipes: after a timeout, a grandchild holding one would keep run() waiting anyway
        return subprocess.run('npm run db:start --if-present', shell=True, cwd=MAIN, stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600).returncode == 0
    except subprocess.TimeoutExpired: return False

def run_walker(name, checklist, place, where):
    """One walker, waited on for its own worker_done. Returns (outcome, summary); a walker that
    did not start or never reported is ('blocked', why)."""
    dispatch, why = start_walker(name, checklist, place, where)
    if not dispatch: return 'blocked', why
    for _ in range(8):   # up to 2h; walk.sh time-boxes itself at ~45 min
        r = oj('orchestration', 'check', '--run', RUN, '--wait', '--types', 'worker_done', '--timeout-ms', '900000')
        got = walker_report(r.get('messages', []), dispatch)
        if r.get('deliveryId'): oj('orchestration', 'check', '--run', RUN, '--ack', r['deliveryId'], '--timeout-ms', '1')
        if got: return got
    return 'blocked', f'BLOCKED - walker {name} sent no worker_done in 2h'

def walk_verdicts(summary, routes):
    """({route: (kind, line)} for the listed routes, [finding lines on a route no PR listed]).
    kind is ok, finding or not walked; a finding outranks the rest, and a route the walker did
    not report is not walked."""
    got, stray = {}, []
    rank = {'OK': 0, 'NOT WALKED': 1, 'FINDING': 2}
    longest = sorted(routes, key=len, reverse=True)
    for line in summary.splitlines():
        m = re.match(r'\s*(?:[-*]\s*)?(OK|FINDING|NOT WALKED):\s*(.+?)\s*$', line)
        if not m: continue
        kind, rest = m.groups()
        r = next((x for x in longest if rest == x or rest.startswith(x + ' - ')), None)
        if r is None:
            if kind == 'FINDING': stray.append((rest.split(' - ', 1)[0], line.strip()))
            continue
        if r not in got or rank[kind] > rank[got[r][0].upper()]: got[r] = (kind.lower(), line.strip())
    for r in routes: got.setdefault(r, ('not walked', f'NOT WALKED: {r} - the walker did not report this route'))
    return got, stray

def attribute(route, candidates, issues):
    """Re-walk one route on each candidate PR's own worktree, one after another. Returns the PRs
    where it reproduced, plus those that could not be re-walked; every candidate when it
    reproduced on none (a sibling's OK alone never clears an unexplained finding)."""
    hit, unwalked = [], []
    try: wts = repo_worktrees() if REPO else []
    except (ValueError, KeyError, TypeError): wts = []
    for pr in candidates:
        k, v = issues[pr]
        w = [w for w in wts if w.get('displayName') == v['slug'] and w.get('hostId', 'local') == 'local']
        key = (w[0].get('identity') or {}).get('key') if len(w) == 1 else None
        if not key: unwalked.append(pr); continue   # its branch cannot be walked alone: not cleared
        name = f"walk-{time.strftime('%Y-%m-%d')}-{v['slug']}"
        outcome, summary = run_walker(name, f'PR #{pr}: {WALK_PREFIX} {route}', ['--worktree', f'identity:{key}'],
                                      f"you are walking only PR #{pr}'s own branch, to attribute a finding")
        kind = walk_verdicts(summary, [route])[0][route][0] if outcome == 'succeeded' else 'not walked'
        (hit if kind == 'finding' else unwalked if kind != 'ok' else []).append(pr)
    return hit + unwalked if hit else list(candidates)

def walk_hold(d, k, v, reason, note, review=False):
    pr = str(v['pr'])
    if not review or subprocess.run(['gh', 'pr', 'review', pr, '--comment', '--body', note], cwd=MAIN, capture_output=True).returncode:
        gh('pr', 'comment', pr, '--body', note)
    v['status'], v['reason'] = 'held', reason[:200]
    gh('pr', 'edit', pr, '--add-label', 'wave-held')   # retained when it was parked for the walk
    log(k, '->', v['status'], v['reason']); track_hold(k, v)
    save(d)   # a crash before the walk ends must not walk (and merge) a PR already held on GitHub

def walk_phase(d):
    """Walk the PRs parked in 'walk', then put the clean ones back to 'done' (walked) for settle to
    merge. Returns the WAVE line's walk text, '' when no PR asked for a walk."""
    issues = {v['pr']: (k, v) for k, v in d['issues'].items() if v['status'] == 'walk'}
    if not issues: return ''
    branch, included, left = build_integration(sorted(issues))
    if not branch:
        for k, v in issues.values():
            walk_hold(d, k, v, 'pre-merge walk BLOCKED: integration branch not built',
                      f'wave: held. The integration branch for the pre-merge walk could not be built from origin/{BASE}; this PR asked for a walk and is never merged unwalked.')
        return 'BLOCKED - integration branch not built'
    for pr, why in left.items():
        k, v = issues[pr]
        walk_hold(d, k, v, f'pre-merge walk: {why}', f'wave: held before the pre-merge walk: {why}. Rebase onto {BASE} and the next wave walks it.')
    if not included: return f'walked nothing; {len(left)} PR(s) did not merge onto {branch}'
    routes, checklist = {}, []
    for pr in included:
        for line in issues[pr][1].get('walkLines') or []:
            checklist.append(f'PR #{pr}: {line}'); routes.setdefault(route_of(line), []).append(pr)
    name = f"walk-{time.strftime('%Y-%m-%d')}-{RUN.replace('run_', '', 1)}"
    outcome, summary = run_walker(name, '\n'.join(checklist),
                                  ['--worktree', 'new-top-level', '--name', name, '--repo', f'id:{REPO}', '--base-branch', branch],
                                  f"you are walking the integration branch {branch} (PRs {', '.join(f'#{p}' for p in included)} merged together)")
    if outcome != 'succeeded':
        for pr in included:
            k, v = issues[pr]
            walk_hold(d, k, v, 'pre-merge walk BLOCKED: ' + (summary.strip().splitlines() or ['?'])[0],
                      f'wave: held. The pre-merge walk on {branch} did not complete, and a PR that asked for a walk is never merged unwalked.\n\n{summary[:1500]}')
        return f"BLOCKED on {branch}: {(summary.strip().splitlines() or ['?'])[0][:200]}"
    got, stray = walk_verdicts(summary, list(routes))
    held = {}
    for r, prs in routes.items():
        kind, line = got[r]
        if kind == 'ok': continue
        for pr in (prs if kind != 'finding' or len(prs) == 1 else attribute(r, prs, issues)):
            held.setdefault(pr, []).append(line)
    for r, line in stray:   # a finding on a route no PR listed: every walked PR is a candidate
        for pr in attribute(r, included, issues): held.setdefault(pr, []).append(line)
    for pr in included:
        k, v = issues[pr]
        if pr in held:
            walk_hold(d, k, v, 'pre-merge walk: ' + held[pr][0],
                      f'wave: pre-merge walk on {branch} (held; fix on this branch, by a worker redispatch or by hand):\n\n'
                      + '\n'.join(held[pr]), review=True)
        else:
            gh('pr', 'comment', str(pr), '--body', f'wave: walked {len(routes)} routes on the integration branch {branch}, 0 findings'
               + (' on the routes this PR listed' if held else ''))
            v.update(status='done', walked=True, walkedHead=included[pr], doneAt=time.time())   # a fresh PENDING clock for settle
    return f'walked {len(routes)} routes on {branch}: {len(included) - len(held)} clean, {len(held)} held on findings'

def walk():
    take_lock()
    try:
        d = load(); result = walk_phase(d)
        if WALKERS: result += ' | db:start back up' if restore_db() else ' | db:start NOT confirmed'
        if result: d['walk'] = result
        save(d)
    finally:
        drop_lock()

def main():
    take_lock()
    d = load(); reconcile(d); save(d)   # the first consume() recovers settled dispatches, after any queued worker_done
    while any(v['status'] in ('running', 'done') for v in d['issues'].values()):
        if any(v['status'] == 'running' for v in d['issues'].values()):
            consume(d); save(d)   # the acked turn-end clock must survive a crash in settle
        settle(d); save(d)
        if all(v['status'] == 'done' for v in d['issues'].values() if v['status'] in ('running','done')): time.sleep(60)  # CI pending
    save(d)
    drop_lock()
    log('workers settled:', {k: v['status'] for k, v in d['issues'].items()})


if __name__ == '__main__':
    if sys.argv[1:2] == ['--finish']: finish(sys.argv[2] if len(sys.argv) > 2 else '')
    elif sys.argv[1:2] == ['--walk']: walk(); main()   # main merges the walked PRs (gate, rebase, merge)
    else: main()
