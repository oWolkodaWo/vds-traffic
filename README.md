# VDS Traffic Monitor

Лёгкий веб-дашборд мониторинга сетевого трафика на VDS поверх `vnstat` и встроенного `python3` HTTP-сервера без сторонних зависимостей.

## Возможности

- **Учёт биллингового периода** с настраиваемым днём сброса (`1–31`) и автоматическим прогнозом расхода к концу периода.
- **Единицы измерения**: `GB` ($1000^3$ байт, как у большинства хостеров) и `GiB` ($1024^3$ байт).
- **Режимы учёта**: `Входящий + Исходящий`, только `Исходящий (Upload)` или только `Входящий (Download)`.
- **Интерактивный график**: stacked-столбцы (`↓ Вход` / `↑ Исход`), линия дневного бюджета, переключение срезов `24 часа`, `14 дней`, `30 дней`, `Месяцы`, экспорт в CSV.
- **Корректировка до установки (`offsetGb`)**: учёт трафика, потраченного до установки дашборда, с автоматическим сбросом в следующем периоде.
- **Уведомления в Telegram**: предупреждение при достижении заданного порога (по умолчанию `85%`) и критическое уведомление при `100%`.
- **Безопасность**: пароли хранятся в виде PBKDF2-HMAC-SHA256 хэша, защита от подбора пароля, маскировка Telegram Bot Token в API, выделенный системный пользователь `traffic-dash`.

## Установка одной командой (Debian / Ubuntu)

```bash
curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh | sudo bash
```

Скрипт сам установит `vnstat`, `python3`, `curl`, проведёт первичную настройку и запустит `systemd`-службу `traffic-dash`.

## Обновление

Повторно выполните команду установки — конфигурация `/opt/traffic-dash/config.json` сохранится, обновится только код:

```bash
curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh | sudo bash
```

## Смена логина и пароля

```bash
curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh | sudo bash -s -- passwd
```

## Удаление

```bash
curl -fsSL https://raw.githubusercontent.com/oWolkodaWo/vds-traffic/main/install.sh | sudo bash -s -- uninstall
```

## Структура проекта

```text
.
├── install.sh       # Установщик / обновление / смена пароля / удаление
├── server.py        # Бэкенд, HTTP API, расчёт периодов и Telegram-алерты
└── web/
    ├── index.html   # Разметка интерфейса
    ├── style.css    # Стили (тёмная тема)
    └── app.js       # Клиентская логика, графики и экспорт CSV
```
