"""Offline verification replay must not re-run commands or trust bare receipts."""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

cli = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp, "repo")
    root.mkdir()
    marker = Path(tmp, "marker")
    (root / "input").write_text("example\n")
    (root / "deps.lock").write_text("version 1\n")

    def rows(*args, code=0):
        proc = subprocess.run([cli, *args, "--json"] if args[0] != "verify" else [cli, *args],
                              cwd=root, env={"HOME": tmp, "PATH": os.environ["PATH"]},
                              capture_output=True, text=True, timeout=15)
        assert proc.returncode == code, (args, proc.stdout, proc.stderr)
        return list(map(json.loads, proc.stdout.splitlines()))

    def observe():
        [r] = rows("verify", "--json", "sh", "-c", 'printf ran >> "$1"; cat input', "sh", str(marker))
        assert r["achieved_level"] == "observed" and not r["truncated"]
        return r["receipt_id"]

    subprocess.run([cli, "sessions"], cwd=root, env={"HOME": tmp, "PATH": os.environ["PATH"]},
                   check=True, capture_output=True)
    db = next(Path(tmp).rglob("journal.db"))
    with sqlite3.connect(db) as blocker:
        assert blocker.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",)
        blocker.execute("BEGIN IMMEDIATE")
        [error] = rows("verify", "--json", "sh", "-c", 'printf ran >> "$1"', "sh", str(marker), code=6)
        assert error["event"] == "storage_unavailable" and not marker.exists(), error
        assert blocker.execute("SELECT count(*) FROM sessions").fetchone() == (0,)

    with sqlite3.connect(db) as writer:
        writer.execute('CREATE TRIGGER unavailable BEFORE INSERT ON sessions BEGIN SELECT RAISE(IGNORE); END')
        try:
            [error] = rows('verify', '--json', 'sh', '-c', 'printf ran >> "$1"', 'sh', str(marker), code=6)
            assert error['event'] == 'storage_unavailable' and not marker.exists(), error
            assert writer.execute('SELECT count(*) FROM journal_events').fetchone() == (0,)
        finally:
            writer.execute('DROP TRIGGER unavailable')

    rid = observe()
    listing = subprocess.check_output([cli,"sessions"], cwd=root, text=True,
                                      env={"HOME":tmp, "PATH":os.environ["PATH"]})
    assert "[verification] [unowned]" in listing and "[active]" not in listing, listing
    # A historical session can be present even when the lock file is gone.
    lock = db.parent / (hashlib.blake2b(rid.encode(), digest_size=32).hexdigest() + '.lock')
    saved = lock.with_suffix('.saved')
    lock.rename(saved)
    try:
        listing = subprocess.check_output([cli, 'sessions'], cwd=root, text=True,
                                          env={'HOME': tmp, 'PATH': os.environ['PATH']})
        assert '[verification] [ownership unknown]' in listing and not lock.exists(), listing
    finally:
        saved.rename(lock)
    (root / "input").write_text("changed\n")
    journal = rows("replay", rid)
    [e] = journal[-1]["evidence"]
    assert e["receipt"] == rid and e["replay"] == "consistent" and e["recorded_status"] == "satisfied", e
    assert rows("inspect", rid)[0]["evidence"] == [e]
    kinds = [row["kind"] for row in journal[:-1]]
    assert kinds == ["verification_admitted.v1", "verification_receipt.v2",
                     "verification_execution.v1", "verification_bundle.v1", "verification_settled.v1"], kinds
    admitted = json.loads(journal[0]["payload"])
    assert admitted["operation_id"] == rid and admitted["side"] == "single"
    assert json.loads(journal[4]["payload"])["operation_id"] == rid
    data = json.loads(journal[2]["payload"])
    assert data["scope_evidence"]["manifest"][0]["role"] == "dependency_lock"
    assert marker.read_text() == "ran"
    missing = rows("verify", "--json", "no_such_engine_123", code=4)[0]
    [item] = rows("inspect", missing["receipt_id"])[0]["evidence"]
    assert item["recorded_status"] == "unavailable"
    for code in (126,127):
        [ordinary] = rows("verify", "--json", "sh", "-c", f"exit {code}", code=4)
        assert ordinary["status"] == "blocked" and ordinary["launch"] == "executed" and ordinary["exit_code"] == code
        assert rows("inspect", ordinary["receipt_id"])[0]["evidence"][0]["recorded_status"] == "blocked"
    assert missing["launch"] == "missing"
    db = next(Path(tmp).rglob("journal.db"))
    [clipped] = rows("verify", "--json", "sh", "-c", "printf '%01048575d€1234' 0; printf 'done' >&2")
    assert clipped["truncated"] and clipped["capture"] == {
        "stdout_omitted": 6, "stderr_omitted": 0, "capture_error": False}, clipped
    captured = rows("replay", clipped["receipt_id"])
    recorded_capture = json.loads(next(row["payload"] for row in captured
                                       if row.get("kind") == "verification_execution.v1"))
    assert recorded_capture["capture"] == clipped["capture"]
    assert captured[-1]["evidence"][0]["replay"] == "consistent"
    with sqlite3.connect(db) as conn:
        def artifact(stream):
            ref = recorded_capture[stream + "_redacted_cas"]
            return conn.execute("SELECT content FROM cas_artifacts WHERE digest=?", (ref,)).fetchone()[0]
        assert artifact("stdout") == "0" * 1048575 + " [incomplete UTF-8 character omitted]"
        assert artifact("stderr") == "done"
    # Compare independent receipts, then replay without a live checkout.
    # The comparison row cannot overrule either underlying observation.
    for side, value in (("base", "before"), ("candidate", "after")):
        (root / side).mkdir()
        (root / side / "main.ml").write_text(value)
        (root / side / "check.sh").write_text("grep -qx after main.ml\n")
    compare = ("verify", "compare", "base", "candidate", "--implementation", "main.ml", "--json")
    # The baseline's admission never grants permission to launch the candidate.
    sides = Path(tmp, 'sides')
    with sqlite3.connect(db) as writer:
        writer.execute('''CREATE TRIGGER no_candidate BEFORE INSERT ON journal_events
            WHEN NEW.kind='verification_admitted.v1' AND json_extract(NEW.payload,'$.side')='candidate'
            BEGIN SELECT RAISE(IGNORE); END''')
        try:
            [error] = rows(*compare, 'sh', '-c', 'cat main.ml >> "$1"', 'sh', str(sides), code=6)
            assert error['event'] == 'storage_unavailable' and sides.read_text() == 'before'
            session, = writer.execute('SELECT id FROM sessions ORDER BY rowid DESC LIMIT 1').fetchone()
            inspection = rows('inspect', session)[0]
            assert inspection['pending_effects'] == 0 and len(inspection['evidence']) == 1, inspection
            assert inspection['evidence'][0]['replay'] == 'consistent'
            assert inspection['comparisons'] == [dict(comparison_id=session, replay='incomplete', verdict=None)]
            assert sides.read_text() == 'before'
        finally:
            writer.execute('DROP TRIGGER no_candidate')
    [compared] = rows(*compare, "sh", "check.sh")
    sid = compared["session_id"]
    assert compared["verdict"] == "improved" and compared["baseline_receipt"] != compared["candidate_receipt"]
    assert compared["purpose"] == "command_observation"
    assert compared["baseline_achieved_level"] == compared["candidate_achieved_level"] == "observed"
    assert compared["baseline_cleanup_observed"] and compared["candidate_cleanup_observed"]
    assert compared["baseline_launch"] == compared["candidate_launch"] == "executed"
    summary = rows("replay", sid)[-1]
    [pair] = summary["comparisons"]
    assert pair["replay"] == "consistent" and pair["verdict"] == "improved" and pair["same_scope"]
    assert pair["purpose"] == compared["purpose"]
    assert pair["baseline"] == sid and pair["candidate"] == compared["candidate_receipt"]
    assert [i["recorded_status"] for i in summary["evidence"]] == ["blocked", "satisfied"]
    assert rows("inspect", sid)[0]["comparisons"] == [pair]
    with sqlite3.connect(db) as conn:
        query = "SELECT payload FROM journal_events WHERE session_id=? AND kind='verification_comparison.v1'"
        original = conn.execute(query, (sid,)).fetchone()[0]
        update = "UPDATE journal_events SET payload=? WHERE session_id=? AND kind='verification_comparison.v1'"
        for fields in (dict(verdict="preserved_pass"), dict(candidate=sid), dict(baseline="other"),
                       dict(candidate=None), dict(same_scope=False), dict(baseline_revoked=True)):
            conn.execute(update, (json.dumps(dict(json.loads(original), **fields), separators=(",", ":")), sid))
            conn.commit()
            [bad] = rows("inspect", sid)[0]["comparisons"]
            assert bad["replay"] == "incomplete" and bad["verdict"] is None, bad
        conn.execute(update, (original, sid))
        conn.execute("DELETE FROM journal_events WHERE session_id=? AND kind='verification_comparison.v1'", (sid,))
        conn.commit()
        replay = rows("inspect", sid)[0]
        assert replay["comparisons"][0]["replay"] == "incomplete"
        assert all(r["replay"] == "consistent" for r in replay["evidence"])
    # A source that changed during the opposite side is stale even if both
    # process exits and both historical bundles are individually consistent.
    [drift] = rows(*compare, "sh", "-c", 'if grep -qx after main.ml; then printf drift > "$1"; fi',
                   "sh", str(root / "base/main.ml"), code=4)
    assert drift["baseline_status"] == "stale" and not drift["same_scope"]
    (root / "base/main.ml").write_text("before")
    stale = rows("inspect", drift["session_id"])[0]
    assert stale["comparisons"][0]["verdict"] == "inconclusive:scope_mismatch", stale
    assert stale["evidence"][0]["recorded_status"] == "stale", stale["evidence"]

    with sqlite3.connect(db) as conn:
        # Recompute the bundle so these fixtures exercise outcome consistency,
        # independently of the digest mismatch checks below.
        def recorded(verdict, code, cleanup, expected):
            receipt = journal[1]["payload"].split("|")
            assert receipt[:2] == ["lc1", "receipt.v2"] and receipt[5] == "passed"
            receipt[5], receipt[-2] = verdict, str(cleanup).lower()
            receipt = "|".join(receipt)
            execution = json.dumps(dict(data, exit_code=code, decision=verdict), separators=(",", ":"))
            bundle = hashlib.blake2b((receipt + "\0" + execution).encode(), digest_size=32).hexdigest()
            for kind, payload in (("receipt", receipt), ("execution", execution), ("bundle", bundle)):
                conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind=?",
                             (payload, rid, ("verification_receipt.v2" if kind=="receipt" else f"verification_{kind}.v1")))
            settlement = dict(json.loads(journal[4]["payload"]),cleanup_observed=cleanup)
            conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind='verification_settled.v1'",
                         (json.dumps(settlement,separators=(",",":")), rid))
            conn.commit()
            [item] = rows("replay", rid)[-1]["evidence"]
            assert item["recorded_status"] == expected, item
            assert item["replay"] == ("consistent" if expected else "incomplete"), item

        recorded("uncertain", 17, False, "uncertain")
        recorded("uncertain", 17, True, None)
        recorded("cancelled", -1, True, "cancelled")
        recorded("cancelled", 130, True, "cancelled")
        recorded("cancelled", -1, False, None)
        for entry in journal[1:5]:
            conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind=?",
                         (entry["payload"], rid, entry["kind"]))

        def incomplete():
            conn.commit()
            [item] = rows("replay", rid)[-1]["evidence"]
            assert item["replay"] == "incomplete" and item["recorded_status"] is None, item
        for row in (journal[0],journal[4]):
            mismatched = dict(json.loads(row["payload"]),operation_id="wrong")
            conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind=?",
                         (json.dumps(mismatched,separators=(",",":")),rid,row["kind"]))
            incomplete()
            conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind=?",
                         (row["payload"],rid,row["kind"]))
        def change(payload):
            conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind='verification_execution.v1'",
                         (json.dumps(payload, separators=(",", ":")), rid))
            incomplete()
        change(dict(data, exit_code=42))
        change(dict(data, receipt="wrong"))
        change(dict(data, scope_evidence=None))
        data["scope_evidence"]["manifest"][0]["mode"] = 0
        change(data)
        conn.execute("DELETE FROM journal_events WHERE session_id=? AND kind='verification_execution.v1'", (rid,))
        incomplete()
        rid = observe()
        conn.execute("UPDATE cas_artifacts SET byte_len=byte_len+1")
        incomplete()
        conn.execute("UPDATE cas_artifacts SET content='corrupt'")
        incomplete()
        conn.execute("DELETE FROM cas_artifacts")
        incomplete()
    assert marker.read_text() == "ranran"

    # A failed admission must launch nothing. Losing settlement must leave an
    # inspectable attempt even if the external process already returned.
    marker_text = marker.read_text()
    for boundary, trigger in (("admitted", "IGNORE"), ("admitted", "ABORT,'fixture'"),
                              ("execution", "IGNORE"), ("settled", "IGNORE"), ("settled", "ABORT,'fixture'")):
        with sqlite3.connect(db) as conn:
            conn.execute(f"""CREATE TRIGGER block_check BEFORE INSERT ON journal_events
                         WHEN NEW.kind='verification_{boundary}.v1'
                         BEGIN SELECT RAISE({trigger}); END""")
        [error] = rows("verify", "--json", "sh", "-c", 'printf ran >> "$1"', "sh", str(marker), code=6)
        assert error["event"] == "storage_unavailable"
        with sqlite3.connect(db) as conn:
            conn.execute("DROP TRIGGER block_check")
            sid, = conn.execute("SELECT id FROM sessions ORDER BY rowid DESC LIMIT 1").fetchone()
        if boundary == "admitted":
            assert marker.read_text() == marker_text
        else:
            marker_text += "ran"
            assert marker.read_text() == marker_text
            events = rows("replay", sid)
            assert len(events) == 2 and events[-1]["pending_effects"] == 1
            pending = rows("recover", sid, "--confirm", code=6)[0]["pending"]
            assert len(pending) == 1 and pending[0]["kind"] == "verification" and pending[0]["resolvable"]
            rows("resolve", sid, pending[0]["operation_id"], "--acknowledge-unknown")
            assert rows("inspect", sid)[0]["pending_effects"] == 0
            assert marker.read_text() == marker_text
print("Verification evidence: offline scope, outcome, missing and corrupt bundle checks passed")
