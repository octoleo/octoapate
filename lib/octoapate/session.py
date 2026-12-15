#!/usr/bin/python3
"""One private SSH PTY. Only sanitized, tagged events go to the Bash logger."""

from collections import deque
import fcntl
import html
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import termios
import time

import pexpect


# Match an unfinished line after output settles. A mention of "password" or
# "[Y/n]" in a completed log line must never trigger an answer.
SECRET = re.compile(r"(?:^\[sudo(?:\:[^]]*)?\].{1,256}|\bpassword(?: for [^:]{1,128})?|"
                    r"\bpassphrase(?: for .{1,256})?):\s*$", re.I)
IDLE_NOTICE_SECONDS = 120
QUESTION = re.compile(r"(?:\[[yn]/[yn]\]|\[yes/no\]|\[default=[^]]*\]\s*\?|"
                      r"\bpress (?:<enter>|enter|return)\b.*|\(yes/no(?:/\[fingerprint\])?\)\??|"
                      r"\?\s*(?:\[[^]]+\])?)\s*$", re.I)
ANSI = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-_])")


class PromptError(Exception):
    """A local input method was unavailable or cancelled."""


def clean(line):
    return "".join(c for c in ANSI.sub("", line.replace("\t", " ")) if c.isprintable()).strip()


def event(tag, message):
    print(tag, message, flush=True)


def changed(child):
    # New data or EOF while waiting in the queue may mean the original
    # question has expired. Never pass an answer to the next question.
    return bool(select.select([child.child_fd], [], [], 0)[0])


def terminal(child, title, prompt):
    try:
        fd = os.open("/dev/tty", os.O_RDWR | os.O_NOCTTY)
    except OSError:
        raise PromptError("Input required but no terminal or desktop is available") from None
    try:
        before = termios.tcgetattr(fd)
        during = before.copy()
        during[3] &= ~(termios.ECHO | termios.ECHONL)
        try:
            termios.tcsetattr(fd, termios.TCSAFLUSH, during)
            os.write(fd, f"\n[{title}] {prompt} ".encode())
            ready, _, _ = select.select([child.child_fd, fd], [], [])
            if child.child_fd in ready:
                return None
            data = os.read(fd, 4096)
            if not data.endswith(b"\n"):
                raise PromptError("Input cancelled or too long")
            return data[:-1].decode()
        finally:
            termios.tcsetattr(fd, termios.TCSAFLUSH, before)
            os.write(fd, b"\n")
    finally:
        os.close(fd)


