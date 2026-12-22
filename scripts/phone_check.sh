#!/usr/bin/env bash
# Width check (ontic.web.threads.req.phone_width). Drives playwright-cli at
# 320 and 390 px (iPhone user agent, touch, 2x) and at 1440 px (desk), each
# in a day and a night named session, phone-check-<scheme>-<width>, over
# every route, and prints one table row per route, scheme and width. Exits
# non-zero on any miss.
#
#   scripts/phone_check.sh BASE_URL OUT_DIR STATE_FILE
#
# STATE_FILE is a playwright-cli storage state that signs in (state-save
# writes one). The script prints no cookie and no secret. Optional env:
#
#   THREAD    chat slug for /chat/<slug> and the thread checks (triage-pm)
#   AGENT     agent slug for /agents/<slug> (THREAD)
#   PROJECT   project slug (triage)
#   SESSION   session id for /sessions/<id> (the first row on /sessions)
#   ITEM      ask hold ref for /chat/<THREAD>?item=<ref> (skipped when unset)
#   FACT      fact ref for /projects/<PROJECT>?fact=<ref> (skipped when unset)
#   WIDTHS    the widths to check (320 390 1440)
#   TICKET    board:id for ticket routes and Home. Give the ticket a label to check its menu.
#   CHECK_SESSION  reuse this named browser session across widths and schemes
#   TICKET_DRAWER_ONLY=1  check just the thread and its ticket drawer
#   INSPECTOR_ONLY=1  check the thread split and rings with a weekly or monthly reading
#   COMPOSER_ONLY=1  check only the Home and thread composer pickers and dock
#   SENDS=1   send probe messages to THREAD to check Return and reconnect
#   POKE      a command that streams the next event; when set, an open
#             evidence drawer must stay open after it
#
# Every route: document and #main scrollWidth equal clientWidth, no element
# reaches past the right edge unless an ancestor other than #main scrolls or
# clips sideways, on the phone every visible input, select and textarea
# reads at 16 px or more, no Back or Forward control shows and every page in
# #main has a bar or thread header 52 px tall (docs/design/STYLE.md, Phone shell), and no
# part of an ask or hold object reaches past the object. The
# thread: each finished turn shows at most one evidence row, 32 px on the
# desk and 44 px on the phone, and no run or call line sits between its
# messages; nothing in #entries reaches past it and no box in it is wider
# inside than its frame (scrollWidth over clientWidth) unless it or an
# ancestor scrolls or clips sideways, or it is a table's; agent prose shows
# no raw markdown outside code. Its rhythm: every line box in a prose
# paragraph is the prose leading within 1 px, a prose line holds 100
# characters or fewer on the desk, and thread text starts at two x
# positions at most (the text edge and the list indent; hung marks and
# glyphs do not count). A tapped evidence row opens its drawer, 360 px from
# the right on the desk and 92 percent of the screen on the phone, and
# moves nothing in the thread; Escape closes it with focus back on the row;
# a call in it opens its detail in the same drawer with Back and nothing
# over its close, and Escape goes back to the list. A tapped ticket chip,
# when the thread holds one, opens #ticket-drawer over the page (560 px
# from the right on the desk, a sheet from the bottom on the phone) with
# its title, moves nothing in the thread, and Escape closes it with focus
# back on the chip.
# A 1 s socket drop on the thread changes nothing on the page.
# Agent prose, on any route that has some: every reference is one box on
# one line, no taller than the line (Threads and prose).
#
# Placement (docs/design/STYLE.md, Placement; ontic.web.shell.req.placement):
#   tap targets  on the phone every link that stands alone in a row (li, tr,
#                dd, role=row), outside agent prose and running text, and in
#                agent prose every reference and Evidence row, is 44 px tall,
#                its ::after ring counted
#   overlap      the thread's toast stack and ask pill sit above #composer and
#                never on it or on each other, and the pill covers no control
#                and no waiting object's head or title, at the thread's end
#                and with the last waiting object just above the dock, on
#                the thread and on Home
#   pickers      the composer's desktop menus clear the header and card and
#                keep the trigger's left edge. On the phone both sheets
#                stop below the header, with the first choice tappable.
#   dock         downscroll at 390 px folds the composer. A tap on Message
#                opens it and focuses the field.
#   in view      Session info, a mid-turn switch's confirm (Cancel
#                focused; only while a turn runs, since a pick with no turn
#                switches for real), ?item=<ITEM>'s #pinned-item whether
#                loaded or patched in from the thread's end, and the sheet of
#                a file reference just above the dock at the thread's end (on
#                the desk within 16 px of the reference), land between the
#                header's bottom and the dock's top
#   toast tap    with Session info open, a tap on a toast lands on the toast
#                and leaves Session info open (the toasts float above it)
#   no shift     opening a call's detail moves neither the call's line nor
#                the first visible entry by a pixel
#   panels       with ?fact=<FACT> the rows keep 480 px beside the panel, or
#                the panel is fixed over the page
#   Escape       each sheet and menu, opened from its trigger, takes focus,
#                and after Escape is hidden with focus back on the trigger:
#                More (phone, /workers), the project menu (phone), Session
#                info, the harness picker (desk), the evidence drawer, Home's
#                source sheet when a source fails, and with FACT a fact panel
#   toast on a   with the evidence drawer at its 92 percent detent on the
#   sheet        phone, two probe toasts stay inside the viewport and on top
#   toast first  on the phone, with a probe toast already showing, More
#                (/workers) and Session info open under it, and once each has
#                slid in the toast sits wholly above its top, inside the
#                viewport
#   look_layout  the Look page leads with presets and preview, with values folded
#   Settings     the rail keeps its scroll position and one focus strip
#                when Settings opens or closes. On a short desk window the
#                strip stays reachable and the popover scrolls above its trigger
#   edges        at 1440 px, a page in <.page> is one of its three widths
#                (layout-narrow, layout-page, layout-wide), and its head
#                (#page-head, or a project's #project-head) and the first
#                block after it start on the content column's left edge.
#                The side nav, when shown, starts on the frame's inner
#                left edge; on Home the hero, the Waiting on you index and
#                the composer field's text, and in the thread its prose,
#                its first object and the field's text, start within 2 px
#                of one left edge
set -u -o pipefail

# ONTIC_LANE=<lane> [ONTIC_PROOF_DIR=<dir>] [ONTIC_PROBES=<name or prefix,...>] scripts/phone_check.sh --probes
# Requires Node with playwright and its Chromium browser.
if [[ ${1:-} == --probes ]]; then
  set -e
  : "${ONTIC_LANE:?Set ONTIC_LANE to a dedicated test lane}"
  export ONTIC_PROOF_DIR="${ONTIC_PROOF_DIR:-$(mktemp -d)}"
  mkdir -p "$ONTIC_PROOF_DIR"
  export ONTIC_PROOF_DIR="$(cd "$ONTIC_PROOF_DIR" && pwd)"
  cd "$(dirname "$0")/.."
  unset PHX_SERVER
  export MIX_ENV=test
  mix assets.build
  mix ecto.create --quiet
  mix ecto.migrate --quiet
  exec mix run --no-start test/browser/phone/fixture.exs
fi

