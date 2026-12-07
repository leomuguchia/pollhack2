#!/usr/bin/env python3
# record_flow.py — record a real browser's vote flow, optionally pinned to origin.
# Usage:
#   python3 record_flow.py --mode origin    # MAP domain -> 66.96.83.3 (bypass CF)
#   python3 record_flow.py --mode normal    # normal DNS, goes through Cloudflare
import argparse, json, time, tempfile
from selenium import webdriver
from selenium.webdriver.chrome.options import Options

ORIGIN_IP = "66.96.83.3"
AWARD_ID  = "730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
COUNTY    = "006"
START_URL = f"https://psara.awardpath.io/vote/public/{AWARD_ID}?view=nominees&pageToken=eop-psara2026&countyCode={COUNTY}"

def build_driver(mode: str):
    profile = tempfile.mkdtemp(prefix=f"rec-{mode}-")
    o = Options()
    o.add_argument(f"--user-data-dir={profile}")
    o.add_argument("--window-size=1280,900")
    o.add_argument("--disable-blink-features=AutomationControlled")
    o.add_experimental_option("excludeSwitches", ["enable-automation"])
    o.add_experimental_option("useAutomationExtension", False)
    if mode == "origin":
        o.add_argument(f"--host-resolver-rules=MAP psara.awardpath.io {ORIGIN_IP}")
    o.set_capability("goog:loggingPrefs", {"performance": "ALL"})
    return webdriver.Chrome(options=o)

def drain(driver):
    return [json.loads(e["message"])["message"] for e in driver.get_log("performance")]

def collect(driver):
    events = drain(driver)
    reqs = {}          # requestId -> record
    extra_req = {}     # requestId -> extra request headers (incl Cookie)
    extra_resp = {}    # requestId -> extra response headers (incl Set-Cookie)
    bodies = {}        # requestId -> response body

    for m in events:
        meth = m.get("method", "")
        p = m.get("params", {})
        if meth == "Network.requestWillBeSent":
            r = p["request"]
            reqs[p["requestId"]] = {
                "requestId": p["requestId"],
                "timestamp": p.get("timestamp"),
                "method": r.get("method"),
                "url": r.get("url"),
                "headers": r.get("headers") or {},
                "postData": r.get("postData"),
                "status": None,
                "cookie": None,
                "set_cookie": None,
                "response_body": None,
            }
        elif meth == "Network.requestWillBeSentExtraInfo":
            extra_req[p["requestId"]] = p.get("headers", {})
        elif meth == "Network.responseReceivedExtraInfo":
            extra_resp[p["requestId"]] = p.get("headers", {})
        elif meth == "Network.responseReceived":
            rid = p["requestId"]
            if rid in reqs:
                reqs[rid]["status"] = p["response"].get("status")
                # stash body fetch for later
                reqs[rid]["_has_body"] = True
        elif meth == "Network.loadingFinished":
            rid = p["requestId"]
            if rid in reqs and reqs[rid].get("_has_body"):
                try:
                    body = driver.execute_cdp_cmd("Network.getResponseBody", {"requestId": rid})
                    reqs[rid]["response_body"] = body.get("body")
                except Exception:
                    pass

    # merge extra headers (case-insensitive)
    def ci_get(d, name):
        for k, v in (d or {}).items():
            if k.lower() == name:
                return v
        return None

    for rid, r in reqs.items():
        r["cookie"]    = ci_get(extra_req.get(rid), "cookie")
        r["set_cookie"]= ci_get(extra_resp.get(rid), "set-cookie")

    out = [r for r in reqs.values() if r["url"]]
    out.sort(key=lambda r: r.get("timestamp") or 0)
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["origin", "normal"], default="origin")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    outfile = args.out or f"recording_{args.mode}.json"

    driver = build_driver(args.mode)
    try:
        driver.execute_cdp_cmd("Page.addScriptToEvaluateOnNewDocument", {
            "source": "Object.defineProperty(navigator,'webdriver',{get:()=>undefined})"
        })
        driver.execute_cdp_cmd("Network.enable", {})
        driver.execute_cdp_cmd("Network.setCacheDisabled", {"cacheDisabled": True})

        print("=" * 70)
        print(f"MODE={args.mode}  target={'origin '+ORIGIN_IP if args.mode=='origin' else 'normal DNS (Cloudflare)'}")
        print("=" * 70)
        print("1. Vote manually for Ummi.\n2. Solve any ALTCHA challenge.\n3. Press Enter here when the vote result is visible.")
        driver.get(START_URL)
        time.sleep(3)
        input("Press Enter when done... ")

        recs = collect(driver)
        with open(outfile, "w") as f:
            json.dump(recs, f, indent=2)

        api = [r for r in recs if "/api/" in r["url"]]
        print("\n" + "=" * 110)
        print(f"API CALLS ({len(api)} total)  ->  {outfile}")
        print("=" * 110)
        for i, r in enumerate(api, 1):
            url = r["url"].replace("https://psara.awardpath.io", "")
            print(f"\n[{i}] {r['method']} {url}   ->  {r['status']}")
            if r.get("cookie"):
                print(f"    Cookie: {r['cookie'][:200]}")
            if r.get("set_cookie"):
                print(f"    Set-Cookie: {r['set_cookie'][:300]}")
            if r.get("postData"):
                print(f"    body: {r['postData'][:300]}")
            if r.get("response_body"):
                print(f"    resp: {r['response_body'][:300]}")
    finally:
        try: time.sleep(1); driver.quit()
        except Exception: pass

if __name__ == "__main__":
    main()