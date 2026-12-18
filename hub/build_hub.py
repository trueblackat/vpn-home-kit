#!/usr/bin/env python3
"""Build a self-contained OneXray subscription & onboarding portal.

Zero external Python dependencies, zero external CDN/network requests in generated HTML.
Includes a pure-Python ISO/IEC 18004 QR Code SVG encoder.

Usage:
  python3 hub/build_hub.py --env hub/hub.env            # PHP hosting (sub.php + .htaccess)
  python3 hub/build_hub.py --env hub/hub.env --static   # Pure static hosting (sub.txt)
"""

from __future__ import annotations

import argparse
import base64
import html
import json
import os
import secrets
import shutil
import string
import urllib.parse
import zipfile
from pathlib import Path

HUB_DIR = Path(__file__).resolve().parent
DEFAULT_ROUTING_JSON = HUB_DIR / "onexray-refilter.json"

ONEXRAY_IOS_URL = "https://apps.apple.com/ru/app/onexray/id6745748773"
ONEXRAY_ANDROID_URL = "https://play.google.com/store/apps/details?id=net.yuandev.onexray"


# ---------------------------------------------------------------------------
# Pure-Python ISO/IEC 18004 QR Code encoder (Byte mode, ECC-L, Version 1..10)
# ---------------------------------------------------------------------------
_GF_EXP = [0] * 512
_GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    _GF_EXP[_i] = _x
    _GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _GF_EXP[_i] = _GF_EXP[_i - 255]


def _gf_mul(a: int, b: int) -> int:
    if a == 0 or b == 0:
        return 0
    return _GF_EXP[_GF_LOG[a] + _GF_LOG[b]]


def _rs_gen_poly(degree: int) -> list[int]:
    poly = [1]
    for i in range(degree):
        nxt = [0] * (len(poly) + 1)
        factor = _GF_EXP[i]
        for j, coeff in enumerate(poly):
            nxt[j] ^= coeff
            nxt[j + 1] ^= _gf_mul(coeff, factor)
        poly = nxt
    return poly


def _rs_encode(data: list[int], ec_count: int) -> list[int]:
    gen = _rs_gen_poly(ec_count)
    buf = list(data) + [0] * ec_count
    for i in range(len(data)):
        coef = buf[i]
        if coef != 0:
            for j in range(1, len(gen)):
                buf[i + j] ^= _gf_mul(gen[j], coef)
    return buf[len(data) :]


_QR_L_SPECS: dict[int, tuple[int, int, int, int, int, int, list[int]]] = {
    1: (26, 7, 1, 19, 0, 0, []),
    2: (44, 10, 1, 34, 0, 0, [6, 18]),
    3: (70, 15, 1, 55, 0, 0, [6, 22]),
    4: (100, 20, 1, 80, 0, 0, [6, 26]),
    5: (134, 26, 1, 108, 0, 0, [6, 30]),
    6: (172, 18, 2, 68, 0, 0, [6, 34]),
    7: (196, 20, 2, 78, 0, 0, [6, 22, 38]),
    8: (242, 24, 2, 97, 0, 0, [6, 24, 42]),
    9: (292, 30, 2, 116, 0, 0, [6, 26, 46]),
    10: (346, 18, 2, 68, 2, 69, [6, 28, 50]),
}


def _bch_format(ecc_bits: int, mask: int) -> int:
    data = (ecc_bits << 3) | mask
    rem = data << 10
    for i in range(4, -1, -1):
        if rem & (1 << (i + 10)):
            rem ^= 0x537 << i
    return ((data << 10) | rem) ^ 0x5412


def _bch_version(ver: int) -> int:
    rem = ver << 12
    for i in range(5, -1, -1):
        if rem & (1 << (i + 12)):
            rem ^= 0x1F25 << i
    return (ver << 12) | rem