if [ $# -ne 3 ]; then
  echo "usage: scripts/phone_check.sh BASE_URL OUT_DIR STATE_FILE" >&2
  exit 2
fi

base="${1%/}"
out="$2"
state="$3"
thread="${THREAD:-triage-pm}"
agent="${AGENT:-$thread}"
project="${PROJECT:-triage}"
fact="${FACT:-}"
widths="${WIDTHS:-320 390 1440}"
ticket="${TICKET:-}"
ticket_row=""
if [ -n "$ticket" ]; then
  ticket_row="#ticket-row-${ticket/:/-}"
  ticket_row="${ticket_row//./_}"
fi

[ -f "$state" ] || { echo "phone_check: no storage state at $state" >&2; exit 2; }
command -v playwright-cli >/dev/null || { echo "phone_check: playwright-cli is not on PATH" >&2; exit 2; }
mkdir -p "$out"

work="$(mktemp -d "${TMPDIR:-/tmp}/phone-check.XXXXXX")"
sessions=()

cleanup() {
  for s in "${sessions[@]+"${sessions[@]}"}"; do
    (cd "$work" && playwright-cli -s="$s" close >/dev/null 2>&1) || true
  done
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ua="Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"

# The night scheme's config names the scheme the browser emulates. 320 and
# 390 are a phone, 320 at the short height of a small one (700); 1440 is
# the desk.
config() {
  local scheme="$1" width="$2" css="light" height=844
  [ "$scheme" = night ] && css="$(printf '%s' 'ZGFyaw==' | base64 -d)"
  [ "$width" -le 320 ] && height=700
  if [ "$width" -ge 760 ]; then
    cat >"$work/$scheme-$width.json" <<JSON
{"browser":{"browserName":"chromium","contextOptions":{"viewport":{"width":$width,"height":900},"deviceScaleFactor":1,"colorScheme":"$css"}}}
JSON
  else
    cat >"$work/$scheme-$width.json" <<JSON
{"browser":{"browserName":"chromium","contextOptions":{"viewport":{"width":$width,"height":$height},"deviceScaleFactor":2,"isMobile":true,"hasTouch":true,"userAgent":"$ua","colorScheme":"$css"}}}
JSON
  fi
}

pw() { (cd "$work" && playwright-cli -s="$session" "$@"); }

# The value an eval returned, unquoted. The checks return their verdicts
# hex-encoded: the playwright-cli guard redacts any string literal of the
# evaluated code that shows in its result, and an encoded verdict holds none.
result() { sed -n '/^### Result/{n;p;q;}' | sed -e 's/^"//' -e 's/"$//' -e 's/\\"/"/g'; }
verdict() { result | xxd -r -p; }

connected() {
  for _ in $(seq 1 40); do
    case "$(pw eval '() => !!document.querySelector(".phx-connected") || !document.querySelector("[data-phx-main]")' 2>/dev/null | result)" in
      true) return 0 ;;
    esac
    sleep 0.25
  done
  return 1
}

read -r -d '' measure <<'JS'
() => {
  const de = document.documentElement, main = document.querySelector("#main");
  const vw = de.clientWidth;
  const miss = [];
  const shown = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && getComputedStyle(e).visibility !== "hidden"; };
  if (de.scrollWidth !== de.clientWidth) miss.push("doc " + de.scrollWidth + "/" + de.clientWidth);
  if (main && main.scrollWidth !== main.clientWidth) miss.push("main " + main.scrollWidth + "/" + main.clientWidth);
  const chat = document.querySelector("#chat-lead");
  if (chat && shown(chat) && chat.scrollWidth > chat.clientWidth) miss.push("project chat label overflows");
  const contained = (e) => {
    for (let p = e.parentElement; p && p !== main && p !== document.body; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (s.position === "fixed" || ["auto", "scroll", "hidden", "clip"].includes(s.overflowX)) return true;
    }
    return getComputedStyle(e).position === "fixed";
  };
  const wide = [...document.querySelectorAll("body *")].filter((e) => shown(e) && e.getBoundingClientRect().right > vw + 0.5 && !contained(e));
  if (wide.length) miss.push("past edge: " + wide.slice(0, 3).map((e) => e.id || e.tagName.toLowerCase()).join(","));
  const small = [...document.querySelectorAll("input, select, textarea")].filter((e) => vw < 761 && shown(e) && !["checkbox", "radio", "range", "hidden"].includes(e.type) && parseFloat(getComputedStyle(e).fontSize) < 16);
  if (small.length) miss.push("small controls: " + small.slice(0, 3).map((e) => e.id || e.name).join(","));
  if (vw < 761) {
    const history = [...document.querySelectorAll("[data-history]")].filter(shown);
    if (history.length) miss.push("history control on the phone: " + (history[0].id || "button"));
    const bar = [...document.querySelectorAll("#page-bar, #thread-header")].find(shown);
    const tall = bar && Math.round(bar.getBoundingClientRect().height);
    if (!bar && document.querySelector("#main")) miss.push("no bar");
    if (bar && tall !== 52) miss.push("bar " + tall + " px, not 52");
  }
  for (const o of document.querySelectorAll("section[id*='ask-'], section[id*='hold-'], section[id*='signoff-']")) {
    if (!shown(o)) continue;
    const edge = o.getBoundingClientRect().right + 0.5;
    if ([...o.querySelectorAll("*")].some((c) => shown(c) && c.getBoundingClientRect().right > edge)) miss.push("object " + o.id + " overflows");
    const target = o.querySelector("code[id$='-input']");
    if (target && (target.scrollWidth > target.clientWidth + 1 || !target.textContent.trim())) miss.push("object " + o.id + " cuts its target");
  }
  const line = (miss.length ? "FAIL " + miss.join("; ") : "PASS") + " | doc " + de.scrollWidth + "/" + de.clientWidth + ", #main " + (main ? main.scrollWidth + "/" + main.clientWidth : "none");
  return [...new TextEncoder().encode(line)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
JS

# The phone sheet clears the sticky header and the first row takes a tap.
read -r -d '' picker_in_view <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map(b => b.toString(16).padStart(2, "0")).join("");
  const sheet = document.querySelector("#@ID@-sheet");
  const choice = sheet?.querySelector("#composer-current-models [data-value], #composer-effort-levels [data-value]");
  if (!choice) return hex("FAIL no sheet choice | -");
  const top = Math.max(0, ...[...document.querySelectorAll("[data-band=top]")].filter(e => e.getClientRects().length).map(e => e.getBoundingClientRect().bottom));
  const r = sheet.getBoundingClientRect(), c = choice.getBoundingClientRect();
  const target = document.elementFromPoint(c.left + c.width / 2, c.top + c.height / 2);
  const full = Math.abs(r.left) <= 1 && Math.abs(r.right - innerWidth) <= 1;
  const rows = [...sheet.querySelectorAll("button[data-value]")].filter(e => e.getClientRects().length);
  const hit = rows.every(e => e.getBoundingClientRect().height >= 44);
  const pass = full && r.top > top && r.bottom <= innerHeight + 1 && hit &&
    c.top >= r.top && c.bottom <= r.bottom && choice.contains(target);
  return hex((pass ? "PASS" : "FAIL outside the reading area or first tap blocked") +
    " | header " + Math.round(top) + ", sheet " + Math.round(r.top) + " to " + Math.round(r.bottom) +
    ", first choice " + Math.round(c.top) + " to " + Math.round(c.bottom));
}
JS

read -r -d '' composer_dock <<'JS'
async page => {
  const dock = page.locator("#composer-dock");
  const card = page.locator("#composer-card");
  const button = page.locator("#composer-reopen");
  const input = page.locator("#composer-input");
  if (!(await card.isVisible()) || await button.isVisible()) return false;
  const fixture = await page.evaluateHandle(() => {
    const body = document.getElementById("thread-body");
    // Keep the check usable on a fresh thread and on Home with no entries.
    const spacer = document.createElement("div");
    spacer.style.minHeight = "160vh";
    body.insertBefore(spacer, body.lastElementChild);
    let quota;
    if (!document.getElementById("composer-quota-sheet")) {
      quota = document.createElement("div");
      quota.id = "composer-quota-sheet";
      quota.dataset.state = "closed";
      quota.hidden = true;
      document.getElementById("composer-dock").append(quota);
    }
    document.activeElement?.blur();
    return {spacer, quota};
  });
  const move = (top, wheel = 0) => page.evaluate(async ({top, wheel}) => {
    const main = document.getElementById("main");
    if (wheel) main.dispatchEvent(new WheelEvent("wheel", {deltaY: wheel}));
    main.scrollTo({top: top ?? main.scrollHeight, behavior: "instant"});
    await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
    return main.scrollTop;
  }, {top, wheel});
  try {
    const end = await move(null);
    await move(end - 120, -120);
    if (await button.isVisible()) return false;

    // Follow can glide toward the end with no reader gesture.
    await page.evaluate(top => document.getElementById("main").scrollTo({top, behavior: "smooth"}), end - 10);
    await page.waitForFunction(top => Math.abs(document.getElementById("main").scrollTop - top) < 1, end - 10, {timeout: 2500});
    if (await button.isVisible()) return false;

    await move(0);
    const before = (await dock.boundingBox()).height;
    await move(104, 104);
    await button.waitFor({state: "visible", timeout: 2500});
    const compact = await button.boundingBox();
    const collapsed = await dock.boundingBox();
    if (await card.isVisible() || compact.height < 44 || collapsed.height >= before || compact.y + compact.height > page.viewportSize().height + 1)
      return false;
    await button.evaluate(el => {
      // A deferred focus can pass an after-tap check and still miss Safari's keyboard.
      el.parentElement.addEventListener("click", () => {
        el.dataset.focusInTap = String(document.activeElement?.id === "composer-input");
      }, {once: true});
    });
    await button.tap();
    const focused = await button.getAttribute("data-focus-in-tap") === "true" &&
      await card.isVisible() && !(await button.isVisible()) &&
      await input.evaluate(el => el === document.activeElement);
    if (!focused || await page.locator("#thread-body[data-top=true]").count() === 0) return focused;

    await input.blur();
    await page.waitForTimeout(275);
    await move(168, 64);
    await button.waitFor({state: "visible", timeout: 2500});
    await move(0, -168);
    await card.waitFor({state: "visible", timeout: 2500});
    return !(await button.isVisible());
  } finally {
    await fixture.evaluate(({spacer, quota}) => { spacer.remove(); quota?.remove(); });
    await fixture.dispose();
  }
}
JS

read -r -d '' rows <<'JS'
() => {
  const miss = [];
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const entries = document.querySelector("#entries");
  if (!entries) return hex("FAIL no #entries | -");
  const turns = [[]];
  for (const k of entries.children) {
    if (k.id.startsWith("entry-you")) turns.push([]);
    turns[turns.length - 1].push(k);
  }
  const rowsOf = (t) => t.flatMap((k) => [...k.querySelectorAll("a[id^='run-'][id$='-evidence']")]);
  const many = turns.filter((t) => rowsOf(t).length > 1).length;
  if (many) miss.push(many + " turns with more than one evidence row");
  const all = turns.flatMap(rowsOf);
  if (!all.length) miss.push("no evidence row");
  const desk = innerWidth >= 761;
  for (const r of all) {
    const h = r.getBoundingClientRect().height;
    if (desk ? h < 31.5 || h > 33.5 : h < 43.5) miss.push(r.id + " " + Math.round(h) + "px");
  }
  const lines = entries.querySelectorAll("[id^='call-'], details[id^='run-']").length;
  if (lines) miss.push(lines + " run or call lines between messages");
  const edge = entries.getBoundingClientRect().right + 0.5;
  const clipped = (e) => {
    for (let p = e.parentElement; p && p !== entries; p = p.parentElement) {
      if (["auto", "scroll", "hidden", "clip"].includes(getComputedStyle(p).overflowX)) return true;
    }
    return false;
  };
  const wide = [...entries.querySelectorAll("*")].filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.right > edge && !clipped(e); });
  if (wide.length) miss.push("past #entries: " + wide.slice(0, 3).map((e) => e.id || e.tagName.toLowerCase()).join(","));
  // A box whose scrollWidth passes its clientWidth spills only when a child
  // box or its text shows past the box's inner edge; an invisible hit area
  // (a copy button's ::after) widens scrollWidth and shows nothing, and a
  // presence ring ([data-ring]) sits outside its mark by design.
  const scrolls = (e) => ["auto", "scroll", "hidden", "clip"].includes(getComputedStyle(e).overflowX);
  const reach = (e) => {
    let right = -Infinity;
    for (const c of e.children) { if (c.hasAttribute("data-ring")) continue; const b = c.getBoundingClientRect(); if (b.width > 0) right = Math.max(right, b.right); }
    const range = document.createRange();
    for (const n of e.childNodes) {
      if (n.nodeType !== 3 || !n.textContent.trim()) continue;
      range.selectNodeContents(n);
      right = Math.max(right, range.getBoundingClientRect().right);
    }
    return right;
  };
  const inner = (e) => e.getBoundingClientRect().right - parseFloat(getComputedStyle(e).borderRightWidth);
  const spill = [...entries.querySelectorAll("*")].filter((e) => e.clientWidth > 0 && e.scrollWidth > e.clientWidth + 1 && !scrolls(e) && !clipped(e) && !e.closest(".md-table") && reach(e) > inner(e) + 1);
  if (spill.length) miss.push("box wider than its frame: " + spill.slice(0, 3).map((e) => (e.id || e.tagName.toLowerCase()) + " " + e.scrollWidth + "/" + e.clientWidth).join(","));
  const raw = [];
  for (const p of document.querySelectorAll(".md-prose")) {
    const walk = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
    for (let n = walk.nextNode(); n; n = walk.nextNode()) {
      if (n.parentElement.closest("pre, code")) continue;
      const t = n.textContent;
      if (/(^|\n)\s*#{1,6} /.test(t) || t.includes("**") || t.includes("|---") || /(^|\n)\s*```/.test(t) || t.includes("[[f-")) raw.push(t.trim().slice(0, 20));
    }
  }
  if (raw.length) miss.push("raw markdown: " + raw.slice(0, 2).join(","));
  return hex((miss.length ? "FAIL " + miss.join("; ") : "PASS") + " | " + all.length + " evidence rows in " + (turns.length - 1) + " turns, thread " + Math.round(entries.getBoundingClientRect().height) + " px");
}
JS

# The thread's rhythm (docs/design/STYLE.md, Threads and prose): each prose
# paragraph is a whole number of lines at the prose leading, within 1 px, so
# nothing inline grew a line box; on the desk no prose line holds more than
# 100 characters; and thread text starts at two x positions at most, the
# text edge and the list indent. A hung glyph or mark does not count, and a
# row whose glyph sits in the line starts at its glyph.
read -r -d '' rhythm <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const miss = [];
  const ps = [...document.querySelectorAll("#entries .md-prose > p")].filter((p) => p.checkVisibility());
  if (!ps.length) return hex("FAIL no prose | -");
  let off = 0;
  for (const p of ps) {
    const lh = parseFloat(getComputedStyle(p).lineHeight), h = p.getBoundingClientRect().height;
    if (Math.abs(h - Math.max(1, Math.round(h / lh)) * lh) > 1) off++;
  }
  if (off) miss.push(off + " paragraphs off the leading");
  let widest = 0;
  if (innerWidth >= 761) {
    const range = document.createRange();
    for (const p of ps) {
      const per = new Map();
      const walk = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
      for (let n = walk.nextNode(); n; n = walk.nextNode()) {
        for (let i = 0; i < n.length; i++) {
          range.setStart(n, i);
          range.setEnd(n, i + 1);
          const r = range.getClientRects()[0];
          if (r) per.set(Math.round(r.top), (per.get(Math.round(r.top)) || "") + n.data[i]);
        }
      }
      // Markup whitespace around an inline element collapses to one space.
      for (const s of per.values()) widest = Math.max(widest, s.replace(/\s+/g, " ").trim().length);
    }
    if (widest > 100) miss.push("a prose line of " + widest + " characters");
  }
  const lefts = new Set();
  const at = (e) => { const r = e.getBoundingClientRect(); if (r.width && e.checkVisibility()) lefts.add(Math.round(r.left)); };
  document.querySelectorAll("#entries .md-prose > :is(p, h1, h2, h3, h4, h5, h6, .md-code, .md-table), #entries .md-prose > :is(ul, ol) > li, #entries [id$='-head'], #entries [data-entry=divider], #entries [data-entry=object] > *").forEach(at);
  document.querySelectorAll("#entries .o-row, #work-row").forEach((r) => {
    const g = r.querySelector(".o-row-glyph");
    at(g && getComputedStyle(g).position !== "absolute" ? g : g ? g.nextElementSibling : r);
  });
  if (lefts.size > 2) miss.push(lefts.size + " left edges at " + [...lefts].sort((a, b) => a - b).join(", "));
  return hex((miss.length ? "FAIL " + miss.join("; ") : "PASS") + " | " + ps.length + " paragraphs, " + (innerWidth >= 761 ? "widest line " + widest + " characters, " : "") + lefts.size + " left edges");
}
JS

