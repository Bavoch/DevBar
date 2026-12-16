"""Supervise the foreground development commands of one DevBar project."""
import os
import signal
import subprocess
import sys
import time


def main():
    bootstrap, *entries = sys.argv[1:]
    stopping = False
    processes = []
    # launchd reaps the entire private process group if a managed driver crashes.
    managed = os.environ.get("DEVBAR_DEVELOPMENT") == "1" and os.environ.get("DEVBAR_RUNTIME_GROUP") == str(os.getpgrp())

    def stop(signum, frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        for directory, command, title in zip(*[iter(entries)] * 3):
            if stopping:
                return 0
            child = subprocess.Popen(
                ["/bin/zsh", "-lc", bootstrap, "DevBar", directory, command],
                cwd=directory, env={**os.environ, "DEVBAR_TARGET_DIRECTORY": directory},
                start_new_session=not managed,
            )
            processes.append((child, title))
        while not stopping:
            for child, title in processes:
                code = child.poll()
                if code is not None:
                    print(f"{title} 已退出（{code}）", flush=True)
                    return code if code and code > 0 else 1
            time.sleep(0.1)
        return 0
    finally:
        def signal_groups(signum):
            alive = False
            for child, _ in processes:
                try:
                    if managed:
                        if child.poll() is not None:
                            continue
                        os.kill(child.pid, signum)
                    else:
                        os.killpg(child.pid, signum)
                    alive = True
                except ProcessLookupError:
                    pass
                child.poll()
            return alive

        signal_groups(signal.SIGTERM)
        deadline = time.monotonic() + 2
        while signal_groups(0) and time.monotonic() < deadline:
            time.sleep(0.05)
        signal_groups(signal.SIGKILL)
        for child, _ in processes:
            child.wait()


if __name__ == "__main__":
    sys.exit(main())
