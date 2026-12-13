"""Independent fixture writer. The only reply is an edit completion time."""

import os
from pathlib import Path
import shutil
import sys
import time


def save(package, index, data):
    tmp = package / ".saving"
    tmp.write_bytes(data)
    tmp.replace(package / f"part{index}")


def edit(root, step):
    if step <= 16:
        case = (step - 1) % 4
        group = (6, 0, 4, 7)[case]
        package = root / f"pkg{group}"
        if case == 3:
            save(package, 11, bytes([step]) * 65536)
        elif case == 1:
            save(package, 0, bytes([step]) + bytes(127))
        else:
            path = package / "part0"
            stamp = path.stat()
            with path.open("r+b", buffering=0) as out:
                if case == 2:
                    for value in range(32):
                        os.pwrite(out.fileno(), bytes([value]), 0)
                os.pwrite(out.fileno(), bytes([step]), 0)
            os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    elif step == 17:
        save(root / "pkg0", 0, bytes([step]) * 128)
    elif step == 18:
        new = root / "next"
        shutil.copytree(root / "pkg2", new)
        save(new, 2, bytes([step]) * 128)
        (root / "pkg2").rename(root / "previous")
        new.rename(root / "pkg2")
    elif step == 19:
        save(root / "pkg2", 1, bytes([step]) * 128)
    elif step == 20:
        for group in range(5):
            save(root / f"pkg{group}", 1, bytes([step]) * 128)
    elif step == 21:
        root.rename(root.with_name("displaced"))
        root.mkdir()
        (root / "sentinel").write_bytes(b"untouched")
    else:
        raise ValueError(step)


if __name__ == "__main__":
    for number in range(1, 22):
        if sys.stdin.readline() != "edit\n":
            break
        edit(Path(sys.argv[1]), number)
        print(time.clock_gettime_ns(time.CLOCK_UPTIME_RAW), flush=True)
