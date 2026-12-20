import json
import os
from datetime import datetime, timezone


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def emit(event, **fields):
    print(json.dumps(dict(event=event, timestamp=utc_now(), pid=os.getpid(),
                          **fields), separators=(",", ":")), flush=True)
