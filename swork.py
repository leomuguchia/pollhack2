#!/usr/bin/env python3
"""
swork.py — undetected-chromedriver flow for psara 2026.

Proxy support:
  --proxy <url>        for the browser (residential or Tor). Accepts:
                       http://user:pass@host:port
                       http://host:port
                       socks5://host:port
  --vote-proxy <url>   optional separate proxy for the vote step only
                       (falls back to --proxy if unset)

Note on authenticated HTTP proxies: Chrome ignores credentials in
--proxy-server. Auth is injected via:
  1. An unpacked extension that answers onAuthRequired (most reliable)
  2. CDP Network.setExtraHTTPHeaders with Proxy-Authorization (fallback)

Flow (5 steps, everything as fetch() from inside the page):
  0. navigate to /vote/public/<award>?...&countyCode=CC
  1. fetch POST /api/awards/pages/public/<page>/visit          {deviceId}
  2. fetch GET  /api/awards/public/county-verification/challenge?countyCode=CC
  3. fetch POST /api/awards/public/<award>/credential          {deviceId}
  4. fetch POST /api/awards/public/<award>/nominee-view        {credential}
  5. fetch POST /api/awards/public/<award>/vote                {recipientId, deviceId, countyCode}

Exit: 0 voted, 1 flow failure, 3 rate-limited, 2 bad args.
"""
import argparse, base64, json, os, random, sys, tempfile, time, uuid
from pathlib import Path
from urllib.parse import urlparse

# ---------- config ----------
API_ROOT     = "https://psara.awardpath.io/api"
PAGE_ID      = "eop-psara2026"
AWARD_ID     = "730ca8d11a8008ad5a91a43b8f49c051b70e6cac9cab293ca77fca418490f72d"
BASE         = f"{API_ROOT}/awards/public/{AWARD_ID}"
CHALLENGE    = f"{API_ROOT}/awards/public/county-verification/challenge"
RECIPIENT    = "ba2de7fc-b2fa-4f44-ad11-d33c191ae202"
PAGE_URL_TMPL= ("https://psara.awardpath.io/vote/public/{award}"
                "?view=nominees&pageToken={page}&countyCode={county}")
