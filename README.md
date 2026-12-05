# 📊 VDS Traffic Monitor

[🇷🇺 Русский](#русский) | [🇬🇧 English](#english)

---

## Русский

Легковесный автономный веб-дашборд для отслеживания расхода сетевого трафика на VDS/VPS серверах с квотами. Построен поверх `vnStat` и стандартной библиотеки Python 3 — без Docker, без тяжелых баз данных и сторонних зависимостей.

### ✨ Возможности
* **Сверхлегкий вес:** Потребляет ~10 МБ RAM, не нагружает CPU и не требует установки Docker или Node.js.
* **Гибкий учет квоты:** Настройка лимита в ГБ, дня сброса расчетного периода (1–28 число) и направления подсчета (Входящий + Исходящий, только исходящий или только входящий) прямо в веб-интерфейсе.
* **Уведомления в Telegram:** Встроенная фоновая проверка (раз в час) отправит предупреждение в Telegram при достижении заданного порога (например, 85%).
* **Визуализация:** Карточки расхода и остатка, столбчатый график за последние 14 дней и таблица статистики по дням.
* **Безопасность:** Защита входа по логину и паролю (HTTP Basic Auth), запуск службы от бесправного системного пользователя `nobody` без доступа к терминалу и файлам системы.

### 🚀 Быстрая установка

Запустите на сервере (Debian / Ubuntu) от имени `root` или через `sudo`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh)
```

Во время установки скрипт интерактивно запросит:
1. Порт для веб-интерфейса (по умолчанию `8088`).
2. Логин и пароль для входа на страницу.
3. Лимит трафика (ГБ) и день сброса.
4. *(Опционально)* Данные Telegram-бота (`Bot Token` и `Chat ID`) — их можно указать или изменить позже в настройках сайта.

### 🗑️ Удаление

Чтобы полностью удалить дашборд, службу `systemd` и закрыть порт:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh) uninstall
```

### ⚙️ Управление службой

* **Проверить статус:** `sudo systemctl status traffic-dash`
* **Перезапустить:** `sudo systemctl restart traffic-dash`
* **Конфигурационный файл:** `/opt/traffic-dash/config.json`

---

## English

A lightweight, self-hosted web dashboard for monitoring network traffic quotas on VDS/VPS servers. Built on top of `vnStat` and Python 3's standard library — no Docker, no heavy databases, and zero third-party dependencies.

### ✨ Features
* **Ultra-lightweight:** Uses ~10 MB of RAM, virtually zero CPU, and requires no Docker or Node.js.
* **Flexible Quota Tracking:** Configure traffic limit (GB), billing cycle reset day (1–28), and traffic direction (`Total`, `Upload only`, or `Download only`) directly in the browser.
* **Telegram Alerts:** Built-in hourly background check sends a notification to your Telegram bot once usage reaches your threshold (e.g., 85%).
* **Clean UI:** Modern dark dashboard with usage/remaining cards, a 14-day bar chart, and a 30-day breakdown table.
* **Secure by Design:** Protected with HTTP Basic Auth and runs under the unprivileged `nobody` user with no shell or system write access.

### 🚀 Quick Install

Run on your server (Debian / Ubuntu) as `root` or via `sudo`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh)
```

The installer will interactively ask for:
1. Web interface port (default `8088`).
2. Username and password for web login.
3. Monthly traffic limit (GB) and reset day.
4. *(Optional)* Telegram `Bot Token` and `Chat ID` — can also be configured later in the web UI.

### 🗑️ Uninstall

To completely remove the dashboard, systemd service, and firewall rule:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh) uninstall
```

### ⚙️ Service Management

* **Check status:** `sudo systemctl status traffic-dash`
* **Restart service:** `sudo systemctl restart traffic-dash`
* **Configuration file:** `/opt/traffic-dash/config.json`
