#!/usr/bin/env bash
set -euo pipefail

REPO="${TRAFFIC_DASH_REPO:-oWolkodaWo/vds-traffic}"
BRANCH="${TRAFFIC_DASH_BRANCH:-main}"
APP_DIR="/opt/traffic-dash"
CFG_FILE="$APP_DIR/config.json"
SVC_FILE="/etc/systemd/system/traffic-dash.service"
SUDOERS_FILE="/etc/sudoers.d/traffic-dash"
SVC_USER="traffic-dash"

if [ "$(id -u)" -ne 0 ]; then
    echo "Ошибка: запустите скрипт от имени root (через sudo)."
    exit 1
fi

ACTION="${1:-install}"

if [ "$ACTION" = "uninstall" ]; then
    echo "=== Удаление VDS Traffic Monitor ==="
    systemctl disable --now traffic-dash 2>/dev/null || true
    rm -rf "$APP_DIR" "$SVC_FILE" "$SUDOERS_FILE"
    systemctl daemon-reload
    if id "$SVC_USER" >/dev/null 2>&1; then
        userdel "$SVC_USER" 2>/dev/null || true
    fi
    echo "✅ Дашборд полностью удалён (пакет vnstat оставлен в системе)."
    exit 0
fi

if [ "$ACTION" = "passwd" ]; then
    if [ ! -f "$CFG_FILE" ]; then
        echo "❌ Конфигурация $CFG_FILE не найдена. Сначала установите дашборд."
        exit 1
    fi
    while true; do
        read -r -p "Новый логин (только латиница) [admin]: " NEW_USER </dev/tty
        NEW_USER=${NEW_USER:-admin}
        if [[ "$NEW_USER" =~ ^[a-zA-Z0-9._-]+$ ]]; then break; fi
        echo "❌ Используйте только латинские буквы, цифры и ._-"
    done
    while true; do
        read -r -s -p "Новый пароль (видимые ASCII-символы без пробелов): " NEW_PASS </dev/tty
        echo ""
        if [[ -n "$NEW_PASS" && "$NEW_PASS" =~ ^[!-~]+$ ]]; then break; fi
        echo "❌ Пароль не должен быть пустым или содержать пробелы/кириллицу."
    done

    NEW_USER="$NEW_USER" NEW_PASS="$NEW_PASS" CFG_FILE="$CFG_FILE" python3 -c '
import hashlib, json, os, secrets
cfg_path = os.environ["CFG_FILE"]
with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)
salt = secrets.token_hex(16)
iters = 200000
dk = hashlib.pbkdf2_hmac("sha256", os.environ["NEW_PASS"].encode("utf-8"), bytes.fromhex(salt), iters)
cfg["user"] = os.environ["NEW_USER"]
cfg["passHash"] = f"pbkdf2_sha256${iters}${salt}${dk.hex()}"
cfg.pop("pass", None)
tmp = cfg_path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, cfg_path)
'
    chown "$SVC_USER:$SVC_USER" "$CFG_FILE" 2>/dev/null || true
    echo "✅ Логин и пароль обновлены."
    exit 0
fi

echo "=========================================="
echo "    Установка / Обновление VDS Traffic    "
echo "=========================================="

echo "[1/5] Проверка необходимых пакетов..."
if ! command -v vnstat >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=60 -o Acquire::ForceIPv4=true update -qq
    apt-get -o DPkg::Lock::Timeout=60 -o Acquire::ForceIPv4=true install -y -qq vnstat python3 curl >/dev/null
fi
systemctl enable --now vnstat >/dev/null 2>&1 || true

if ! id "$SVC_USER" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
fi

mkdir -p "$APP_DIR/web"

NEED_SETUP=1
if [ -f "$CFG_FILE" ]; then
    if CFG_FILE="$CFG_FILE" python3 -c 'import json, os; json.load(open(os.environ["CFG_FILE"], encoding="utf-8"))' >/dev/null 2>&1; then
        NEED_SETUP=0
        echo "🔄 Обнаружена существующая установка! Обновляю код, настройки сохранятся..."
        PORT=$(CFG_FILE="$CFG_FILE" python3 -c 'import json, os; print(int(json.load(open(os.environ["CFG_FILE"], encoding="utf-8")).get("port", 8088)))')
    else
        echo "⚠️ Обнаружен повреждённый config.json, запускаю первичную настройку заново..."
    fi
fi

