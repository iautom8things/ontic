#!/usr/bin/env bash
# Scroll and typing check (ontic.web.threads.req.follow_on_intent and
# ontic.web.threads.req.typing_off_layout). Drives playwright-cli at 1440 px
# (desk) and 390 px (iPhone user agent, touch, 2x), each in a named session,
# scroll-check-<width>, on one thread with a live session, and prints one
# table row per width and check. Exits non-zero on a miss.
#
#   scripts/scroll_check.sh BASE_URL OUT_DIR STATE_FILE
#
# STATE_FILE is a playwright-cli storage state that signs in (state-save
# writes one). POKE_URL is a URL whose GET starts the next streamed reply on
# the thread's live session (the POKE of scripts/phone_check.sh, as a URL, as
# in scripts/pace_probe.sh); the reply should run past a screen. ASK_URL is a
# URL whose GET starts a reply that asks for approval partway, keeps
# streaming and leaves the ask waiting; the pill check needs it. RESET_URL,
# when set, gives the thread a fresh live session with only its stored
# history before each check, so no stream or ask from an earlier check is
# still running. Optional env:
#
#   THREAD   chat slug (triage-pm)
#   OTHER    the slug the switch check moves to, a thread longer than a
#            screen (diagnose)
#   WIDTHS   the widths to check (1440 390)
#   CHECKS   the checks to run (reader composer pill switch typing)
#
# The checks. On the desk the reader scrolls with the wheel; on the phone with a
# touch drag (CDP Input.synthesizeScrollGesture):
#   reader    following a reply past a screen, the reader scrolls 100 px up, less
#             than the 160 px that used to snap back: over the next 10
#             patches the scroll position and the first visible entry move
#             at most 2 px.
#   composer  at the thread's end, six lines in the composer: the newest
#             entry still ends above the dock's top.
#   pill      a reply that asks partway, two patches after the ask, the reader
#             scrolls to the top and taps the ask pill: the ask lands between
#             the header and the dock with focus, its flash starts only once
#             the scroll has arrived, and 5 patches later it is still there,
#             moved at most 2 px.
#   switch    scrolled up, the reader follows the rail's link to OTHER: the first
#             frame that shows OTHER is within 2 px of its end.
#   typing    while a reply streams, 20 characters typed one at a time
#             (fill, one input event each) under a Chromium trace: no Layout
#             event runs inside an input or key event's dispatch. Then three
#             lines grow the field by two lines.
set -u -o pipefail
# A & in a ${var//pattern/replacement} replacement stays an &.
shopt -u patsub_replacement 2>/dev/null || true

if [ $# -ne 3 ]; then
  echo "usage: scripts/scroll_check.sh BASE_URL OUT_DIR STATE_FILE" >&2
  exit 2
fi

base="${1%/}"
out="$2"
state="$3"
thread="${THREAD:-triage-pm}"
other="${OTHER:-diagnose}"
widths="${WIDTHS:-1440 390}"
checks="${CHECKS:-reader composer pill switch typing}"
poke="${POKE_URL:-}"
ask="${ASK_URL:-}"
reset="${RESET_URL:-}"

[ -f "$state" ] || { echo "scroll_check: no storage state at $state" >&2; exit 2; }
command -v playwright-cli >/dev/null || { echo "scroll_check: playwright-cli is not on PATH" >&2; exit 2; }
mkdir -p "$out"

work="$(mktemp -d "${TMPDIR:-/tmp}/scroll-check.XXXXXX")"
sessions=()

cleanup() {
  for s in "${sessions[@]+"${sessions[@]}"}"; do
    (cd "$work" && playwright-cli -s="$s" close >/dev/null 2>&1) || true
  done
  rm -rf "$work"
}
trap cleanup EXIT INT TERM

ua="Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"

config() {
  local width="$1"
  if [ "$width" -ge 761 ]; then
    printf '{"browser":{"browserName":"chromium","contextOptions":{"viewport":{"width":%s,"height":900},"deviceScaleFactor":1}}}' "$width" >"$work/$width.json"
  else
    printf '{"browser":{"browserName":"chromium","contextOptions":{"viewport":{"width":%s,"height":844},"deviceScaleFactor":2,"isMobile":true,"hasTouch":true,"userAgent":"%s"}}}' "$width" "$ua" >"$work/$width.json"
  fi
}

pw() { (cd "$work" && playwright-cli -s="$session" "$@"); }

# The value a run-code returned: hex, since the playwright-cli guard redacts
# any string literal of the code that shows in its result.
verdict() { sed -n '/^### Result/{n;p;q;}' | sed -e 's/^"//' -e 's/"$//' | xxd -r -p; }

connected() {
  for _ in $(seq 1 40); do
    case "$(pw eval '() => !!document.querySelector(".phx-connected")' 2>/dev/null | sed -n '/^### Result/{n;p;q;}')" in
      true) return 0 ;;
    esac
    sleep 0.25
  done
  return 1
}