def qr_matrix(text: str) -> list[list[bool]]:
    payload = text.encode("utf-8")
    ver = None
    for v, spec in _QR_L_SPECS.items():
        data_cap = spec[2] * spec[3] + spec[4] * spec[5]
        count_bits = 8 if v <= 9 else 16
        if 4 + count_bits + 8 * len(payload) <= data_cap * 8:
            ver = v
            break
    if ver is None:
        raise ValueError(f"QR payload too long ({len(payload)} bytes)")

    _, ec_per_blk, g1_n, g1_k, g2_n, g2_k, aligns = _QR_L_SPECS[ver]
    data_cap = g1_n * g1_k + g2_n * g2_k
    count_bits = 8 if ver <= 9 else 16

    bits: list[int] = []

    def push_bits(val: int, width: int) -> None:
        for i in range(width - 1, -1, -1):
            bits.append((val >> i) & 1)

    push_bits(0b0100, 4)
    push_bits(len(payload), count_bits)
    for b in payload:
        push_bits(b, 8)
    term = min(4, data_cap * 8 - len(bits))
    push_bits(0, term)
    while len(bits) % 8:
        bits.append(0)
    codewords = [
        sum(bits[i + j] << (7 - j) for j in range(8)) for i in range(0, len(bits), 8)
    ]
    pad_bytes = [0xEC, 0x11]
    pidx = 0
    while len(codewords) < data_cap:
        codewords.append(pad_bytes[pidx & 1])
        pidx += 1

    data_blocks: list[list[int]] = []
    ec_blocks: list[list[int]] = []
    pos = 0
    for count, length in ((g1_n, g1_k), (g2_n, g2_k)):
        for _ in range(count):
            blk = codewords[pos : pos + length]
            pos += length
            data_blocks.append(blk)
            ec_blocks.append(_rs_encode(blk, ec_per_blk))

    final_cw: list[int] = []
    max_data = max(len(b) for b in data_blocks)
    for i in range(max_data):
        for blk in data_blocks:
            if i < len(blk):
                final_cw.append(blk[i])
    for i in range(ec_per_blk):
        for blk in ec_blocks:
            final_cw.append(blk[i])

    size = 17 + 4 * ver
    grid: list[list[bool]] = [[False] * size for _ in range(size)]
    func: list[list[bool]] = [[False] * size for _ in range(size)]

    def set_fn(r: int, c: int, val: bool) -> None:
        if 0 <= r < size and 0 <= c < size:
            grid[r][c] = val
            func[r][c] = True

    for fr, fc in ((0, 0), (0, size - 7), (size - 7, 0)):
        for dr in range(-1, 8):
            for dc in range(-1, 8):
                r, c = fr + dr, fc + dc
                if 0 <= r < size and 0 <= c < size:
                    in_outer = 0 <= dr <= 6 and 0 <= dc <= 6
                    on_border = dr in (0, 6) or dc in (0, 6)
                    in_center = 2 <= dr <= 4 and 2 <= dc <= 4
                    set_fn(r, c, in_outer and (on_border or in_center))

    for ar in aligns:
        for ac in aligns:
            if func[ar][ac]:
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    set_fn(ar + dr, ac + dc, max(abs(dr), abs(dc)) != 1)

    for i in range(8, size - 8):
        set_fn(6, i, i % 2 == 0)
        set_fn(i, 6, i % 2 == 0)

    for i in range(9):
        if i != 6:
            set_fn(8, i, False)
            set_fn(i, 8, False)
    for i in range(8):
        set_fn(8, size - 1 - i, False)
        set_fn(size - 1 - i, 8, False)
    set_fn(size - 8, 8, True)

    if ver >= 7:
        vbits = _bch_version(ver)
        for i in range(18):
            bit = bool((vbits >> i) & 1)
            r = i // 3
            c = size - 11 + (i % 3)
            set_fn(r, c, bit)
            set_fn(c, r, bit)

    data_bits: list[bool] = []
    for cw in final_cw:
        for i in range(7, -1, -1):
            data_bits.append(bool((cw >> i) & 1))

    bidx = 0
    up = True
    col = size - 1
    while col > 0:
        if col == 6:
            col -= 1
        rows = range(size - 1, -1, -1) if up else range(size)
        for r in rows:
            for dc in (0, -1):
                c = col + dc
                if not func[r][c]:
                    grid[r][c] = data_bits[bidx] if bidx < len(data_bits) else False
                    bidx += 1
        col -= 2
        up = not up

    mask_fns = [
        lambda r, c: (r + c) % 2 == 0,
        lambda r, c: r % 2 == 0,
        lambda r, c: c % 3 == 0,
        lambda r, c: (r + c) % 3 == 0,
        lambda r, c: (r // 2 + c // 3) % 2 == 0,
        lambda r, c: (r * c) % 2 + (r * c) % 3 == 0,
        lambda r, c: ((r * c) % 2 + (r * c) % 3) % 2 == 0,
        lambda r, c: ((r + c) % 2 + (r * c) % 3) % 2 == 0,
    ]

    def apply_format(m: list[list[bool]], mask_id: int) -> None:
        fbits = _bch_format(0b01, mask_id)

        def bit(k: int) -> bool:
            return bool((fbits >> k) & 1)

        c1 = [
            (8, 0), (8, 1), (8, 2), (8, 3), (8, 4), (8, 5), (8, 7), (8, 8),
            (7, 8), (5, 8), (4, 8), (3, 8), (2, 8), (1, 8), (0, 8),
        ]
        c2 = [
            (size - 1, 8), (size - 2, 8), (size - 3, 8), (size - 4, 8),
            (size - 5, 8), (size - 6, 8), (size - 7, 8),
            (8, size - 8), (8, size - 7), (8, size - 6), (8, size - 5),
            (8, size - 4), (8, size - 3), (8, size - 2), (8, size - 1),
        ]
        for idx in range(15):
            b = bit(14 - idx)
            r1, col1 = c1[idx]
            r2, col2 = c2[idx]
            m[r1][col1] = b
            m[r2][col2] = b

    def penalty(m: list[list[bool]]) -> int:
        score = 0
        for r in range(size):
            run = 1
            for c in range(1, size):
                if m[r][c] == m[r][c - 1]:
                    run += 1
                    score += 3 if run == 5 else (1 if run > 5 else 0)
                else:
                    run = 1
        for c in range(size):
            run = 1
            for r in range(1, size):
                if m[r][c] == m[r - 1][c]:
                    run += 1
                    score += 3 if run == 5 else (1 if run > 5 else 0)
                else:
                    run = 1
        for r in range(size - 1):
            for c in range(size - 1):
                v = m[r][c]
                if v == m[r][c + 1] == m[r + 1][c] == m[r + 1][c + 1]:
                    score += 3
        dark = sum(1 for r in m for v in r if v)
        score += (abs((dark * 100 // (size * size)) - 50) // 5) * 10
        return score

    best_m = None
    best_score = 10**9
    for mid, mfn in enumerate(mask_fns):
        cand = [
            [grid[r][c] ^ (not func[r][c] and mfn(r, c)) for c in range(size)]
            for r in range(size)
        ]
        apply_format(cand, mid)
        sc = penalty(cand)
        if sc < best_score:
            best_score = sc
            best_m = cand
    assert best_m is not None
    return best_m


def qr_svg(text: str, quiet: int = 4) -> str:
    mat = qr_matrix(text)
    n = len(mat)
    dim = n + 2 * quiet
    parts = [
        f"M{c + quiet},{r + quiet}h1v1h-1z"
        for r, row in enumerate(mat)
        for c, val in enumerate(row)
        if val
    ]
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {dim} {dim}" '
        f'width="172" height="172" role="img" aria-label="QR" shape-rendering="crispEdges">'
        f'<rect width="{dim}" height="{dim}" fill="#ffffff"/>'
        f'<path d="{"".join(parts)}" fill="#0f1115"/>'
        f"</svg>"
    )


# ---------------------------------------------------------------------------
# Env & Link Helpers
# ---------------------------------------------------------------------------
def parse_env_file(path: Path) -> dict[str, str]:
    data: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
            v = v[1:-1]
        data[k.strip()] = v
    return data


def rename_vless(link: str, new_name: str) -> str:
    base = link.split("#", 1)[0]
    return f"{base}#{urllib.parse.quote(new_name, safe='')}"


def normalize_nodes(env: dict[str, str]) -> list[tuple[str, str]]:
    flag = env.get("COUNTRY_FLAG", "🇪🇺").strip()
    country = env.get("COUNTRY_NAME", "Сервер").strip()
    raw_links = [
        v.strip()
        for k, v in sorted(env.items())
        if k.startswith("NODE_LINK_") and v.strip().startswith("vless://")
    ]
    if not raw_links:
        raise RuntimeError("No NODE_LINK_* (vless://...) found in env file")

    nodes: list[tuple[str, str]] = []
    for idx, link in enumerate(raw_links, 1):
        parsed = urllib.parse.urlparse(link)
        q = urllib.parse.parse_qs(parsed.query)
        sec = q.get("security", [""])[0]
        typ = q.get("type", [""])[0]
        if sec == "reality":
            label = f"{flag} {country} · основной"
        elif typ == "xhttp":
            label = f"{flag} {country} · запасной"
        else:
            label = f"{flag} {country} · узел {idx}"
        nodes.append((label, rename_vless(link, label)))

    nodes.sort(key=lambda item: 0 if "основной" in item[0] else 1)
    return nodes


def build_onexray_routing_link(routing_json_path: Path) -> str:
    """Official OneXray 1-click custom routing App Link (no .json file download needed)."""
    obj = json.loads(routing_json_path.read_text(encoding="utf-8"))
    compact = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    b64 = base64.b64encode(compact.encode("utf-8")).decode("ascii")
    name = obj.get("name", "Family Re:filter")
    return (
        "onexray://onexray.com/config/add?type=custom&data="
        + urllib.parse.quote(b64, safe="")
        + "#"
        + urllib.parse.quote(name, safe="")
    )


def render_portal_html(
    profile_title: str,
    country_name: str,
    sub_url: str,
    onexray_routing_url: str,
    nodes_count: int,
    tg_proxy_url: str,
) -> str:
    svg_qr = qr_svg(sub_url)
    onexray_sub_url = (
        "onexray://onexray.com/sub/add?url="
        + urllib.parse.quote(sub_url, safe="")
        + "&panel=generic&mode=appManaged#"
        + urllib.parse.quote(profile_title, safe="")
    )

    tg_section = ""
    lead_suffix = ""
    if tg_proxy_url.startswith("tg://proxy?"):
        lead_suffix = " и прокси для Telegram"
        tg_section = f"""
  <section class="card">
    <h2>4. Прокси для Telegram</h2>
    <p class="sub-note">Работает отдельно, даже если VPN выключен.</p>
    <a class="btn btn-tg" href="{html.escape(tg_proxy_url, quote=True)}">Подключить в Telegram</a>
  </section>"""

    return f"""<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow,noarchive">
<meta name="referrer" content="no-referrer">
<title>Hub</title>
<style>
  :root {{
    --bg: #0e1116; --card: #161b22; --card2: #1c222b; --border: #28303d;
    --text: #e6edf3; --muted: #8b949e;
    --accent: #3b82f6; --accent-h: #2563eb;
    --tg: #229ed9; --tg-h: #1b8cc2;
  }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0; padding: 22px 14px 40px;
    background: var(--bg); color: var(--text);
    font: 15px/1.48 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    -webkit-font-smoothing: antialiased;
  }}
  .wrap {{ max-width: 460px; margin: 0 auto; }}
  header {{ margin-bottom: 16px; text-align: center; }}
  h1 {{ margin: 0 0 4px; font-size: 21px; font-weight: 700; letter-spacing: -.01em; }}
  .lead {{ margin: 0; color: var(--muted); font-size: 13.5px; }}
  .card {{
    background: var(--card); border: 1px solid var(--border);
    border-radius: 14px; padding: 16px; margin-bottom: 12px;
  }}
  .card h2 {{ margin: 0 0 6px; font-size: 15px; font-weight: 600; }}
  .sub-note {{ margin: 0 0 12px; font-size: 13px; color: var(--muted); }}
  .hint {{ margin: 10px 0 0; font-size: 12.5px; color: var(--muted); text-align: center; }}
  .callout {{
    margin-top: 12px; padding: 10px 12px; border-radius: 10px;
    background: rgba(245, 158, 11, .10); border: 1px solid rgba(245, 158, 11, .35);
    border-left: 3px solid #f59e0b; font-size: 13px; line-height: 1.45; color: var(--text);
  }}
  .callout b {{ color: #fbbf24; font-weight: 600; }}
  .callout strong {{ color: #ffffff; font-weight: 600; }}
  .qr-box {{
    display: flex; justify-content: center; padding: 10px;
    background: #ffffff; border-radius: 12px; width: fit-content; margin: 4px auto 14px;
  }}
  .qr-box svg {{ display: block; width: 172px; height: 172px; }}
  .btn-stack {{ display: grid; gap: 8px; }}
  .btn {{
    display: flex; align-items: center; justify-content: center; gap: 8px;
    width: 100%; padding: 11px 12px; border-radius: 10px;
    border: 1px solid var(--border); background: var(--card2); color: var(--text);
    font: inherit; font-weight: 600; font-size: 13.5px; text-decoration: none;
    text-align: center; cursor: pointer; transition: background .15s, border-color .15s;
  }}
  .btn:hover {{ background: #222a36; border-color: #3c475a; }}
  .btn-primary {{ background: var(--accent); border-color: var(--accent); color: #fff; }}
  .btn-primary:hover {{ background: var(--accent-h); border-color: var(--accent-h); }}
  .btn-tg {{ background: var(--tg); border-color: var(--tg); color: #fff; }}
  .btn-tg:hover {{ background: var(--tg-h); border-color: var(--tg-h); }}
  .btn-row {{ display: grid; grid-template-columns: 1fr 1fr; gap: 8px; }}
  .toast {{
    position: fixed; left: 50%; bottom: 20px; transform: translateX(-50%) translateY(20px);
    background: #1f2937; color: #fff; border: 1px solid #374151;
    padding: 9px 15px; border-radius: 999px; font-size: 13px; font-weight: 500;
    opacity: 0; pointer-events: none; transition: opacity .2s, transform .2s;
  }}
  .toast.show {{ opacity: 1; transform: translateX(-50%) translateY(0); }}
  footer {{ text-align: center; color: var(--muted); font-size: 12px; margin-top: 14px; }}
</style>
</head>
<body>
<div class="wrap">
  <header>
    <h1>{html.escape(profile_title)}</h1>
    <p class="lead">OneXray ({html.escape(country_name)}){lead_suffix}</p>
  </header>

  <section class="card">
    <h2>1. Установи OneXray</h2>
    <p class="sub-note">Бесплатное приложение, есть в российском App Store и Google Play.</p>
    <div class="btn-row">
      <a class="btn" href="{ONEXRAY_IOS_URL}" target="_blank" rel="noopener">App Store (iPhone)</a>
      <a class="btn" href="{ONEXRAY_ANDROID_URL}" target="_blank" rel="noopener">Google Play (Android)</a>
    </div>
  </section>

  <section class="card">
    <h2>2. Добавь подписку</h2>
    <div class="qr-box">{svg_qr}</div>
    <div class="btn-stack">
      <a class="btn btn-primary" href="{html.escape(onexray_sub_url, quote=True)}">Добавить подписку в OneXray</a>
      <button class="btn" data-copy="{html.escape(sub_url, quote=True)}" data-toast="Ссылка подписки скопирована">Скопировать ссылку</button>
    </div>
    <p class="hint">Узлов в подписке: {nodes_count} · обновляется автоматически</p>
  </section>

  <section class="card">
    <h2>3. Добавь и включи правила</h2>
    <p class="sub-note">Чтобы банки, Госуслуги, Ozon и Яндекс работали напрямую, без отключения VPN.</p>
    <div class="btn-stack">
      <a class="btn btn-primary" href="{html.escape(onexray_routing_url, quote=True)}">Добавить правила в OneXray</a>
      <button class="btn" data-copy="{html.escape(onexray_routing_url, quote=True)}" data-toast="Ссылка правил скопирована">Скопировать правила в буфер</button>
    </div>
    <div class="callout">
      <b>Важно — включи их вручную:</b> после добавления открой в OneXray <strong>Подключение → Маршрутизация → Своя маршрутизация</strong> и напротив <strong>Family Re:filter</strong> нажми <strong>Выбрать</strong> (иначе останется «Всё через VPN»).
    </div>
  </section>{tg_section}

  <footer>Частный доступ</footer>
</div>
<div class="toast" id="toast">Скопировано</div>
<script>
const toast = document.getElementById('toast');
let tTimer;
function showToast(msg) {{
  toast.textContent = msg;
  toast.classList.add('show');
  clearTimeout(tTimer);
  tTimer = setTimeout(() => toast.classList.remove('show'), 1800);
}}
document.addEventListener('click', async (e) => {{
  const btn = e.target.closest('[data-copy]');
  if (!btn) return;
  const text = btn.getAttribute('data-copy');
  const msg = btn.getAttribute('data-toast') || 'Скопировано';
  try {{
    await navigator.clipboard.writeText(text);
    showToast(msg);
  }} catch {{
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    document.execCommand('copy');
    ta.remove();
    showToast(msg);
  }}
}});
</script>
</body>
</html>
"""


def render_sub_php(profile_title: str, b64_payload: str) -> str:
    title_b64 = base64.b64encode(profile_title.encode("utf-8")).decode("ascii")
    return f"""<?php
header('Content-Type: text/plain; charset=utf-8');
header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
header('Pragma: no-cache');
header('X-Robots-Tag: noindex, nofollow, noarchive');
header('Referrer-Policy: no-referrer');
header('profile-title: base64:{title_b64}');
header('profile-update-interval: 1');
header('subscription-userinfo: upload=0; download=0; total=0; expire=0');
echo "{b64_payload}";
"""


def main() -> None:
    parser = argparse.ArgumentParser(description="Build self-contained OneXray portal hub")
    parser.add_argument("--env", required=True, type=Path, help="Path to hub.env file")
    parser.add_argument("--routing-json", type=Path, default=DEFAULT_ROUTING_JSON, help="OneXray custom routing JSON")
    parser.add_argument("--out", type=Path, default=HUB_DIR / "out", help="Output directory (gitignored)")
    parser.add_argument("--static", action="store_true", help="Emit static sub.txt instead of sub.php (for Caddy/Nginx/Pages)")
    args = parser.parse_args()

    os.umask(0o077)
    env = parse_env_file(args.env)
    domain = env.get("HUB_DOMAIN", "").strip()
    if not domain:
        raise RuntimeError("HUB_DOMAIN is required in env file")

    token = env.get("HUB_SECRET_TOKEN", "").strip()
    if len(token) < 16:
        alphabet = string.ascii_lowercase + string.digits
        token = "".join(secrets.choice(alphabet) for _ in range(24))

    profile_title = env.get("PROFILE_TITLE", "Family Hub").strip()
    country_name = env.get("COUNTRY_NAME", "VPN").strip()
    tg_proxy_url = env.get("TG_PROXY_URL", "").strip()
    nodes = normalize_nodes(env)

    sub_file = "sub.txt" if args.static else "sub.php"
    portal_url = f"https://{domain}/{token}/"
    sub_url = f"https://{domain}/{token}/{sub_file}"

    raw_nodes = "\n".join(link for _, link in nodes) + "\n"
    b64_payload = base64.b64encode(raw_nodes.encode("utf-8")).decode("ascii")
    onexray_routing_url = build_onexray_routing_link(args.routing_json)
    portal_html = render_portal_html(
        profile_title, country_name, sub_url, onexray_routing_url, len(nodes), tg_proxy_url
    )

    site_dir = args.out / "site"
    zip_path = args.out / "hub.zip"
    if site_dir.exists():
        shutil.rmtree(site_dir)
    secret_dir = site_dir / token
    secret_dir.mkdir(parents=True, mode=0o755)

    (site_dir / "robots.txt").write_text("User-agent: *\nDisallow: /\n", encoding="utf-8")
    (site_dir / "index.html").write_text(
        '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="robots" content="noindex,nofollow"><title>404</title></head><body style="font-family:system-ui,sans-serif;background:#0e1116;color:#6e7681;display:grid;place-items:center;height:100vh;margin:0">404 — Not Found</body></html>\n',
        encoding="utf-8",
    )
    (secret_dir / "index.html").write_text(portal_html, encoding="utf-8")

    if args.static:
        (secret_dir / "sub.txt").write_text(b64_payload + "\n", encoding="utf-8")
    else:
        (site_dir / ".htaccess").write_text(
            """Options -Indexes
<IfModule mod_headers.c>
    Header always set X-Robots-Tag "noindex, nofollow, noarchive"
    Header always set Referrer-Policy "no-referrer"
    Header always set X-Content-Type-Options "nosniff"
    Header always set Strict-Transport-Security "max-age=31536000"
</IfModule>
""",
            encoding="utf-8",
        )
        (secret_dir / ".htaccess").write_text(
            """Options -Indexes
<IfModule mod_rewrite.c>
    RewriteEngine On
    RewriteRule ^sub$ sub.php [L]
</IfModule>
<IfModule mod_headers.c>
    Header always set Cache-Control "no-store, no-cache, must-revalidate"
    Header always set X-Robots-Tag "noindex, nofollow, noarchive"
</IfModule>
""",
            encoding="utf-8",
        )
        (secret_dir / "sub.php").write_text(render_sub_php(profile_title, b64_payload), encoding="utf-8")

    if zip_path.exists():
        zip_path.unlink()
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for path in sorted(site_dir.rglob("*")):
            if path.is_file():
                zf.write(path, path.relative_to(site_dir))
    os.chmod(zip_path, 0o600)

    print("BUILD_OK")
    print("PORTAL_URL:", portal_url)
    print("SUB_URL:", sub_url)
    print("HUB_SECRET_TOKEN:", token)
    print("ZIP_PATH:", zip_path, f"({zip_path.stat().st_size} bytes)")
    print("NODES:", [label for label, _ in nodes])


if __name__ == "__main__":
    main()
