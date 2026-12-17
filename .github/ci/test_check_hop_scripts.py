"""Run with python3 -B -m unittest discover -s .github/ci."""

from pathlib import Path
import unittest

import check_hop_scripts


class HopScriptChecks(unittest.TestCase):
    def test_valid_script_passes(self):
        script = '# comment\nactivate\nwait 0.5\nexpect tabTitle "Hello World"\n'
        errors = check_hop_scripts.check_script(Path("ok.hop"), script, check_hop_scripts.FALLBACK_COMMANDS)
        self.assertEqual(errors, [])

    def test_unclosed_quote_and_unknown_verb_fail(self):
        script = 'expect title "unterminated\nboguscmd foo\n'
        errors = check_hop_scripts.check_script(Path("bad.hop"), script, check_hop_scripts.FALLBACK_COMMANDS)
        self.assertEqual(len(errors), 2)
        self.assertIn("unclosed double quote", errors[0])
        self.assertIn("unknown command 'boguscmd'", errors[1])

    def test_repo_hop_scripts_and_driver_verbs_are_valid(self):
        driver = check_hop_scripts.DRIVER_PATH
        if not driver.is_file():
            self.skipTest("DebugDriver.swift not present in cwd")
        verbs = check_hop_scripts.extract_commands(driver.read_text(encoding="utf-8"))
        self.assertIn("click", verbs)
        self.assertIn("waitfor", verbs)
        self.assertIn("call", verbs)
        for script in sorted(check_hop_scripts.UI_DIR.glob("*.hop")):
            errors = check_hop_scripts.check_script(script, script.read_text(encoding="utf-8"), verbs)
            self.assertEqual(errors, [], f"Errors in {script}: {errors}")


if __name__ == "__main__":
    unittest.main()
