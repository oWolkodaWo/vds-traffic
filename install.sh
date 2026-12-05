#!/bin/bash
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Ошибка: запустите скрипт от имени root (через sudo)."
    exit 1
fi

if [ "$1" = "uninstall" ]; then
    echo "=== Удаление VDS Traffic Monitor ==="
    systemctl disable --now traffic-dash 2>/dev/null || true
    rm -rf /opt/traffic-dash /etc/systemd/system/traffic-dash.service /etc/sudoers.d/traffic-dash
    systemctl daemon-reload
    echo "✅ Дашборд полностью удален (пакет vnstat оставлен в системе)."
    exit 0
fi

echo "=========================================="
echo "     Установка / Обновление VDS Traffic   "
echo "=========================================="

echo "[1/4] Проверка необходимых пакетов..."
if ! command -v vnstat >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=60 -o Acquire::ForceIPv4=true update -qq
    apt-get -o DPkg::Lock::Timeout=60 -o Acquire::ForceIPv4=true install -y -qq vnstat python3 curl >/dev/null
fi
systemctl enable --now vnstat >/dev/null 2>&1 || true

mkdir -p /opt/traffic-dash
CFG_FILE="/opt/traffic-dash/config.json"

NEED_SETUP=1
if [ -f "$CFG_FILE" ]; then
    if python3 -c 'import json; d=json.load(open("/opt/traffic-dash/config.json", encoding="utf-8")); assert "port" in d and "user" in d and "pass" in d' 2>/dev/null; then
        NEED_SETUP=0
        echo "🔄 Обнаружена существующая установка! Обновляю код, ваши настройки сохранятся..."
        PORT=$(python3 -c 'import json; print(json.load(open("/opt/traffic-dash/config.json", encoding="utf-8")).get("port", 8088))')
    else
        echo "⚠️ Обнаружен поврежденный файл настроек. Запускаю повторную настройку..."
    fi
fi

if [ "$NEED_SETUP" -eq 1 ]; then
    echo "🆕 Настройка параметров сервера:"
    DEFAULT_HOST=$(hostname)
    read -p "Имя сервера (для заголовка и ТГ) [$DEFAULT_HOST]: " SRV_NAME </dev/tty
    SRV_NAME=${SRV_NAME:-$DEFAULT_HOST}

    read -p "Порт для веб-интерфейса [8088]: " PORT </dev/tty
    PORT=${PORT:-8088}

    while true; do
        read -p "Логин для входа (только латиница) [admin]: " WEB_USER </dev/tty
        WEB_USER=${WEB_USER:-admin}
        if [[ "$WEB_USER" =~ ^[a-zA-Z0-9._-]+$ ]]; then break; fi
        echo "❌ Ошибка: используйте только латинские буквы и цифры (переключите раскладку на EN!)."
    done

    while true; do
        read -s -p "Пароль для входа (только латиница и цифры): " WEB_PASS </dev/tty
        echo ""
        if [[ "$WEB_PASS" =~ ^[a-zA-Z0-9._@!-]+$ ]]; then break; fi
        echo "❌ Ошибка: пароль пустой или введена кириллица! Переключите раскладку на EN и попробуйте снова."
    done

    read -p "Лимит трафика в ГБ [1000]: " LIMIT_GB </dev/tty
    LIMIT_GB=${LIMIT_GB:-1000}

    read -p "День сброса трафика (1-28) [1]: " RESET_DAY </dev/tty
    RESET_DAY=${RESET_DAY:-1}

    echo ""
    echo "--- Настройка Telegram (нажмите Enter, чтобы пропустить) ---"
    read -p "Bot Token (от @BotFather): " TG_TOKEN </dev/tty
    read -p "Chat ID (от @userinfobot): " TG_CHAT </dev/tty
    read -p "Порог уведомления в % [85]: " TG_PCT </dev/tty
    TG_PCT=${TG_PCT:-85}

    echo "[2/4] Сохранение конфигурации..."
    SRV_NAME="$SRV_NAME" PORT="$PORT" WEB_USER="$WEB_USER" WEB_PASS="$WEB_PASS" \
    LIMIT_GB="$LIMIT_GB" RESET_DAY="$RESET_DAY" TG_TOKEN="$TG_TOKEN" TG_CHAT="$TG_CHAT" TG_PCT="$TG_PCT" \
    python3 -c '