def desktop(child, title, prompt, secret):
    if secret:
        # The desktop dialog has only its title to identify this prompt.
        if "[sudo" in prompt.lower():
            title += " — sudo"
        elif "passphrase" in prompt.lower():
            title += " — SSH key"
        else:
            title += " — login"
    options = ["--password"] if secret else ["--entry", "--hide-text", "--text=" + html.escape(prompt)]
    with subprocess.Popen(["zenity", "--title=" + title, *options], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as dialog:
        try:
            while True:
                try:
                    answer, _ = dialog.communicate(timeout=0.25)
                    break
                except subprocess.TimeoutExpired:
                    if changed(child):
                        return None
            if dialog.returncode:
                raise PromptError("Desktop prompt cancelled or unavailable")
            return answer.decode().removesuffix("\n")
        finally:
            if dialog.poll() is None:
                dialog.kill()


def reply(child, directory, label, mode, prompt, context, secret):
    event("AUTH", "Password required" if secret else "Manual reply required")
    title = "OctoApate — " + clean(label)
    if not secret:
        prompt = "\n".join([*list(context)[-5:], prompt])
    with (directory / "input.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if changed(child):
            return None
        graphical = (os.getenv("WAYLAND_DISPLAY") or os.getenv("DISPLAY")) and not os.getenv("SSH_CONNECTION")
        if mode == "desktop" or (mode == "auto" and graphical and shutil.which("zenity")):
            answer = desktop(child, title, prompt, secret)
        else:
            # Progress from other hosts must never hide who will receive input.
            active = directory / "active-input"
            active.write_text(clean(label) + "\n", encoding="utf-8")
            try:
                answer = terminal(child, title, prompt)
            finally:
                active.unlink(missing_ok=True)
        if answer is None or changed(child):
            return None
        if not all(c.isprintable() for c in answer):
            raise PromptError("Control characters are not accepted")
        child.sendline(answer)
        return answer


def run(directory, label, mode, verbose, command, alias=None):
    history = deque(maxlen=25)
    redactions = []
    pending = ""
    env = dict(os.environ, SSH_ASKPASS_REQUIRE="never")
    matched = False
    check_error = ""
    if alias:
        env["LC_ALL"] = "C"
    child = pexpect.spawn(command[0], command[1:], env=env, encoding="utf-8",
                          codec_errors="replace", echo=False, use_poll=True)

    def sanitize(line):
        line = clean(line)
        for answer in redactions:
            line = line.replace(answer, "[redacted]")
        return line[:2048]

    def remember(line):
        nonlocal matched, check_error
        text = sanitize(line)
        if alias:
            # An unconfigured name still succeeds with ssh -G. A wildcard
            # matching every host is insufficient without a real mapping.
            if text.startswith("debug1:") and "Applying options for " in text:
                host = text.rsplit("Applying options for ", 1)[1]
                matched |= host.lower() == alias.lower()
            elif text.startswith("hostname "):
                matched |= text[9:].lower() != alias.lower()
            elif text and not text.startswith("debug") and not re.match(r"^[a-z0-9]+ ", text):
                check_error = text
            return
        if text:
            history.append(text)
            if verbose:
                event("OUTPUT", text)

    last_activity = time.monotonic()
    try:
        while True:
            try:
                chunk = child.read_nonblocking(8192, timeout=0.2 if pending else IDLE_NOTICE_SECONDS)
                last_activity = time.monotonic()
            except pexpect.TIMEOUT:
                if time.monotonic() - last_activity >= IDLE_NOTICE_SECONDS:
                    event("WAIT", "No new output for two minutes. Check for an unusual prompt or slow operation.")
                    last_activity = time.monotonic()
                prompt = sanitize(pending)
                raw = clean(pending)
                secret = bool(SECRET.search(raw))
                if secret or QUESTION.search(raw):
                    answer = reply(child, directory, label, mode, prompt, history, secret)
                    if answer and answer.strip() and (secret or len(answer) > 1):
                        # Redact literal echoes before emitting complete lines.
                        redactions.append(answer.strip())
                        redactions.sort(key=len, reverse=True)
                    pending = ""
                continue
            except pexpect.EOF:
                remember(pending)
                break
            lines = re.split(r"[\r\n]+", pending + chunk)
            pending = lines.pop()
            # Do not retain unbounded output from a remote progress display.
            if len(pending) > 65536:
                pending = "[long line omitted]"
            for line in lines:
                remember(line)
    finally:
        child.close(force=True)

    status = child.exitstatus if child.exitstatus is not None else 128 + (child.signalstatus or 1)
    if alias:
        if status:
            reason = check_error or f"SSH exited {status}"
            event("ERROR", f"SSH check failed on {label} for {alias}: {reason}")
        elif not matched:
            event("ERROR", f"SSH alias '{alias}' not configured on {label}")
            return 1
    if status:
        for line in history:
            event("DETAIL", line)
    return status


def interrupted(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    try:
        sys.exit(run(Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4] == "1",
                     sys.argv[6:], sys.argv[5].removeprefix("--alias=") if sys.argv[5] != "--" else None))
    except PromptError as error:
        event("ERROR", str(error))
        sys.exit(1)
    except (OSError, UnicodeError, pexpect.ExceptionPexpect, termios.error):
        # Pexpect exceptions can include the raw terminal buffer.
        event("ERROR", "SSH session or input terminal unavailable")
        sys.exit(1)
