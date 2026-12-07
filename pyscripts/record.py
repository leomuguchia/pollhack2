#!/usr/bin/env python3
# record.py — record every request/response during manual voting.
# Rewritten to:
#   - survive a failed vote (403 included) and still save
#   - tag requests with initiator + response Set-Cookie
#   - print a live tail of API calls during the vote, not only after
#   - keep the raw CDP capture for offline diffing against the old recording.json

import json, time, tempfile, base64, threading, sys
from selenium import webdriver
from selenium.webdriver.chrome.options import Options

START_URL = ("https://psara.awardpath.io/vote/public/"
             "730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
             "?view=nominees&pageToken=eop-psara2026&countyCode=001")
OUTFILE = "recording.json"
ORIGIN = "https://psara.awardpath.io"

# Set to True to reproduce a cold first-time visitor. False keeps whatever the
# fresh --user-data-dir gets, which is also "cold" but without the explicit
# CDP clears (useful when you want to diff CDP-cleared vs pristine profile).
EXPLICIT_CLEAR = False

API_MARKERS = ("/api/", "captcha", "challenge", "county-verification",
               "nominee", "credential", "/vote")

# ---------- live tail ----------
class LiveTail(threading.Thread):
    """Poll driver.get_log('performance') every 250ms and print new API calls."""
    daemon = True
    def __init__(self, driver, seen_ids):
        super().__init__()
        self.driver = driver
        self.seen = seen_ids
        self.stop_flag = threading.Event()

    def run(self):
        while not self.stop_flag.is_set():
            try:
                events = [json.loads(e["message"])["message"]
                          for e in self.driver.get_log("performance")]
            except Exception:
                time.sleep(0.5)
                continue
            for m in events:
                method = m.get("method", "")
                if method == "Network.requestWillBeSent":
                    p = m["params"]; r = p["request"]; rid = p["requestId"]
                    url = r.get("url", "")
                    if rid in self.seen or not any(k in url for k in API_MARKERS):
                        continue
                    self.seen.add(rid)
                    print(f"\n  → {r.get('method','?')} {url.replace(ORIGIN,'')}")
                    if r.get("postData"):
                        print(f"      body: {r['postData'][:300]}")
                elif method == "Network.responseReceived":
                    p = m["params"]; rid = p.get("requestId")
                    if rid not in self.seen:
                        continue
                    resp = p.get("response", {}) or {}
                    status = resp.get("status")
                    mime = (resp.get("mimeType") or "").lower()
                    if "json" in mime or status and status >= 400:
                        hdrs = resp.get("headers", {}) or {}
                        set_cookie = hdrs.get("set-cookie")
                        marker = "" if status == 200 else f"  [{status}]"
                        print(f"  ← {status}{marker}  {resp.get('url','').replace(ORIGIN,'')[:90]}")
                        if set_cookie:
                            print(f"      set-cookie: {set_cookie[:200]}")
            time.sleep(0.25)


def harvest(driver):
    """One pass over the CDP log, return list of request dicts (same shape as before)."""
    events = [json.loads(e["message"])["message"] for e in driver.get_log("performance")]
    reqs = {}
    for m in events:
        method = m.get("method", "")
        if method == "Network.requestWillBeSent":
            p = m["params"]; r = p["request"]; rid = p["requestId"]
            init = p.get("initiator", {}) or {}
            reqs[rid] = {
                "requestId": rid,
                "method": r.get("method", ""),
                "url": r.get("url", ""),
                "headers": r.get("headers", {}) or {},
                "postData": r.get("postData"),
                "timestamp": p.get("timestamp", 0),
                "type": p.get("type", ""),
                "initiator_type": init.get("type", ""),
                "initiator_url": (init.get("url") or "")[:200],
                "initiator_stack": (init.get("stack") or {}).get("callFrames", [])[:1],
                "status": None,
                "mimeType": "",
                "resp_headers": {},
                "body": None,
            }
        elif method == "Network.responseReceived":
            p = m["params"]; rid = p.get("requestId")
            if rid in reqs:
                resp = p.get("response", {}) or {}
                reqs[rid]["status"] = resp.get("status")
                reqs[rid]["mimeType"] = resp.get("mimeType") or ""
                reqs[rid]["resp_headers"] = resp.get("headers", {}) or {}
    for rid, info in reqs.items():
        url = info.get("url", "")
        if not any(k in url for k in API_MARKERS):
            continue
        mime = (info.get("mimeType") or "").lower()
        if "json" not in mime and (info.get("status") or 0) < 400:
            continue
        try:
            b = driver.execute_cdp_cmd("Network.getResponseBody", {"requestId": rid})
            body = b.get("body", "") or ""
            if b.get("base64Encoded"):
                body = base64.b64decode(body).decode(errors="replace")
            info["body"] = body[:5000]
        except Exception as e:
            info["body_error"] = str(e)[:100]
    return list(reqs.values())


