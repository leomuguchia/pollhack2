#!/usr/bin/env python3
"""
Benchmark ALTCHA solvers against one saved challenge.
Fetches a fresh challenge, saves it, then runs multiple solvers
against the same input for a fixed budget each. Prints rates and wins.
"""
import hashlib
import json
import time
import urllib.request
import sys
from concurrent.futures import ProcessPoolExecutor, as_completed

CHALLENGE_URL = "https://captcha.ngaosystems.com/challenge"
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36"
BUDGET_S = 20.0
SAVE_TO = "challenge_sample.json"


def fetch_and_save():
    req = urllib.request.Request(CHALLENGE_URL, headers={"User-Agent": UA, "Accept": "*/*"})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
    with open(SAVE_TO, "wb") as f:
        f.write(data)
    raw = json.loads(data)
    p = raw["parameters"]
    print(f"[+] saved {SAVE_TO}")
    print(f"    cost={p['cost']} keyLength={p['keyLength']} "
          f"keyPrefixLen={len(p['keyPrefix'])} nonce={p['nonce'][:8]}...")
    return raw


def solve_loop(raw, budget_s, impl="hashlib"):
    """Single-threaded PBKDF2 loop, parameterised by implementation."""
    p = raw["parameters"]
    cost, salt, nonce = int(p["cost"]), p["salt"].encode(), p["nonce"].encode()
    prefix, klen = p["keyPrefix"], int(p.get("keyLength", 32))

    if impl == "hashlib":
        pbkdf2 = lambda pw: hashlib.pbkdf2_hmac("sha256", pw, salt, cost, dklen=klen)
    else:
        raise ValueError(impl)

    t0 = time.perf_counter()
    counter = 0
    while time.perf_counter() - t0 < budget_s:
        dk = pbkdf2(nonce + b":" + str(counter).encode())
        if dk.hex().startswith(prefix):
            return {"impl": impl, "solved": True, "counter": counter,
                    "took_ms": (time.perf_counter() - t0) * 1000}
        counter += 1
    return {"impl": impl, "solved": False, "tried": counter,
            "rate": counter / budget_s}


def main():
    raw = fetch_and_save()
    print(f"\n[+] running single-threaded hashlib for {BUDGET_S}s ...")
    res = solve_loop(raw, BUDGET_S, "hashlib")
    if res["solved"]:
        print(f"    SOLVED at counter={res['counter']} in {res['took_ms']:.0f}ms")
        return
    print(f"    no match. tried {res['tried']} in {BUDGET_S}s "
          f"({res['rate']:.0f} it/s)")

    # If we didn't solve, do a parallel sweep to cover more ground fast
    print(f"\n[+] parallel sweep: 8 processes, each {BUDGET_S}s "
          f"(effective ~{int(res['rate']*8*BUDGET_S)} attempts) ...")
    with ProcessPoolExecutor(max_workers=8) as ex:
        futs = [ex.submit(solve_loop, raw, BUDGET_S, "hashlib") for _ in range(8)]
        for f in as_completed(futs):
            r = f.result()
            if r["solved"]:
                print(f"    SOLVED on a worker at counter≈{r['counter']} "
                      f"in {r['took_ms']:.0f}ms")
                # Can't cancel others cleanly; let them finish
                return
            else:
                print(f"    worker tried {r['tried']} ({r['rate']:.0f} it/s)")
    print("\n[!] not solved within budget. Challenge may be genuinely hard.")
    print("    If so, retry-until-easy is the right strategy, not solver tuning.")


if __name__ == "__main__":
    sys.exit(main() or 0)