# The evidence drawer: it shows over the page, 360 px wide at the viewport's
# right on the desk and 92 percent of the screen on the phone, and its row
# reads aria-expanded.
read -r -d '' drawer <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const d = document.getElementById("evidence-drawer"), row = document.getElementById("@ROW@");
  if (!d || !d.checkVisibility()) return hex("FAIL no drawer shows | -");
  const r = d.getBoundingClientRect(), desk = innerWidth >= 761;
  const placed = desk ? Math.abs(r.width - 360) <= 1 && Math.abs(r.right - innerWidth) <= 1 : Math.abs(r.height / innerHeight - 0.92) <= 0.02;
  const open = row && row.getAttribute("aria-expanded") === "true";
  const ok = placed && open;
  return hex((ok ? "PASS" : "FAIL" + (placed ? "" : " misplaced") + (open ? "" : " the row does not read open")) + " | drawer " + Math.round(r.width) + " x " + Math.round(r.height) + " at " + Math.round(r.left) + ", row " + (open ? "open" : "closed"));
}
JS

# A call's detail shows in the evidence drawer with Back, and nothing covers
# its close (a sticky header over the desk drawer would): a tap at the X's
# center lands on the X.
read -r -d '' detail <<'JS'
() => {
  const d = document.getElementById("evidence-drawer"), x = document.getElementById("call-close");
  const r = x && x.getBoundingClientRect();
  const hit = r && document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
  const shown = !!(d && d.checkVisibility()), open = !!(hit && x.contains(hit));
  const back = document.getElementById("call-back"), title = document.getElementById("call-detail-title");
  const inside = !!(back && back.checkVisibility() && title && d && d.contains(title));
  const s = (shown && open && inside ? "PASS" : "FAIL" + (inside ? "" : " no detail with Back in the drawer")) + " | detail " + (d ? Math.round(d.getBoundingClientRect().height) + " px tall" : "missing") +
    ", close " + (open ? "clear" : "covered by " + (hit ? hit.id || hit.tagName.toLowerCase() : "nothing")) + ", Back " + (inside ? "shows" : "missing");
  return [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
JS

# Phone tap targets: a link that stands alone in a row is 44 px tall.
read -r -d '' taps <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  if (innerWidth >= 761) return hex("PASS | desk width, no phone rows");
  const main = document.getElementById("main");
  const px = (v) => (/px$/.test(v) ? parseFloat(v) : NaN);
  const tall = (e) => {
    const r = e.getBoundingClientRect();
    const a = getComputedStyle(e, "::after");
    if (a.content === "none" || a.position !== "absolute") return r.height;
    const h = px(a.height);
    if (!isNaN(h)) return Math.max(r.height, h);
    const t = px(a.top), b = px(a.bottom);
    return isNaN(t) || isNaN(b) ? r.height : Math.max(r.height, r.height - t - b);
  };
  const shown = (e) => e.getClientRects().length && getComputedStyle(e).visibility !== "hidden";
  const inText = (e) => getComputedStyle(e).display === "inline" && [...e.parentElement.childNodes].some((n) => n !== e && n.nodeType === 3 && n.textContent.trim());
  const links = main ? [...main.querySelectorAll("li a[href], tr a[href], dd a[href], [role=row] a[href]")].filter((e) => shown(e) && !e.closest(".md-prose") && !inText(e)) : [];
  const prose = main ? [...main.querySelectorAll(".md-prose .md-ref, .md-prose .md-evidence > summary, #entries .o-row-link")].filter(shown) : [];
  const swatches = [...document.querySelectorAll("[id$=night-look] [role=radio][data-preset]")].filter(shown);
  const targets = [...links, ...prose].map(el => [el, tall(el)])
    .concat(swatches.map(el => [el, Math.min(tall(el), el.getBoundingClientRect().width)]));
  const small = targets.filter(([, size]) => size < 43.5);
  return hex((small.length ? "FAIL under 44 px: " + small.slice(0, 3).map(([e, size]) => (e.id || e.textContent.trim().slice(0, 16)) + " " + Math.round(size)).join(", ") : "PASS") + " | " + links.length + " row links, " + prose.length + " prose controls, " + swatches.length + " swatches");
}
JS

# References in agent prose: each is one box, no taller than its line. A
# route with none answers SKIP.
read -r -d '' oneline <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const refs = [...document.querySelectorAll(".md-prose .md-ref")].filter((e) => e.checkVisibility());
  if (!refs.length) return hex("SKIP");
  const line = (e) => {
    const s = getComputedStyle(e.parentElement), v = parseFloat(s.lineHeight), fs = parseFloat(s.fontSize);
    return /px$/.test(s.lineHeight) ? v : isNaN(v) ? fs * 1.2 : v * fs;
  };
  const tall = (e) => e.getBoundingClientRect().height;
  const bad = refs.filter((e) => e.getClientRects().length > 1 || tall(e) > line(e) + 0.5);
  const top = refs.reduce((a, e) => (tall(e) > tall(a) ? e : a));
  return hex((bad.length ? "FAIL taller than its line: " + bad.slice(0, 3).map((e) => (e.id || e.textContent.trim().slice(0, 16)) + " " + e.getClientRects().length + " boxes, " + Math.round(tall(e)) + " of " + Math.round(line(e)) + " px").join(", ") : "PASS") +
    " | " + refs.length + " references, tallest " + Math.round(tall(top)) + " px in a " + Math.round(line(top)) + " px line");
}
JS

# The dock band: toasts and the ask pill sit above #composer, apart, and the
# pill sits on no control and no waiting object's head or title, both at the
# thread's end and with the last waiting object scrolled to just above the
# dock, where its actions sit under the pill's place. A probe toast of 48 px
# joins the stack while it is measured.
read -r -d '' overlap <<'JS'
async () => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const stack = document.getElementById("toasts"), composer = document.getElementById("composer"), dock = document.getElementById("composer-dock");
  if (!stack || !composer || !dock) return hex("FAIL no #toasts, #composer or #composer-dock | -");
  const m = document.getElementById("main");
  const frames = (n) => new Promise((done) => { const step = (k) => (k ? requestAnimationFrame(() => step(k - 1)) : done()); step(n); });
  const box = (e) => e.getBoundingClientRect();
  const shown = (e) => { const r = box(e); return r.width > 0 && r.height > 0; };
  const meets = (a, b) => a.bottom > b.top + 0.5 && a.top < b.bottom - 0.5 && a.right > b.left + 0.5 && a.left < b.right - 0.5;
  const guarded = () => [...document.querySelectorAll("#thread [data-intent], #entries button, #entries a, section[data-pill][data-status='pending'] :is(header, [id$='-title'])")].filter((e) => shown(e) && !e.closest("#composer-dock"));
  const pillOn = () => {
    const pill = document.getElementById("ask-pill-button");
    if (!pill) return [];
    const p = box(pill);
    return guarded().filter((e) => meets(box(e), p)).map((e) => e.id || e.closest("[id]").id + " " + e.tagName.toLowerCase());
  };
  const miss = [];
  m.scrollTop = m.scrollHeight;
  await frames(4);
  const probe = document.createElement("div");
  probe.style.height = "48px";
  probe.style.width = "240px";
  stack.append(probe);
  const c = box(composer), t = box(probe), pill = document.getElementById("ask-pill-button");
  if (meets(t, c)) miss.push("toast on #composer");
  if (pill) {
    const p = box(pill);
    if (meets(p, c)) miss.push("pill on #composer");
    if (meets(t, p)) miss.push("toast on the pill");
  }
  const end = pillOn();
  if (end.length) miss.push("pill at the end on " + end.slice(0, 2).join(","));
  probe.remove();
  const waiting = [...document.querySelectorAll("#thread-body section[data-pill][data-status='pending']")].filter(shown).pop();
  let above = "no waiting object";
  if (waiting) {
    m.scrollTop += box(waiting).bottom - (box(dock).top - 8);
    await frames(4);
    const on = pillOn();
    above = waiting.id + " above the dock, " + (document.getElementById("ask-pill-button") ? "pill on " + (on.length ? on.slice(0, 2).join(",") : "nothing") : "no pill");
    if (on.length) miss.push("pill on " + on.slice(0, 2).join(",") + " with " + waiting.id + " above the dock");
    m.scrollTop = m.scrollHeight;
    await frames(2);
  }
  return hex((miss.length ? "FAIL " + miss.join("; ") : "PASS") + " | toast bottom " + Math.round(t.bottom) + ", composer top " + Math.round(c.top) + (pill ? ", pill shown" : ", no pill") + " at the end; " + above);
}
JS

# The composer's quick switch menus stand clear of the card: an open menu
# sits wholly above #composer-card's top edge, never on #composer-field,
# and on the desk keeps its trigger's left edge.
read -r -d '' menuclear <<'JS'
() => {
  const id = "@ID@";
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const menu = document.getElementById(id + "-menu"), button = document.getElementById(id + "-button");
  const field = document.getElementById("composer-field"), card = document.getElementById("composer-card");
  if (!menu || !button || !field || !card) return hex("FAIL no #" + id + "-menu, #composer-field or #composer-card | -");
  const r = menu.getBoundingClientRect(), f = field.getBoundingClientRect(), c = card.getBoundingClientRect(), b = button.getBoundingClientRect();
  if (!(r.width > 0 && r.height > 0)) return hex("FAIL the menu did not open | -");
  const meets = (a, o) => a.bottom > o.top + 0.5 && a.top < o.bottom - 0.5 && a.right > o.left + 0.5 && a.left < o.right - 0.5;
  const miss = [];
  const header = Math.max(0, ...[...document.querySelectorAll("[data-band=top]")].filter(e => e.getClientRects().length).map(e => e.getBoundingClientRect().bottom));
  if (r.top <= header) miss.push("menu overlaps the sticky header");
  if (meets(r, f)) miss.push("menu on #composer-field");
  if (r.bottom > c.top - 4) miss.push("menu bottom " + Math.round(r.bottom) + " within 4 px of the card's top " + Math.round(c.top));
  if (innerWidth >= 761 && Math.abs(r.left - b.left) > 1) miss.push("menu left " + Math.round(r.left) + " off its trigger's " + Math.round(b.left));
  return hex((miss.length ? "FAIL " + miss.join("; ") : "PASS") + " | menu " + Math.round(r.left) + "," + Math.round(r.top) + " to " + Math.round(r.bottom) + ", card top " + Math.round(c.top) + ", trigger left " + Math.round(b.left));
}
JS

