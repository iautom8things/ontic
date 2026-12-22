"""Signal only the Linux process observed in the session snapshot."""
import errno
import os
import signal
import sys


def reap(pid, start):
    if pid <= 1:
        return
    handle = os.pidfd_open(pid)
    try:
        root = f"/proc/{pid}"
        if os.stat(root).st_uid != os.geteuid():
            return
        with open(root + "/stat", "rb") as stat:
            fields = stat.read().rsplit(b") ", 1)[1].split()
        if int(fields[19]) != start or fields[0] in (b"Z", b"X"):
            return
        signal.pidfd_send_signal(handle, signal.SIGKILL)
        print(pid, flush=True)
    finally:
        os.close(handle)


def main(targets):
    if not hasattr(os, "pidfd_open") or not hasattr(signal, "pidfd_send_signal"):
        return errno.ENOSYS

    failure = 0
    for target in targets:
        try:
            reap(*map(int, target.split(":")))
        except OSError as error:
            if error.errno not in (errno.ESRCH, errno.ENOENT):
                failure = error.errno or errno.EIO
        except (ValueError, IndexError):
            failure = errno.EINVAL
    return failure


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
