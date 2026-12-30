#!/usr/bin/python3
"""Bounded input generator. Never accepts a destination or a cleanup path."""

import argparse
import contextlib
import os
import signal
import stat
import sys
import tempfile
import time

MIB = 1024 * 1024
BLOCK = bytes(4096)
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def identity(info):
    return info.st_dev, info.st_ino, info.st_birthtime


class Fixture:
    """All paths are generated components under a private temporary root."""

    def __init__(self, full):
        self.deadline = time.monotonic() + (720 if full else 150)
        self.limit = (512 if full else 2) * MIB
        self.entry_limit = 112000 if full else 1024
        self.entries = {}
        self.written = 0
        self.created = 0
        self.root = tempfile.mkdtemp(prefix="highwater-bench-")
        self.fd = os.open(self.root, DIRECTORY)
        self.root_id = identity(os.fstat(self.fd))

    def check(self, size=0):
        if time.monotonic() >= self.deadline:
            raise TimeoutError("Fixture time limit reached")
        if self.written + size > self.limit or self.created >= self.entry_limit:
            raise ValueError("Fixture size or creation limit reached")
        if self.created % 256 == 0 or size:
            info = os.fstatvfs(self.fd)
            if info.f_bavail * info.f_frsize < 12 * 1024 * MIB + self.limit - self.written:
                raise ValueError("Insufficient free space for fixture and 12 GiB safety margin")

    @contextlib.contextmanager
    def directory(self, path):
        current = os.dup(self.fd)
        try:
            for i, part in enumerate(path):
                child = os.open(part, DIRECTORY, dir_fd=current)
                os.close(current)
                current = child
                if identity(os.fstat(child)) != self.entries[path[:i + 1]][0]:
                    raise ValueError("Directory identity changed")
            yield current
        finally:
            os.close(current)

    def make_dir(self, path):
        self.check()
        with self.directory(path[:-1]) as parent:
            os.mkdir(path[-1], 0o700, dir_fd=parent)
            info = os.stat(path[-1], dir_fd=parent, follow_symlinks=False)
            if not stat.S_ISDIR(info.st_mode):
                raise ValueError("Directory replaced")
            self.entries[path] = (identity(info), True)
            self.created += 1

    def create(self, path, parent, data=b""):
        self.check(len(data))
        fd = os.open(path[-1], os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW,
                     0o600, dir_fd=parent)
        try:
            self.entries[path] = (identity(os.fstat(fd)), False)
            self.created += 1
            if data:
                self.write(fd, data)
        finally:
            os.close(fd)

    def write(self, fd, data):
        self.check(len(data))
        if os.write(fd, data) != len(data):
            raise OSError("Short write")
        self.written += len(data)

    @contextlib.contextmanager
    def log(self, path):
        with self.directory(path[:-1]) as parent:
            fd = os.open(path[-1], os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK,
                         dir_fd=parent)
            try:
                self.verify(path, os.fstat(fd))
                yield fd
            finally:
                os.close(fd)

    def verify(self, path, info):
        expected, directory = self.entries[path]
        if identity(info) != expected or (not directory and info.st_nlink != 1):
            raise ValueError("Entry changed or linked")

    def remove(self, path, parent):
        self.verify(path, os.stat(path[-1], dir_fd=parent, follow_symlinks=False))
        if self.entries[path][1]:
            os.rmdir(path[-1], dir_fd=parent)
        else:
            os.unlink(path[-1], dir_fd=parent)
        del self.entries[path]

    def clean(self):
        # Reverse creation order removes children first. Never recurse through unknown files.
        skipped = 0
        for path in reversed(list(self.entries)):
            try:
                with self.directory(path[:-1]) as parent:
                    self.remove(path, parent)
            except (ValueError, OSError):
                skipped += 1
        os.close(self.fd)
        try:
            if identity(os.lstat(self.root)) != self.root_id:
                raise ValueError("Temporary root replaced")
            os.rmdir(self.root)
        except (ValueError, OSError):
            skipped += 1
        if skipped:
            raise RuntimeError(f"Left changed or nonempty entries intact. Inspect {self.root}")


def wait_until(target):
    delay = target - time.monotonic()
    if delay < -0.5:
        raise TimeoutError("Workload missed a deadline")
    if delay > 0:
        time.sleep(delay)


def announce(fixture, args):
    print(f"fixture={fixture.root} prepare_s={args.prepare} hold_s={args.hold}", flush=True)
    time.sleep(args.prepare)
    fixture.check()


