#!/usr/bin/env python3
"""Lightweight VDS Traffic Monitor backend powered by vnstat."""

import base64
import calendar
from datetime import datetime, timedelta
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
import secrets
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
WEB_DIR = os.path.join(BASE_DIR, "web")
DATA_DIR = os.environ.get("TRAFFIC_DASH_DATA_DIR", BASE_DIR)
CFG_PATH = os.path.join(DATA_DIR, "config.json")
ALERT_STATE_PATH = os.path.join(DATA_DIR, "alert_state.json")
LEGACY_STATE_PATH = os.path.join(DATA_DIR, "alert_sent.txt")

CFG_LOCK = threading.Lock()
AUTH_LOCK = threading.Lock()
AUTH_FAILURES = {}  # ip -> [timestamps]

STATIC_FILES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/style.css": ("style.css", "text/css; charset=utf-8"),
    "/app.js": ("app.js", "application/javascript; charset=utf-8"),
}

ALLOWED_CFG_KEYS = {
    "serverName",
    "iface",
    "limit",
    "resetDay",
    "mode",
    "unit",
    "offsetGb",
    "offsetPeriod",
    "tgToken",
    "tgChat",
    "tgPct",
    "tgNotify100",
}

PBKDF2_ITERS = 200_000


def log_err(msg):
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    sys.stderr.write(f"[{ts}] {msg}\n")
    sys.stderr.flush()


def _atomic_write_json(path, payload, mode=0o600):
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp_path = f"{path}.tmp.{os.getpid()}.{threading.get_ident()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2, ensure_ascii=False)
        f.write("\n")
    try:
        os.chmod(tmp_path, mode)
    except OSError:
        pass
    os.replace(tmp_path, path)


def hash_password(password, salt_hex=None, iters=PBKDF2_ITERS):
    if salt_hex is None:
        salt_hex = secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), iters)
    return f"pbkdf2_sha256${iters}${salt_hex}${dk.hex()}"


def verify_password(cfg, username, password):
    expected_user = str(cfg.get("user", ""))
    if not expected_user or not hmac.compare_digest(username, expected_user):
        return False

    pass_hash = cfg.get("passHash", "")
    if pass_hash:
        try:
            algo, iters_s, salt_hex, hash_hex = pass_hash.split("$", 3)
            if algo != "pbkdf2_sha256":
                return False
            calc = hash_password(password, salt_hex=salt_hex, iters=int(iters_s))
            return hmac.compare_digest(calc, pass_hash)
        except Exception:
            return False

    legacy_pass = str(cfg.get("pass", ""))
    if not legacy_pass:
        return False
    return hmac.compare_digest(password, legacy_pass)


def unit_divisor(unit_name):
    return 1000 ** 3 if str(unit_name).lower() == "gb" else 1024 ** 3


def mask_token(token):
    token = (token or "").strip()
    if not token:
        return ""
    if len(token) <= 10:
        return "***"
    return f"{token[:6]}...{token[-4:]}"


def _normalize_cfg(cfg):
    if not cfg.get("serverName"):
        cfg["serverName"] = socket.gethostname()
    cfg.setdefault("port", 8088)
    cfg.setdefault("limit", 1000.0)
    cfg.setdefault("resetDay", 1)
    cfg.setdefault("mode", "total")
    # Existing installations without "unit" keep GiB (1024^3) for continuity
    cfg.setdefault("unit", "gib")
    cfg.setdefault("iface", "")
    cfg.setdefault("offsetGb", 0.0)
    cfg.setdefault("offsetPeriod", "")
    cfg.setdefault("tgToken", "")
    cfg.setdefault("tgChat", "")
    cfg.setdefault("tgPct", 85)
    cfg.setdefault("tgNotify100", True)
    return cfg


def load_cfg():
    with CFG_LOCK:
        with open(CFG_PATH, "r", encoding="utf-8") as f:
            cfg = json.load(f)
        return _normalize_cfg(cfg)


