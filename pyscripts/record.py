#!/usr/bin/env python3
# record.py — record every request/response during manual voting.

import json, time, tempfile, base64
from selenium import webdriver
from selenium.webdriver.chrome.options import Options

START_URL = "https://psara.awardpath.io/vote/public/730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d?view=nominees&pageToken=eop-psara2026&countyCode=001"
OUTFILE = "recording.json"
ORIGIN = "https://psara.awardpath.io"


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

    try:
        driver.execute_cdp_cmd("Network.enable", {})
        driver.execute_cdp_cmd("Network.setCacheDisabled", {"cacheDisabled": True})

        # explicitly clear state before navigating
        driver.get("about:blank")
        try:
            driver.execute_cdp_cmd("Storage.clearDataForOrigin",
                {"origin": ORIGIN, "storageTypes": "all"})
            driver.execute_cdp_cmd("Network.clearBrowserCookies", {})
            driver.execute_cdp_cmd("Network.clearBrowserCache", {})
        except Exception as e:
            print(f"warning: clear failed: {e}")

        driver.get(START_URL)
        time.sleep(2)

        print("=" * 70)
        print("Browser open — clean profile, cleared site data.")
        print("Vote manually — full flow.")
        print("When you see the success page, press Enter here.")
        print("=" * 70)
        input("Press Enter when done... ")

        events = [json.loads(e["message"])["message"] for e in driver.get_log("performance")]

        reqs = {}
        for m in events:
            method = m.get("method", "")
            if method == "Network.requestWillBeSent":
                p = m["params"]
                r = p["request"]
                reqs[p["requestId"]] = {
                    "requestId": p["requestId"],
                    "method": r.get("method", ""),
                    "url": r.get("url", ""),
                    "headers": r.get("headers", {}) or {},
                    "postData": r.get("postData"),
                    "timestamp": p.get("timestamp", 0),
                    "type": p.get("type", ""),
                    "status": None,
                    "mimeType": "",
                    "body": None,
                }
            elif method == "Network.responseReceived":
                p = m["params"]
                rid = p.get("requestId")
                if rid in reqs:
                    resp = p.get("response", {}) or {}
                    reqs[rid]["status"] = resp.get("status")
                    reqs[rid]["mimeType"] = resp.get("mimeType") or ""

        for rid, info in reqs.items():
            url = info.get("url", "")
            if "/api/" not in url and "captcha" not in url:
                continue
            mime = (info.get("mimeType") or "").lower()
            if "json" not in mime:
                continue
            try:
                b = driver.execute_cdp_cmd("Network.getResponseBody", {"requestId": rid})
                body = b.get("body", "") or ""
                if b.get("base64Encoded"):
                    body = base64.b64decode(body).decode(errors="replace")
                info["body"] = body[:5000]
            except Exception as e:
                info["body_error"] = str(e)[:100]

        out = list(reqs.values())
        with open(OUTFILE, "w") as f:
            json.dump(out, f, indent=2)

        api = [r for r in out if "/api/" in r.get("url", "") or "captcha" in r.get("url", "")]
        api.sort(key=lambda r: r.get("timestamp") or 0)

        print("\n" + "=" * 100)
        print(f"API / CAPTCHA CALLS ({len(api)} total, in order)")
        print("=" * 100)

        for i, r in enumerate(api, 1):
            url = (r.get("url") or "").replace(ORIGIN, "")
            if len(url) > 85:
                url = url[:82] + "..."
            print(f"\n[{i}] {r.get('method','?')} {url}")
            print(f"    status={r.get('status')}  type={r.get('type')}")
            if r.get("postData"):
                print(f"    body: {r['postData'][:500]}")
            if r.get("body"):
                print(f"    response: {r['body'][:300]}")
            headers = r.get("headers") or {}
            interesting = {k: v for k, v in headers.items()
                           if k.lower() in ("idempotency-key", "content-type", "cookie",
                                            "authorization", "x-public-vote-device",
                                            "x-csrf-token", "x-request-id")}
            if interesting:
                print(f"    headers: {interesting}")

        print(f"\n{'='*100}")
        print(f"Saved: {OUTFILE}")
        print(f"Total requests: {len(out)}")
        print(f"API calls: {len(api)}")

    finally:
        try:
            time.sleep(1)
            driver.quit()
        except Exception:
            pass


if __name__ == "__main__":
    main()