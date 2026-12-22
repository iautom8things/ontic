#!/usr/bin/env bash
# Paced streaming probe (ontic.web.threads.req.paced_page). Drives
# playwright-cli at 1440 px (desk) and 390 px (iPhone user agent, touch, 2x),
# each in a named session, pace-probe-<width>, on one thread with a live
# session, and prints one table row per width and check. Exits non-zero on a
# miss.
#
#   scripts/pace_probe.sh BASE_URL OUT_DIR STATE_FILE
#
# STATE_FILE is a playwright-cli storage state that signs in (state-save
# writes one). POKE_URL is a URL whose GET starts the next text-only reply on
# the thread's live session (the POKE of scripts/phone_check.sh, as a URL so
# the probe can start it while it listens). TOOL_URL is a URL whose GET makes
# the next reply, and only that one, start a tool call a paragraph or more
# into its text; anchor-up needs it. FENCE_URL is a URL whose GET makes the
# next reply, and only that one, a short line and then a long code block
# (test/fixtures/pace/spec_file_reply.md at 400 characters a second, about
# 78 s); fence needs it. The reply should run 20 releases or more: the bench
# reply at 240 characters a second runs about 45 s. Each check reloads the
# thread and waits for one whole reply. Optional env:
#
#   THREAD   chat slug (triage-pm)
#   WIDTHS   the widths to check (1440 390)
#   CHECKS   the checks to run (stream anchor anchor-up reader reload fence)
#   SAY      the message the anchor check sends (Where does the poller stand?)
#
# The checks:
#   stream   a reply started elsewhere: from its first text to its end, at
#            most 3 animation frames patch #thread-body in any 1 s window,
#            the message's end burst aside (the last release, its end and the
#            turn's end land together); a block on screen for 700 ms or more
#            never fades again, never moves inside its message and keeps its
#            node, through message_done. Prints page updates a second, frame
#            bytes from CDP Network.webSocketFrameReceived, and time to first
#            text (the turn's start on the page to the reply's first paint).
#   anchor   a send from the composer: the reader's first visible element moves at
#            most 1 px over the 20 patches after the reply's first text.
#   anchor-up  a send from the composer whose reply starts a tool (TOOL_URL),
#            then the reader scrolled 300 px up with the wheel while the pin
#            holds and the reply is still shorter than the screen: the tool's
#            row lands inside the next 20 patches and the reader's first visible
#            element moves at most 1 px over them, so neither a scroll up nor
#            the turn's first tool (thread:follow) brings following back.
#   reader   a reply started elsewhere, the reader scrolled 300 px up with
#            the wheel once the page has followed it past a screen: the first
#            visible element moves at most 1 px over the next 20 patches.
#   reload   a reload mid-reply: right after the page connects, no animation
#            runs inside agent prose and the open message has no
#            data-streaming.
#   fence    a reply that opens a long code block (FENCE_URL): the stream
#            check's limits, the first text inside the code block paints
#            within 2 s of the reply's first text, and the block gains lines
#            in 20 patches or more while it streams. What the reader sees grows with
#            it: in 9 of 10 patches that add code lines, the last line drawn
#            inside the code box is a new one (a fold that freezes the block
#            fails here), and no code block's height ever drops. Once the
#            block shows Show all, it waits 8 s, taps it, and the block stays
#            open through every later patch and the message's end. It opens
#            where the reader is: 2 s after the tap (past the 1.5 s a reveal holds
#            the page), with patches still landing, the page has moved under
#            2 px and the block's first line is on screen between the sticky
#            top and the composer.
set -u -o pipefail
# A & in a ${var//pattern/replacement} replacement stays an &.
shopt -u patsub_replacement 2>/dev/null || true