def validate_cfg_patch(data):
    if not isinstance(data, dict):
        raise ValueError("Ожидался JSON-объект")

    patch = {}
    clear_tg = bool(data.get("clearTgToken"))

    for key in ALLOWED_CFG_KEYS:
        if key not in data:
            continue
        val = data[key]

        if key == "serverName":
            patch[key] = str(val).strip()[:64] or socket.gethostname()
        elif key == "iface":
            patch[key] = str(val).strip()[:64]
        elif key == "limit":
            num = float(val)
            if num <= 0 or num > 1_000_000:
                raise ValueError("Лимит должен быть больше 0")
            patch[key] = round(num, 3)
        elif key == "resetDay":
            day = int(val)
            if day < 1 or day > 31:
                raise ValueError("День сброса должен быть от 1 до 31")
            patch[key] = day
        elif key == "mode":
            if val not in ("total", "rx", "tx"):
                raise ValueError("Недопустимый режим учёта трафика")
            patch[key] = val
        elif key == "unit":
            if val not in ("gb", "gib"):
                raise ValueError("Недопустимая единица измерения")
            patch[key] = val
        elif key == "offsetGb":
            num = float(val)
            if num < 0 or num > 1_000_000:
                raise ValueError("Корректировка не может быть отрицательной")
            patch[key] = round(num, 3)
        elif key == "offsetPeriod":
            patch[key] = str(val).strip()[:16]
        elif key == "tgToken":
            tok = str(val).strip()
            if tok:
                patch[key] = tok
        elif key == "tgChat":
            patch[key] = str(val).strip()[:64]
        elif key == "tgPct":
            pct = int(val)
            if pct < 1 or pct > 100:
                raise ValueError("Порог уведомления должен быть от 1 до 100%")
            patch[key] = pct
        elif key == "tgNotify100":
            patch[key] = bool(val)

    if clear_tg:
        patch["tgToken"] = ""

    return patch


def save_cfg(data):
    patch = validate_cfg_patch(data)
    with CFG_LOCK:
        with open(CFG_PATH, "r", encoding="utf-8") as f:
            cfg = json.load(f)
        cfg.update(patch)
        _normalize_cfg(cfg)
        _atomic_write_json(CFG_PATH, cfg, mode=0o600)
        return cfg


def load_alert_state():
    with CFG_LOCK:
        if os.path.exists(ALERT_STATE_PATH):
            try:
                with open(ALERT_STATE_PATH, "r", encoding="utf-8") as f:
                    state = json.load(f)
                    if isinstance(state, dict):
                        return state
            except Exception:
                pass
        if os.path.exists(LEGACY_STATE_PATH):
            try:
                with open(LEGACY_STATE_PATH, "r", encoding="utf-8") as f:
                    old_key = f.read().strip()
                if old_key:
                    return {"period": old_key, "warnSent": True, "critSent": False}
            except Exception:
                pass
    return {"period": "", "warnSent": False, "critSent": False}


def save_alert_state(state):
    with CFG_LOCK:
        _atomic_write_json(ALERT_STATE_PATH, state, mode=0o600)


def get_vnstat_data():
    out = subprocess.check_output(["vnstat", "--json"], stderr=subprocess.PIPE, timeout=10).decode("utf-8")
    payload = json.loads(out)
    json_ver = str(payload.get("jsonversion", "2"))
    mult = 1024 if json_ver == "1" else 1
    ifaces = payload.get("interfaces", [])
    return ifaces, mult


def pick_interface(ifaces, preferred=""):
    if not ifaces:
        return {"name": "eth0", "traffic": {"day": [], "hour": [], "month": []}}
    if preferred:
        for i in ifaces:
            if i.get("name") == preferred:
                return i
    ignore_prefixes = ("lo", "docker", "br-", "veth", "tun", "tap", "wg", "virbr")
    physical = [i for i in ifaces if not i.get("name", "").startswith(ignore_prefixes)]
    pool = physical if physical else ifaces

    def total_bytes(iface_obj):
        return sum(d.get("rx", 0) + d.get("tx", 0) for d in iface_obj.get("traffic", {}).get("day", []))

    return max(pool, key=total_bytes)


def get_period_start(now, r_day):
    r_day = max(1, min(int(r_day), 31))
    last_day_cur = calendar.monthrange(now.year, now.month)[1]
    cur_reset = min(r_day, last_day_cur)
    if now.day >= cur_reset:
        return datetime(now.year, now.month, cur_reset)
    m = now.month - 1 or 12
    y = now.year if now.month > 1 else now.year - 1
    last_day_prev = calendar.monthrange(y, m)[1]
    return datetime(y, m, min(r_day, last_day_prev))