def summarise(reqs):
    api = [r for r in reqs if any(k in r.get("url", "") for k in API_MARKERS)]
    api.sort(key=lambda r: r.get("timestamp") or 0)
    print("\n" + "=" * 110)
    print(f"API / CAPTCHA CALLS ({len(api)} total, in order)")
    print("=" * 110)
    for i, r in enumerate(api, 1):
        url = (r.get("url") or "").replace(ORIGIN, "")
        if len(url) > 90:
            url = url[:87] + "..."
        print(f"\n[{i}] {r.get('method','?')} {url}")
        print(f"    status={r.get('status')}  type={r.get('type')}  "
              f"initiator={r.get('initiator_type')}  "
              f"from={r.get('initiator_url','')[:60]}")
        if r.get("postData"):
            print(f"    body: {r['postData'][:500]}")
        if r.get("body"):
            print(f"    response: {r['body'][:400]}")
        interesting = {k: v for k, v in (r.get("resp_headers") or {}).items()
                       if k.lower() in ("set-cookie", "cf-ray", "cf-cache-status",
                                        "server", "x-public-vote-device",
                                        "x-csrf-token", "x-request-id",
                                        "idempotency-key")}
        if interesting:
            print(f"    resp headers: {interesting}")


def main():
    profile = tempfile.mkdtemp(prefix="rec-")
    opts = Options()
    opts.add_argument(f"--user-data-dir={profile}")
    opts.add_argument("--window-size=1280,900")
    opts.add_argument("--disable-blink-features=AutomationControlled")
    opts.add_argument("--no-sandbox")
    opts.add_argument("--disable-dev-shm-usage")
    opts.set_capability("goog:loggingPrefs", {"performance": "ALL"})

    driver = webdriver.Chrome(options=opts)
    seen_ids = set()
    tail = LiveTail(driver, seen_ids)

    try:
        driver.execute_cdp_cmd("Network.enable", {})
        driver.execute_cdp_cmd("Network.setCacheDisabled", {"cacheDisabled": True})

        if EXPLICIT_CLEAR:
            driver.get("about:blank")
            try:
                driver.execute_cdp_cmd("Storage.clearDataForOrigin",
                    {"origin": ORIGIN, "storageTypes": "all"})
                driver.execute_cdp_cmd("Network.clearBrowserCookies", {})
                driver.execute_cdp_cmd("Network.clearBrowserCache", {})
            except Exception as e:
                print(f"warning: clear failed: {e}")

        print("=" * 78)
        print("Browser opening — fresh profile, no clears (cold visitor).")
        print("Live tail below: each API call prints as the browser makes it.")
        print("Vote manually, and stop when you hit the 403 / success page.")
        print("Press Enter here when done (or on a failed vote — we still save).")
        print("=" * 78)
        tail.start()

        driver.get(START_URL)
        time.sleep(2)

        input("\nPress Enter when done (or on 403)... ")

        tail.stop_flag.set()
        time.sleep(0.3)

        reqs = harvest(driver)

        # save raw, plus a flattened "api only" file for quick diffing
        with open(OUTFILE, "w") as f:
            json.dump(reqs, f, indent=2)
        api = [r for r in reqs if any(k in r.get("url", "") for k in API_MARKERS)]
        api.sort(key=lambda r: r.get("timestamp") or 0)
        with open("recording.api.json", "w") as f:
            json.dump(api, f, indent=2)

        summarise(reqs)
        print(f"\n{'='*110}")
        print(f"Saved raw:     {OUTFILE}")
        print(f"Saved api only: recording.api.json")
        print(f"Total requests: {len(reqs)}   API calls: {len(api)}")
        print(f"Profile kept at: {profile}")
        print("Diff against old recording.json to find the new step(s).")

    finally:
        try:
            time.sleep(1)
            driver.quit()
        except Exception:
            pass


if __name__ == "__main__":
    main()