# One check as one run-code. The page counts patches to #thread-body (one
# per animation frame a change lands in), finds the first visible entry and
# measures the band between the sticky top and the dock; the check returns
# its measures hex encoded.
read -r -d '' run <<'JS'
async (page) => {
  const check = "@CHECK@", phone = @PHONE@, other = "@OTHER@";
  // run-code has no TextEncoder; the JSON it returns is ASCII.
  const hex = (s) => [...s].map((c) => c.charCodeAt(0).toString(16).padStart(2, "0")).join("");
  const get = (url) => url ? page.request.get(url) : null;
  const cdp = await page.context().newCDPSession(page);
  await page.evaluate(() => {
    const main = document.getElementById("main"), body = document.getElementById("thread-body");
    const S = window.__scroll = {patches: 0};
    let queued = false;
    new MutationObserver(() => { if (queued) return; queued = true; requestAnimationFrame(() => { queued = false; S.patches++; }); })
      .observe(body, {childList: true, subtree: true, characterData: true});
    const edges = (sel, side) => [...document.querySelectorAll(sel)].map((e) => e.getBoundingClientRect()).filter((r) => r.width > 0 && r.height > 0).map((r) => r[side]);
    S.band = () => ({top: Math.max(0, ...edges("[data-band=top]", "bottom")), bottom: Math.min(innerHeight, ...edges("[data-band=bottom]", "top"))});
    S.first = () => [...document.querySelectorAll("#entries > *")].find((e) => e.getBoundingClientRect().bottom > S.band().top + 1);
    S.gap = () => main.scrollHeight - main.clientHeight - main.scrollTop;
  });
  // Resolves once #main has not moved for 10 frames, after a smooth scroll.
  const settle = () => page.evaluate(() => new Promise((done) => {
    const m = document.getElementById("main");
    let last = m.scrollTop, still = 0;
    const frame = () => { if (Math.abs(m.scrollTop - last) < 0.5) still++; else { still = 0; last = m.scrollTop; } if (still >= 10) done(true); else requestAnimationFrame(frame); };
    requestAnimationFrame(frame);
  }));
  // The reader's own scroll: the wheel on the desk, a notch of at most 1000 px at a
  // time, and a touch drag on the phone.
  const scroll = async (dy) => {
    const box = await page.locator("#thread-body").boundingBox();
    const x = Math.round(box.x + box.width / 2), y = 400;
    if (phone) await cdp.send("Input.synthesizeScrollGesture", {x, y, yDistance: -dy, gestureSourceType: "touch", speed: 1200});
    else {
      await page.mouse.move(x, y);
      for (let left = dy; Math.abs(left) > 0.5; ) { const step = Math.max(-1000, Math.min(1000, left)); await page.mouse.wheel(0, step); left -= step; }
    }
    await settle();
    // A touch fling's scrollend lands a few hundred ms after the page stops
    // moving. Wait it out, so the next scroll (a reveal) never takes it for
    // its own.
    await page.evaluate(() => new Promise((done) => { document.getElementById("main").addEventListener("scrollend", () => done(true), {once: true}); setTimeout(() => done(false), 1500); }));
  };
  const patches = (n) => page.waitForFunction((n) => window.__scroll.patches >= n, n, {timeout: 60000});
  let r = {};
  try {
  if (check === "reader") {
    await get("@POKE@");
    await page.waitForFunction(() => {
      const m = document.getElementById("main");
      return window.__scroll.patches >= 4 && m.scrollHeight - m.clientHeight > m.clientHeight && window.__scroll.gap() < 2;
    }, null, {timeout: 60000, polling: 50});
    const before = await page.evaluate(() => document.getElementById("main").scrollTop);
    await scroll(-100);
    const at = await page.evaluate(() => {
      const S = window.__scroll, m = document.getElementById("main");
      S.ref = S.first(); S.top0 = m.scrollTop; S.ref0 = S.ref.getBoundingClientRect().top; S.from = S.patches;
      return {top: m.scrollTop};
    });
    await page.waitForFunction(() => window.__scroll.patches - window.__scroll.from >= 10, null, {timeout: 60000});
    r = await page.evaluate(() => {
      const S = window.__scroll, m = document.getElementById("main");
      return {moved: Math.abs(m.scrollTop - S.top0), drift: Math.abs(S.ref.getBoundingClientRect().top - S.ref0), seen: S.patches - S.from};
    });
    r.up = Math.round(before - at.top);
  } else if (check === "composer") {
    await page.waitForFunction(() => window.__scroll.gap() < 2, null, {timeout: 10000});
    const field = page.locator("#composer-input");
    const one = await field.evaluate((e) => e.getBoundingClientRect().height);
    await field.fill("One\nTwo\nThree\nFour\nFive\nSix");
    await page.waitForTimeout(400);
    r = await page.evaluate(() => {
      const dock = document.getElementById("composer-dock").getBoundingClientRect().top;
      const last = Math.max(...[...document.querySelectorAll("#entries > :last-child, #work-row, #starting")].map((e) => e.getBoundingClientRect().bottom));
      const f = document.getElementById("composer-input");
      return {over: +(last - dock).toFixed(1), field: f.getBoundingClientRect().height, line: parseFloat(getComputedStyle(f).lineHeight)};
    });
    r.one = one;
    await field.fill("");
  } else if (check === "pill") {
    await get("@ASK@");
    await page.waitForSelector("section[data-pill][data-status='pending']", {timeout: 60000});
    await page.evaluate(() => { window.__scroll.asked = window.__scroll.patches; });
    await page.waitForFunction(() => window.__scroll.patches - window.__scroll.asked >= 2, null, {timeout: 60000});
    await scroll(-30000);
    await page.waitForSelector("#ask-pill-button", {timeout: 5000});
    r.dir = await page.getAttribute("#ask-pill-button", "data-dir");
    r.asks = await page.evaluate(() => document.querySelectorAll("section[data-pill][data-status='pending']").length);
    // Where the page stood when the ask's flash (.o-reveal) began: a flash
    // on arrival begins where the scroll ends.
    await page.evaluate(() => {
      const S = window.__scroll, m = document.getElementById("main"), el = document.querySelector("section[data-pill][data-status='pending']");
      S.flash = null;
      new MutationObserver(() => { if (S.flash === null && el.classList.contains("o-reveal")) S.flash = m.scrollTop; }).observe(el, {attributes: true, attributeFilter: ["class"]});
    });
    if (phone) await page.tap("#ask-pill-button"); else await page.click("#ask-pill-button");
    await page.waitForTimeout(100);
    await settle();
    await page.waitForFunction(() => window.__scroll.flash !== null, null, {timeout: 3000}).catch(() => null);
    const where = () => page.evaluate(() => {
      const S = window.__scroll, el = document.querySelector("section[data-pill][data-status='pending']"), a = el.getBoundingClientRect(), b = S.band();
      const tall = a.height > b.bottom - b.top;
      // What sits between the band's top and the ask, for a reader of a miss.
      const above = [...document.querySelectorAll("#entries > *")].filter((e) => { const r = e.getBoundingClientRect(); return r.bottom > b.top && r.top < a.top; }).map((e) => e.id + ":" + Math.round(e.getBoundingClientRect().height));
      return {inside: tall ? a.top >= b.top - 0.5 && a.top < b.bottom : a.top >= b.top - 0.5 && a.bottom <= b.bottom + 0.5, top: +a.top.toFixed(1), band: [Math.round(b.top), Math.round(b.bottom)], patches: S.patches, above, focus: document.activeElement === el, flash: S.flash, scroll: document.getElementById("main").scrollTop};
    });
    r.land = await where();
    await page.evaluate(() => { window.__scroll.from = window.__scroll.patches; });
    await page.waitForFunction(() => window.__scroll.patches - window.__scroll.from >= 5, null, {timeout: 60000});
    r.after = await where();
    r.moved = Math.abs(r.after.top - r.land.top);
  } else if (check === "switch") {
    await scroll(-600);
    await page.evaluate((other) => {
      const body = document.getElementById("thread-body"), main = document.getElementById("main");
      const W = window.__switch = {first: null, sync: null};
      new MutationObserver(() => {
        if (body.dataset.thread !== other || W.sync !== null) return;
        W.sync = main.scrollHeight - main.clientHeight - main.scrollTop;
        requestAnimationFrame(() => { W.first = main.scrollHeight - main.clientHeight - main.scrollTop; W.room = main.scrollHeight - main.clientHeight; });
      }).observe(body, {attributes: true, attributeFilter: ["data-thread"]});
    }, other);
    r.from = await page.evaluate(() => Math.round(window.__scroll.gap()));
    await page.evaluate((other) => document.getElementById("thread-row-" + other).click(), other);
    await page.waitForFunction(() => window.__switch.first !== null, null, {timeout: 15000});
    r = {...r, ...(await page.evaluate(() => window.__switch))};
  } else if (check === "typing") {
    await get("@POKE@");
    await page.waitForFunction(() => window.__scroll.patches >= 3, null, {timeout: 60000});
    const field = page.locator("#composer-input");
    const events = [];
    cdp.on("Tracing.dataCollected", (e) => events.push(...e.value));
    const complete = new Promise((resolve) => cdp.once("Tracing.tracingComplete", resolve));
    await cdp.send("Tracing.start", {traceConfig: {includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline"]}});
    const from = await page.evaluate(() => window.__scroll.patches);
    let text = "";
    for (const c of "Check the poller now") { text += c; await field.fill(text); await page.waitForTimeout(150); }
    await cdp.send("Tracing.end");
    await complete;
    r.during = await page.evaluate((from) => window.__scroll.patches - from, from);
    // textInput's default action is the browser's own text insertion, which
    // lays out for the caret; only the page's input and key handlers count.
    const kinds = new Set(["input", "beforeinput", "keydown", "keyup"]);
    const spans = events.filter((e) => e.name === "EventDispatch" && e.ph === "X" && kinds.has(e.args && e.args.data && e.args.data.type))
      .map((e) => ({pid: e.pid, tid: e.tid, from: e.ts, to: e.ts + (e.dur || 0)}));
    const inside = (e) => spans.some((s) => s.pid === e.pid && s.tid === e.tid && e.ts >= s.from && e.ts <= s.to);
    r.inputs = spans.length;
    const inputs = spans.filter((s, i) => events.find((e) => e.ts === s.from && e.name === "EventDispatch" && e.args.data.type === "input")).map((s) => (s.to - s.from) / 1000).sort((a, b) => a - b);
    r.inputMs = inputs.length ? +inputs[Math.floor(inputs.length / 2)].toFixed(3) : null;
    r.forced = events.filter((e) => e.name === "Layout" && (e.ph === "X" || e.ph === "B") && inside(e)).length;
    r.layouts = events.filter((e) => e.name === "Layout" && (e.ph === "X" || e.ph === "B")).length;
    const h1 = await field.evaluate((e) => e.getBoundingClientRect().height);
    await field.fill("One\nTwo\nThree");
    await page.waitForTimeout(200);
    const h3 = await field.evaluate((e) => e.getBoundingClientRect().height);
    r.line = await field.evaluate((e) => parseFloat(getComputedStyle(e).lineHeight));
    r.grew = +(h3 - h1).toFixed(1);
    await field.fill("");
  }
  } catch (e) {
    // What the page showed when a step timed out.
    r.error = String(e.message || e).split("\n")[0];
    r.state = await page.evaluate(() => {
      const m = document.getElementById("main"), S = window.__scroll;
      return {top: Math.round(m.scrollTop), gap: Math.round(S.gap()), patches: S.patches, asks: document.querySelectorAll("section[data-pill][data-status='pending']").length, pill: !!document.getElementById("ask-pill-button")};
    }).catch(() => null);
  }
  return hex(JSON.stringify(r));
}
JS

failed=0
printf '| Width | Check | Result | Measured |\n|---|---|---|---|\n'

row() {
  local check="$1" line="$2"
  local verdict="${line%% | *}" detail="${line#* | }"
  [ "$verdict" = PASS ] || failed=1
  printf '| %s | %s | %s | %s |\n' "$width" "$check" "$verdict" "$detail"
}

# PASS or FAIL and what was measured, from a check's JSON.
judge() {
  local check="$1" json="$2"
  [ -n "$json" ] || { echo "FAIL no measurement | -"; return; }
  printf '%s' "$json" | CHECK="$check" python3 -I -c '
import json, os, sys
r = json.load(sys.stdin)
c = os.environ["CHECK"]
miss = []
if "error" in r:
    print("FAIL %s | %s" % (r["error"], json.dumps(r.get("state"))))
    sys.exit(0)
if c == "reader":
    if r["seen"] < 10: miss.append("only %d patches" % r["seen"])
    if r["moved"] > 2 or r["drift"] > 2: miss.append("moved %.1f px" % max(r["moved"], r["drift"]))
    m = "scrolled up %d px; over %d patches the page moved %.1f px and the first entry %.1f px" % (r["up"], r["seen"], r["moved"], r["drift"])
elif c == "composer":
    lines = (r["field"] - r["one"]) / r["line"] + 1
    if r["over"] > 0.5: miss.append("the dock covers %.1f px of the newest entry" % r["over"])
    if lines < 5.5: miss.append("the field shows %.1f lines" % lines)
    m = "field %.0f px (%.1f lines), newest entry ends %.1f px %s the dock" % (r["field"], lines, abs(r["over"]), "above" if r["over"] <= 0 else "under")
elif c == "pill":
    if r["asks"] != 1: miss.append("%d asks waiting, not one" % r["asks"])
    if not r["land"]["inside"]: miss.append("landed at %s outside the band %s" % (r["land"]["top"], r["land"]["band"]))
    if not r["after"]["inside"]: miss.append("left the band after 5 patches (top %s)" % r["after"]["top"])
    if r["moved"] > 2: miss.append("moved %.1f px" % r["moved"])
    if not r["land"]["focus"]: miss.append("the ask does not have focus")
    if r["land"]["flash"] is None: miss.append("the ask never flashed")
    elif abs(r["land"]["flash"] - r["land"]["scroll"]) > 1: miss.append("the flash began %.0f px before the scroll arrived" % abs(r["land"]["scroll"] - r["land"]["flash"]))
    m = "pill pointed %s; the ask landed at %s px in the band %s with focus %s, flashed %s px from where the scroll ended, and moved %.1f px over 5 patches" % (r["dir"], r["land"]["top"], r["land"]["band"], r["land"]["focus"], "-" if r["land"]["flash"] is None else "%.0f" % abs(r["land"]["scroll"] - r["land"]["flash"]), r["moved"])
elif c == "switch":
    if r["room"] < 100: miss.append("the other thread fits on a screen")
    if r["first"] > 2: miss.append("first frame %.1f px from the end" % r["first"])
    m = "from %d px up, the first frame of the other thread sits %.1f px from its end (%d px of thread)" % (r["from"], r["first"], r["room"])
else:
    if r["inputs"] < 20: miss.append("only %d input events traced" % r["inputs"])
    if r["forced"]: miss.append("%d layouts inside input handlers" % r["forced"])
    if abs(r["grew"] - 2 * r["line"]) > 2: miss.append("three lines grew the field %.1f px" % r["grew"])
    m = "%d layouts inside %d input and key events (%d layouts in all, %d patches while typing, input handlers %s ms median); three lines grew the field %.0f px" % (r["forced"], r["inputs"], r["layouts"], r["during"], r.get("inputMs"), r["grew"])
print(("FAIL " + "; ".join(miss) if miss else "PASS") + " | " + m)
'
}

for width in $widths; do
  session="scroll-check-$width"
  sessions+=("$session")
  config "$width"
  phone=false
  [ "$width" -lt 761 ] && phone=true
  pw open --config "$work/$width.json" >/dev/null 2>&1 || { echo "scroll_check: could not open $session" >&2; exit 2; }
  pw state-load "$state" >/dev/null 2>&1

  for check in $checks; do
    case "$check" in
      reader | typing) [ -n "$poke" ] || { row "$check" "FAIL POKE_URL is not set | -"; continue; } ;;
      pill) [ -n "$ask" ] || { row "$check" "FAIL ASK_URL is not set | -"; continue; } ;;
    esac
    [ -z "$reset" ] || curl -fsS "$reset" >/dev/null || { row "$check" "FAIL RESET_URL failed | -"; continue; }
    pw goto "$base/chat/$thread" >/dev/null 2>&1
    connected || { row "$check" "FAIL page never connected | -"; continue; }
    sleep 0.5
    code="${run//@CHECK@/$check}"
    code="${code//@PHONE@/$phone}"
    code="${code//@OTHER@/$other}"
    code="${code//@POKE@/$poke}"
    code="${code//@ASK@/$ask}"
    raw="$(pw run-code "$code")"
    json="$(printf '%s\n' "$raw" | verdict)"
    printf '%s\n' "$json" >"$out/$width-$check.json"
    # A check that threw keeps playwright-cli's output for the reader.
    [ -n "$json" ] || printf '%s\n' "$raw" >"$out/$width-$check.log"
    pw screenshot --filename="$out/$width-$check.png" >/dev/null 2>&1
    row "$check" "$(judge "$check" "$json")"
  done

  (cd "$work" && playwright-cli -s="$session" close >/dev/null 2>&1) || true
done

exit "$failed"
