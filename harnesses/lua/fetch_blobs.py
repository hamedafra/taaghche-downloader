#!/usr/bin/env python3
"""fetch_blobs — dump `indexData` for a few books so the Lua side can decrypt
real containers without the network.

    python3 fetch_blobs.py 21447 14771 349422

Writes `/tmp/tqblob_<id>.txt` (the 152-char blob) for each.  Reuses the session
`tq_pull.py` caches at `~/.tq_session_<contact>` so we do not trip the login
rate limit.

The containers themselves are the ones already pulled off the phone under
`harnesses/android/{backup_21447,phonebooks,phonebooks3}`.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "android"))

from tq_pull import API, ORDER_PATH, call, indexdata_of  # noqa: E402

CONTACT = os.environ.get("TQ_CONTACT")
if not CONTACT:
    sys.exit("TQ_CONTACT is your Taaghche contact (phone or email)")
SESSION = os.path.expanduser("~/.tq_session_%s" % CONTACT)


def main():
    ids = [int(x) for x in sys.argv[1:]] or [21447, 14771, 349422]
    sess = open(SESSION).read().strip()
    print(f"session: {len(sess)} chars ({CONTACT})")
    for bid in ids:
        body = {"bookId": bid, "foreign": False, "fromHiddenShelf": False,
                "refId": "Library", "suppressIab": False, "themeId": 2, "type": 2,
                "session": ""}
        st, b = call(API + ORDER_PATH, body, sess)
        order = __import__("json").loads(b)
        idx = indexdata_of(order)
        if not idx:
            print(f"  {bid}: order {st} type={order.get('type')} — **no indexData**")
            continue
        path = f"/tmp/tqblob_{bid}.txt"
        with open(path, "w") as f:
            f.write(idx)
        print(f"  {bid}: type={order.get('type')} key={order.get('key')!r} "
              f"indexData {len(idx)} chars -> {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())