import json, os
cfg = {
    "serverName": os.environ["SRV_NAME"],
    "port": int(os.environ["PORT"]),
    "user": os.environ["WEB_USER"],
    "pass": os.environ["WEB_PASS"],
    "limit": float(os.environ["LIMIT_GB"]),
    "resetDay": int(os.environ["RESET_DAY"]),
    "mode": "total",
    "iface": "auto",
    "tgToken": os.environ["TG_TOKEN"].strip(),
    "tgChat": os.environ["TG_CHAT"].strip(),
    "tgPct": int(os.environ["TG_PCT"])
}
with open("/opt/traffic-dash/config.json", "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
'
    chmod 600 "$CFG_FILE"
fi

echo "[3/4] Запись веб-сервера и интерфейса..."
cat << 'PY' > /opt/traffic-dash/server.py
#!/usr/bin/env python3
import base64, json, os, socket, subprocess, threading, time, urllib.parse, urllib.request
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CFG_PATH = "/opt/traffic-dash/config.json"
STATE_PATH = "/opt/traffic-dash/alert_sent.txt"

def load_cfg():
    with open(CFG_PATH, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    if "serverName" not in cfg or not cfg["serverName"]:
        cfg["serverName"] = socket.gethostname()
    if "iface" not in cfg or not cfg["iface"]:
        cfg["iface"] = "auto"
    return cfg

def save_cfg(new_data):
    cfg = load_cfg()
    cfg.update(new_data)
    with open(CFG_PATH, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)

def flush_vnstat():
    try:
        subprocess.run(["sudo", "-n", "/usr/bin/systemctl", "kill", "-s", "USR1", "vnstat"], timeout=3, check=False)
        time.sleep(0.25)
    except Exception:
        pass

def select_iface(interfaces, preferred="auto"):
    if not interfaces:
        return {"name": "none", "traffic": {"day": []}}
    if preferred and preferred != "auto":
        for i in interfaces:
            if i.get("name") == preferred:
                return i
    ignored_prefixes = ("lo", "docker", "br-", "veth", "tun", "tap", "wg", "virbr")
    real_ifaces = [i for i in interfaces if not i.get("name", "").startswith(ignored_prefixes)]
    candidates = real_ifaces if real_ifaces else interfaces
    def total_bytes(iface):
        t = iface.get("traffic", {}).get("total", {})
        return t.get("rx", 0) + t.get("tx", 0)
    return max(candidates, key=total_bytes)

def get_vnstat_all():
    out = subprocess.check_output(["vnstat", "--json"]).decode()
    return json.loads(out).get("interfaces", [])

def calc_usage(cfg):
    all_ifaces = get_vnstat_all()
    iface = select_iface(all_ifaces, cfg.get("iface", "auto"))
    days = iface.get("traffic", {}).get("day", [])
    now = datetime.now()
    r_day = min(int(cfg.get("resetDay", 1)), 28)
    start = datetime(now.year, now.month, r_day)
    if now.day < r_day:
        m = now.month - 1 or 12
        y = now.year if now.month > 1 else now.year - 1
        start = datetime(y, m, r_day)
    used = 0
    mode = cfg.get("mode", "total")
    for d in days:
        dt = datetime(d["date"]["year"], d["date"]["month"], d["date"]["day"])
        if dt >= start:
            used += (d["rx"] + d["tx"]) if mode == "total" else (d["tx"] if mode == "tx" else d["rx"])
    iface_names = [i.get("name") for i in all_ifaces if i.get("name")]
    return iface.get("name", "eth0"), iface_names, start.strftime("%d.%m.%Y"), start.strftime("%Y-%m-%d"), used, days

def send_tg(token, chat_id, text):
    token = token.strip().removeprefix("bot")
    url = f"https://api.telegram.org/bot{token}/sendMessage"
    data = urllib.parse.urlencode({"chat_id": chat_id.strip(), "text": text}).encode()
    try:
        with urllib.request.urlopen(url, data=data, timeout=10) as resp:
            res = json.loads(resp.read().decode())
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
                _, _, _, period_key, used, _ = calc_usage(cfg)
                used_gb = used / (1024 ** 3)
                limit = float(cfg.get("limit", 1000))
                pct = (used_gb / limit) * 100
                sent_key = open(STATE_PATH).read().strip() if os.path.exists(STATE_PATH) else ""
                if pct >= float(cfg.get("tgPct", 85)) and sent_key != period_key:
                    srv = cfg.get("serverName") or socket.gethostname()
                    msg = f"⚠️ [{srv}] Внимание! Трафик VDS достиг {pct:.1f}% ({used_gb:.2f} ГБ из {limit:.0f} ГБ)."
                    ok, _ = send_tg(cfg["tgToken"], cfg["tgChat"], msg)
                    if ok:
                        with open(STATE_PATH, "w") as f:
                            f.write(period_key)
        except Exception:
            pass
        time.sleep(3600)

HTML = """<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
  <title>VDS Traffic Monitor</title>
  <link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 100 100'><text y='.9em' font-size='90'>📊</text></svg>">
  <style>
    :root { --bg: #09090b; --card: #121215; --card-hover: #18181c; --border: #27272a; --text: #fafafa; --muted: #a1a1aa; --accent: #3b82f6; --green: #10b981; --yellow: #f59e0b; --red: #ef4444; }
    * { box-sizing: border-box; }
    body { font-family: -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", Roboto, sans-serif; background: var(--bg); color: var(--text); margin: 0; padding: 24px 16px; line-height: 1.5; }
    .container { max-width: 960px; margin: 0 auto; }
    .header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 24px; flex-wrap: wrap; gap: 12px; }
    .title-wrap { display: flex; align-items: center; gap: 12px; flex-wrap: wrap; }
    .badge { background: rgba(16, 185, 129, 0.12); color: var(--green); border: 1px solid rgba(16, 185, 129, 0.25); padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 500; display: flex; align-items: center; gap: 6px; }
    .dot { width: 7px; height: 7px; border-radius: 50%; background: var(--green); box-shadow: 0 0 8px var(--green); }
    h1 { font-size: 20px; font-weight: 600; margin: 0; letter-spacing: -0.02em; }
    .btn { background: var(--card); color: var(--text); border: 1px solid var(--border); padding: 8px 14px; border-radius: 8px; font-size: 13px; font-weight: 500; cursor: pointer; transition: 0.15s; display: inline-flex; align-items: center; gap: 6px; }
    .btn:hover { background: var(--card-hover); border-color: #3f3f46; }
    .btn:disabled { opacity: 0.5; cursor: wait; }
    .btn-primary { background: var(--accent); border-color: var(--accent); color: #fff; }
    .btn-primary:hover { background: #2563eb; }
    .grid-3 { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 16px; margin-bottom: 20px; }
    .card { background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 20px; margin-bottom: 20px; }
    .grid-3 .card { margin-bottom: 0; }
    .stat-label { font-size: 13px; color: var(--muted); margin-bottom: 8px; display: flex; justify-content: space-between; }
    .stat-val { font-size: 26px; font-weight: 700; letter-spacing: -0.03em; margin-bottom: 4px; }
    .stat-sub { font-size: 12px; color: var(--muted); }
    .bar-wrap { background: #1e1e24; border-radius: 999px; height: 10px; overflow: hidden; margin: 14px 0 8px; }
    .bar-fill { height: 100%; border-radius: 999px; background: linear-gradient(90deg, #3b82f6, #60a5fa); transition: width 0.5s ease; }
    .bar-fill.warn { background: linear-gradient(90deg, #f59e0b, #fbbf24); }
    .bar-fill.danger { background: linear-gradient(90deg, #ef4444, #f87171); }
    .chart { display: flex; align-items: flex-end; gap: 6px; height: 140px; padding-top: 20px; border-bottom: 1px solid var(--border); margin-bottom: 8px; }
    .bar-col { flex: 1; display: flex; flex-direction: column; align-items: center; height: 100%; justify-content: flex-end; position: relative; }
    .col-fill { width: 100%; max-width: 28px; background: rgba(59, 130, 246, 0.75); border-radius: 4px 4px 0 0; min-height: 3px; transition: 0.2s; }
    .bar-col:hover .col-fill { background: #60a5fa; }
    .bar-col:hover::after { content: attr(data-tip); position: absolute; bottom: 100%; margin-bottom: 6px; background: #27272a; color: #fff; font-size: 11px; padding: 4px 8px; border-radius: 6px; white-space: nowrap; z-index: 10; pointer-events: none; border: 1px solid #3f3f46; }
    .chart-labels { display: flex; justify-content: space-between; font-size: 11px; color: var(--muted); }
    .settings-panel { display: none; border-color: #3f3f46; }
    .settings-panel.open { display: block; }
    .form-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(180px, 1fr)); gap: 16px; margin-bottom: 16px; }
    label { display: flex; flex-direction: column; font-size: 12px; color: var(--muted); gap: 6px; font-weight: 500; }
    input, select { padding: 9px 12px; border: 1px solid var(--border); border-radius: 8px; font-size: 13px; background: #09090b; color: var(--text); outline: none; width: 100%; }
    input:focus, select:focus { border-color: var(--accent); }
    table { width: 100%; border-collapse: collapse; font-size: 13px; }
    th { text-align: left; padding: 10px 12px; color: var(--muted); font-weight: 500; border-bottom: 1px solid var(--border); }
    td { padding: 11px 12px; border-bottom: 1px solid rgba(39, 39, 42, 0.6); }
    tr:last-child td { border-bottom: none; }
    tr:hover td { background: rgba(255, 255, 255, 0.02); }
    .pill-rx { color: #38bdf8; } .pill-tx { color: #a78bfa; }
  </style>
</head>
<body>
<div class="container">
  <div class="header">
    <div class="title-wrap">
      <h1 id="pageTitle">Мониторинг трафика</h1>
      <span class="badge"><span class="dot"></span><span id="ifaceBadge">eth0</span></span>
    </div>
    <div style="display:flex; gap:8px;">
      <button id="refreshBtn" class="btn" onclick="forceRefresh()">↻ Обновить</button>
      <button class="btn" onclick="toggleSettings()">⚙️ Настройки</button>
    </div>
  </div>

  <div id="settingsCard" class="card settings-panel">
    <div style="font-size:15px; font-weight:600; margin-bottom:16px;">Параметры сервера, лимита и Telegram</div>
    <div class="form-grid">
      <label>Имя сервера (для заголовка и ТГ)<input type="text" id="serverName" placeholder="Мой VDS"></label>
      <label>Сетевой интерфейс
        <select id="ifaceSelect"><option value="auto">Автовыбор (внешний)</option></select>
      </label>
      <label>Лимит трафика (ГБ)<input type="number" id="limit"></label>
      <label>День сброса (1–28)<input type="number" id="resetDay" min="1" max="28"></label>
      <label>Учитывать трафик
        <select id="mode">
          <option value="total">Входящий + Исходящий</option>
          <option value="tx">Только исходящий (Upload)</option>
          <option value="rx">Только входящий (Download)</option>
        </select>
      </label>
    </div>
    <div class="form-grid">
      <label>Telegram Bot Token<input type="password" id="tgToken" placeholder="123456:ABC..."></label>
      <label>Telegram Chat ID<input type="text" id="tgChat" placeholder="123456789"></label>
      <label>Порог уведомления (%)<input type="number" id="tgPct" min="1" max="100"></label>
    </div>
    <div style="display:flex; gap:10px; align-items:center; flex-wrap:wrap;">
      <button class="btn btn-primary" onclick="save()">Сохранить изменения</button>
      <button class="btn" onclick="testTg()">Отправить тест в Telegram</button>
      <span id="msg" style="font-size:13px; margin-left:6px;"></span>
    </div>
  </div>

  <div class="grid-3">
    <div class="card">
      <div class="stat-label"><span>Израсходовано</span><span id="pctBadge">0%</span></div>
      <div class="stat-val" id="usedVal">0.00 ГБ</div>
      <div class="bar-wrap"><div id="bar" class="bar-fill" style="width:0%"></div></div>
      <div class="stat-sub" id="limitSub">из 1000 ГБ • период с 01.01.2026</div>
    </div>
    <div class="card">
      <div class="stat-label"><span>Остаток квоты</span><span>До сброса</span></div>
      <div class="stat-val" id="remVal">1000.00 ГБ</div>
      <div class="stat-sub" id="remSub" style="margin-top:22px;">Доступно до конца периода</div>
    </div>
    <div class="card">
      <div class="stat-label"><span>Средний расход</span><span>В день</span></div>
      <div class="stat-val" id="avgVal">0.00 ГБ</div>
      <div class="stat-sub" id="rxTxSub" style="margin-top:22px;">↓ 0.00 ГБ • ↑ 0.00 ГБ</div>
    </div>
  </div>

  <div class="card">
    <div class="stat-label" style="margin-bottom:4px;"><span style="color:var(--text); font-weight:600;">Динамика расхода по дням</span><span>Последние 14 дней</span></div>
    <div class="chart" id="chart"></div>
    <div class="chart-labels"><span id="chartStart"></span><span id="chartEnd">Сегодня</span></div>
  </div>

  <div class="card" style="padding: 12px 20px;">
    <table>
      <thead><tr><th>Дата</th><th>Входящий (↓)</th><th>Исходящий (↑)</th><th>Итого</th></tr></thead>
      <tbody id="tbl"></tbody>
    </table>
  </div>
</div>

<script>
  const fmt = b => (b / (1024**3)).toFixed(2) + ' ГБ';
  const note = (t, err=false) => { const m = document.getElementById('msg'); m.style.color = err ? '#ef4444' : '#10b981'; m.innerText = t; };
  function toggleSettings() { document.getElementById('settingsCard').classList.toggle('open'); }

  function renderData(r) {
    const sName = r.cfg.serverName || 'VDS';
    document.getElementById('pageTitle').innerText = 'Трафик • ' + sName;
    document.title = 'Трафик • ' + sName;
    document.getElementById('ifaceBadge').innerText = r.iface;
    document.getElementById('serverName').value = sName;

    const sel = document.getElementById('ifaceSelect');
    sel.innerHTML = '<option value="auto">Автовыбор (внешний)</option>';
    (r.allIfaces || []).forEach(name => {
      sel.innerHTML += `<option value="${name}">${name}</option>`;
    });
    sel.value = r.cfg.iface || 'auto';

    document.getElementById('limit').value = r.cfg.limit;
    document.getElementById('resetDay').value = r.cfg.resetDay;
    document.getElementById('mode').value = r.cfg.mode;
    document.getElementById('tgToken').value = r.cfg.tgToken || '';
    document.getElementById('tgChat').value = r.cfg.tgChat || '';
    document.getElementById('tgPct').value = r.cfg.tgPct || 85;

    const usedGb = r.used / (1024**3);
    const remGb = Math.max(r.cfg.limit - usedGb, 0);
    const pct = Math.min((usedGb / r.cfg.limit) * 100, 100);

    document.getElementById('usedVal').innerText = usedGb.toFixed(2) + ' ГБ';
    document.getElementById('pctBadge').innerText = pct.toFixed(1) + '%';
    document.getElementById('limitSub').innerText = `из ${r.cfg.limit} ГБ • период с ${r.start}`;
    document.getElementById('remVal').innerText = remGb.toFixed(2) + ' ГБ';

    const bar = document.getElementById('bar');
    bar.style.width = pct + '%';
    bar.className = 'bar-fill' + (pct > 85 ? ' danger' : (pct > 65 ? ' warn' : ''));

    const periodDays = r.days.slice(-30);
    const avgGb = periodDays.length ? (usedGb / Math.min(periodDays.length, 30)) : 0;
    document.getElementById('avgVal').innerText = avgGb.toFixed(2) + ' ГБ';

    let totRx = 0, totTx = 0;
    r.days.slice(-30).forEach(d => { totRx += d.rx; totTx += d.tx; });
    document.getElementById('rxTxSub').innerText = `↓ Вход: ${fmt(totRx)}  •  ↑ Исход: ${fmt(totTx)}`;

    const chartDays = r.days.slice(-14);
    const maxVal = Math.max(...chartDays.map(d => d.rx + d.tx), 1);
    const chart = document.getElementById('chart');
    chart.innerHTML = '';
    chartDays.forEach((d, idx) => {
      const val = d.rx + d.tx;
      const h = Math.max((val / maxVal) * 100, 3);
      const dt = `${String(d.date.day).padStart(2,'0')}.${String(d.date.month).padStart(2,'0')}`;
      if (idx === 0) document.getElementById('chartStart').innerText = dt;
      chart.innerHTML += `<div class="bar-col" data-tip="${dt}: ${fmt(val)}"><div class="col-fill" style="height:${h}%"></div></div>`;
    });

    const tb = document.getElementById('tbl'); tb.innerHTML = '';
    [...r.days].reverse().slice(0, 30).forEach(d => {
      const dt = `${String(d.date.day).padStart(2,'0')}.${String(d.date.month).padStart(2,'0')}.${d.date.year}`;
      tb.innerHTML += `<tr><td>${dt}</td><td class="pill-rx">${fmt(d.rx)}</td><td class="pill-tx">${fmt(d.tx)}</td><td><b>${fmt(d.rx+d.tx)}</b></td></tr>`;
    });
  }

  async function load() {
    const r = await (await fetch('/api/data')).json();
    renderData(r);
  }

  async function forceRefresh() {
    const btn = document.getElementById('refreshBtn');
    btn.disabled = true; btn.innerText = '↻ Сброс кэша...';
    try {
      const r = await (await fetch('/api/refresh', { method: 'POST' })).json();
      renderData(r);
    } finally {
      btn.disabled = false; btn.innerText = '↻ Обновить';
    }
  }

  function payload() {
    return {
      serverName: document.getElementById('serverName').value.trim(),
      iface: document.getElementById('ifaceSelect').value,
      limit: parseFloat(document.getElementById('limit').value) || 1000,
      resetDay: parseInt(document.getElementById('resetDay').value) || 1,
      mode: document.getElementById('mode').value,
      tgToken: document.getElementById('tgToken').value.trim(),
      tgChat: document.getElementById('tgChat').value.trim(),
      tgPct: parseInt(document.getElementById('tgPct').value) || 85
    };
  }
  async function save() {
    await fetch('/api/save', { method: 'POST', body: JSON.stringify(payload()) });
    note('✅ Сохранено'); load();
  }
  async function testTg() {
    note('Отправка...');
    const r = await (await fetch('/api/test', { method: 'POST', body: JSON.stringify(payload()) })).json();
    note(r.ok ? '✅ Отправлено в Telegram!' : '❌ ' + r.msg, !r.ok);
  }
  load();
</script>
</body>
</html>"""

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def check_auth(self):
        cfg = load_cfg()
        expected = base64.b64encode(f"{cfg['user']}:{cfg['pass']}".encode()).decode()
        if self.headers.get("Authorization") != f"Basic {expected}":
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="Traffic Monitor"')
            self.end_headers()
            return False
        return True
    def send_json(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
    def build_data_response(self):
        cfg = load_cfg()
        iface, all_ifaces, start, _, used, days = calc_usage(cfg)
        safe_cfg = {k: v for k, v in cfg.items() if k not in ("user", "pass")}
        return {"cfg": safe_cfg, "iface": iface, "allIfaces": all_ifaces, "start": start, "used": used, "days": days}
    def do_GET(self):
        if not self.check_auth(): return
        if self.path == "/api/data":
            self.send_json(self.build_data_response())
        else:
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(HTML.encode())
    def do_POST(self):
        if not self.check_auth(): return
        if self.path == "/api/refresh":
            flush_vnstat()
            return self.send_json(self.build_data_response())
        length = int(self.headers.get("Content-Length", 0))
        data = json.loads(self.rfile.read(length).decode())
        save_cfg(data)
        if self.path == "/api/test":
            cfg = load_cfg()
            if not cfg.get("tgToken") or not cfg.get("tgChat"):
                return self.send_json({"ok": False, "msg": "Заполните Bot Token и Chat ID"})
            srv = cfg.get("serverName") or socket.gethostname()
            ok, msg = send_tg(cfg["tgToken"], cfg["tgChat"], f"✅ [{srv}] Тест VDS: бот подключен! Лимит {cfg['limit']} ГБ, порог {cfg['tgPct']}%.")
            self.send_json({"ok": ok, "msg": msg})
        else:
            self.send_json({"ok": True})

if __name__ == "__main__":
    threading.Thread(target=bg_checker, daemon=True).start()
    port = int(load_cfg().get("port", 8088))
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
PY
chmod +x /opt/traffic-dash/server.py

echo "[4/4] Настройка прав сброса кэша и запуск службы..."
cat << SUDO > /etc/sudoers.d/traffic-dash
nobody ALL=(root) NOPASSWD: /usr/bin/systemctl kill -s USR1 vnstat
SUDO
chmod 440 /etc/sudoers.d/traffic-dash

cat << SVC > /etc/systemd/system/traffic-dash.service
[Unit]
Description=Lightweight VDS Traffic Dashboard
After=network.target vnstat.service

[Service]
ExecStart=/usr/bin/python3 /opt/traffic-dash/server.py
Restart=always
User=nobody
Group=nogroup

[Install]
WantedBy=multi-user.target
SVC

chown -R nobody:nogroup /opt/traffic-dash
systemctl daemon-reload
systemctl enable --now traffic-dash
systemctl restart traffic-dash
command -v ufw >/dev/null 2>&1 && ufw allow "$PORT"/tcp >/dev/null 2>&1 || true

IPV4=$(curl -4 -s ifconfig.me || hostname -I | awk '{print $1}')
echo ""
echo "=========================================="
echo "✅ Готово! Дашборд успешно установлен/обновлен."
echo "🌐 Адрес: http://$IPV4:$PORT"
echo "=========================================="