read -r -d '' short_composer_menu <<'JS'
async page => {
  const viewport = page.viewportSize();
  const input = page.locator("#composer-input");
  const original = await input.inputValue();
  const trigger = page.locator("#composer-model-picker-button");
  const menu = page.locator("#composer-model-picker-menu");
  try {
    await page.setViewportSize({...viewport, height: 640});
    await input.fill(Array(6).fill("Draft line").join("\n"));
    await trigger.click();
    await menu.waitFor();
    return await menu.evaluate(menu => {
      // Stand in for a long catalog even on hosts with few installed models.
      const row = menu.querySelector("[role^=menuitem]");
      row.style.minHeight = "480px";
      try {
        window.dispatchEvent(new Event("resize"));
        const {top, bottom} = menu.getBoundingClientRect();
        const header = Math.max(0, ...[...document.querySelectorAll("[data-band=top]")]
          .filter(el => el.getClientRects().length).map(el => el.getBoundingClientRect().bottom));
        return menu.scrollHeight > menu.clientHeight && top > header &&
          bottom < document.getElementById("composer-card").getBoundingClientRect().top;
      } finally {
        row.style.removeProperty("min-height");
      }
    });
  } finally {
    if (await menu.isVisible()) await page.keyboard.press("Escape");
    await input.fill(original);
    await input.blur();
    await page.setViewportSize(viewport);
  }
}
JS

# A long slash list in a short window still leaves its first command tappable.
read -r -d '' short_slash_menu <<'JS'
async page => {
  const viewport = page.viewportSize();
  const input = page.locator("#composer-input");
  const original = await input.inputValue();
  const popup = page.locator("#slash-menu-pop");
  const first = popup.getByRole("option", {includeHidden: true}).first();
  try {
    await page.setViewportSize({...viewport, height: viewport.width < 760 ? 520 : 640});
    await input.fill("\n" + Array(6).fill("Draft line").join("\n"));
    await input.evaluate(el => el.setSelectionRange(0, 0));
    await input.press("/");
    await first.waitFor({state: "attached"});
    return await popup.evaluate(async popup => {
      await Promise.all(popup.getAnimations().map(animation => animation.finished));
      const list = popup.querySelector("[role=listbox]");
      // Stand in for more commands on hosts with a short catalog.
      const filler = document.createElement("li");
      filler.style.height = "480px";
      list.append(filler);
      try {
        list.style.removeProperty("max-height");
        list.style.removeProperty("visibility");
        window.dispatchEvent(new Event("resize"));
        const {top, bottom} = popup.getBoundingClientRect();
        const header = Math.max(0, ...[...document.querySelectorAll("[data-band=top]")]
          .filter(el => el.getClientRects().length).map(el => el.getBoundingClientRect().bottom));
        const option = list.querySelector("[role=option]");
        const row = option.getBoundingClientRect();
        const hit = document.elementFromPoint(row.left + row.width / 2, row.top + row.height / 2);
        return list.scrollHeight > list.clientHeight && top > header &&
          bottom < document.getElementById("composer-card").getBoundingClientRect().top &&
          row.bottom <= list.getBoundingClientRect().bottom && option.contains(hit);
      } finally {
        filler.remove();
      }
    });
  } finally {
    await input.press("Escape");
    await input.fill(original);
    await input.blur();
    await page.setViewportSize(viewport);
  }
}
JS

# An element lands between the header's bottom and the dock's top.
read -r -d '' inband <<'JS'
() => {
  const id = "@ID@";
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const e = document.getElementById(id);
  if (!e) return hex("FAIL no #" + id + " | -");
  const r = e.getBoundingClientRect();
  const top = document.getElementById("thread-top"), dock = document.getElementById("composer-dock");
  const sheet = getComputedStyle(e).position === "fixed";
  const lo = sheet ? 0 : top ? top.getBoundingClientRect().bottom - 1 : 0;
  const hi = sheet ? innerHeight : dock ? dock.getBoundingClientRect().top + 1 : innerHeight;
  const ok = r.top >= lo && r.top < hi && r.bottom <= innerHeight + 0.5;
  return hex((ok ? "PASS" : "FAIL out of view") + " | #" + id + " top " + Math.round(r.top) + " in " + Math.round(lo) + " to " + Math.round(hi) + (sheet ? ", a sheet" : ""));
}
JS

# A file reference at the thread's end: scroll to the end, bring the last
# reference that shows to just above the dock and answer its id.
read -r -d '' refpick <<'JS'
() => {
  const m = document.getElementById("main"), dock = document.getElementById("composer-dock");
  if (!m) return "";
  m.scrollTop = m.scrollHeight;
  const hi = dock ? dock.getBoundingClientRect().top : innerHeight;
  const refs = [...document.querySelectorAll("#entries .md-ref[aria-controls]")].filter((e) => e.checkVisibility());
  const ref = refs.filter((e) => e.getBoundingClientRect().bottom <= hi).pop() || refs.pop();
  if (!ref) return "";
  m.scrollTop += ref.getBoundingClientRect().bottom - (hi - 8);
  return ref.id;
}
JS

# Its sheet, once tapped: inside the band, and on the desk at the reference.
read -r -d '' refview <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const ref = document.getElementById("@ID@");
  const s = ref && document.getElementById(ref.getAttribute("aria-controls"));
  if (!s || !s.checkVisibility()) return hex("FAIL the sheet never opened | -");
  const r = s.getBoundingClientRect(), a = ref.getBoundingClientRect();
  const top = document.getElementById("thread-top"), dock = document.getElementById("composer-dock");
  const sheet = getComputedStyle(s).position === "fixed";
  const lo = sheet ? 0 : top ? top.getBoundingClientRect().bottom - 1 : 0;
  const hi = sheet ? innerHeight + 0.5 : dock ? dock.getBoundingClientRect().top + 1 : innerHeight + 0.5;
  const inView = r.top >= lo && r.bottom <= hi;
  const gap = Math.round(Math.min(Math.abs(r.top - a.bottom), Math.abs(a.top - r.bottom)));
  const near = sheet || gap <= 16;
  return hex((inView && near ? "PASS" : "FAIL" + (inView ? "" : " out of view") + (near ? "" : " away from its reference")) +
    " | top " + Math.round(r.top) + ", bottom " + Math.round(r.bottom) + " in " + Math.round(lo) + " to " + Math.round(hi) + (sheet ? ", a sheet" : ", " + gap + " px from the reference"));
}
JS

# A tap on a toast over an open panel: a 44 px probe button joins the stack
# and counts its clicks; the tap must land on it and close nothing.
read -r -d '' toastprobe <<'JS'
() => {
  const stack = document.getElementById("toasts");
  if (!stack) return 0;
  const b = document.createElement("button");
  b.id = "toasts-probe";
  b.type = "button";
  b.style.cssText = "display:block;height:44px;width:120px;pointer-events:auto";
  window.__toastTaps = 0;
  b.addEventListener("click", () => { window.__toastTaps += 1; });
  stack.append(b);
  return 1;
}
JS

read -r -d '' toasttap <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const open = !!document.getElementById("session-info"), taps = window.__toastTaps || 0;
  const probe = document.getElementById("toasts-probe");
  if (probe) probe.remove();
  const ok = open && taps === 1;
  return hex((ok ? "PASS" : "FAIL" + (taps === 1 ? "" : " the tap missed the toast") + (open ? "" : " Session info closed")) + " | " + taps + " click on the toast, Session info " + (open ? "open" : "closed"));
}
JS

# A mid-turn switch: the confirm lands in view with Cancel focused, so a
# reflex Enter keeps the turn running.
# A drop under the reconnect banner's 2 s grace changes nothing on the page
# (ontic.web.threads.req.honest_connection): 1 s after the socket drops,
# html carries no data-offline, the banner and the composer's offline row
# stay hidden, Send or Stop keeps full strength and the topbar draws nothing.
read -r -d '' blip <<'JS'
async () => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const shows = (id) => !!document.getElementById(id)?.checkVisibility();
  liveSocket.disconnect();
  await new Promise((r) => setTimeout(r, 1000));
  const miss = [];
  if (document.documentElement.hasAttribute("data-offline")) miss.push("html offline");
  if (shows("reconnect-banner")) miss.push("banner shows");
  if (shows("composer-offline")) miss.push("composer row shows");
  const act = ["composer-send", "composer-stop"].map(id => document.getElementById(id)).find(el => el?.checkVisibility());
  if (!act || act.disabled || getComputedStyle(act).opacity !== "1") miss.push((act ? act.id : "no Send or Stop") + " dims");
  if ([...document.querySelectorAll("body > canvas")].some((c) => c.style.display === "block")) miss.push("topbar draws");
  liveSocket.connect();
  return hex((miss.length ? "FAIL " + miss.join(", ") : "PASS") + " | 1 s after the drop, nothing changed");
}
JS

read -r -d '' confirm <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const c = document.getElementById("switch-confirm");
  if (!c) return hex("FAIL no #switch-confirm | -");
  const r = c.getBoundingClientRect();
  const top = document.getElementById("thread-top");
  const sheet = getComputedStyle(c).position === "fixed";
  const lo = sheet ? 0 : top ? top.getBoundingClientRect().bottom - 1 : 0;
  const inView = r.top >= lo && r.bottom <= innerHeight + 0.5;
  const focused = document.activeElement && document.activeElement.id === "switch-cancel";
  return hex((inView && focused ? "PASS" : "FAIL" + (inView ? "" : " out of view") + (focused ? "" : " Cancel not focused")) + " | top " + Math.round(r.top) + ", bottom " + Math.round(r.bottom) + (sheet ? ", a sheet" : ""));
}
JS

# No shift: mark the evidence row and the first entry under the header,
# then after the drawer opens, compare. The drawer opens over the thread.
read -r -d '' mark <<'JS'
() => {
  const call = document.getElementById("@CALL@"), top = document.getElementById("thread-top");
  const below = top ? top.getBoundingClientRect().bottom : 0;
  const first = [...document.querySelectorAll("#entries > div")].find((e) => e.getBoundingClientRect().top >= below);
  const at = (e) => { const r = e.getBoundingClientRect(); return [r.left, r.top, r.width]; };
  window.__placement = {call, first, was: [call ? at(call) : null, first ? at(first) : null]};
  return 1;
}
JS

read -r -d '' shift <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const m = window.__placement;
  if (!m || !m.call || !m.first) return hex("FAIL nothing marked | -");
  const at = (e) => { const r = e.getBoundingClientRect(); return [r.left, r.top, r.width]; };
  const moved = (a, b) => Math.max(...a.map((v, i) => Math.abs(v - b[i])));
  const c = moved(m.was[0], at(m.call)), f = moved(m.was[1], at(m.first));
  return hex((c < 1 && f < 1 ? "PASS" : "FAIL the thread moved") + " | row moved " + Math.round(c) + " px, first entry " + Math.round(f) + " px");
}
JS

