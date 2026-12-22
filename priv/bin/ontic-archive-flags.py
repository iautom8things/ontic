"""Change only UF_IMMUTABLE, on the Darwin file whose identity Ontic recorded."""
import ctypes
import os
import stat
import sys


def change(path, expected, freeze):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or (info.st_dev, info.st_ino) != expected:
            return 2

        flags = info.st_flags
        if freeze:
            flags |= stat.UF_IMMUTABLE
        else:
            flags &= ~stat.UF_IMMUTABLE

        fchflags = ctypes.CDLL(None, use_errno=True).fchflags
        fchflags.argtypes = (ctypes.c_int, ctypes.c_uint)
        if fchflags(fd, flags) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        return 0
    finally:
        os.close(fd)


if __name__ == "__main__":
    _, action, path, device, inode = sys.argv
    try:
        sys.exit(change(path, (int(device), int(inode)), action == "uchg"))
    except OSError as error:
        print(error.strerror)
        sys.exit(1)
