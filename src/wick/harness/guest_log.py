"""Check the managed Wick guest after a storage test or benchmark."""


def check_guest_log(log):
    # Linux 7.4 kernel/rcu/tree_stall.h reports a stall differently
    # when the CPU that notices it is also the stalled CPU.
    for line in log.splitlines():
        if "rcu:" in line and "detected stall" in line:
            raise RuntimeError(f"Guest RCU stall: {line}")
        if any(marker in line for marker in ("BUG:", "Oops:", "WARNING:", "Kernel panic")):
            raise RuntimeError(f"Guest diagnostic: {line}")
    if "guest powered off" not in log:
        raise RuntimeError("Missing Wick shutdown marker\n" + log[-1500:])