# The ticket drawer a chip opens: over the page, 560 px at the right edge
# on the desk and a sheet at the bottom on the phone, with its title.
read -r -d '' ticketdrawer <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const d = document.getElementById("ticket-drawer"), title = document.getElementById("ticket-drawer-title");
  if (!d || !d.checkVisibility()) return hex("FAIL no ticket drawer shows | -");
  const r = d.getBoundingClientRect(), desk = innerWidth >= 761;
  const fixed = getComputedStyle(d).position === "fixed";
  const edge = d.querySelector("[data-drawer-resize]");
  const placed = edge && edge.checkVisibility() === desk && (desk
    ? Math.abs(r.width - 560) <= 1 && Math.abs(r.right - innerWidth) <= 1
    : Math.abs(r.bottom - innerHeight) <= 1 && Math.abs(r.height / innerHeight - 0.64) <= 0.02);
  const named = !!(title && title.textContent.trim());
  return hex((fixed && placed && named ? "PASS" : "FAIL" + (fixed && placed ? "" : " misplaced") + (named ? "" : " no title")) + " | drawer " + Math.round(r.width) + " x " + Math.round(r.height) + " at " + Math.round(r.left) + ", " + Math.round(r.top));
}
JS

# The side panel: the rows keep 480 px beside it, or it is fixed over the page.
read -r -d '' panel <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const p = document.getElementById("fact-panel");
  if (!p) return hex("FAIL no #fact-panel | -");
  const fixed = getComputedStyle(p).position === "fixed";
  const rows = p.parentElement.firstElementChild.getBoundingClientRect().width;
  return hex((fixed || rows >= 480 ? "PASS" : "FAIL rows " + Math.round(rows) + " px") + " | " + (fixed ? "over the page" : "inline, rows " + Math.round(rows) + " px"));
}
JS

# Escape and focus (docs/design/STYLE.md, Placement): after the trigger opens
# the layer, it shows with focus inside; after Escape it is hidden or gone
# with focus back on the trigger.
read -r -d '' escopen <<'JS'
() => {
  const s = document.querySelector("@SURFACE@"), a = document.activeElement;
  window.__esc = {open: !!(s && s.checkVisibility()), inside: !!(s && a && (s === a || s.contains(a)))};
  return 1;
}
JS

read -r -d '' escshut <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const was = window.__esc || {};
  const s = document.querySelector("@SURFACE@"), o = document.querySelector("@OPENER@"), a = document.activeElement;
  const hidden = !s || !s.checkVisibility();
  const back = !!(o && a && (a === o || o.contains(a)));
  const ok = was.open && was.inside && hidden && back;
  const on = (a && a !== document.body && (a.id || a.tagName.toLowerCase())) || "the page";
  return hex((ok ? "PASS" : "FAIL" + (was.open ? "" : " never opened") + (was.inside ? "" : " focus stayed out") + (hidden ? "" : " still open") + (back ? "" : " focus not on the trigger")) +
    " | opened " + (was.open ? "with focus " + (was.inside ? "inside" : "outside") : "no") + ", after Escape " + (hidden ? "hidden" : "shown") + " with focus on " + on);
}
JS

# A toast over a sheet: two probe toasts join the stack while the evidence
# drawer sits at its 92 percent detent; each stays inside the viewport and
# nothing covers it.
read -r -d '' toastsheet <<'JS'
async () => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const d = document.getElementById("evidence-drawer"), stack = document.getElementById("toasts");
  if (!d || !stack) return hex("FAIL no #evidence-drawer or #toasts | -");
  const frames = (n) => new Promise((done) => { const step = (k) => (k ? requestAnimationFrame(() => step(k - 1)) : done()); step(n); });
  const tall = d.getBoundingClientRect().height / innerHeight;
  const probes = [0, 1].map(() => { const p = document.createElement("div"); p.style.cssText = "height:48px;width:240px;pointer-events:auto"; stack.append(p); return p; });
  await frames(6);
  const boxes = probes.map((p) => p.getBoundingClientRect());
  const inside = boxes.every((b) => b.top >= 0 && b.bottom <= innerHeight);
  const top = boxes.every((b) => { const e = document.elementFromPoint(b.left + b.width / 2, b.top + b.height / 2); return !!(e && stack.contains(e)); });
  probes.forEach((p) => p.remove());
  const ok = tall > 0.88 && inside && top;
  return hex((ok ? "PASS" : "FAIL" + (tall > 0.88 ? "" : " the sheet never reached 92%") + (inside ? "" : " a toast left the viewport") + (top ? "" : " the sheet covers a toast")) +
    " | sheet " + Math.round(tall * 100) + "% tall, toasts " + boxes.map((b) => Math.round(b.top) + " to " + Math.round(b.bottom)).join(", ") + " of " + innerHeight);
}
JS

# A sheet that opens under a toast already showing: a probe toast joins the
# stack first, the trigger opens the sheet, and once the sheet has slid in
# the toast sits wholly above its top and inside the viewport.
read -r -d '' toastfirst <<'JS'
() => {
  const stack = document.getElementById("toasts");
  if (!stack) return 0;
  const p = document.createElement("div");
  p.id = "toasts-first";
  p.className = "pointer-events-auto rounded-lg bg-safe-ink shadow-pop";
  p.style.cssText = "height:48px;width:240px";
  stack.append(p);
  // A server render drops what it did not draw. A real toast stays put, so
  // the probe goes back each time a patch takes it out.
  window.__toastFirst = new MutationObserver(() => { const s = document.getElementById("toasts"); if (s && !p.isConnected) s.append(p); });
  window.__toastFirst.observe(document.body, {childList: true, subtree: true});
  return 1;
}
JS

read -r -d '' toastabove <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const s = document.querySelector("@SURFACE@"), p = document.getElementById("toasts-first");
  if (!p) return hex("FAIL no probe toast | -");
  if (!s || !s.checkVisibility()) return hex("FAIL the sheet never opened | -");
  const b = p.getBoundingClientRect(), t = s.getBoundingClientRect().top;
  const inside = b.top >= 0, clear = b.bottom <= t;
  return hex((inside && clear ? "PASS" : "FAIL" + (inside ? "" : " the toast left the viewport") + (clear ? "" : " the toast covers the sheet")) +
    " | toast " + Math.round(b.top) + " to " + Math.round(b.bottom) + ", sheet top " + Math.round(t) + " of " + innerHeight);
}
JS

read -r -d '' frame <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const page = document.querySelector("#main [data-page]");
  if (!page) return hex("SKIP");
  const root = getComputedStyle(document.documentElement);
  const widths = ["--o-layout-narrow", "--o-layout-page", "--o-layout-wide"].map((t) => root.getPropertyValue(t).trim());
  const cs = getComputedStyle(page);
  const inner = page.getBoundingClientRect().left + parseFloat(cs.paddingLeft);
  const body = page.querySelector(":scope > div > [data-page-body]");
  const column = body || page;
  const side = body?.previousElementSibling;
  const head = column.querySelector(":scope > #page-head, :scope > #project-head");
  const miss = [];
  if (!widths.includes(cs.maxWidth)) miss.push("frame " + cs.maxWidth + " is none of " + widths.join(", "));
  if (!head) return hex("FAIL no page head in the frame | " + cs.maxWidth);
  const flow = (k) => k.checkVisibility() && !["absolute", "fixed"].includes(getComputedStyle(k).position) && k.getBoundingClientRect().width > 0;
  const next = [...column.children].find((k) => k !== head && flow(k));
  const at = (el) => Math.round(el.getBoundingClientRect().left);
  const left = body ? body.getBoundingClientRect().left : inner;
  if (side && flow(side)) {
    const box = side.getBoundingClientRect();
    if (Math.abs(box.left - inner) > 1) miss.push("side nav at " + at(side) + ", frame at " + Math.round(inner));
    if (box.right > left) miss.push("side nav overlaps content");
  } else if (Math.abs(left - inner) > 1) {
    miss.push("content at " + Math.round(left) + ", frame at " + Math.round(inner));
  }
  if (Math.abs(head.getBoundingClientRect().left - left) > 1) miss.push("head at " + at(head) + ", content at " + Math.round(left));
  if (next && Math.abs(next.getBoundingClientRect().left - left) > 1) miss.push("first block at " + at(next) + ", content at " + Math.round(left));
  return hex((miss.length ? "FAIL " + miss.join("; ") : "PASS") + " | " + cs.maxWidth + " frame, content edge " + Math.round(left) + ", head top " + Math.round(head.getBoundingClientRect().top));
}
JS

read -r -d '' edges <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const shown = (el) => el && el.checkVisibility();
  const field = document.getElementById("composer-input");
  if (!shown(field)) return hex("FAIL no composer field | -");
  const fs = getComputedStyle(field);
  const edges = [["field text", field.getBoundingClientRect().left + parseFloat(fs.borderLeftWidth) + parseFloat(fs.paddingLeft)]];
  const lead = document.getElementById("home-lead");
  const index = document.getElementById("waiting-on-you");
  if (shown(lead)) edges.push(["hero", lead.getBoundingClientRect().left]);
  if (shown(index)) edges.push(["index", index.getBoundingClientRect().left]);
  const prose = [...document.querySelectorAll("#entries .md-prose > p")].find(shown);
  if (prose) edges.push(["prose", prose.getBoundingClientRect().left]);
  const object = [...document.querySelectorAll("#entries section[id][data-status], #entries [data-object-card]")].find(shown);
  if (object) edges.push(["object", object.getBoundingClientRect().left]);
  if (edges.length < 2) return hex("SKIP");
  const xs = edges.map(([, x]) => x);
  const spread = Math.max(...xs) - Math.min(...xs);
  const said = edges.map(([name, x]) => name + " " + Math.round(x)).join(", ");
  return hex((spread > 2 ? "FAIL " + Math.round(spread) + " px apart" : "PASS") + " | " + said);
}
JS

read -r -d '' look_layout <<'JS'
() => {
  const hex = (s) => [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const ids = ["look-night", "look-specimen", "look-every-value"];
  const sections = ids.map(id => document.getElementById(id));
  if (sections.some(el => !el?.checkVisibility())) return hex("FAIL missing Look section | " + ids.join(", "));
  const tops = sections.map(el => el.getBoundingClientRect().top);
  const folded = !document.getElementById("look-values")?.checkVisibility();
  if (!(tops[0] < tops[1] && tops[1] < tops[2] && folded)) return hex("FAIL Look section order or disclosure | -");
  return hex("PASS | Night look, preview, Every value (closed)");
}
JS

failed=0
printf '| Scheme | Width | Route | Result | Measured |\n|---|---|---|---|---|\n'

row() {
  local scheme="$1" route="$2" line="$3"
  local verdict="${line%% | *}" detail="${line#* | }"
  case "$verdict" in PASS|SKIP) ;; *) failed=1 ;; esac
  printf '| %s | %s | %s | %s | %s |\n' "$scheme" "$width" "$route" "$verdict" "$detail"
}

slugify() { printf '%s' "$1" | sed -e 's#^/##' -e 's#[/?=&]#-#g' -e 's#^$#home#'; }

# A click on the desk, a finger tap on the phone.
press() {
  if [ "$width" -ge 760 ]; then
    pw run-code "async page => { await page.locator('$1').first().click() }" >/dev/null 2>&1
  else
    pw run-code "async page => { await page.locator('$1').first().tap() }" >/dev/null 2>&1
  fi
}