def run(f, args):
    full = args.full
    if args.mode == "index":
        projects, directories, files = (10, 1000, 10) if full else (2, 4, 4)
        for i in range(projects):
            project = (f"project-{i}",)
            f.make_dir(project)
            for j in range(directories):
                directory = project + (f"dir-{j}",)
                f.make_dir(directory)
                with f.directory(directory) as parent:
                    for k in range(files):
                        f.create(directory + (f"file-{k}",), parent, b"x")
        print(f"projects={projects} directories={projects*directories} files={projects*directories*files}")
        announce(f, args)
        return

    if args.mode == "wide":
        f.make_dir(("wide",))
        with f.directory(("wide",)) as parent:
            for i in range(100000 if full else 64):
                f.create(("wide", f"entry-{i}"), parent)

    f.make_dir(("project",))
    if args.mode == "churn":
        announce(f, args)
        operations, rate = (12000, 100) if full else (40, 20)
        with f.directory(("project",)) as parent:
            start = time.monotonic()
            for i in range(operations):
                wait_until(start + i / rate)
                path = ("project", f"product-{i // 2}")
                if i % 2:
                    f.remove(path, parent)
                else:
                    f.create(path, parent, b"x")
            wait_until(start + operations / rate)
        print(f"operations={operations} elapsed_s={time.monotonic()-start:.4f} final_bytes=0")
        return

    f.make_dir(("project", "clean"))
    with f.directory(("project", "clean")) as parent:
        f.create(("project", "clean", "constant"), parent, b"x")
    f.make_dir(("project", "logs"))
    path = ("project", "logs", "build.log")
    with f.directory(path[:-1]) as parent:
        f.create(path, parent, BLOCK)
    continuous = args.mode != "append-close"
    # Whole MiB increments stay distinguishable in the UI for all 300 full-size appends.
    block = bytes(MIB) if full and args.mode.startswith("append-") else BLOCK
    with contextlib.ExitStack() as stack:
        held = stack.enter_context(f.log(path)) if continuous and not args.open_after_watch else None
        announce(f, args)
        if args.open_after_watch:
            held = stack.enter_context(f.log(path))
        steps = (60 if args.mode == "wide" else 300) if full else 3
        if args.mode == "smoke":
            steps = 1
        start = time.monotonic()
        for i in range(steps):
            wait_until(start + i)
            with (contextlib.nullcontext(held) if continuous else f.log(path)) as fd:
                f.verify(path, os.fstat(fd))
                f.write(fd, block)
                when = time.time_ns()
                size = os.fstat(fd).st_blocks * 512
            print(f"append={i+1} unix_ns={when} allocated_bytes={size}", flush=True)
        wait_until(start + steps)
        if args.mode == "smoke":
            time.sleep(7)
            f.verify(path, os.fstat(held))
            os.ftruncate(held, 0)
            print(f"truncate unix_ns={time.time_ns()} allocated_bytes={os.fstat(held).st_blocks*512}")


def replay(full):
    # Stream virtual directory entries to a replay consumer. No large tree or in-memory list.
    count = 1000000 if full else 64
    if full and sys.stdout.isatty():
        raise ValueError("Pipe the large replay to a consumer")
    for index in range(count):
        print(f"{index % 10}\tdir-{index // 1000}\tfile-{index}\t4096")


def bounded_seconds(value):
    result = int(value)
    if not 0 <= result <= 120:
        raise argparse.ArgumentTypeError("Choose 0 through 120 seconds")
    return result


def interrupt(_signal, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("mode", nargs="?", default="smoke",
                        choices=["smoke", "index", "wide", "append-open", "append-close", "churn", "replay"])
    parser.add_argument("--full", action="store_true", help="opt in to the full workload")
    parser.add_argument("--open-after-watch", action="store_true",
                        help="open the continuous descriptor after preparation")
    parser.add_argument("--prepare", type=bounded_seconds, default=0, help="pause after setup in seconds")
    parser.add_argument("--hold", type=bounded_seconds, default=0, help="pause before cleanup in seconds")
    args = parser.parse_args()
    if args.open_after_watch and args.mode != "append-open":
        parser.error("--open-after-watch requires append-open")
    if not args.full and args.prepare + args.hold > 120:
        parser.error("Combined pauses are limited to 120 seconds for small runs")
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGALRM, interrupt)
    if args.mode == "replay":
        signal.alarm(60)
        replay(args.full)
        return
    fixture = Fixture(args.full)
    try:
        signal.alarm(720 if args.full else 150)
        run(fixture, args)
        print(f"created={fixture.created} payload_bytes={fixture.written} hold_s={args.hold}", flush=True)
        time.sleep(args.hold)
    finally:
        signal.alarm(0)
        fixture.clean()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, RuntimeError, OSError, KeyboardInterrupt) as error:
        sys.exit(str(error) or "Workload interrupted")