UA_CHROME_VERSION = "156"
UA = (f"Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      f"(KHTML, like Gecko) Chrome/{UA_CHROME_VERSION}.0.0.0 Safari/537.36")

STEP_DELAY         = int(os.environ.get("STEP_DELAY", "5"))
PAGE_WAIT_SECONDS  = int(os.environ.get("PAGE_WAIT_SECONDS", "30"))
CF_BM_WAIT_SECONDS = int(os.environ.get("CF_BM_WAIT_SECONDS", "15"))
MIN_THINK_SECONDS  = float(os.environ.get("MIN_THINK_SECONDS", "2.0"))
MAX_THINK_SECONDS  = float(os.environ.get("MAX_THINK_SECONDS", "4.0"))
HEADLESS           = os.environ.get("HEADLESS", "1") == "1"
DUMP_SIGNALS       = os.environ.get("DUMP_SIGNALS", "1") == "1"

# ---------- args ----------
ap = argparse.ArgumentParser()
ap.add_argument("--proxy",         default="")
ap.add_argument("--vote-proxy",    default="")
ap.add_argument("--county",        required=True)
ap.add_argument("--outdir",        required=True)
ap.add_argument("--worker-id",     default="0")
ap.add_argument("--progress-file", default="")
ap.add_argument("--exit-ip-log",   default="")
args = ap.parse_args()

OUT = Path(args.outdir); OUT.mkdir(parents=True, exist_ok=True)

def emit_progress(step, state):
    if not args.progress_file:
        return
    with open(args.progress_file, "a") as f:
        f.write(json.dumps({
            "worker": args.worker_id, "step": step, "state": state,
            "ts": int(time.time() * 1000),
        }) + "\n")

def emit_final(status, cred="", vote_id="-", reason="unknown"):
    print(f"STATUS={status} CRED={cred[:16]} VOTE_ID={vote_id} REASON={reason}")

def die_step(step, http, reason, cred=""):
    emit_progress(step, "fail")
    emit_final(http, cred, "-", reason)
    sys.exit(1)

def die_ratelimited(cred=""):
    emit_progress("vote", "ratelimited")
    emit_final("429", cred, "-", "rate_limited")
    sys.exit(3)

def pace():
    if STEP_DELAY > 0:
        time.sleep(STEP_DELAY)

# ---------- proxy auth extension ----------
def make_proxy_auth_extension(proxy_url):
    """Build an unpacked Chrome extension that configures the proxy and
    answers onAuthRequired. This is the most reliable way to use
    authenticated HTTP proxies with Selenium/UC."""
    u = urlparse(proxy_url if "://" in proxy_url else "http://" + proxy_url)
    scheme = u.scheme.lower()
    host = u.hostname or ""
    port = u.port or (1080 if scheme.startswith("socks") else 8080)
    user = u.username
    passwd = u.password

    if scheme.startswith("socks"):
        proxy_scheme = "socks5"
    else:
        proxy_scheme = "http"

    manifest = json.dumps({
        "version": "1.0.0",
        "manifest_version": 2,
        "name": "Proxy Auth",
        "permissions": [
            "proxy", "tabs", "unlimitedStorage", "storage",
            "<all_urls>", "webRequest", "webRequestBlocking"
        ],
        "background": {"scripts": ["background.js"]},
        "minimum_chrome_version": "22.0.0",
    })

    auth_block = ""
    if user and passwd:
        auth_block = f"""
        chrome.webRequest.onAuthRequired.addListener(
            function(details) {{
                return {{authCredentials: {{username: "{user}", password: "{passwd}"}}}};
            }},
            {{urls: ["<all_urls>"]}},
            ["blocking"]
        );
        """

    background = f"""
    var config = {{
        mode: "fixed_servers",
        rules: {{
            singleProxy: {{ scheme: "{proxy_scheme}", host: "{host}", port: {port} }},
            bypassList: ["localhost"]
        }}
    }};
    chrome.proxy.settings.set({{value: config, scope: "regular"}}, function() {{}});
    {auth_block}
    """

    d = tempfile.mkdtemp(prefix="proxyauth-")
    Path(d, "manifest.json").write_text(manifest)
    Path(d, "background.js").write_text(background)
    return d

# ---------- browser setup (UC) ----------
def make_driver():
    import undetected_chromedriver as uc

    opts = uc.ChromeOptions()
    if HEADLESS:
        opts.add_argument("--headless=new")
    opts.add_argument("--no-sandbox")
    opts.add_argument("--disable-dev-shm-usage")
    opts.add_argument("--window-size=1920,1080")
    opts.add_argument("--lang=en-US,en")
    opts.add_argument(f"--user-agent={UA}")

    # Proxy: use extension so auth works for HTTP proxies
    if args.proxy:
        ext_dir = make_proxy_auth_extension(args.proxy)
        opts.add_argument(f"--load-extension={ext_dir}")
        opts.add_argument(f"--disable-extensions-except={ext_dir}")

    driver = uc.Chrome(options=opts, use_subprocess=True,
                       version_main=int(UA_CHROME_VERSION))

    # Force UA + client hints (UC's --user-agent is unreliable on some versions)
    driver.execute_cdp_cmd("Network.setUserAgentOverride", {
        "userAgent": UA,
        "acceptLanguage": "en-US,en;q=0.9",
        "platform": "Linux x86_64",
        "userAgentMetadata": {
            "brands": [
                {"brand": "Google Chrome", "version": UA_CHROME_VERSION},
                {"brand": "Chromium",      "version": UA_CHROME_VERSION},
                {"brand": "Not_A Brand",   "version": "24"},
            ],
            "fullVersionList": [
                {"brand": "Google Chrome", "version": f"{UA_CHROME_VERSION}.0.0.0"},
                {"brand": "Chromium",      "version": f"{UA_CHROME_VERSION}.0.0.0"},
                {"brand": "Not_A Brand",   "version": "24.0.0.0"},
            ],
            "fullVersion": f"{UA_CHROME_VERSION}.0.0.0",
            "platform": "Linux",
            "platformVersion": "6.5.0",
            "architecture": "x86",
            "model": "",
            "mobile": False,
        },
    })

    # Belt-and-braces: also send Proxy-Authorization header on every request
    if args.proxy:
        u = urlparse(args.proxy if "://" in args.proxy else "http://" + args.proxy)
        if u.username and u.password:
            creds = f"{u.username}:{u.password}"
            b64 = base64.b64encode(creds.encode()).decode()
            driver.execute_cdp_cmd("Network.enable", {})
            driver.execute_cdp_cmd("Network.setExtraHTTPHeaders", {
                "headers": {"Proxy-Authorization": f"Basic {b64}"}
            })

    return driver

# ---------- in-page fetch ----------
def page_fetch(driver, method, url, body=None, extra_headers=None):
    body_str = json.dumps(body) if body is not None else None
    driver.execute_script("""
        window.__pf_result = null;
        const [url, method, bodyStr, extraHeaders] = arguments;
        const opts = {
            method: method,
            credentials: 'include',
            headers: Object.assign(
                {
                    'Accept': 'application/json, text/plain, */*',
                    'Referer': 'https://psara.awardpath.io/',
                    'Sec-Fetch-Dest': 'empty',
                    'Sec-Fetch-Mode': 'cors',
                    'Sec-Fetch-Site': 'same-origin',
                },
                extraHeaders || {}
            )
        };
        if (bodyStr) {
            opts.headers['Content-Type'] = 'application/json';
            opts.body = bodyStr;
        }
        fetch(url, opts)
            .then(r => r.text().then(t => { window.__pf_result = {status: r.status, body: t}; }))
            .catch(e => { window.__pf_result = {status: 0, body: String(e)}; });
    """, url, method, body_str, extra_headers or {})

    deadline = time.time() + 60
    while time.time() < deadline:
        res = driver.execute_script("return window.__pf_result;")
        if res is not None:
            return int(res.get("status", 0)), (res.get("body") or "")
        time.sleep(0.1)
    return 0, "fetch_timeout"

# ---------- exit IP logging ----------
def log_exit_ip(driver):
    if not args.exit_ip_log:
        return
    try:
        # use a public endpoint to see the actual exit IP (through the proxy)
        status, body = page_fetch(driver, "GET", "https://api.ipify.org?format=json")
        ip = "unknown"
        if status == 200:
            try:
                ip = json.loads(body).get("ip", "unknown")
            except Exception:
                ip = body.strip()[:64] or "unknown"
        with open(args.exit_ip_log, "a") as f:
            f.write(json.dumps({
                "worker": args.worker_id, "exit_ip": ip,
                "ts": int(time.time() * 1000),
            }) + "\n")
    except Exception as e:
        sys.stderr.write(f"--- exit IP log failed: {e} ---\n")

# ---------- step 0: page load + diagnostics ----------
def page_load(driver):
    url = PAGE_URL_TMPL.format(award=AWARD_ID, page=PAGE_ID, county=args.county)
    driver.get(url)

    deadline = time.time() + PAGE_WAIT_SECONDS
    ok = False
    while time.time() < deadline:
        try:
            body = driver.execute_script(
                "return (document.body && document.body.innerText) || ''")
            if "Choose your county" in body or "Most Impactful" in body:
                ok = True
                break
        except Exception:
            pass
        time.sleep(0.5)

    # wait for __cf_bm
    cf_bm_deadline = time.time() + CF_BM_WAIT_SECONDS
    cf_bm_present = False
    while time.time() < cf_bm_deadline:
        try:
            names = [c["name"] for c in driver.get_cookies()]
            if "__cf_bm" in names:
                cf_bm_present = True
                break
        except Exception:
            pass
        time.sleep(0.5)
    if cf_bm_present:
        sys.stderr.write(f"--- __cf_bm present ---\n")
    else:
        sys.stderr.write(f"--- WARN: __cf_bm not present after {CF_BM_WAIT_SECONDS}s ---\n")

    # diagnostics
    try:
        jar = driver.get_cookies()
        jar_view = [{"name": c.get("name"), "domain": c.get("domain"),
                     "httpOnly": c.get("httpOnly"), "secure": c.get("secure"),
                     "len": len(c.get("value",""))} for c in jar]
        sys.stderr.write("--- selenium cookie jar ---\n")
        sys.stderr.write(json.dumps(jar_view, indent=2) + "\n")
    except Exception as e:
        sys.stderr.write(f"--- jar read failed: {e} ---\n")

    try:
        sys.stderr.write(f"--- current URL: {driver.current_url} ---\n")
    except Exception:
        pass
    try:
        sys.stderr.write(f"--- title: {driver.title!r} ---\n")
    except Exception:
        pass

    if DUMP_SIGNALS:
        try:
            signals = driver.execute_script(r"""
                return {
                    webdriver: navigator.webdriver,
                    ua: navigator.userAgent,
                    uaData_brands: navigator.userAgentData ? navigator.userAgentData.brands : null,
                    languages: navigator.languages,
                    plugins: navigator.plugins.length,
                    webgl_vendor: (function(){ try {
                        const c = document.createElement('canvas').getContext('webgl');
                        return c ? c.getParameter(c.VENDOR) : null; } catch(e){ return null; } })(),
                    webgl_renderer: (function(){ try {
                        const c = document.createElement('canvas').getContext('webgl');
                        return c ? c.getParameter(c.RENDERER) : null; } catch(e){ return null; } })(),
                    webgl2_vendor: (function(){ try {
                        const c = document.createElement('canvas').getContext('webgl2');
                        return c ? c.getParameter(c.VENDOR) : null; } catch(e){ return null; } })(),
                    webgl2_renderer: (function(){ try {
                        const c = document.createElement('canvas').getContext('webgl2');
                        return c ? c.getParameter(c.RENDERER) : null; } catch(e){ return null; } })(),
                    hardwareConcurrency: navigator.hardwareConcurrency,
                    deviceMemory: navigator.deviceMemory,
                    screen: { w: screen.width, h: screen.height },
                    outer: { w: window.outerWidth, h: window.outerHeight },
                    tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
                };
            """)
            sys.stderr.write("--- browser signals ---\n")
            sys.stderr.write(json.dumps(signals, indent=2, default=str) + "\n")
        except Exception as e:
            sys.stderr.write(f"--- signals dump failed: {e} ---\n")

    if not ok:
        sys.stderr.write("--- page load timeout (render markers not found) ---\n")
        return False

    # human-ish warmup
    time.sleep(random.uniform(MIN_THINK_SECONDS, MAX_THINK_SECONDS))
    try:
        driver.execute_script(f"window.scrollTo(0, {random.randint(80, 500)});")
    except Exception:
        pass
    time.sleep(random.uniform(0.4, 1.2))
    return True

# ---------- steps 1-5 ----------
def step_visit(driver, device_id):
    pace(); emit_progress("visit", "run")
    url = f"{API_ROOT}/awards/pages/public/{PAGE_ID}/visit"
    status, body = page_fetch(driver, "POST", url, {"deviceId": device_id})
    (OUT / "visit.json").write_text(body)
    if status not in (200, 201):
        sys.stderr.write(f"--- visit body ({status}) ---\n{body[:1500]}\n")
        die_step("visit", str(status), "visit_fail")
    emit_progress("visit", "done")

def step_challenge(driver):
    pace(); emit_progress("challenge", "run")
    url = f"{CHALLENGE}?countyCode={args.county}"
    status, body = page_fetch(driver, "GET", url)
    (OUT / "challenge.json").write_text(body)
    if status != 200:
        sys.stderr.write(f"--- challenge body ({status}) ---\n{body[:1500]}\n")
        die_step("challenge", str(status), "challenge_fail")
    try:
        obj = json.loads(body or "{}")
        if "parameters" in obj or (isinstance(obj.get("challenge"), dict)
                                   and "parameters" in obj["challenge"]):
            sys.stderr.write(f"--- challenge has ALTCHA params ---\n{body}\n")
            die_step("challenge", "200", "altcha_required")
    except json.JSONDecodeError:
        pass
    cookie_str = ""
    try:
        cookie_str = driver.execute_script("return document.cookie || ''")
    except Exception:
        pass
    if "psara_county_verified" not in cookie_str:
        try:
            jar_names = [c["name"] for c in driver.get_cookies()]
        except Exception:
            jar_names = []
        if "psara_county_verified" not in jar_names:
            sys.stderr.write(f"--- document.cookie: {cookie_str!r} ---\n")
            sys.stderr.write(f"--- jar names: {jar_names} ---\n")
            die_step("challenge", "200", "county_cookie_missing")
    emit_progress("challenge", "done")

def step_credential(driver, device_id):
    pace(); emit_progress("cred", "run")
    url = f"{BASE}/credential"
    status, body = page_fetch(driver, "POST", url, {"deviceId": device_id})
    (OUT / "credential.json").write_text(body)
    if status not in (200, 201):
        sys.stderr.write(f"--- credential body ({status}) ---\n{body[:1500]}\n")
        die_step("cred", str(status), "credential_fail")
    try:
        cred = json.loads(body).get("credential")
    except Exception:
        cred = None
    if not cred:
        sys.stderr.write(f"--- credential unparseable ---\n{body[:1500]}\n")
        die_step("cred", str(status), "credential_fail")
    emit_progress("cred", "done")
    return cred

def step_nominee_view(driver, cred):
    pace(); emit_progress("nominee", "run")
    url = f"{BASE}/nominee-view"
    status, body = page_fetch(driver, "POST", url, {"credential": cred})
    (OUT / "nominee_view.json").write_text(body)
    if status not in (200, 201):
        sys.stderr.write(f"--- nominee-view body ({status}) ---\n{body[:1500]}\n")
        die_step("nominee", str(status), "nv_fail", cred)
    emit_progress("nominee", "done")

def step_vote(driver, cred):
    pace(); emit_progress("vote", "run")
    url = f"{BASE}/vote"
    idem = str(uuid.uuid4())
    body = {"recipientId": RECIPIENT, "deviceId": cred, "countyCode": args.county}
    status, resp = page_fetch(driver, "POST", url, body,
                              extra_headers={"Idempotency-Key": idem})
    (OUT / "vote.json").write_text(resp)

    vote_id = ""
    try:
        vote_id = json.loads(resp or "{}").get("id", "")
    except Exception:
        pass

    if status == 201:
        emit_progress("vote", "done")
        emit_final("201", cred, vote_id or "-", "ok")
        sys.exit(0)
    if status == 429:
        die_ratelimited(cred)
    if status == 403:
        try:
            jar = driver.execute_script("return document.cookie || ''")
        except Exception:
            jar = ""
        sys.stderr.write(f"--- vote 403 body ---\n{resp[:1500]}\n")
        sys.stderr.write(f"--- document.cookie at 403 ---\n{jar}\n")
        die_step("vote", "403", "vote_forbidden", cred)
    sys.stderr.write(f"--- vote body ({status}) ---\n{resp[:1500]}\n")
    die_step("vote", str(status), "vote_fail", cred)

# ---------- main ----------
def main():
    emit_progress("page", "run")
    try:
        driver = make_driver()
    except Exception as e:
        sys.stderr.write(f"--- driver init failed: {e} ---\n")
        emit_progress("page", "fail")
        emit_final("000", "", "-", f"driver_init_fail:{type(e).__name__}")
        sys.exit(1)

    try:
        log_exit_ip(driver)
        if not page_load(driver):
            emit_progress("page", "fail")
            emit_final("000", "", "-", "page_fail")
            sys.exit(1)
        emit_progress("page", "done")

        device_id = str(uuid.uuid4())
        step_visit(driver, device_id)
        step_challenge(driver)
        cred = step_credential(driver, device_id)
        step_nominee_view(driver, cred)
        step_vote(driver, cred)
    finally:
        try:
            driver.quit()
        except Exception:
            pass

if __name__ == "__main__":
    main()