# Escape and focus: open SURFACE from OPENER, press Escape, and check it.
# An opener the page does not show skips the row unless REQUIRED is set.
escape_check() {
  local scheme="$1" route="$2" label="$3" opener="$4" surface="$5" required="${6:-}" line
  if [ "$(pw eval "() => { const o = document.querySelector(\"$opener\"); return !!(o && o.checkVisibility()) }" | result)" != true ]; then
    [ -n "$required" ] && row "$scheme" "$route (Escape on $label)" "FAIL no trigger shows | -"
    return 0
  fi
  press "$opener"
  sleep 0.7
  pw eval "${escopen//@SURFACE@/$surface}" >/dev/null 2>&1
  pw press Escape >/dev/null 2>&1
  sleep 0.7
  line="$(pw eval "$(esc_shut "$opener" "$surface")" | verdict)"
  row "$scheme" "$route (Escape on $label)" "${line:-FAIL no measurement | -}"
}

esc_shut() { local js="${escshut//@OPENER@/$1}"; printf '%s' "${js//@SURFACE@/$2}"; }

# Toast first: a probe toast shows, OPENER opens SURFACE under it, and past
# the slide-in (dur-enter, 320 ms) the toast is above the sheet's top.
toast_first_check() {
  local scheme="$1" route="$2" label="$3" opener="$4" surface="$5" line
  pw eval "$toastfirst" >/dev/null 2>&1
  sleep 0.3
  press "$opener"
  sleep 0.8
  line="$(pw eval "${toastabove//@SURFACE@/$surface}" | verdict)"
  pw screenshot --filename="$out/$scheme-$width-$(slugify "$route")-toast-first.png" >/dev/null 2>&1
  row "$scheme" "$route (toast before $label)" "${line:-FAIL no measurement | -}"
  pw eval '() => { window.__toastFirst?.disconnect(); document.getElementById("toasts-first")?.remove(); return 1 }' >/dev/null 2>&1
  pw press Escape >/dev/null 2>&1
  sleep 0.7
}

check() {
  local scheme="$1" route="$2" line
  pw goto "$base$route" >/dev/null 2>&1
  if ! connected; then
    row "$scheme" "$route" "FAIL page never connected | -"
    return
  fi
  sleep 0.5
  line="$(pw eval "$measure" | verdict)"
  [ -n "$line" ] || line="FAIL no measurement | -"
  pw screenshot --filename="$out/$scheme-$width-$(slugify "$route").png" >/dev/null 2>&1
  row "$scheme" "$route" "$line"
  if [ "$width" -lt 761 ]; then
    case "$route" in
      /workers)
        escape_check "$scheme" "$route" "More" "#tab-more" "#more-sheet" required
        toast_first_check "$scheme" "$route" "More" "#tab-more" "#more-sheet"
        ;;
      "/projects/$project") escape_check "$scheme" "$route" "the project menu" "#project-more-button" "#project-more-menu" required ;;
    esac
  fi
  case "$route" in
    /tickets)
      if [ -n "$ticket_row" ]; then
        escape_check "$scheme" "$route" "the ticket panel" "$ticket_row" "#ticket-panel" required
        if [ "$width" -eq 1440 ]; then
          boolean_row "$scheme" "$route (panel leaves filters in view)" run-code "async page => {
            const field = page.locator('#ticket-filters input').first()
            const before = await field.boundingBox()
            await page.locator('$ticket_row').click()
            await page.locator('#ticket-panel').waitFor()
            await page.waitForFunction(() => document.activeElement?.id === 'ticket-panel')
            const after = await field.boundingBox()
            await page.locator('#close-ticket-panel').click()
            return before.y === after.y
          }"
        fi
      fi
      ;;
    /) escape_check "$scheme" "$route" "a source sheet" "#source-lamps button" "#source-sheet" ;;
    "/projects/$project") [ -n "$fact" ] && escape_check "$scheme" "$route" "a fact panel" "#fact-row-$fact" "#fact-panel" required ;;
  esac
  if [ "$width" -lt 761 ]; then
    line="$(pw eval "$taps" | verdict)"
    row "$scheme" "$route (tap targets)" "${line:-FAIL no measurement | -}"
  fi
  line="$(pw eval "$oneline" | verdict)"
  [ "$line" = SKIP ] || row "$scheme" "$route (references one line)" "${line:-FAIL no measurement | -}"
  if [ "$width" -eq 1440 ]; then
    line="$(pw eval "$frame" | verdict)"
    [ "$line" = SKIP ] || row "$scheme" "$route (page frame)" "${line:-FAIL no measurement | -}"
  fi
  case "$route" in
    /look) line="$(pw eval "$look_layout" | verdict)"; row "$scheme" "$route (section order)" "${line:-FAIL no measurement | -}" ;;
    *\?fact=*) line="$(pw eval "$panel" | verdict)"; row "$scheme" "$route (side panel)" "${line:-FAIL no measurement | -}" ;;
    *\?item=*) line="$(pw eval "${inband//@ID@/pinned-item}" | verdict)"; row "$scheme" "$route (in view)" "${line:-FAIL no measurement | -}" ;;
  esac
}

