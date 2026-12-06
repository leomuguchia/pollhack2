#!/usr/bin/env python3
"""
One automated vote via headless Chrome.
Mirrors the browser flow recorded earlier:
  /visit -> captcha solve -> /county-verification -> /credential
  -> /nominee-view -> /vote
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
PAGE_SLUG     = "eop-psara2026"
COUNTY        = "001"
URL           = f"https://psara.awardpath.io/vote/{PAGE_SLUG}?countyCode={COUNTY}"
HEADLESS      = True
WAIT_VERIFY_S = 90
WAIT_BTN_S    = 30
SETTLE_S      = 3
DEBUG_DIR     = "/tmp/psara-debug"
# ----------------------------------------


def build_driver():
    opts = Options()
    opts.add_argument(f"--user-data-dir=/tmp/psara-vote-{uuid.uuid4()}")
    opts.add_argument("--window-size=1280,900")
    opts.add_argument("--no-first-run")
    opts.add_argument("--no-default-browser-check")
    opts.add_argument("--no-sandbox")
    opts.add_argument("--disable-dev-shm-usage")
    opts.add_argument("--disable-blink-features=AutomationControlled")
    opts.add_argument(
        "--user-agent=Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
        "(KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36"
    )
    if HEADLESS:
        opts.add_argument("--headless=new")
        opts.add_argument("--disable-gpu")
    opts.add_experimental_option("excludeSwitches", ["enable-automation"])
    opts.add_experimental_option("useAutomationExtension", False)
    opts.set_capability("goog:loggingPrefs", {"performance": "ALL"})
    driver = webdriver.Chrome(options=opts)

    # Hide navigator.webdriver BEFORE any page script runs
    driver.execute_cdp_cmd(
        "Page.addScriptToEvaluateOnNewDocument",
        {"source": "Object.defineProperty(navigator,'webdriver',{get:()=>undefined});"},
    )
    return driver


def scan_perf(driver):
    """Yield (method, url, status) for every network event in the log."""
    for entry in driver.get_log("performance"):
        msg = json.loads(entry["message"])["message"]
        m = msg.get("method")
        if m == "Network.requestWillBeSent":
            req = msg["params"]["request"]
            yield ("REQ", req["method"], req["url"], None, msg["params"]["requestId"])
        elif m == "Network.responseReceived":
            p = msg["params"]
            yield ("RES", None, p["response"]["url"], p["response"]["status"], p["requestId"])


def wait_for_verify_post(driver, timeout=WAIT_VERIFY_S):
    """Wait for POST /county-verification to get a response. Returns (status, url)."""
    deadline = time.time() + timeout
    pending = {}
    seen = set()
    while time.time() < deadline:
        for kind, method, url, status, rid in scan_perf(driver):
            if kind == "REQ":
                if url.rstrip("/").endswith("/county-verification") and method == "POST":
                    pending[rid] = True
            elif kind == "RES":
                if rid in pending and rid not in seen:
                    seen.add(rid)
                    return status, url
        time.sleep(0.3)
    return None, None


def find_vote_button(driver, timeout=WAIT_BTN_S):
    xp = "//button[normalize-space()='Vote']"
    return WebDriverWait(driver, timeout).until(
        EC.element_to_be_clickable((By.XPATH, xp))
    )


def find_confirm_button(driver, timeout=WAIT_BTN_S):
    xp = "//button[normalize-space()='Yes, vote']"
    return WebDriverWait(driver, timeout).until(
        EC.element_to_be_clickable((By.XPATH, xp))
    )


def collect_vote_status(driver):
    for kind, method, url, status, rid in scan_perf(driver):
        if kind == "RES" and url.rstrip("/").endswith("/vote"):
            return status, url
    return None, None


def dump_debug(driver, tag):
    import os
    os.makedirs(DEBUG_DIR, exist_ok=True)
    png = f"{DEBUG_DIR}/{tag}.png"
    html = f"{DEBUG_DIR}/{tag}.html"
    try:
        driver.save_screenshot(png)
        print(f"[debug] screenshot -> {png}")
    except Exception as e:
        print(f"[debug] screenshot failed: {e}")
    try:
        with open(html, "w", encoding="utf-8") as f:
            f.write(driver.page_source)
        print(f"[debug] html -> {html}")
    except Exception as e:
        print(f"[debug] html dump failed: {e}")

    print("[debug] network log (last 50 events):")
    events = list(scan_perf(driver))
    for kind, method, url, status, rid in events[-50:]:
        if kind == "REQ":
            print(f"    ->  {method:6s} {url}")
        else:
            print(f"    <-  {status:3}    {url}")


def main():
    driver = build_driver()
    try:
        print(f"[+] Opening {URL}")
        driver.get(URL)

        print(f"[+] Waiting for POST /county-verification (up to {WAIT_VERIFY_S}s) ...")
        vstatus, vurl = wait_for_verify_post(driver)
        if vstatus is None:
            print("[!] POST /county-verification never completed — page stuck on 'Verifying…'")
            dump_debug(driver, "stuck-verify")
            return 2
        print(f"    /county-verification -> HTTP {vstatus}")
        if vstatus not in (200, 201):
            print(f"[!] verification rejected: {vstatus}")
            dump_debug(driver, "verify-rejected")
            return 2

        # Small settle for UI to advance past "Verifying…"
        time.sleep(1.0)

        print("[+] Locating Vote button ...")
        try:
            btn = find_vote_button(driver)
        except Exception:
            print("[!] Vote button not found")
            dump_debug(driver, "no-button")
            return 2
        driver.execute_script("arguments[0].scrollIntoView({block:'center'});", btn)
        time.sleep(0.3)
        btn.click()
        print("    clicked 'Vote'")

        print("[+] Locating confirm button ...")
        try:
            yes = find_confirm_button(driver)
        except Exception:
            print("[!] Confirm button not found")
            dump_debug(driver, "no-confirm")
            return 2
        time.sleep(0.3)
        yes.click()
        print("    clicked 'Yes, vote'")

        print(f"[+] Waiting {SETTLE_S}s for /vote ...")
        time.sleep(SETTLE_S)

        status, url = collect_vote_status(driver)
        if status is None:
            print("[-] No /vote response observed")
            dump_debug(driver, "no-vote")
            return 2
        print(f"[=] /vote -> HTTP {status}  ({url})")
        return 0 if status == 201 else 1

    finally:
        try:
            driver.quit()
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())