def get_next_period_start(start_dt, r_day):
    r_day = max(1, min(int(r_day), 31))
    m = start_dt.month + 1
    y = start_dt.year
    if m > 12:
        m = 1
        y += 1
    last_day_next = calendar.monthrange(y, m)[1]
    return datetime(y, m, min(r_day, last_day_next))


def _normalize_entries(entries, mult, with_time=False, with_day=True):
    res = []
    for item in entries:
        dt = item.get("date", {})
        entry = {
            "date": {
                "year": int(dt.get("year", 1970)),
                "month": int(dt.get("month", 1)),
            },
            "rx": int(item.get("rx", 0)) * mult,
            "tx": int(item.get("tx", 0)) * mult,
        }
        if with_day:
            entry["date"]["day"] = int(dt.get("day", 1))
        if with_time:
            tm = item.get("time", {})
            entry["time"] = {"hour": int(tm.get("hour", 0)), "minute": int(tm.get("minute", 0))}
        res.append(entry)
    return res


def calc_usage(cfg, now=None):
    ifaces, mult = get_vnstat_data()
    iface_names = [i.get("name", "") for i in ifaces if i.get("name")]
    iface = pick_interface(ifaces, cfg.get("iface", ""))
    traffic = iface.get("traffic", {})

    days = _normalize_entries(traffic.get("day", []), mult, with_time=False, with_day=True)
    hours = _normalize_entries(traffic.get("hour", []), mult, with_time=True, with_day=True)
    months = _normalize_entries(traffic.get("month", []), mult, with_time=False, with_day=False)

    now = now or datetime.now()
    reset_day = int(cfg.get("resetDay", 1))
    start = get_period_start(now, reset_day)
    next_reset = get_next_period_start(start, reset_day)
    period_key = start.strftime("%Y-%m-%d")

    days_in_period = max(1, (next_reset.date() - start.date()).days)
    elapsed_days = max(1, (now.date() - start.date()).days + 1)
    days_left = max(0, (next_reset.date() - now.date()).days)

    mode = cfg.get("mode", "total")
    period_rx = 0
    period_tx = 0
    period_days_count = 0
    for d in days:
        dt = datetime(d["date"]["year"], d["date"]["month"], d["date"]["day"])
        if dt >= start and dt.date() <= now.date():
            period_rx += d["rx"]
            period_tx += d["tx"]
            period_days_count += 1

    if mode == "tx":
        measured_used = period_tx
    elif mode == "rx":
        measured_used = period_rx
    else:
        measured_used = period_rx + period_tx

    divisor = unit_divisor(cfg.get("unit", "gib"))
    offset_gb = 0.0
    if cfg.get("offsetPeriod") == period_key:
        offset_gb = float(cfg.get("offsetGb", 0) or 0)
    used = measured_used + int(offset_gb * divisor)

    avg_per_day = used / elapsed_days
    forecast_bytes = int(avg_per_day * days_in_period)

    return {
        "iface": iface.get("name", "eth0"),
        "ifaces": iface_names,
        "start": start.strftime("%d.%m.%Y"),
        "nextReset": next_reset.strftime("%d.%m.%Y"),
        "periodKey": period_key,
        "daysInPeriod": days_in_period,
        "elapsedDays": elapsed_days,
        "daysLeft": days_left,
        "periodDaysWithData": period_days_count,
        "used": used,
        "periodRx": period_rx,
        "periodTx": period_tx,
        "offsetGb": offset_gb,
        "avgPerDay": avg_per_day,
        "forecastBytes": forecast_bytes,
        "unitDivisor": divisor,
        "days": days[-60:],
        "hours": hours[-48:],
        "months": months[-12:],
    }


def send_tg(token, chat_id, text):
    token = (token or "").strip()
    if token.startswith("bot"):
        token = token[3:]
    url = f"https://api.telegram.org/bot{token}/sendMessage"
    data = urllib.parse.urlencode({"chat_id": (chat_id or "").strip(), "text": text}).encode("utf-8")
    try:
        with urllib.request.urlopen(url, data=data, timeout=10) as resp:
            res = json.loads(resp.read().decode("utf-8"))
            return res.get("ok", False), res.get("description", "OK")
    except urllib.error.HTTPError as e:
        return False, f"HTTP {e.code}: {e.read().decode(errors='ignore')}"
    except Exception as e:
        return False, str(e)