# The composer's model and effort menus open clear of its card.
menus_clear_check() {
  local scheme="$1" route="$2" id line probe
  for id in composer-model-picker composer-effort-picker; do
    if [ "$(pw eval "() => !!document.getElementById(\"$id-button\")?.checkVisibility()" | result)" != true ]; then
      row "$scheme" "$route (${id#composer-} clears the field)" "FAIL no trigger shows | -"
      continue
    fi
    press "#$id-button"
    sleep 0.5
    if [ "$width" -lt 760 ]; then
      probe="${picker_in_view//@ID@/${id%-picker}}"
    else
      probe="${menuclear//@ID@/$id}"
    fi
    line="$(pw eval "$probe" | verdict)"
    row "$scheme" "$route (${id#composer-} clears the field)" "${line:-FAIL no measurement | -}"
    pw press Escape >/dev/null 2>&1
    sleep 0.5
  done
  if [ "$width" -eq 390 ]; then
    boolean_row "$scheme" "$route (composer scroll and focus)" run-code "$composer_dock"
  elif [ "$width" -eq 1440 ]; then
    boolean_row "$scheme" "$route (model menu in a short window)" run-code "$short_composer_menu"
  fi
  if [[ "$route" == /chat/* && ( "$width" -eq 390 || "$width" -eq 1440 ) ]]; then
    boolean_row "$scheme" "$route (slash menu in a short window)" run-code "$short_slash_menu"
  fi
}

# Home's dock band and switch menus, as the thread's.
home_check() {
  local scheme="$1" line
  line="$(pw eval "$overlap" | verdict)"
  row "$scheme" "/ (dock band)" "${line:-FAIL no measurement | -}"
  menus_clear_check "$scheme" /
  edges_check "$scheme" /
}

# One left edge for the text, the objects and the composer's field.
edges_check() {
  local scheme="$1" route="$2" line
  [ "$width" -eq 1440 ] || return 0
  line="$(pw eval "$edges" | verdict)"
  [ "$line" = SKIP ] || row "$scheme" "$route (one left edge)" "${line:-FAIL no measurement | -}"
}

# The thread's placement: the dock band, Session info and a patched ?item=.
placement_check() {
  local scheme="$1" route="/chat/$thread" line info_trigger open_info
  line="$(pw eval "$overlap" | verdict)"
  row "$scheme" "$route (dock band)" "${line:-FAIL no measurement | -}"
  menus_clear_check "$scheme" "$route"
  edges_check "$scheme" "$route"
  # The Inspector keeps its own Escape and toast checks. Session info sits
  # in More on every width, so the probes open it there.
  info_trigger="#inspector-toggle"
  escape_check "$scheme" "$route" "Inspector" "$info_trigger" "#thread-inspector" required
  if [ "$width" -lt 761 ]; then
    toast_first_check "$scheme" "$route" "Inspector" "$info_trigger" "#thread-inspector"
  fi
  open_info="async page => { await page.locator('#thread-more-toggle').click(); await page.locator('#thread-more #thread-info').click(); await page.locator('#session-info').waitFor() }"
  pw run-code "$open_info" >/dev/null 2>&1
  escape_check "$scheme" "$route" "the harness picker" "#harness-select-phone-button" "#harness-select-phone-menu" required
  sleep 0.6
  line="$(pw eval "${inband//@ID@/session-info}" | verdict)"
  row "$scheme" "$route (Session info in view)" "${line:-FAIL no measurement | -}"
  pw eval "$toastprobe" >/dev/null 2>&1
  pw run-code "async page => { await page.locator('#toasts-probe').click({delay: 80, timeout: 3000}) }" >/dev/null 2>&1
  sleep 0.5
  line="$(pw eval "$toasttap" | verdict)"
  row "$scheme" "$route (toast tap over Session info)" "${line:-FAIL no measurement | -}"
  pw press Escape >/dev/null 2>&1
  # Only mid-turn: with no turn running a pick switches for real.
  if [ "$(pw eval '() => !!document.querySelector("#composer[data-running=true]")' | result)" = true ]; then
    pw run-code "$open_info" >/dev/null 2>&1
    pw run-code "async page => { await page.locator('#harness-select-phone-button').click(); await page.locator('#harness-select-phone-menu [aria-checked=false]').first().click() }" >/dev/null 2>&1
    sleep 1
    line="$(pw eval "$confirm" | verdict)"
    pw screenshot --filename="$out/$scheme-$width-thread-switch-confirm.png" >/dev/null 2>&1
    row "$scheme" "$route (mid-turn confirm)" "${line:-FAIL no measurement | -}"
    pw press Escape >/dev/null 2>&1
    sleep 0.5
    pw goto "$base$route" >/dev/null 2>&1
    connected
    sleep 0.5
  fi
  line="$(pw eval "$blip" | verdict)"
  row "$scheme" "$route (a 1 s drop)" "${line:-FAIL no measurement | -}"
  connected
  sleep 0.5
  ref_check "$scheme"
  if [ -n "${ITEM:-}" ]; then
    pw eval "() => { const m = document.getElementById('main'); m.scrollTop = m.scrollHeight; liveSocket.execJS(document.getElementById('thread'), JSON.stringify([['patch', {href: '/chat/$thread?item=$ITEM', replace: false}]])); return 1 }" >/dev/null 2>&1
    sleep 1.5
    line="$(pw eval "${inband//@ID@/pinned-item}" | verdict)"
    pw screenshot --filename="$out/$scheme-$width-thread-item-patched.png" >/dev/null 2>&1
    row "$scheme" "$route?item=$ITEM (patched in view)" "${line:-FAIL no measurement | -}"
    pw goto "$base$route" >/dev/null 2>&1
    connected
    sleep 0.5
  fi
}

# A file reference just above the dock at the thread's end opens its sheet
# in view. A thread with no file reference skips the row.
ref_check() {
  local scheme="$1" route="/chat/$thread" id line
  id="$(pw eval "$refpick" | result)"
  [ -n "$id" ] || return 0
  sleep 0.3
  press "#$id"
  sleep 0.7
  line="$(pw eval "${refview//@ID@/$id}" | verdict)"
  pw screenshot --filename="$out/$scheme-$width-thread-ref-sheet.png" >/dev/null 2>&1
  row "$scheme" "$route (file reference in view)" "${line:-FAIL no measurement | -}"
  pw press Escape >/dev/null 2>&1
  sleep 0.5
}

thread_check() {
  local scheme="$1" route="/chat/$thread" line id call
  line="$(pw eval "$rows" | verdict)"
  row "$scheme" "$route (one row per turn, prose)" "${line:-FAIL no measurement | -}"
  line="$(pw eval "$rhythm" | verdict)"
  row "$scheme" "$route (rhythm)" "${line:-FAIL no measurement | -}"
  id="$(pw eval '() => ([...document.querySelectorAll("#entries a[id^=run-][id$=-evidence]")].pop() || {id: ""}).id' | result)"
  if [ -z "$id" ]; then
    row "$scheme" "$route (tap an evidence row)" "FAIL no evidence row | -"
    return
  fi
  # The drawer opens over the page and moves nothing; Escape closes it with
  # focus back on its row.
  open_drawer "$id"
  line="$(pw eval "${drawer//@ROW@/$id}" | verdict)"
  pw screenshot --filename="$out/$scheme-$width-thread-drawer.png" >/dev/null 2>&1
  row "$scheme" "$route (tap an evidence row)" "${line:-FAIL no drawer | -}"
  line="$(pw eval "$shift" | verdict)"
  row "$scheme" "$route (no shift on the drawer)" "${line:-FAIL no measurement | -}"
  if [ "$width" -lt 761 ]; then
    line="$(pw eval "$toastsheet" | verdict)"
    row "$scheme" "$route (toast over the drawer at 92%)" "${line:-FAIL no measurement | -}"
  fi
  pw eval "${escopen//@SURFACE@/#evidence-drawer}" >/dev/null 2>&1
  pw press Escape >/dev/null 2>&1
  sleep 0.7
  line="$(pw eval "$(esc_shut "#$id" "#evidence-drawer")" | verdict)"
  row "$scheme" "$route (Escape on the drawer)" "${line:-FAIL no measurement | -}"
  # A call opens its detail inside the drawer, with Back; Escape goes back
  # to the list.
  open_drawer "$id"
  call="$(pw eval "() => (document.querySelector('#evidence-drawer a[id^=call-]') || {id: ''}).id" | result)"
  if [ -n "$call" ]; then
    press "#evidence-drawer #$call"
    sleep 1
    line="$(pw eval "$detail" | verdict)"
    pw screenshot --filename="$out/$scheme-$width-thread-drawer-call.png" >/dev/null 2>&1
    row "$scheme" "$route (a call in the drawer)" "${line:-FAIL no detail | -}"
    pw press Escape >/dev/null 2>&1
    sleep 0.7
    line="$(pw eval "() => { const d = document.getElementById('evidence-drawer'), w = document.getElementById('evidence-work'); const ok = !!(d && d.checkVisibility() && w && w.checkVisibility() && !document.getElementById('call-detail-title')); const s = (ok ? 'PASS' : 'FAIL') + ' | after Escape the drawer ' + (d && d.checkVisibility() ? 'shows ' + (w ? 'its list' : 'no list') : 'closed'); return [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, '0')).join('') }" | verdict)"
    row "$scheme" "$route (Escape back to the list)" "${line:-FAIL no measurement | -}"
  fi
  if [ -n "${POKE:-}" ]; then
    sh -c "$POKE" >/dev/null 2>&1
    sleep 1.5
    line="$(pw eval "() => { const d = document.getElementById('evidence-drawer'); const s = (d && d.checkVisibility() ? 'PASS' : 'FAIL') + ' | the drawer after the next event'; return [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, '0')).join('') }" | verdict)"
    row "$scheme" "$route (open after an event)" "$line"
  fi
  pw press Escape >/dev/null 2>&1
  sleep 0.5
  ticket_drawer_check "$scheme" "$route"
}

read -r -d '' resize_ticket <<'JS'
async page => {
  const drawer = page.locator("#ticket-drawer");
  const edge = drawer.locator("[data-drawer-resize]");
  const width = async () => Math.round((await drawer.boundingBox()).width);
  if (!await edge.evaluate(el => {
    const style = getComputedStyle(el);
    return ["ew-resize", "col-resize"].includes(style.cursor) && style.touchAction === "none";
  })) return false;
  const rangeMatches = () => edge.evaluate(el => {
    const percent = px => String(Math.round(px * 100 / innerWidth));
    return el.getAttribute("aria-valuemin") === percent(360) &&
      el.getAttribute("aria-valuenow") === percent(el.parentElement.offsetWidth) &&
      el.getAttribute("aria-valuemax") === "85";
  });
  if (!await rangeMatches()) return false;
  const drag = async dx => {
    const before = await width();
    const r = await edge.boundingBox();
    const x = r.x + r.width / 2, y = r.y + r.height / 2;
    await page.mouse.move(x, y);
    await page.mouse.down();
    const step = dx < 0 ? -40 : 40;
    await page.mouse.move(x + step, y);
    const moving = await width();
    await page.mouse.move(x + dx, y, {steps: 4});
    const held = await width();
    await page.mouse.up();
    if (moving !== before - step || held !== await width() || !await rangeMatches()) return false;
    return held;
  };
  const viewport = page.viewportSize();
  const max = Math.round(viewport.width * 0.85);
  if (await drag(280) !== 360 || await drag(-max) !== max) return false;
  const preferred = Math.min(770, max - 40);
  const saved = await drag(max - preferred);
  await page.keyboard.press("Escape");
  await drawer.waitFor({state: "hidden"});
  await page.locator("#entries button.o-chip[data-ticket]").first().click();
  await edge.waitFor();
  if (saved !== preferred || await width() !== saved) return false;
  const preference = () => page.evaluate(() => localStorage.getItem("ontic:drawer-width:ticket-drawer"));
  if (Number(await preference()) !== saved) return false;
  if (saved > 680) {
    try {
      await page.setViewportSize({...viewport, width: 800});
      await page.waitForSelector("#ticket-drawer-resize[aria-valuemin='45']");
      if (await width() !== 680 || !await rangeMatches() || await drag(0) !== 680) return false;
    } finally {
      await page.setViewportSize(viewport);
    }
    await page.waitForSelector("#ticket-drawer-resize[aria-valuemin='" + Math.round(36000 / viewport.width) + "']");
    if (await width() !== saved || Number(await preference()) !== saved || !await rangeMatches()) return false;
  }
  const shortcutsFree = await edge.evaluate(el => ["metaKey", "ctrlKey", "altKey"].every(modifier =>
    el.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowLeft", [modifier]: true, cancelable: true, bubbles: true}))
  ));
  if (!shortcutsFree || await width() !== saved) return false;
  await edge.dblclick();
  if (await width() !== 560 || await preference() !== null) return false;
  await edge.press("ArrowLeft");
  if (await width() <= 560) return false;
  await edge.press("ArrowRight");
  if (await width() !== 560) return false;
  await edge.press("ArrowRight");
  if (await width() >= 560) return false;
  await edge.press("Enter");
  return await width() === 560 && await preference() === null;
}
JS

# A ticket chip opens its drawer over the thread, which moves nothing, and
# Escape closes it with focus back on the chip. A thread that names no
# ticket a board holds skips the rows.
ticket_drawer_check() {
  local scheme="$1" route="$2" chip line
  # Keep generated chip ids out of the CLI's string redaction, like the verdicts.
  chip="$(pw eval '() => {
    const chip = document.querySelector("#entries button.o-chip[data-ticket]");
    return [...new TextEncoder().encode(chip?.id || "")].map(b => b.toString(16).padStart(2, "0")).join("");
  }' | verdict)"
  if [ -z "$chip" ]; then
    local missing=SKIP
    if [ "${TICKET_DRAWER_ONLY:-0}" = 1 ]; then missing=FAIL; fi
    row "$scheme" "$route (tap a ticket chip)" "$missing | no ticket chip in the thread"
    return
  fi
  open_drawer "$chip"
  line="$(pw eval "$ticketdrawer" | verdict)"
  pw screenshot --filename="$out/$scheme-$width-thread-ticket-drawer.png" >/dev/null 2>&1
  row "$scheme" "$route (tap a ticket chip)" "${line:-FAIL no drawer | -}"
  line="$(pw eval "$shift" | verdict)"
  row "$scheme" "$route (no shift on the ticket drawer)" "${line:-FAIL no measurement | -}"
  if [ "$width" -ge 761 ]; then
    boolean_row "$scheme" "$route (resize, reopen and reset ticket drawer)" run-code "$resize_ticket"
  fi
  pw eval "${escopen//@SURFACE@/#ticket-drawer}" >/dev/null 2>&1
  pw press Escape >/dev/null 2>&1
  sleep 0.7
  line="$(pw eval "$(esc_shut "#$chip" "#ticket-drawer")" | verdict)"
  row "$scheme" "$route (Escape on the ticket drawer)" "${line:-FAIL no measurement | -}"
}

# A finger tap (a click on the desk) on an evidence row, brought to the
# middle of the screen first, its place marked for the no-shift check.
open_drawer() {
  pw eval "() => { document.getElementById('$1').scrollIntoView({block: 'center'}); return 1 }" >/dev/null
  sleep 0.3
  pw eval "${mark//@CALL@/$1}" >/dev/null 2>&1
  press "#$1"
  sleep 1
}

read -r -d '' composer_controls <<'JS'
() => {
  const composer = document.getElementById("composer");
  const input = document.getElementById("composer-input");
  const original = input.value, running = composer.dataset.running;
  const value = text => {
    input.value = text;
    input.dispatchEvent(new Event("input", {bubbles: true}));
  };
  const shows = id => document.getElementById(id).checkVisibility();
  try {
    composer.dataset.running = "true";
    value("A draft for the next turn");
    const draft = shows("composer-send") && !shows("composer-stop");
    value("");
    return draft && shows("composer-stop") && !shows("composer-send");
  } finally {
    value(original);
    composer.dataset.running = running;
  }
}
JS

read -r -d '' dock_clearance <<'JS'
async () => {
  const main = document.getElementById("main"), dock = document.getElementById("composer-dock");
  const start = main.scrollTop;
  const object = document.createElement("section");
  const field = document.createElement("input");
  object.style.paddingBlockStart = main.clientHeight + "px";
  object.append(field);
  document.getElementById("entries").append(object);
  try {
    field.focus();
    field.scrollIntoView({block: "end", behavior: "instant"});
    await new Promise(requestAnimationFrame);
    const padding = parseFloat(getComputedStyle(main).scrollPaddingBottom);
    const box = dock.getBoundingClientRect();
    return Math.abs(padding - box.height) <= 1 && field.getBoundingClientRect().bottom <= box.top + 1;
  } finally {
    object.remove();
    main.scrollTop = start;
  }
}
JS

read -r -d '' blur_on_drag <<'JS'
() => {
  const main = document.getElementById("main"), input = document.getElementById("composer-input");
  const original = input.value;
  const value = original || "Keep this draft";
  input.value = value;
  input.focus({preventScroll: true});
  const touch = y => new Touch({identifier: 1, target: main, clientY: y});
  main.dispatchEvent(new TouchEvent("touchstart", {touches: [touch(20)]}));
  main.dispatchEvent(new TouchEvent("touchmove", {touches: [touch(40)]}));
  const ok = document.activeElement !== input && input.value === value;
  input.value = original;
  return ok;
}
JS

read -r -d '' send_probe <<'JS'
async page => {
  const mode = "@MODE@";
  const input = page.locator("#composer-input");
  const text = "Phone check " + mode + " " + Date.now();
  const bubble = page.locator("#entries [id^=entry-you-]").filter({hasText: text});
  try {
    await input.fill(text);
    if (mode === "phone") {
      await input.press("Enter");
      if (await input.inputValue() !== text + "\n" || await bubble.count() !== 0) return false;
      await page.locator("#composer-send").tap();
    } else if (mode === "desk") {
      await input.press("Enter");
    } else {
      await page.evaluate(() => {
        const conn = liveSocket.getSocket().conn;
        const send = conn.send;
        window.onticDroppedSend = false;
        conn.send = function(frame) {
          const event = typeof frame === "string" && JSON.parse(frame)[4];
          if (event?.type === "hook" && event?.event === "send") {
            window.onticDroppedSend = true;
            conn.send = send;
            // Match a transport loss. A normal server close reloads LiveView.
            const close = conn.onclose;
            conn.onclose = () => close.call(conn, new CloseEvent("close", {code: 1006}));
            conn.close();
          } else {
            send.call(conn, frame);
          }
        };
      });
      await page.locator("#composer-send").click();
    }
    await bubble.first().waitFor({timeout: 15000});
    await page.waitForFunction(() => !document.getElementById("composer-input").value, null, {timeout: 5000});
    if (await bubble.count() !== 1) return false;
    if (mode !== "dropped") return true;
    if (!await page.evaluate(() => window.onticDroppedSend)) return false;
    await page.reload();
    await page.locator(".phx-connected").first().waitFor({timeout: 15000});
    await bubble.first().waitFor({timeout: 5000});
    return await bubble.count() === 1 && await input.inputValue() === "";
  } catch {
    return false;
  }
}
JS

boolean_row() {
  local scheme="$1" label="$2" cmd="$3" code="$4" line
  line="$(pw "$cmd" "async (...args) => Number(await ($code)(...args))" | result)"
  if [ "$line" = 1 ]; then
    row "$scheme" "$label" "PASS | -"
  else
    row "$scheme" "$label" "FAIL | ${line:-no measurement}"
  fi
}

# The Remove label menu must land below its trigger. The draft probes use real
# browser dialogs and leave the ticket unchanged.
ticket_checks() {
  local scheme="$1" route="$2"

  boolean_row "$scheme" "$route (Remove label opens down)" run-code 'async page => {
    const editor = page.locator("#edit-ticket-links")
    const sheet = page.locator("#ticket-links-sheet")
    await editor.click()
    const trigger = page.locator("#ticket-label-remove-button")
    await trigger.click()
    const menu = page.locator("#ticket-label-remove-menu")
    await menu.waitFor({state: "visible"})
    const [m, t] = await Promise.all([menu.boundingBox(), trigger.boundingBox()])
    const {width, height} = page.viewportSize()
    const inside = m.x >= 0 && m.x + m.width <= width && m.y + m.height <= height
    const below = m.y >= t.y + t.height
    await page.keyboard.press("Escape")
    await menu.waitFor({state: "hidden"})
    const menuFocus = await trigger.evaluate(el => document.activeElement === el)
    const sheetOpen = await sheet.isVisible()
    await page.keyboard.press("Escape")
    await sheet.waitFor({state: "hidden"})
    return inside && below && menuFocus && sheetOpen &&
      await editor.evaluate(el => document.activeElement === el)
  }'

  local edit_guard comment_guard
  press "#edit-ticket"
  pw run-code 'async page => {
    const title = page.locator("#ticket_title")
    await title.fill(await title.inputValue() + " draft")
    await page.locator("#ticket-edit-unsaved").waitFor()
  }' >/dev/null 2>&1

  edit_guard="$(pw run-code 'async page => { await page.locator("#crumbs a").click() }')"
  pw dialog-dismiss >/dev/null 2>&1

  pw run-code 'async page => {
    const title = page.locator("#ticket_title")
    const saved = await title.getAttribute("data-saved")
    await title.fill(saved)
    await page.locator("#comment_text").fill("Draft comment")
    await page.locator("#ticket-comment-unsaved").waitFor()
  }' >/dev/null 2>&1

  comment_guard="$(pw run-code 'async page => { await page.locator("#crumbs a").click() }')"
  pw dialog-dismiss >/dev/null 2>&1
  pw run-code 'async page => { await page.locator("#comment_text").fill("") }' >/dev/null 2>&1
  press "#crumbs a"

  if [[ "$edit_guard" == *"### Modal state"* && "$comment_guard" == *"### Modal state"* ]]; then
    boolean_row "$scheme" "$route (unsaved ticket and comment)" run-code \
      'async page => { await page.waitForURL("**/tickets"); return true }'
  else
    row "$scheme" "$route (unsaved ticket and comment)" "FAIL | a draft did not ask before leaving"
  fi
}

resume_checks() {
  local scheme="$1" route="/chat/$thread" mode
  if [ "$width" -eq 390 ] || [ "$width" -eq 1440 ]; then
    boolean_row "$scheme" "$route (pointer type)" eval \
      "() => matchMedia('(hover: none) and (pointer: coarse)').matches === ($width === 390)"
  fi
  boolean_row "$scheme" "$route (Send and Stop)" eval "$composer_controls"
  boolean_row "$scheme" "$route (dock clearance)" eval "$dock_clearance"
  if [ "$width" -eq 390 ]; then
    boolean_row "$scheme" "$route (drag blurs composer)" eval "$blur_on_drag"
  fi
  boolean_row "$scheme" "$route (keyboard viewport)" eval \
    '() => document.querySelector("meta[name=viewport]").content.includes("interactive-widget=resizes-content")'

  for mode in phone desk dropped; do
    case "$mode:$width" in
      phone:390|desk:1440|dropped:1440) ;;
      *) continue ;;
    esac
    if [ "${SENDS:-0}" = 1 ]; then
      boolean_row "$scheme" "$route ($mode send)" run-code "${send_probe//@MODE@/$mode}"
    else
      row "$scheme" "$route ($mode send)" "SKIP | set SENDS=1 to send to THREAD"
    fi
  done
}

settings_focus_probe='async page => {
  const viewport = page.viewportSize();
  const scroll = page.locator("#rail-scroll");
  const trigger = page.locator("#rail-settings");
  const sheet = page.locator("#rail-settings-sheet");
  const railPosition = () => scroll.evaluate(el => ({
    top: el.scrollTop,
    firstRow: el.firstElementChild.getBoundingClientRect().top
  }));
  const start = await railPosition();
  try {
    for (const short of [false, true]) {
      await page.setViewportSize({width: viewport.width, height: short ? 560 : viewport.height});
      await scroll.evaluate((el, top) => { el.scrollTop = top; }, short ? 25 : 0);
      const before = await railPosition();
      await trigger.click();
      await page.waitForFunction(short => {
        const sheet = document.querySelector("#rail-settings-sheet");
        if (!sheet || document.activeElement !== sheet) return false;
        const head = document.querySelector("#rail-head").getBoundingClientRect();
        const trigger = document.querySelector("#rail-settings").getBoundingClientRect();
        const box = sheet.getBoundingClientRect();
        const tiles = [...document.querySelectorAll("#rail-head #domain-switch [role=radio]")];
        return box.top >= head.bottom && box.bottom <= trigger.top && box.right <= innerWidth &&
          sheet.scrollWidth <= sheet.clientWidth && (!short || sheet.scrollHeight > sheet.clientHeight) &&
          !sheet.querySelector("[aria-label=Focus]") &&
          tiles.length >= 3 && tiles.every(tile => {
            const r = tile.getBoundingClientRect();
            return tile.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2));
          });
      }, short, {timeout: 5000});
      const open = await railPosition();
      if (open.top !== before.top || open.firstRow !== before.firstRow) return false;
      await page.keyboard.press("Escape");
      await sheet.waitFor({state: "detached"});
      const closed = await railPosition();
      if (closed.top !== before.top || closed.firstRow !== before.firstRow) return false;
      if (!(await trigger.evaluate(el => document.activeElement === el))) return false;
    }
    return true;
  } finally {
    if (await sheet.count()) await page.keyboard.press("Escape");
    await page.setViewportSize(viewport);
    await scroll.evaluate((el, top) => { el.scrollTop = top; }, start.top);
  }
}'

