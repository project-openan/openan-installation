#!/usr/bin/env python3
"""Run a command on a pseudo terminal.

usage: pty_run.py [--cwd DIR] [--input FILE] -- COMMAND [ARG...]

The command runs with the pty slave as stdin, stdout and stderr and with that
pty as its controlling terminal, so shell tests such as `[ -t 0 ]` are true and
`read ... < /dev/tty` prompts work. The contents of --input are written to the
terminal, the terminal output is copied to this process' stdout, and the exit
status of the command becomes the exit status of this process.
"""

import argparse
import errno
import fcntl
import os
import pty
import select
import signal
import sys
import termios


def main() -> int:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--cwd", default=None)
    parser.add_argument("--input", default=None)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()

    command = list(args.command)
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        print("pty_run.py: no command given", file=sys.stderr)
        return 2

    payload = b""
    if args.input:
        with open(args.input, "rb") as stream:
            payload = stream.read()

    master, slave = pty.openpty()
    pid = os.fork()
    if pid == 0:
        try:
            os.setsid()
            try:
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            except OSError:
                pass
            os.dup2(slave, 0)
            os.dup2(slave, 1)
            os.dup2(slave, 2)
            if slave > 2:
                os.close(slave)
            os.close(master)
            if args.cwd:
                os.chdir(args.cwd)
            os.execvp(command[0], command)
        except BaseException as exc:  # noqa: BLE001 - the child must never return
            try:
                os.write(2, f"pty_run.py: {exc}\n".encode())
            except OSError:
                pass
            os._exit(127)

    os.close(slave)

    if payload:
        view = memoryview(payload)
        while view:
            try:
                written = os.write(master, view)
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    select.select([], [master], [], 0.1)
                    continue
                break
            view = view[written:]

    status = None
    out = sys.stdout.buffer
    while True:
        try:
            readable, _, _ = select.select([master], [], [], 0.2)
        except InterruptedError:
            continue
        if readable:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                chunk = b""
            if chunk:
                out.write(chunk)
                out.flush()
                continue
        if status is None:
            try:
                waited, raw_status = os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                break
            if waited == pid:
                status = raw_status
        else:
            # The child is gone; drain whatever is still buffered, then stop.
            try:
                readable, _, _ = select.select([master], [], [], 0.2)
            except InterruptedError:
                continue
            if not readable:
                break
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out.write(chunk)
            out.flush()

    if status is None:
        try:
            _, status = os.waitpid(pid, 0)
        except ChildProcessError:
            status = 0

    try:
        os.close(master)
    except OSError:
        pass

    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return os.WEXITSTATUS(status)


if __name__ == "__main__":
    sys.exit(main())