def bg_checker():
    while True:
        try:
            cfg = load_cfg()
            if cfg.get("tgToken") and cfg.get("tgChat"):
                usage = calc_usage(cfg)
                divisor = usage["unitDivisor"]
                unit_label = "GB" if cfg.get("unit") == "gb" else "GiB"
                used_val = usage["used"] / divisor
                limit = max(float(cfg.get("limit", 1000)), 0.001)
                pct = (used_val / limit) * 100
                period_key = usage["periodKey"]

                state = load_alert_state()
                if state.get("period") != period_key:
                    state = {"period": period_key, "warnSent": False, "critSent": False}

                srv = cfg.get("serverName") or socket.gethostname()
                warn_pct = float(cfg.get("tgPct", 85))
                notify_100 = bool(cfg.get("tgNotify100", True))
                changed = False

                if notify_100 and pct >= 100.0 and not state.get("critSent"):
                    msg = (
                        f"🚨 [{srv}] Лимит трафика исчерпан! "
                        f"{pct:.1f}% ({used_val:.2f} из {limit:.0f} {unit_label}). "
                        f"Сброс {usage['nextReset']}."
                    )
                    ok, err = send_tg(cfg["tgToken"], cfg["tgChat"], msg)
                    if ok:
                        state["critSent"] = True
                        state["warnSent"] = True
                        changed = True
                    else:
                        log_err(f"Telegram crit alert failed: {err}")
                elif pct >= warn_pct and not state.get("warnSent"):
                    msg = (
                        f"⚠️ [{srv}] Внимание! Трафик VDS достиг {pct:.1f}% "
                        f"({used_val:.2f} из {limit:.0f} {unit_label}). "
                        f"Сброс {usage['nextReset']}."
                    )
                    ok, err = send_tg(cfg["tgToken"], cfg["tgChat"], msg)
                    if ok:
                        state["warnSent"] = True
                        changed = True
                    else:
                        log_err(f"Telegram warn alert failed: {err}")

                if changed:
                    save_alert_state(state)
        except Exception as e:
            log_err(f"bg_checker error: {e}")
        time.sleep(300)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _client_ip(self):
        return self.client_address[0] if self.client_address else "unknown"

    def _is_rate_limited(self, ip):
        now = time.time()
        with AUTH_LOCK:
            recent = [t for t in AUTH_FAILURES.get(ip, []) if now - t < 60]
            AUTH_FAILURES[ip] = recent
            return len(recent) >= 12

    def _record_auth_failure(self, ip):
        now = time.time()
        with AUTH_LOCK:
            recent = [t for t in AUTH_FAILURES.get(ip, []) if now - t < 60]
            recent.append(now)
            AUTH_FAILURES[ip] = recent

    def _clear_auth_failures(self, ip):
        with AUTH_LOCK:
            AUTH_FAILURES.pop(ip, None)

    def check_auth(self):
        ip = self._client_ip()
        if self._is_rate_limited(ip):
            self.send_json({"ok": False, "error": "Слишком много неудачных попыток входа. Подождите минуту."}, status=429)
            return False

        auth_hdr = self.headers.get("Authorization", "")
        if not auth_hdr.startswith("Basic "):
            self._send_unauthorized()
            return False

        try:
            decoded = base64.b64decode(auth_hdr[6:].strip(), validate=True).decode("utf-8")
            username, password = decoded.split(":", 1)
        except Exception:
            self._record_auth_failure(ip)
            self._send_unauthorized()
            return False

        cfg = load_cfg()
        if not verify_password(cfg, username, password):
            self._record_auth_failure(ip)
            self._send_unauthorized()
            return False

        self._clear_auth_failures(ip)
        return True

    def _send_unauthorized(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="Traffic Monitor"')
        self.send_header("Content-Length", "0")
        self.end_headers()

    def send_json(self, obj, status=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_static(self, filename, content_type):
        file_path = os.path.join(WEB_DIR, filename)
        if not os.path.isfile(file_path):
            self.send_json({"ok": False, "error": f"Static file not found: {filename}"}, status=404)
            return
        with open(file_path, "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_json_body(self):
        length = int(self.headers.get("Content-Length", 0))
        if length <= 0:
            return {}
        if length > 65536:
            raise ValueError("Слишком большой запрос")
        raw = self.rfile.read(length).decode("utf-8")
        return json.loads(raw)

    def do_GET(self):
        if not self.check_auth():
            return
        path = urllib.parse.urlsplit(self.path).path

        if path == "/api/data":
            try:
                cfg = load_cfg()
                usage = calc_usage(cfg)
                state = load_alert_state()
                if state.get("period") != usage["periodKey"]:
                    alert_status = {"warnSent": False, "critSent": False}
                else:
                    alert_status = {
                        "warnSent": bool(state.get("warnSent")),
                        "critSent": bool(state.get("critSent")),
                    }

                safe_cfg = {
                    "serverName": cfg.get("serverName", ""),
                    "iface": cfg.get("iface", ""),
                    "limit": cfg.get("limit", 1000),
                    "resetDay": cfg.get("resetDay", 1),
                    "mode": cfg.get("mode", "total"),
                    "unit": cfg.get("unit", "gib"),
                    "tgChat": cfg.get("tgChat", ""),
                    "tgPct": cfg.get("tgPct", 85),
                    "tgNotify100": bool(cfg.get("tgNotify100", True)),
                    "hasTgToken": bool(cfg.get("tgToken")),
                    "tgTokenMasked": mask_token(cfg.get("tgToken", "")),
                }
                self.send_json({"ok": True, "cfg": safe_cfg, "alertStatus": alert_status, **usage})
            except Exception as e:
                log_err(f"/api/data error: {e}")
                self.send_json({"ok": False, "error": f"Ошибка чтения статистики vnstat: {e}"}, status=500)
            return

        if path in STATIC_FILES:
            fname, ctype = STATIC_FILES[path]
            self.send_static(fname, ctype)
            return

        self.send_json({"ok": False, "error": "Not found"}, status=404)

    def do_POST(self):
        if not self.check_auth():
            return
        path = urllib.parse.urlsplit(self.path).path

        if path == "/api/refresh":
            try:
                subprocess.run(
                    ["sudo", "-n", "/usr/bin/systemctl", "kill", "-s", "USR1", "vnstat"],
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=5,
                )
            except Exception as e:
                log_err(f"/api/refresh warning: {e}")
            time.sleep(0.3)
            self.send_json({"ok": True})
            return

        try:
            data = self._read_json_body()
        except Exception as e:
            self.send_json({"ok": False, "error": f"Некорректный JSON: {e}"}, status=400)
            return

        if path == "/api/save":
            try:
                save_cfg(data)
                self.send_json({"ok": True})
            except ValueError as e:
                self.send_json({"ok": False, "error": str(e)}, status=400)
            except Exception as e:
                log_err(f"/api/save error: {e}")
                self.send_json({"ok": False, "error": "Не удалось сохранить настройки"}, status=500)
            return

        if path == "/api/test":
            try:
                cfg = load_cfg()
                token = str(data.get("tgToken") or "").strip() or cfg.get("tgToken", "")
                chat_id = str(data.get("tgChat") if "tgChat" in data else cfg.get("tgChat", "")).strip()
                if not token or not chat_id:
                    self.send_json({"ok": False, "msg": "Заполните Bot Token и Chat ID"}, status=400)
                    return

                srv = str(data.get("serverName") or "").strip() or cfg.get("serverName") or socket.gethostname()
                limit = float(data.get("limit") or cfg.get("limit", 1000))
                pct = int(data.get("tgPct") or cfg.get("tgPct", 85))
                unit = data.get("unit") or cfg.get("unit", "gib")
                unit_label = "GB" if unit == "gb" else "GiB"

                ok, msg = send_tg(
                    token,
                    chat_id,
                    f"✅ [{srv}] Тест VDS: бот подключен! Лимит {limit:g} {unit_label}, порог {pct}%.",
                )
                self.send_json({"ok": ok, "msg": msg})
            except Exception as e:
                self.send_json({"ok": False, "msg": str(e)}, status=400)
            return

        self.send_json({"ok": False, "error": "Not found"}, status=404)


def run_server():
    cfg = load_cfg()
    port = int(cfg.get("port", 8088))
    threading.Thread(target=bg_checker, daemon=True).start()
    ThreadingHTTPServer.allow_reuse_address = True
    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    server.serve_forever()


if __name__ == "__main__":
    run_server()
