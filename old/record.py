import json
import time
from selenium import webdriver
from selenium.webdriver.chrome.options import Options

URL = "https://psara.awardpath.io/vote/eop-psara2026?countyCode=001"
OUT_FILE = "recording.json"

opts = Options()
opts.add_argument("--window-size=1280,900")
opts.set_capability("goog:loggingPrefs", {"performance": "ALL"})

driver = webdriver.Chrome(options=opts)
events = []
reqs = {}


def flush_events():
    # 1. Grab any clicks recorded in the page since last check
    clicks = driver.execute_script("""
        const c = window.__clicks || [];
        window.__clicks = [];
        return c;
    """) or []

    for c in clicks:
        print(f"\n[CLICK] <{c['tag']}> {c['text']!r}")
        events.append({"type": "click", **c})

    # 2. Grab any /api/ network requests and responses
    for entry in driver.get_log("performance"):
        msg = json.loads(entry["message"])["message"]
        method = msg.get("method")
        params = msg.get("params", {})

        if method == "Network.requestWillBeSent":
            req = params["request"]
            if "/api/" in req["url"]:
                reqs[params["requestId"]] = {
                    "type": "api",
                    "method": req["method"],
                    "url": req["url"],
                    "body": req.get("postData"),
                    "status": None,
                }

        elif method == "Network.responseReceived":
            rid = params["requestId"]
            if rid in reqs:
                reqs[rid]["status"] = params["response"]["status"]
                item = reqs.pop(rid)
                print(f"  [API] {item['method']} {item['url']} -> {item['status']}")
                if item["body"]:
                    print(f"        body: {item['body']}")
                events.append(item)


def attach_click_hook():
    driver.execute_script("""
        if (!window.__clicks) {
            window.__clicks = [];
            document.addEventListener('click', (e) => {
                const el = e.target.closest('button, a, li, [role="button"]') || e.target;
                window.__clicks.push({
                    tag: el.tagName.toLowerCase(),
                    text: (el.innerText || '').trim().replace(/\\s+/g, ' ').slice(0, 80)
                });
            }, true);
        }
    """)


try:
    print(f"Opening {URL} ...")
    driver.get(URL)
    attach_click_hook()

    print("Recording clicks and /api/ calls. Click around in Chrome; press Ctrl+C here to save & quit.\n")
    while True:
        attach_click_hook()
        flush_events()
        time.sleep(0.4)

except KeyboardInterrupt:
    print("\nStopping...")
finally:
    try:
        flush_events()
        driver.quit()
    except Exception:
        pass

    with open(OUT_FILE, "w", encoding="utf-8") as f:
        json.dump(events, f, indent=2)
    print(f"Saved {len(events)} events to {OUT_FILE}")