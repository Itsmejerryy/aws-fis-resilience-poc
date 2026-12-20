import time


class SimulatedDatabaseError(Exception):
    pass


def processing_delay(reader, control):
    """No DB/Redis resource is held. Disable/expiry interrupts the wait."""
    started = time.monotonic()
    deadline = started + control.delay_ms / 1000
    interrupted = False
    while True:
        if not reader.same_active(control):
            interrupted = True
            break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(0.05, remaining))
    return round((time.monotonic() - started) * 1000, 3), interrupted