if [ $# -ne 3 ]; then
  echo "usage: scripts/pace_probe.sh BASE_URL OUT_DIR STATE_FILE" >&2
  exit 2
fi

base="${1%/}"
out="$2"
state="$3"
thread="${THREAD:-triage-pm}"
widths="${WIDTHS:-1440 390}"
checks="${CHECKS:-stream anchor anchor-up reader reload fence}"
say="${SAY:-Where does the poller stand?}"
poke="${POKE_URL:?POKE_URL starts the next reply}"
tool="${TOOL_URL:-}"
fence="${FENCE_URL:-}"

[ -f "$state" ] || { echo "pace_probe: no storage state at $state" >&2; exit 2; }
command -v playwright-cli >/dev/null || { echo "pace_probe: playwright-cli is not on PATH" >&2; exit 2; }
mkdir -p "$out"

work="$(mktemp -d "${TMPDIR:-/tmp}/pace-probe.XXXXXX")"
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

# Watches #thread-body from the page: each animation frame a patch lands in,
# the new message's blocks (each block and list item, when it first showed,
# where it sat, whether it fades again), the turn's start, the reply's first
# text, its code block's first text, each patch that adds code lines and each
# that shows the reader a new one, any code block's height dropping, Show all
# closing after a tap, where the tapped block sits 2 s after Show all, and on
# demand how far the reader's first visible element moves
# and whether a tool's row lands while it is watched.
read -r -d '' observe <<'JS'
() => {
  const body = document.getElementById("thread-body"), main = document.getElementById("main");
  const known = new Set([...document.querySelectorAll(".md-prose")].map((e) => e.id));
  const P = window.__pace = {frames: [], t0: performance.now(), turnAt: null, textAt: null, codeAt: null, lines: 0, grew: 0, saw: 0, shown: [0, 0], heights: [], shrank: 0, opened: false, reclosed: 0, tap: null, msg: null, nodes: new Map(), refade: 0, moved: 0, replaced: 0, drift: null, done: false};
  const band = () => { const b = document.getElementById("thread-top"); return b ? b.getBoundingClientRect().bottom : main.getBoundingClientRect().top; };
  const firstVisible = () => [...document.querySelectorAll("#entries > *")].find((e) => e.getBoundingClientRect().bottom > band() + 1);
  const blocks = (m) => [...m.children, ...m.querySelectorAll(":scope > ul > li, :scope > ol > li")];
  const runs = () => document.querySelectorAll("#entries > * > [data-entry=run]").length;
  // The last code line drawn inside its box: hidden lines and lines clipped
  // out of the box do not count.
  const lastShown = (code) => {
    const box = code.getBoundingClientRect(), lines = code.querySelectorAll(".l");
    for (let i = lines.length - 1; i >= 0; i--) {
      const r = lines[i].getBoundingClientRect();
      if (r.height > 0 && r.top < box.bottom - 1 && r.bottom > box.top + 1 && lines[i].checkVisibility()) return i + 1;
    }
    return 0;
  };
  // The page before Show all's own click handler runs, then 2 s later: how far
  // it moved, whether the block's first line is between the sticky top and
  // the composer, and how many patches landed meanwhile.
  window.addEventListener("click", (e) => {
    const b = e.target.closest && e.target.closest("[data-show-all]");
    if (b && !P.tap) P.tap = {at: performance.now() - P.t0, top: main.scrollTop, block: b.closest(".md-code")};
  }, true);
  P.held = () => {
    const t = P.tap;
    if (!t) return;
    const dock = document.getElementById("composer-dock");
    const bottom = dock ? dock.getBoundingClientRect().top : main.getBoundingClientRect().bottom;
    const first = t.block.querySelector(".l").getBoundingClientRect();
    t.result = {moved: +Math.abs(main.scrollTop - t.top).toFixed(2), first: first.top >= band() - 1 && first.bottom <= bottom + 1, patches: P.frames.filter((f) => f > t.at).length};
  };
  P.track = (n) => { const ref = firstVisible(); P.drift = {ref, top: ref.getBoundingClientRect().top, max: 0, left: n, seen: 0, runs: runs(), tool: false}; };
  const frame = () => {
    const now = performance.now() - P.t0;
    P.frames.push(Math.round(now));
    if (!P.msg) P.msg = [...document.querySelectorAll(".md-prose")].find((e) => !known.has(e.id)) || null;
    if (P.msg && P.textAt === null && P.msg.textContent.trim()) P.textAt = Math.round(now);
    if (P.msg) {
      const code = P.msg.querySelectorAll("pre code .l");
      if (P.codeAt === null && [...code].some((l) => l.textContent.trim())) P.codeAt = Math.round(now);
      const before = P.lines, added = code.length > before;
      if (added) { if (before > 0) P.grew++; P.lines = code.length; }
      const boxes = [...P.msg.querySelectorAll(".md-code")];
      boxes.forEach((b, i) => { const h = b.getBoundingClientRect().height; if (h < (P.heights[i] || 0) - 1) P.shrank++; P.heights[i] = h; });
      const codes = P.msg.querySelectorAll("pre code");
      const shown = [codes.length, codes.length ? lastShown(codes[codes.length - 1]) : 0];
      if (shown[0] > P.shown[0] || (shown[0] === P.shown[0] && shown[1] > P.shown[1])) { if (added && before > 0) P.saw++; P.shown = shown; }
      if (P.opened && !(boxes[0] && boxes[0].hasAttribute("data-all"))) P.reclosed++;
    }
    if (P.msg) {
      for (const n of blocks(P.msg)) if (!P.nodes.has(n)) P.nodes.set(n, {at: now, top: n.offsetTop});
      for (const [n, s] of P.nodes) {
        if (now - s.at < 700) continue;
        if (!n.isConnected) { P.replaced++; P.nodes.delete(n); continue; }
        if (n.getAnimations().length) P.refade++;
        if (Math.abs(n.offsetTop - s.top) > 1) { P.moved++; s.top = n.offsetTop; }
      }
    }
    if (P.drift && P.drift.left > 0) {
      P.drift.left--; P.drift.seen++;
      P.drift.max = Math.max(P.drift.max, Math.abs(P.drift.ref.getBoundingClientRect().top - P.drift.top));
      if (runs() > P.drift.runs) P.drift.tool = true;
    }
  };
  // The work row's clock counts up in the browser every second; it is no patch.
  const tick = (m) => { const e = m.target.nodeType === 1 ? m.target : m.target.parentElement; return !!(e && e.closest("#work-row-clock")); };
  let pending = false;
  new MutationObserver((ms) => { if (pending || ms.every(tick)) return; pending = true; requestAnimationFrame(() => { pending = false; frame(); }); })
    .observe(body, {childList: true, subtree: true, characterData: true});
  const poll = () => { if (P.turnAt === null && document.getElementById("composer-stop")) P.turnAt = Math.round(performance.now() - P.t0); if (!P.done) requestAnimationFrame(poll); };
  requestAnimationFrame(poll);
  P.report = () => {
    P.done = true;
    const f = P.frames.filter((t) => P.textAt !== null && t >= P.textAt);
    let end = f.length;
    while (end > 1 && f[end - 1] - f[end - 2] < 60) end--;
    const stream = f.slice(0, Math.max(end - 1, 1));
    let most = 0;
    for (let i = 0; i < stream.length; i++) { let j = i; while (j < stream.length && stream[j] - stream[i] < 1000) j++; most = Math.max(most, j - i); }
    const span = stream.length > 1 ? (stream[stream.length - 1] - stream[0]) / 1000 : 1;
    return {frames: f.length, burst: f.length - stream.length, most, perSecond: +(stream.length / span).toFixed(2), firstText: P.textAt === null || P.turnAt === null ? null : P.textAt - P.turnAt,
      codeText: P.codeAt === null || P.textAt === null ? null : P.codeAt - P.textAt, grew: P.grew, saw: P.saw, shrank: P.shrank,
      opened: P.opened, reclosed: P.reclosed, open: !!(P.msg && P.msg.querySelector(".md-code[data-all]")), tap: P.tap && P.tap.result,
      refade: P.refade, moved: P.moved, replaced: P.replaced, drift: P.drift && {max: +P.drift.max.toFixed(2), seen: P.drift.seen, tool: P.drift.tool}};
  };
  return 1;
}
JS

# One check as one run-code: CDP counts the socket's frames while the page
# watches, the reply starts (a send for anchor and anchor-up, POKE_URL for
# the rest), and the result comes back hex encoded once the turn has ended.
read -r -d '' run <<'JS'
async (page) => {
  const check = "@CHECK@";
  // run-code has no TextEncoder; the JSON it returns is ASCII.
  const hex = (s) => [...s].map((c) => c.charCodeAt(0).toString(16).padStart(2, "0")).join("");
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("Network.enable");
  let bytes = 0;
  cdp.on("Network.webSocketFrameReceived", (e) => { bytes += e.response.payloadData.length; });
  await page.evaluate(@OBSERVE@);
  if (check === "anchor-up") await page.request.get("@TOOL@");
  if (check === "fence") await page.request.get("@FENCE@");
  if (check === "anchor" || check === "anchor-up") {
    await page.locator("#composer-input").fill("@SAY@");
    await page.keyboard.press("Enter");
  } else {
    await page.request.get("@POKE@");
  }
  await page.waitForSelector("#composer-stop", {timeout: 20000});
  let mount = null;
  if (check === "anchor") {
    await page.waitForFunction(() => window.__pace.textAt !== null, null, {timeout: 20000});
    await page.waitForTimeout(100);
    await page.evaluate(() => window.__pace.track(20));
  } else if (check === "anchor-up") {
    // Pinned, before the reply fills the screen, so the end spacer is still
    // there, and before its tool starts, so thread:follow lands while the reader reads.
    await page.waitForFunction(() => window.__pace.textAt !== null, null, {timeout: 20000});
    const box = await page.locator("#thread-body").boundingBox();
    await page.mouse.move(box.x + box.width / 2, 400);
    await page.mouse.wheel(0, -300);
    await page.waitForTimeout(400);
    await page.evaluate(() => window.__pace.track(20));
  } else if (check === "reader") {
    // Past a screen of reply, so the page has followed it and 300 px up is reading.
    await page.waitForFunction(() => {
      const m = document.getElementById("main");
      return window.__pace.textAt !== null && m.scrollHeight - m.clientHeight > m.clientHeight;
    }, null, {timeout: 60000});
    const box = await page.locator("#thread-body").boundingBox();
    await page.mouse.move(box.x + box.width / 2, 400);
    await page.mouse.wheel(0, -300);
    await page.waitForTimeout(400);
    await page.evaluate(() => window.__pace.track(20));
  } else if (check === "fence") {
    // The tail of the block for 8 s once it shows Show all, a tap on it, and
    // where the block sits after 2 s more of patches.
    const handle = await page.waitForFunction(() => {
      const b = window.__pace.msg && window.__pace.msg.querySelector("[data-show-all]");
      return b && b.checkVisibility() ? window.__pace.msg.id : false;
    }, null, {timeout: 60000});
    const id = await handle.jsonValue();
    await page.waitForTimeout(8000);
    await page.locator("#" + id + " [data-show-all]").first().click();
    await page.evaluate(() => { window.__pace.opened = true; });
    await page.waitForTimeout(2000);
    await page.evaluate(() => window.__pace.held());
  } else if (check === "reload") {
    await page.waitForFunction(() => window.__pace.frames.length >= 6, null, {timeout: 20000});
    await page.reload();
    const handle = await page.waitForFunction(() => {
      if (!document.querySelector(".phx-connected")) return false;
      const prose = [...document.querySelectorAll(".md-prose")];
      const anims = document.getAnimations().filter((a) => a.effect && a.effect.target && a.effect.target.closest && a.effect.target.closest(".md-prose"));
      return {anims: anims.length, marked: prose.filter((p) => p.hasAttribute("data-streaming")).length, messages: prose.length};
    }, null, {timeout: 20000, polling: "raf"});
    mount = await handle.jsonValue();
  }
  await page.waitForSelector("#composer-stop", {state: "detached", timeout: 240000});
  await page.waitForTimeout(800);
  const report = mount ? {} : await page.evaluate(() => window.__pace.report());
  return hex(JSON.stringify({...report, mount, bytes}));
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

connected() {
  for _ in $(seq 1 40); do
    case "$(pw eval '() => !!document.querySelector(".phx-connected")' 2>/dev/null | sed -n '/^### Result/{n;p;q;}')" in
      true) return 0 ;;
    esac
    sleep 0.25
  done
  return 1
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
if c in ("stream", "fence"):
    if r["most"] > 3: miss.append("%d patches in 1 s" % r["most"])
    for k in ("refade", "moved", "replaced"):
        if r[k]: miss.append("%s %d" % (k, r[k]))
    m = "%s patches/s, %d frames (end burst %d), most %d in 1 s, %d frame bytes, first text %s ms" % (r["perSecond"], r["frames"], r["burst"], r["most"], r["bytes"], r["firstText"])
    if c == "fence":
        if r["codeText"] is None or r["codeText"] > 2000: miss.append("first code text %s ms after first text" % r["codeText"])
        if r["grew"] < 20: miss.append("code grew in %d patches" % r["grew"])
        if r["saw"] < 0.9 * r["grew"]: miss.append("the reader saw new code in %d of %d patches" % (r["saw"], r["grew"]))
        if r["shrank"]: miss.append("a code block shrank %d times" % r["shrank"])
        if not r["opened"]: miss.append("Show all never tapped")
        elif r["reclosed"] or not r["open"]: miss.append("Show all closed itself %d times" % r["reclosed"])
        t = r.get("tap") or {"moved": None, "first": False, "patches": 0}
        if r["opened"]:
            if t["patches"] < 1: miss.append("no patch landed in the 2 s after the tap")
            if t["moved"] is None or t["moved"] >= 2: miss.append("the page moved %s px in the 2 s after the tap" % t["moved"])
            if not t["first"]: miss.append("the first code line was off screen 2 s after the tap")
        m += ", first code text %s ms after first text, code grew in %d patches, the reader saw new code in %d, shrank %d, Show all closed %d times after a tap" % (r["codeText"], r["grew"], r["saw"], r["shrank"], r["reclosed"])
        m += ", 2 s after the tap the page had moved %s px over %d patches with the first line %s" % (t["moved"], t["patches"], "on screen" if t["first"] else "off screen")
elif c in ("anchor", "anchor-up", "reader"):
    d = r.get("drift") or {"max": 99, "seen": 0}
    if d["seen"] < 20: miss.append("only %d patches" % d["seen"])
    if c == "anchor-up" and not d.get("tool"): miss.append("no tool row in the tracked patches")
    if d["max"] > 1: miss.append("moved %s px" % d["max"])
    m = "first visible element moved %s px over %d patches" % (d["max"], d["seen"])
    if c == "anchor-up": m += ", tool row %s" % ("seen" if d.get("tool") else "not seen")
else:
    t = r.get("mount") or {}
    if t.get("anims", 1): miss.append("%s animations" % t.get("anims"))
    if t.get("marked", 1): miss.append("data-streaming on mount")
    m = "%s animations, %s of %s messages marked at mount" % (t.get("anims"), t.get("marked"), t.get("messages"))
print(("FAIL " + "; ".join(miss) if miss else "PASS") + " | " + m)
'
}

for width in $widths; do
  session="pace-probe-$width"
  sessions+=("$session")
  config "$width"
  pw open --config "$work/$width.json" >/dev/null 2>&1 || { echo "pace_probe: could not open $session" >&2; exit 2; }
  pw state-load "$state" >/dev/null 2>&1

  for check in $checks; do
    if [ "$check" = anchor-up ] && [ -z "$tool" ]; then row "$check" "FAIL TOOL_URL is not set | -"; continue; fi
    if [ "$check" = fence ] && [ -z "$fence" ]; then row "$check" "FAIL FENCE_URL is not set | -"; continue; fi
    pw goto "$base/chat/$thread" >/dev/null 2>&1
    connected || { row "$check" "FAIL page never connected | -"; continue; }
    sleep 0.5
    code="${run//@CHECK@/$check}"
    code="${code//@POKE@/$poke}"
    code="${code//@TOOL@/$tool}"
    code="${code//@FENCE@/$fence}"
    code="${code//@SAY@/$say}"
    code="${code//@OBSERVE@/$observe}"
    json="$(pw run-code "$code" | verdict)"
    printf '%s\n' "$json" >"$out/$width-$check.json"
    pw screenshot --filename="$out/$width-$check.png" >/dev/null 2>&1
    row "$check" "$(judge "$check" "$json")"
  done

  (cd "$work" && playwright-cli -s="$session" close >/dev/null 2>&1) || true
done

exit "$failed"
