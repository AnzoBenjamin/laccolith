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

    rid = observe()
    (root / "input").write_text("changed\n")
    journal = rows("replay", rid)
    [e] = journal[-1]["evidence"]
    assert e["receipt"] == rid and e["replay"] == "consistent" and e["recorded_status"] == "satisfied", e
    assert rows("inspect", rid)[0]["evidence"] == [e]
    data = json.loads(journal[1]["payload"])
    assert data["scope_evidence"]["manifest"][0]["role"] == "dependency_lock"
    assert marker.read_text() == "ran"
    missing = rows("verify", "--json", "no_such_engine_123", code=4)[0]
    [item] = rows("inspect", missing["receipt_id"])[0]["evidence"]
    assert item["recorded_status"] == "unavailable"
    db = next(Path(tmp).rglob("journal.db"))
    with sqlite3.connect(db) as conn:
        # Recompute the bundle so these fixtures exercise outcome consistency,
        # independently of the digest mismatch checks below.
        def recorded(verdict, code, cleanup, expected):
            receipt = journal[0]["payload"].split("|")
            assert receipt[:2] == ["lc1", "receipt"] and receipt[5] == "passed"
            receipt[5], receipt[-2] = verdict, str(cleanup).lower()
            receipt = "|".join(receipt)
            execution = json.dumps(dict(data, exit_code=code, decision=verdict), separators=(",", ":"))
            bundle = hashlib.blake2b((receipt + "\0" + execution).encode(), digest_size=32).hexdigest()
            for kind, payload in (("receipt", receipt), ("execution", execution), ("bundle", bundle)):
                conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind=?",
                             (payload, rid, f"verification_{kind}.v1"))
            conn.commit()
            [item] = rows("replay", rid)[-1]["evidence"]
            assert item["recorded_status"] == expected, item
            assert item["replay"] == ("consistent" if expected else "incomplete"), item

        recorded("uncertain", 17, False, "uncertain")
        recorded("uncertain", 17, True, None)
        recorded("cancelled", -1, True, "cancelled")
        recorded("cancelled", 130, True, "cancelled")
        recorded("cancelled", -1, False, None)
        for entry in journal[:3]:
            conn.execute("UPDATE journal_events SET payload=? WHERE session_id=? AND kind=?",
                         (entry["payload"], rid, entry["kind"]))

        def incomplete():
            conn.commit()
            [item] = rows("replay", rid)[-1]["evidence"]
            assert item["replay"] == "incomplete" and item["recorded_status"] is None, item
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
        conn.execute("UPDATE cas_artifacts SET content='corrupt'")
        incomplete()
    assert marker.read_text() == "ranran"
print("Verification evidence: offline scope, outcome, missing and corrupt bundle checks passed")
