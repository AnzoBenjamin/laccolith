"""Exercise manual release admission without network access or write credentials."""
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import delivery

SHA = "a" * 40
PASSED = [{"headSha": SHA, "conclusion": "success"}]
MAIN = "refs/heads/main"


class Delivery(unittest.TestCase):
    @patch.object(delivery, "github")
    def test_artifacts_and_invalid_inputs_need_no_api(self, github):
        delivery.preflight("1.2.3-rc.2", "artifacts", "refs/heads/feature", SHA)
        for version, mode, ref in [
            ("0.1.0-dev", "artifacts", MAIN), ("v1.2.3", "publish", MAIN),
            ("1.2.3", "other", MAIN), ("1.2.3", "draft", "refs/heads/feature"),
            ("1.2.3", "publish", "refs/tags/main"),
        ]:
            with self.assertRaises(ValueError):
                delivery.preflight(version, mode, ref, SHA)
        github.assert_not_called()

    @patch.object(delivery, "github")
    def test_exact_main_build(self, github):
        for mode in ("draft", "publish"):
            github.side_effect = [PASSED, [{"ref": "refs/tags/v1.2.30"}]]
            delivery.preflight("1.2.3", mode, MAIN, SHA)
            args = github.call_args_list[-2].args
            for flag, value in (("--branch", "main"), ("--event", "push"), ("--commit", SHA)):
                self.assertEqual(args[args.index(flag) + 1], value)

    @patch.object(delivery, "github")
    def test_unavailable_or_unqualified(self, github):
        for runs in ([], [{"headSha": "b" * 40, "conclusion": "success"}],
                     [{"headSha": SHA, "conclusion": "failure"}], [{"headSha": SHA, "conclusion": ""}]):
            github.side_effect = [runs]
            with self.assertRaises(ValueError):
                delivery.preflight("1.2.3", "publish", MAIN, SHA)
        github.side_effect = [PASSED, [{"ref": "refs/tags/v1.2.3"}]]
        with self.assertRaises(ValueError):
            delivery.preflight("1.2.3", "publish", MAIN, SHA)
        github.side_effect = subprocess.TimeoutExpired("gh", 60)
        with self.assertRaises(subprocess.TimeoutExpired):
            delivery.preflight("1.2.3", "publish", MAIN, SHA)


if __name__ == "__main__":
    unittest.main()
