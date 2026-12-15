#!/usr/bin/python3
"""Exercise isolated PTYs, including a deliberate echo and a fake desktop."""
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest

import pexpect


HELPER = Path(__file__).resolve().parents[1] / "lib/octoapate/session.py"


class SessionTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.work = Path(self.directory.name)
        self.env = dict(os.environ, PATH=f"{self.work}:{os.environ['PATH']}", DISPLAY=":mock")
        self.env.pop("SSH_CONNECTION", None)

    def command(self, source, mode="auto", verbose=True, label="gateway/db"):
        return [sys.executable, str(HELPER), str(self.work), label, mode, str(int(verbose)),
                "--", sys.executable, "-c", textwrap.dedent(source)]

    def dialog(self, source):
        zenity = self.work / "zenity"
        zenity.write_text("#!" + sys.executable + "\n" + textwrap.dedent(source))
        zenity.chmod(0o700)

    def start(self, *args, **kwargs):
        return subprocess.Popen(self.command(*args, **kwargs), env=self.env, cwd=self.work,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, text=True, start_new_session=True)

    def result(self, proc, expected):
        with proc:
            out, _ = proc.communicate(timeout=10)
            self.assertEqual(proc.returncode, expected, out)
            return out

    def test_exit_status_and_sanitized_output(self):
        source = r"""
            import os
            assert os.isatty(0)
            print("Not a question [Y/n]")
            print("\x1b[31mE: Offline\x1b[0m\x07")
            raise SystemExit(255)
        """
        out = self.result(self.start(source), 255)
        self.assertIn("OUTPUT E: Offline", out)
        self.assertIn("DETAIL E: Offline", out)
        self.assertNotIn("AUTH", out)
        self.assertNotIn("\x1b", out)
        self.assertNotIn("\x07", out)
        self.assertEqual(self.result(self.start('print("ordinary output")', verbose=False), 0), "")

    def test_interactive_prompt_on_controlling_terminal(self):
        command = self.command("""
            import time
            value = input("[sudo] password for alice: ")
            print(value[:5], flush=True, end="")
            time.sleep(.05)
            print(value[5:])
            assert value == 'mockSecret!'
            assert input("Continue? [y/N] ") == 'n'
            print("E: Declined")
            raise SystemExit(100)
        """, mode="terminal")
        with pexpect.spawn(command[0], command[1:], encoding="utf-8", timeout=6, env=self.env) as proc:
            proc.expect_exact("gateway/db] [sudo] password for alice:")
            self.assertFalse(proc.getecho())
            proc.sendline("mockSecret!")
            proc.expect_exact("Continue? [y/N]")
            self.assertNotIn("mockSecret!", proc.before)
            proc.sendline("n")
            proc.expect(pexpect.EOF)
            self.assertIn("DETAIL E: Declined", proc.before)
            self.assertNotIn("mockSecret!", proc.before)
            proc.close()
            self.assertEqual(proc.exitstatus, 100)

    def test_sudo_rs_and_desktop_serialization(self):
        self.dialog("""
            import os, sys, time
            assert "--password" in sys.argv
            os.mkdir("active")
            time.sleep(.20)
            os.rmdir("active")
            print("mock-" + sys.argv[1].split(" — ")[1])
        """)
        def launch(label):
            return self.start(f"""
                answer = input('[sudo: authenticate] Password: ')
                print('unexpected echo=' + answer)
                assert answer == 'mock-{label}'
                print('done')
            """, label=label)

        jobs = [launch(label) for label in ("one", "two")]
        for job in jobs:
            out = self.result(job, 0)
            self.assertIn("AUTH Password required", out)
            self.assertIn("OUTPUT done", out)
            self.assertNotIn("mock-", out)

    def test_timeout_discards_stale_answer(self):
        self.dialog("""
            import time
            time.sleep(2)
            print("stale")
        """)
        out = self.result(self.start("""
            import sys, time, select
            print("[sudo] password for tester: ", flush=True, end="")
            time.sleep(.6)
            print("expired", flush=True)
            assert not select.select([sys.stdin], [], [], .4)[0]
            raise SystemExit(1)
        """), 1)
        self.assertIn("DETAIL expired", out)
        self.assertNotIn("stale", out)

    def test_gateway_prompt_during_child_check(self):
        self.dialog('print("fixture-passphrase")')
        command = self.command("""
            assert input("Enter passphrase for key '/tmp/key': ") == "fixture-passphrase"
            print("debug1: config line 3: Applying options for db")
            print("hostname db")
            print("setenv INTERNAL=private-value")
        """, label="gateway")
        command[6] = "--alias=db"
        proc = subprocess.run(command, text=True, capture_output=True, timeout=8,
                              env=self.env, cwd=self.work, check=True)
        self.assertEqual(proc.stdout, "AUTH Password required\n")

    def test_interruption_closes_child(self):
        proc = self.start("""
            import os, time
            print(os.getpid(), flush=True)
            time.sleep(15)
        """)
        pid = int(proc.stdout.readline().split()[-1])
        proc.send_signal(signal.SIGTERM)
        self.result(proc, 143)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)

    def test_no_input_and_cancel(self):
        source = "input('[sudo] password for user: ')"
        out = self.result(self.start(source, mode="terminal"), 1)
        self.assertIn("ERROR Input required", out)
        self.dialog("raise SystemExit(1)")
        out = self.result(self.start(source), 1)
        self.assertIn("ERROR Desktop prompt cancelled", out)


if __name__ == "__main__":
    unittest.main()
