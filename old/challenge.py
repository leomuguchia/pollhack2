#!/usr/bin/env python3
"""
One automated vote via headful Selenium + Chromium.
Same Chrome setup as the recorder. Prints phase timings so you can
see exactly how long each step takes.
"""

import json
import sys
import time
import uuid

from selenium import webdriver
from selenium.webdriver.chrome.options import Options
from selenium.webdriver.common.by import By
from selenium.webdriver.support.ui import WebDriverWait
from selenium.webdriver.support import expected_conditions as EC

# ---------------- CONFIG ----------------
PAGE_SLUG   = "eop-psara2026"
COUNTY      = "001"
URL         = f"https://psara.awardpath.io/vote/{PAGE_SLUG}?countyCode={COUNTY}"
WAIT_VERIFY = 90
WAIT_BTN    = 30
SETTLE_S    = 4
OUT_FILE    = "vote_run.json"
# ----------------------------------------


def build_driver():
    opts = Options()
    opts.add_argument("--window-size=1280,900")
    opts.add_argument(f"--user-data-dir=/tmp/psara-vote-{uuid.uuid4()}")
    opts.set_capability("goog:loggingPrefs", {"performance": "ALL"})
    return webdriver.Chrome(options=opts)


def scan_perf(driver):
    for entry in driver.get_log("performance"):
        msg = json.loads(entry["message"])["message"]
        m, p = msg.get("method"), msg.get("params", {})
        if m == "Network.requestWillBeSent":
            req = p["request"]
            yield ("REQ", p["requestId"], req["method"], req["url"],
                   req.get("postData"), None)
        elif m == "Network.responseReceived":
            yield ("RES", p["requestId"], None, p["response"]["url"],
                   None, p["response"]["status"])


def wait_for_verify_post(driver, timeout=WAIT_VERIFY):
    deadline = time.time() + timeout
    pending = {}
    seen = set()
    while time.time() < deadline:
        for kind, rid, method, url, body, status in scan_perf(driver):
            if kind == "REQ" and method == "POST" \
               and url.rstrip("/").endswith("/county-verification"):
                pending[rid] = True
            elif kind == "RES" and rid in pending and rid not in seen:
                seen.add(rid)
                return status, url
        time.sleep(0.3)
    return None, None


def find_vote_button(driver, timeout=WAIT_BTN):
    return WebDriverWait(driver, timeout).until(
        EC.element_to_be_clickable((By.XPATH, "//button[normalize-space()='Vote']"))
    )


def find_confirm_button(driver, timeout=WAIT_BTN):
    return WebDriverWait(driver, timeout).until(
        EC.element_to_be_clickable((By.XPATH, "//button[normalize-space()='Yes, vote']"))
    )


def drain_events(driver):
    out = []
    for kind, rid, method, url, body, status in scan_perf(driver):
        if "/api/" in url or "captcha.ngaosystems.com" in url:
            out.append({"kind": kind, "method": method, "url": url,
                        "body": body, "status": status})
    return out


def main():
    t_start = time.perf_counter()

    def mark(label, t0):
        now = time.perf_counter()
        print(f"  [{label}] {now - t0:6.2f}s  (total {now - t_start:6.2f}s)")
        return now

    print(f"[+] Opening {URL}")
    t = time.perf_counter()
    driver = build_driver()
    t = mark("driver start", t)
    try:
        t = time.perf_counter()
        driver.get(URL)
        t = mark("page load", t)

        print(f"[+] Waiting for POST /county-verification (max {WAIT_VERIFY}s) ...")
        t = time.perf_counter()
        vstatus, vurl = wait_for_verify_post(driver)
        t = mark("verification", t)
        if vstatus is None:
            print("[!] verification POST never completed")
            for e in drain_events(driver): print("   ", e)
            return 2
        print(f"    -> HTTP {vstatus}")
        if vstatus not in (200, 201):
            for e in drain_events(driver): print("   ", e)
            return 2

        time.sleep(1.0)

        print("[+] Clicking Vote ...")
        t = time.perf_counter()
        try:
            btn = find_vote_button(driver)
        except Exception:
            print("[!] Vote button not found")
            for e in drain_events(driver): print("   ", e)
            return 2
        driver.execute_script("arguments[0].scrollIntoView({block:'center'});", btn)
        time.sleep(0.3)
        btn.click()
        t = mark("click Vote", t)

        print("[+] Clicking Yes, vote ...")
        try:
            yes = find_confirm_button(driver)
        except Exception:
            print("[!] Confirm button not found")
            for e in drain_events(driver): print("   ", e)
            return 2
        time.sleep(0.3)
        yes.click()

        t = time.perf_counter()
        print(f"[+] Waiting {SETTLE_S}s for /vote ...")
        time.sleep(SETTLE_S)
        t = mark("settle", t)

        # Drain once, search for both /vote and the whole chain
        events = drain_events(driver)
        vstatus = None
        for e in events:
            if e["kind"] == "RES" and e["url"].rstrip("/").endswith("/vote"):
                vstatus = e["status"]

        if vstatus is None:
            print("[-] no /vote response observed")
            return 2
        print(f"[=] POST /vote -> HTTP {vstatus}")

        with open(OUT_FILE, "w") as f:
            json.dump(events, f, indent=2)
        print(f"[+] wrote {len(events)} events -> {OUT_FILE}")

        total = time.perf_counter() - t_start
        print(f"\n=== TOTAL: {total:.2f}s ===")
        return 0 if vstatus == 201 else 1

    finally:
        try:
            driver.quit()
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())