if [ "$NEED_SETUP" -eq 1 ]; then
    echo "🆕 Новая установка. Ответьте на несколько вопросов:"
    DEFAULT_HOST=$(hostname)
    read -r -p "Имя сервера (для заголовка и ТГ) [$DEFAULT_HOST]: " SRV_NAME </dev/tty
    SRV_NAME=${SRV_NAME:-$DEFAULT_HOST}

    while true; do
        read -r -p "Порт для веб-интерфейса [8088]: " PORT </dev/tty
        PORT=${PORT:-8088}
        if [[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; then break; fi
        echo "❌ Введите порт от 1 до 65535."
    done

    while true; do
        read -r -p "Логин для входа (только латиница) [admin]: " WEB_USER </dev/tty
        WEB_USER=${WEB_USER:-admin}
        if [[ "$WEB_USER" =~ ^[a-zA-Z0-9._-]+$ ]]; then break; fi
        echo "❌ Используйте только латинские буквы, цифры и . _ -"
    done

    while true; do
        read -r -s -p "Пароль для входа (ASCII без пробелов): " WEB_PASS </dev/tty
        echo ""
        if [[ -n "$WEB_PASS" && "$WEB_PASS" =~ ^[!-~]+$ ]]; then break; fi
        echo "❌ Пароль пустой или содержит пробелы/кириллицу."
    done

    while true; do
        read -r -p "Единицы лимита — 1: GB (1000³, как у хостеров), 2: GiB (1024³) [1]: " UNIT_NUM </dev/tty
        UNIT_NUM=${UNIT_NUM:-1}
        if [ "$UNIT_NUM" = "1" ]; then UNIT="gb"; break; fi
        if [ "$UNIT_NUM" = "2" ]; then UNIT="gib"; break; fi
        echo "❌ Введите 1 или 2."
    done

    while true; do
        read -r -p "Лимит трафика в ${UNIT^^} [950]: " LIMIT_GB </dev/tty
        LIMIT_GB=${LIMIT_GB:-950}
        if [[ "$LIMIT_GB" =~ ^[0-9]+([.][0-9]+)?$ ]] && python3 -c "import sys; sys.exit(0 if float('$LIMIT_GB') > 0 else 1)"; then break; fi
        echo "❌ Введите положительное число (например, 950 или 1000)."
    done

    while true; do
        read -r -p "День сброса трафика (1-31) [1]: " RESET_DAY </dev/tty
        RESET_DAY=${RESET_DAY:-1}
        if [[ "$RESET_DAY" =~ ^[0-9]+$ ]] && [ "$RESET_DAY" -ge 1 ] && [ "$RESET_DAY" -le 31 ]; then break; fi
        echo "❌ Введите день от 1 до 31."
    done

    echo ""
    echo "--- Настройка Telegram (нажмите Enter, чтобы пропустить) ---"
    read -r -p "Bot Token (от @BotFather): " TG_TOKEN </dev/tty
    read -r -p "Chat ID (от @userinfobot): " TG_CHAT </dev/tty
    while true; do
        read -r -p "Порог уведомления в % [85]: " TG_PCT </dev/tty
        TG_PCT=${TG_PCT:-85}
        if [[ "$TG_PCT" =~ ^[0-9]+$ ]] && [ "$TG_PCT" -ge 1 ] && [ "$TG_PCT" -le 100 ]; then break; fi
        echo "❌ Введите число от 1 до 100."
    done

    echo "[2/5] Сохранение конфигурации..."
    SRV_NAME="$SRV_NAME" PORT="$PORT" WEB_USER="$WEB_USER" WEB_PASS="$WEB_PASS" \
    UNIT="$UNIT" LIMIT_GB="$LIMIT_GB" RESET_DAY="$RESET_DAY" \
    TG_TOKEN="$TG_TOKEN" TG_CHAT="$TG_CHAT" TG_PCT="$TG_PCT" CFG_FILE="$CFG_FILE" \
    python3 -c '
import hashlib, json, os, secrets
salt = secrets.token_hex(16)
iters = 200000
dk = hashlib.pbkdf2_hmac("sha256", os.environ["WEB_PASS"].encode("utf-8"), bytes.fromhex(salt), iters)
cfg = {
    "serverName": os.environ["SRV_NAME"],
    "port": int(os.environ["PORT"]),
    "user": os.environ["WEB_USER"],
    "passHash": f"pbkdf2_sha256${iters}${salt}${dk.hex()}",
    "limit": float(os.environ["LIMIT_GB"]),
    "unit": os.environ["UNIT"],
    "resetDay": int(os.environ["RESET_DAY"]),
    "mode": "total",
    "iface": "",
    "offsetGb": 0,
    "offsetPeriod": "",
    "tgToken": os.environ["TG_TOKEN"].strip(),
    "tgChat": os.environ["TG_CHAT"].strip(),
    "tgPct": int(os.environ["TG_PCT"]),
    "tgNotify100": True,
}
with open(os.environ["CFG_FILE"], "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
'
    chmod 600 "$CFG_FILE"
else
    echo "[2/5] Конфигурация сохранена без изменений."
fi

echo "[3/5] Загрузка файлов проекта..."
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/web"

SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/server.py" ] && [ -f "$SCRIPT_DIR/web/index.html" ]; then
    echo "📦 Копирование из локального репозитория ($SCRIPT_DIR)..."
    cp "$SCRIPT_DIR/server.py" "$TMP_DIR/server.py"
    cp "$SCRIPT_DIR/web/index.html" "$TMP_DIR/web/index.html"
    cp "$SCRIPT_DIR/web/style.css" "$TMP_DIR/web/style.css"
    cp "$SCRIPT_DIR/web/app.js" "$TMP_DIR/web/app.js"
else
    RAW_BASE="https://raw.githubusercontent.com/${REPO}/${BRANCH}"
    echo "🌐 Загрузка файлов с GitHub (${REPO}@${BRANCH})..."
    curl -fsSL "${RAW_BASE}/server.py" -o "$TMP_DIR/server.py"
    curl -fsSL "${RAW_BASE}/web/index.html" -o "$TMP_DIR/web/index.html"
    curl -fsSL "${RAW_BASE}/web/style.css" -o "$TMP_DIR/web/style.css"
    curl -fsSL "${RAW_BASE}/web/app.js" -o "$TMP_DIR/web/app.js"
fi

if [ ! -s "$TMP_DIR/server.py" ] || [ ! -s "$TMP_DIR/web/index.html" ]; then
    echo "❌ Ошибка: загруженные файлы повреждены или пусты."
    exit 1
fi

cp "$TMP_DIR/server.py" "$APP_DIR/server.py"
cp "$TMP_DIR/web/index.html" "$APP_DIR/web/index.html"
cp "$TMP_DIR/web/style.css" "$APP_DIR/web/style.css"
cp "$TMP_DIR/web/app.js" "$APP_DIR/web/app.js"
chmod +x "$APP_DIR/server.py"

echo "[4/5] Настройка прав и системной службы..."
echo "$SVC_USER ALL=(root) NOPASSWD: /usr/bin/systemctl kill -s USR1 vnstat" > "$SUDOERS_FILE"
chmod 440 "$SUDOERS_FILE"
if command -v visudo >/dev/null 2>&1; then
    visudo -cf "$SUDOERS_FILE" >/dev/null
fi

cat << SVC > "$SVC_FILE"
[Unit]
Description=Lightweight VDS Traffic Dashboard
After=network.target vnstat.service

[Service]
ExecStart=/usr/bin/python3 /opt/traffic-dash/server.py
WorkingDirectory=/opt/traffic-dash
Restart=always
RestartSec=3
User=$SVC_USER
Group=$SVC_USER
PrivateTmp=true
ProtectHome=true

[Install]
WantedBy=multi-user.target
SVC

chown -R "$SVC_USER:$SVC_USER" "$APP_DIR"
chmod 600 "$CFG_FILE"

echo "[5/5] Запуск службы..."
systemctl daemon-reload
systemctl enable traffic-dash >/dev/null 2>&1 || true
systemctl restart traffic-dash
command -v ufw >/dev/null 2>&1 && ufw allow "$PORT"/tcp >/dev/null 2>&1 || true

sleep 1
if ! systemctl is-active --quiet traffic-dash; then
    echo "❌ Служба не запустилась. Последние логи:"
    journalctl -u traffic-dash -n 20 --no-pager || true
    exit 1
fi

IPV4=$(curl -4 -s --max-time 5 ifconfig.me || hostname -I | awk '{print $1}')
echo ""
echo "=========================================="
echo "✅ Готово! Дашборд установлен и запущен."
echo "🌐 Адрес: http://${IPV4}:${PORT}"
echo "🔑 Сменить пароль: curl -fsSL https://raw.githubusercontent.com/${REPO}/${BRANCH}/install.sh | sudo bash -s -- passwd"
echo "=========================================="
