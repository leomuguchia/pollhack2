#!/usr/bin/env python3
"""
browser_single.py — ONE full browser (non-headless) vote via origin IP.
Same anti-detection as browser_scale.py, but one worker, one flow.

Usage:
  DISPLAY=:99 python3 browser_single.py
  DISPLAY=:99 python3 browser_single.py --proxy "http://user:pass@host:port"
  DISPLAY=:99 python3 browser_single.py --county 009

Requires Xvfb running on :99 (or set DISPLAY to any virtual display).
"""
import argparse, json, random, sys, time, uuid
from pathlib import Path

AWARD_ID = "730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
ORIGIN_IP = "66.96.83.3"
RECIPIENT = "ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36")
CHROME_MAJOR = "156"

ap = argparse.ArgumentParser()
ap.add_argument("--county", default="006")
ap.add_argument("--proxy", default="")
ap.add_argument("--outdir", default=f"/tmp/single-{int(time.time())}")
args = ap.parse_args()
OUT = Path(args.outdir); OUT.mkdir(parents=True, exist_ok=True)

from selenium import webdriver
from selenium.webdriver.chrome.options import Options

opts = Options()
# NOT headless — real browser on Xvfb
opts.add_argument("--no-sandbox")
opts.add_argument("--disable-dev-shm-usage")
opts.add_argument("--window-size=1920,1080")
opts.add_argument("--lang=en-US,en")
opts.add_argument("--disable-blink-features=AutomationControlled")
opts.add_experimental_option("excludeSwitches", ["enable-automation"])
opts.add_experimental_option("useAutomationExtension", False)
opts.add_argument(f"--host-resolver-rules=MAP psara.awardpath.io {ORIGIN_IP}")
if args.proxy:
    p = args.proxy
    if p.startswith(("socks5h://", "socks5://")):
        opts.add_argument(f"--proxy-server=socks5://{p.split('://',1)[1]}")
    else:
        opts.add_argument(f"--proxy-server={p if '://' in p else 'http://'+p}")

driver = webdriver.Chrome(options=opts)
driver.execute_cdp_cmd("Page.addScriptToEvaluateOnNewDocument", {"source": r"""
Object.defineProperty(navigator, 'webdriver', {get: () => undefined});
Object.defineProperty(navigator, 'languages', {get: () => ['en-US','en']});
Object.defineProperty(navigator, 'plugins', {get: () => [1,2,3,4,5]});
Object.defineProperty(navigator, 'deviceMemory', {get: () => 8});
if (!window.chrome) window.chrome = {};
"""})
driver.execute_cdp_cmd("Network.enable", {})
driver.execute_cdp_cmd("Network.setUserAgentOverride", {
    "userAgent": UA,
    "acceptLanguage": "en-US,en;q=0.9",
    "platform": "Linux x86_64",
    "userAgentMetadata": {
        "brands": [{"brand":"Google Chrome","version":CHROME_MAJOR},
                   {"brand":"Chromium","version":CHROME_MAJOR},
                   {"brand":"Not_A Brand","version":"24"}],
        "fullVersionList": [{"brand":"Google Chrome","version":f"{CHROME_MAJOR}.0.0.0"},
                            {"brand":"Chromium","version":f"{CHROME_MAJOR}.0.0.0"},
                            {"brand":"Not_A Brand","version":"24.0.0.0"}],
        "fullVersion": f"{CHROME_MAJOR}.0.0.0", "platform": "Linux",
        "platformVersion": "6.5.0", "architecture": "x86", "model": "", "mobile": False,
    },
})

def page_fetch(method, url, body=None, extra_headers=None):
    body_str = json.dumps(body) if body is not None else None
    driver.execute_script("""
        window.__pf_result = null;
        const [url, method, bodyStr, extraHeaders] = arguments;
        const opts = {
            method: method, credentials: 'include',
            headers: Object.assign({
                'Accept': 'application/json, text/plain, */*',
                'Referer': 'https://psara.awardpath.io/',
                'Sec-Fetch-Dest': 'empty', 'Sec-Fetch-Mode': 'cors',
                'Sec-Fetch-Site': 'same-origin',
            }, extraHeaders || {})
        };
        if (bodyStr) { opts.headers['Content-Type'] = 'application/json'; opts.body = bodyStr; }
        fetch(url, opts)
            .then(r => r.text().then(t => { window.__pf_result = {status: r.status, body: t}; }))
            .catch(e => { window.__pf_result = {status: 0, body: String(e)}; });
    """, url, method, body_str, extra_headers or {})
    deadline = time.time() + 120
    while time.time() < deadline:
        res = driver.execute_script("return window.__pf_result;")
        if res is not None:
            return int(res.get("status", 0)), (res.get("body") or "")
        time.sleep(0.1)
    return 0, "fetch_timeout"

try:
    t0 = time.time()
    page_url = (f"https://psara.awardpath.io/vote/public/{AWARD_ID}"
                f"?view=nominees&pageToken=eop-psara2026&countyCode={args.county}")
    print(f"[*] proxy={args.proxy or 'none'}  county={args.county}")
    print(f"[*] navigating to {page_url}")
    driver.get(page_url)
    time.sleep(random.uniform(2.0, 4.0))

    sig = driver.execute_script(r"""
    return {url: window.location.href, title: document.title, cookies: document.cookie,
            ua: navigator.userAgent, webdriver: navigator.webdriver,
            webgl: (function(){try{const c=document.createElement('canvas').getContext('webgl');return c?c.getParameter(c.VENDOR):null}catch(e){return null}})(),
            };""")
    print(f"[*] signals: {json.dumps(sig, indent=2)}")

    device_id = str(uuid.uuid4())

    print(f"\n[*] POST /visit")
    s, b = page_fetch("POST", "https://psara.awardpath.io/api/awards/pages/public/eop-psara2026/visit",
                      {"deviceId": device_id})
    print(f"    -> {s}  {b[:120]}")

    print(f"\n[*] GET /challenge")
    s, b = page_fetch("GET",
        f"https://psara.awardpath.io/api/awards/public/county-verification/challenge?countyCode={args.county}")
    print(f"    -> {s}  {b[:120]}")

    print(f"\n[*] POST /credential")
    s, b = page_fetch("POST",
        f"https://psara.awardpath.io/api/awards/public/{AWARD_ID}/credential",
        {"deviceId": device_id})
    print(f"    -> {s}  {b[:160]}")
    cred = ""
    try: cred = json.loads(b).get("credential", "")
    except Exception: pass

    print(f"\n[*] POST /nominee-view")
    s, b = page_fetch("POST",
        f"https://psara.awardpath.io/api/awards/public/{AWARD_ID}/nominee-view",
        {"credential": cred})
    print(f"    -> {s}  {b[:120]}")

    print(f"\n[*] POST /vote")
    idem = str(uuid.uuid4())
    s, b = page_fetch("POST",
        f"https://psara.awardpath.io/api/awards/public/{AWARD_ID}/vote",
        {"recipientId": RECIPIENT, "deviceId": cred, "countyCode": args.county},
        extra_headers={"Idempotency-Key": idem})
    print(f"    -> {s}  {b[:300]}")

    print(f"\n[*] total: {time.time()-t0:.1f}s")
    (OUT/"signals.json").write_text(json.dumps(sig, indent=2))
    (OUT/"vote.json").write_text(b)
    print(f"[*] outputs in {OUT}")
finally:
    try: driver.quit()
    except: pass