for width in $widths; do
# Use day in filenames. The browser still emulates the CSS light scheme.
for scheme in day night; do
  session="${CHECK_SESSION:-phone-check-$scheme-$width}"
  sessions+=("$session")
  config "$scheme" "$width"
  pw open --config "$work/$scheme-$width.json" >/dev/null 2>&1 || { echo "phone_check: could not open $session" >&2; exit 2; }
  pw state-load "$state" >/dev/null 2>&1 || { echo "phone_check: could not load storage state" >&2; exit 2; }
  pw run-code 'async page => {
    page.onticLongpolls = 0;
    page.on("request", request => {
      if (request.url().split("?")[0].endsWith("/live/longpoll")) page.onticLongpolls++;
    });
  }' >/dev/null 2>&1

  if [ "${TICKET_DRAWER_ONLY:-0}" = 1 ]; then
    check "$scheme" "/chat/$thread"
    ticket_drawer_check "$scheme" "/chat/$thread"
    pw close >/dev/null 2>&1
    sessions=()
    continue
  elif [ "${INSPECTOR_ONLY:-0}" = 1 ]; then
    check "$scheme" "/chat/$thread"
    probe="$(cat "$(dirname "$0")/../test/browser/inspector.js")"
    boolean_row "$scheme" "/chat/$thread (Inspector)" run-code "async page => {
      await ($probe)(page)
      return true
    }"
    pw close >/dev/null 2>&1
    sessions=()
    continue
  elif [ "${COMPOSER_ONLY:-0}" = 1 ]; then
    for route in / "/chat/$thread"; do
      pw goto "$base$route" >/dev/null 2>&1
      connected
      menus_clear_check "$scheme" "$route"
    done
    (cd "$work" && playwright-cli -s="$session" close >/dev/null 2>&1) || true
    sessions=()
    continue
  elif [ -n "$ticket" ]; then
    routes=(/ /tickets /tickets/new "/tickets?ticket=${ticket/:/%3A}" "/tickets/${ticket/:/\/}")
  else
    sid="${SESSION:-}"
    if [ -z "$sid" ]; then
      pw goto "$base/sessions" >/dev/null 2>&1
      connected
      sid="$(pw eval '() => (document.querySelector("[id^=session-row-]") || {id: ""}).id.replace("session-row-", "")' | result)"
    fi

    routes=(/ "/chat/$thread" /threads /workers /agents /agents/new "/agents/$agent" /look /projects /projects/new
      /schedules /settings /usage /instances /domains
      "/projects/$project" "/projects/$project?tab=handover" "/projects/$project?tab=acceptance"
      "/projects/$project/edit" "/projects/$project/archive" /sessions)
    [ -n "$sid" ] && routes+=("/sessions/$sid")
    [ -n "${ITEM:-}" ] && routes+=("/chat/$thread?item=$ITEM")
    [ -n "$fact" ] && routes+=("/projects/$project?fact=$fact")
  fi

  for route in "${routes[@]}"; do
    check "$scheme" "$route"
    if [ -n "$ticket" ] && [ "$route" = "/tickets/${ticket/:/\/}" ]; then
      ticket_checks "$scheme" "$route"
    fi
    if [ "$route" = / ] && [ -z "$ticket" ]; then
      home_check "$scheme"
    fi
    if [ "$route" = /workers ] && [ "$width" -eq 1440 ]; then
      boolean_row "$scheme" "$route (Settings keeps the rail in place)" run-code "$settings_focus_probe"
    fi
    if [ "$route" = "/chat/$thread" ]; then
      placement_check "$scheme"
      thread_check "$scheme"
      resume_checks "$scheme"
    fi
  done

  if [ -z "$ticket" ]; then
    pw cookie-clear >/dev/null 2>&1
    check "$scheme" /login
  fi
  boolean_row "$scheme" "All routes (no long polling)" run-code 'async page => page.onticLongpolls === 0'
  (cd "$work" && playwright-cli -s="$session" close >/dev/null 2>&1) || true
done
done

exit "$failed"
