"""Check terminal ownership and Ctrl-C with one disposable foreground child."""

import os
import pty
import select
import signal
import sys
import time

cli = os.path.abspath(sys.argv[1])
pid, terminal = pty.fork()
if pid == 0:
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    os.execv(cli, [cli, "run", "--", "/bin/sh", "-c",
                   'test -t 0 && test -t 1 && echo ready; exec /bin/cat'])

def receive(marker):
    deadline = time.monotonic() + 3
    data = b""
    while marker not in data:
        if not select.select([terminal], [], [], max(0, deadline - time.monotonic()))[0]:
            raise RuntimeError("The child did not answer.")
        block = os.read(terminal, 4096)
        if not block:
            raise RuntimeError("The terminal closed before the child answered.")
        data += block

try:
    receive(b"ready")
    os.write(terminal, b"hello\n")
    receive(b"hello\r\nhello")
    os.write(terminal, b"\x03")
    # Drain terminal echo so Darwin can finish closing the slave.
    while select.select([terminal], [], [], 2)[0] and os.read(terminal, 4096):
        pass
    os.close(terminal)
    terminal = -1
    _, status = os.waitpid(pid, 0)
    assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGINT
    print("The foreground test child received input and exited on Ctrl-C.")
finally:
    if terminal >= 0:
        os.close(terminal)
