const state = {
  data: null,
  range: '14d',
  autoTimer: null,
};

const pad2 = n => String(n).padStart(2, '0');

function unitDivisor() {
  return state.data?.unitDivisor || (state.data?.cfg?.unit === 'gb' ? 1000 ** 3 : 1024 ** 3);
}

function unitLabel() {
  return state.data?.cfg?.unit === 'gb' ? 'GB' : 'GiB';
}

function fmtBytes(bytes) {
  const val = bytes / unitDivisor();
  return `${val.toFixed(2)} ${unitLabel()}`;
}

function showToast(text, isErr = false) {
  const wrap = document.getElementById('toastWrap');
  const el = document.createElement('div');
  el.className = `toast ${isErr ? 'err' : 'ok'}`;
  el.textContent = text;
  wrap.appendChild(el);
  setTimeout(() => el.remove(), 3500);
}

async function apiFetch(url, opts = {}) {
  const res = await fetch(url, opts);
  let json = {};
  try {
    json = await res.json();
  } catch {
    throw new Error(`HTTP ${res.status}`);
  }
  if (!res.ok || json.ok === false) {
    throw new Error(json.error || json.msg || `HTTP ${res.status}`);
  }
  return json;
}

function entryLabel(entry, range, full = false) {
  const d = entry.date || {};
  if (range === 'hours') {
    const t = entry.time || {};
    const hm = `${pad2(t.hour || 0)}:00`;
    return full ? `${pad2(d.day)}.${pad2(d.month)} ${hm}` : hm;
  }
  if (range === 'months') {
    return `${pad2(d.month)}.${d.year}`;
  }
  return full
    ? `${pad2(d.day)}.${pad2(d.month)}.${d.year}`
    : `${pad2(d.day)}.${pad2(d.month)}`;
}

function getSeries(data, range) {
  if (!data) return [];
  if (range === 'hours') return (data.hours || []).slice(-24);
  if (range === '14d') return (data.days || []).slice(-14);
  if (range === '30d') return (data.days || []).slice(-30);
  if (range === 'months') return (data.months || []).slice(-12);
  return [];
}

function getEntryValue(entry, mode) {
  if (mode === 'rx') return entry.rx;
  if (mode === 'tx') return entry.tx;
  return entry.rx + entry.tx;
}

function populateSettings(r) {
  const cfg = r.cfg;
  const sel = document.getElementById('ifaceSelect');
  sel.replaceChildren();

  const autoOpt = document.createElement('option');
  autoOpt.value = '';
  autoOpt.textContent = `Авто (${r.iface})`;
  sel.appendChild(autoOpt);

  (r.ifaces || []).forEach(name => {
    const opt = document.createElement('option');
    opt.value = name;
    opt.textContent = name;
    if (cfg.iface === name) opt.selected = true;
    sel.appendChild(opt);
  });

  document.getElementById('serverName').value = cfg.serverName || 'VDS';
  document.getElementById('limit').value = cfg.limit;
  document.getElementById('unit').value = cfg.unit || 'gib';
  document.getElementById('resetDay').value = cfg.resetDay;
  document.getElementById('mode').value = cfg.mode || 'total';
  document.getElementById('offsetGb').value = r.offsetGb || 0;

  document.getElementById('tgToken').value = '';
  document.getElementById('tgChat').value = cfg.tgChat || '';
  document.getElementById('tgPct').value = cfg.tgPct || 85;
  document.getElementById('tgNotify100').checked = cfg.tgNotify100 !== false;
  document.getElementById('clearTgToken').checked = false;

  const hint = document.getElementById('tgTokenHint');
  const clearWrap = document.getElementById('clearTokenWrap');
  if (cfg.hasTgToken) {
    hint.textContent = `Сохранён (${cfg.tgTokenMasked})`;
    clearWrap.style.display = 'inline-flex';
  } else {
    hint.textContent = '';
    clearWrap.style.display = 'none';
  }

  const statusLine = document.getElementById('tgStatusLine');
  if (!cfg.hasTgToken || !cfg.tgChat) {
    statusLine.textContent = 'Telegram: не настроен';
  } else if (r.alertStatus?.critSent) {
    statusLine.textContent = 'Telegram: в этом периоде отправлено предупреждение о 100% лимита';
  } else if (r.alertStatus?.warnSent) {
    statusLine.textContent = `Telegram: в этом периоде отправлено предупреждение (${cfg.tgPct}%)`;
  } else {
    statusLine.textContent = `Telegram: активен (порог ${cfg.tgPct}%)`;
  }

  const uLbl = unitLabel();
  document.getElementById('offsetUnitLabel').textContent = uLbl;
  document.getElementById('offsetInputUnit').textContent = uLbl;
}

function renderSummary(r) {
  const div = unitDivisor();
  const uLbl = unitLabel();
  const sName = r.cfg.serverName || 'VDS';

  document.getElementById('pageTitle').textContent = `Трафик • ${sName}`;
  document.title = `Трафик • ${sName}`;
  document.getElementById('ifaceBadge').textContent = r.iface;

  const now = new Date();
  document.getElementById('lastUpdated').textContent =
    `Обновлено в ${pad2(now.getHours())}:${pad2(now.getMinutes())}:${pad2(now.getSeconds())}`;

  const usedVal = r.used / div;
  const limit = Math.max(Number(r.cfg.limit) || 1000, 0.001);
  const remVal = Math.max(limit - usedVal, 0);
  const rawPct = (usedVal / limit) * 100;
  const barPct = Math.min(rawPct, 100);

  document.getElementById('usedVal').textContent = `${usedVal.toFixed(2)} ${uLbl}`;
  const pctBadge = document.getElementById('pctBadge');
  pctBadge.textContent = `${rawPct.toFixed(1)}%`;
  pctBadge.className = 'pct-pill' + (rawPct >= 85 ? ' text-danger' : rawPct >= 65 ? ' text-warn' : '');

  const offNote = r.offsetGb > 0 ? ` (+${r.offsetGb} ${uLbl} учтено)` : '';
  document.getElementById('limitSub').textContent = `из ${limit} ${uLbl} • с ${r.start}${offNote}`;

  const bar = document.getElementById('bar');
  bar.style.width = `${barPct}%`;
  bar.className = 'bar-fill' + (rawPct >= 85 ? ' danger' : rawPct >= 65 ? ' warn' : '');

  document.getElementById('remVal').textContent = `${remVal.toFixed(2)} ${uLbl}`;
  document.getElementById('resetCountdown').textContent = `Сброс через ${r.daysLeft} дн. (${r.nextReset})`;

  const forecastVal = r.forecastBytes / div;
  const forecastPct = (forecastVal / limit) * 100;
  const forecastEl = document.getElementById('forecastSub');
  forecastEl.textContent = `Прогноз к сбросу: ${forecastVal.toFixed(1)} ${uLbl} (${forecastPct.toFixed(0)}%)`;
  forecastEl.className = 'stat-sub stat-sub-mt' +
    (forecastPct > 100 ? ' text-danger' : forecastPct >= 85 ? ' text-warn' : ' text-ok');

  const avgVal = r.avgPerDay / div;
  document.getElementById('avgVal').textContent = `${avgVal.toFixed(2)} ${uLbl} / д`;
  document.getElementById('elapsedLabel').textContent = `День ${r.elapsedDays} из ${r.daysInPeriod}`;

  const modeNote = r.cfg.mode === 'tx' ? ' • учёт: только ↑' : r.cfg.mode === 'rx' ? ' • учёт: только ↓' : '';
  document.getElementById('rxTxSub').textContent =
    `↓ ${fmtBytes(r.periodRx)} • ↑ ${fmtBytes(r.periodTx)}${modeNote}`;
}

function renderChart(r) {
  const mode = r.cfg.mode || 'total';
  const series = getSeries(r, state.range);
  const chart = document.getElementById('chart');
  const labelsEl = document.getElementById('chartLabels');
  const tooltip = document.getElementById('chartTooltip');
  const budgetLine = document.getElementById('budgetLine');
  const budgetLabel = document.getElementById('budgetLabel');
  const budgetLegend = document.getElementById('budgetLegend');

  const titles = {
    hours: 'Расход по часам (последние 24 ч)',
    '14d': 'Динамика расхода по дням (14 дней)',
    '30d': 'Динамика расхода по дням (30 дней)',
    months: 'Расход по месяцам',
  };
  document.getElementById('chartTitle').textContent = titles[state.range] || 'Динамика расхода';

  chart.replaceChildren();
  labelsEl.replaceChildren();
  tooltip.style.display = 'none';

  if (!series.length) {
    const empty = document.createElement('div');
    empty.className = 'chart-empty';
    empty.textContent = 'Недостаточно данных vnstat для этого периода';
    chart.appendChild(empty);
    budgetLine.style.display = 'none';
    budgetLegend.style.display = 'none';
    return;
  }

  const values = series.map(e => getEntryValue(e, mode));
  const dailyBudgetBytes = (Number(r.cfg.limit) * unitDivisor()) / Math.max(r.daysInPeriod || 30, 1);
  const showBudget = state.range === '14d' || state.range === '30d';
  const maxVal = Math.max(...values, showBudget ? dailyBudgetBytes * 1.08 : 0, 1);

  if (showBudget) {
    const pctBottom = Math.min((dailyBudgetBytes / maxVal) * 100, 98);
    // chart height = 170px, padding-top = 16px, active bar height = 153px
    const pxFromBottom = (pctBottom / 100) * 153;
    budgetLine.style.display = 'block';
    budgetLine.style.bottom = `${pxFromBottom + 9}px`;
    budgetLabel.textContent = `Норма: ${(dailyBudgetBytes / unitDivisor()).toFixed(1)} ${unitLabel()}/д`;
    budgetLegend.style.display = 'inline-flex';
  } else {
    budgetLine.style.display = 'none';
    budgetLegend.style.display = 'none';
  }

  const chartRectCalc = () => chart.getBoundingClientRect();

  series.forEach(entry => {
    const col = document.createElement('div');
    col.className = 'bar-col';

    const val = getEntryValue(entry, mode);
    const totalPct = Math.max((val / maxVal) * 100, val > 0 ? 2.5 : 1.5);

    const stack = document.createElement('div');
    stack.className = 'bar-stack';
    stack.style.height = `${totalPct}%`;

    if (mode === 'rx') {
      const seg = document.createElement('div');
      seg.className = 'seg-rx';
      seg.style.height = '100%';
      stack.appendChild(seg);
    } else if (mode === 'tx') {
      const seg = document.createElement('div');
      seg.className = 'seg-tx';
      seg.style.height = '100%';
      stack.appendChild(seg);
    } else {
      const sum = Math.max(entry.rx + entry.tx, 1);
      const rxSeg = document.createElement('div');
      rxSeg.className = 'seg-rx';
      rxSeg.style.height = `${(entry.rx / sum) * 100}%`;

      const txSeg = document.createElement('div');
      txSeg.className = 'seg-tx';
      txSeg.style.height = `${(entry.tx / sum) * 100}%`;

      stack.appendChild(rxSeg);
      stack.appendChild(txSeg);
    }

    col.appendChild(stack);

    col.addEventListener('mouseenter', () => {
      tooltip.replaceChildren();
      const title = document.createElement('div');
      title.style.fontWeight = '600';
      title.textContent = entryLabel(entry, state.range, true);

      const lineTot = document.createElement('div');
      lineTot.textContent = `Итого: ${fmtBytes(entry.rx + entry.tx)}`;

      const lineRx = document.createElement('div');
      lineRx.className = 'pill-rx';
      lineRx.textContent = `↓ Вход: ${fmtBytes(entry.rx)}`;

      const lineTx = document.createElement('div');
      lineTx.className = 'pill-tx';
      lineTx.textContent = `↑ Исход: ${fmtBytes(entry.tx)}`;

      tooltip.append(title, lineTot, lineRx, lineTx);
      tooltip.style.display = 'block';

      const cRect = chartRectCalc();
      const bRect = col.getBoundingClientRect();
      const tWidth = tooltip.offsetWidth;
      let left = bRect.left - cRect.left + bRect.width / 2 - tWidth / 2;
      left = Math.max(0, Math.min(left, cRect.width - tWidth));
      tooltip.style.left = `${left}px`;
      tooltip.style.top = '0px';
    });

    col.addEventListener('mouseleave', () => {
      tooltip.style.display = 'none';
    });

    chart.appendChild(col);
  });

  // Render evenly spaced X-axis labels (up to 6 labels)
  const step = Math.max(1, Math.ceil(series.length / 6));
  series.forEach((entry, idx) => {
    const span = document.createElement('span');
    if (idx === 0 || idx === series.length - 1 || idx % step === 0) {
      span.textContent = entryLabel(entry, state.range, false);
    } else {
      span.textContent = '';
    }
    labelsEl.appendChild(span);
  });
}

function renderTable(r) {
  const series = getSeries(r, state.range);
  const tb = document.getElementById('tbl');
  tb.replaceChildren();

  const titles = {
    hours: 'Детализация по часам',
    '14d': 'Детализация по дням (14 дней)',
    '30d': 'Детализация по дням (30 дней)',
    months: 'Детализация по месяцам',
  };
  document.getElementById('tableTitle').textContent = titles[state.range] || 'Детализация';

  [...series].reverse().forEach(entry => {
    const tr = document.createElement('tr');

    const tdDate = document.createElement('td');
    tdDate.textContent = entryLabel(entry, state.range, true);

    const tdRx = document.createElement('td');
    tdRx.className = 'pill-rx';
    tdRx.textContent = fmtBytes(entry.rx);

    const tdTx = document.createElement('td');
    tdTx.className = 'pill-tx';
    tdTx.textContent = fmtBytes(entry.tx);

    const tdTot = document.createElement('td');
    const b = document.createElement('b');
    b.textContent = fmtBytes(entry.rx + entry.tx);
    tdTot.appendChild(b);

    tr.append(tdDate, tdRx, tdTx, tdTot);
    tb.appendChild(tr);
  });
}

function renderAll() {
  if (!state.data) return;
  renderSummary(state.data);
  renderChart(state.data);
  renderTable(state.data);
}

async function load(silent = false) {
  try {
    const data = await apiFetch('/api/data');
    state.data = data;
    populateSettings(data);
    renderAll();
  } catch (err) {
    if (!silent) showToast(`Ошибка загрузки: ${err.message}`, true);
  }
}

async function forceRefresh() {
  const btn = document.getElementById('refreshBtn');
  btn.textContent = '↻ Сброс кэша...';
  btn.disabled = true;
  try {
    await apiFetch('/api/refresh', { method: 'POST' });
    await load();
    showToast('Данные обновлены');
  } catch (err) {
    showToast(`Ошибка обновления: ${err.message}`, true);
  } finally {
    btn.textContent = '↻ Обновить';
    btn.disabled = false;
  }
}

function collectPayload() {
  const limitVal = parseFloat(document.getElementById('limit').value);
  const resetVal = parseInt(document.getElementById('resetDay').value, 10);
  const tgPctVal = parseInt(document.getElementById('tgPct').value, 10);

  if (!Number.isFinite(limitVal) || limitVal <= 0) {
    throw new Error('Укажите корректный лимит больше 0');
  }
  if (!Number.isInteger(resetVal) || resetVal < 1 || resetVal > 31) {
    throw new Error('День сброса должен быть от 1 до 31');
  }
  if (!Number.isInteger(tgPctVal) || tgPctVal < 1 || tgPctVal > 100) {
    throw new Error('Порог уведомления должен быть от 1 до 100%');
  }

  const payload = {
    serverName: document.getElementById('serverName').value.trim(),
    iface: document.getElementById('ifaceSelect').value,
    limit: limitVal,
    unit: document.getElementById('unit').value,
    resetDay: resetVal,
    mode: document.getElementById('mode').value,
    tgChat: document.getElementById('tgChat').value.trim(),
    tgPct: tgPctVal,
    tgNotify100: document.getElementById('tgNotify100').checked,
  };

  const newToken = document.getElementById('tgToken').value.trim();
  if (newToken) {
    payload.tgToken = newToken;
  } else if (document.getElementById('clearTgToken').checked) {
    payload.clearTgToken = true;
  }
  return payload;
}

async function saveSettings() {
  try {
    const payload = collectPayload();
    await apiFetch('/api/save', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
    showToast('Настройки сохранены');
    await load();
  } catch (err) {
    showToast(err.message, true);
  }
}

async function testTelegram() {
  try {
    const body = {
      serverName: document.getElementById('serverName').value.trim(),
      limit: parseFloat(document.getElementById('limit').value) || 1000,
      unit: document.getElementById('unit').value,
      tgToken: document.getElementById('tgToken').value.trim(),
      tgChat: document.getElementById('tgChat').value.trim(),
      tgPct: parseInt(document.getElementById('tgPct').value, 10) || 85,
    };
    const res = await apiFetch('/api/test', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    showToast(res.ok ? 'Тест отправлен в Telegram!' : res.msg, !res.ok);
  } catch (err) {
    showToast(`Telegram: ${err.message}`, true);
  }
}

async function saveOffset() {
  const offVal = parseFloat(document.getElementById('offsetGb').value);
  if (!Number.isFinite(offVal) || offVal < 0) {
    showToast('Укажите корректное число >= 0', true);
    return;
  }
  try {
    await apiFetch('/api/save', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        offsetGb: offVal,
        offsetPeriod: state.data?.periodKey || '',
      }),
    });
    closeOffsetModal();
    showToast('Корректировка применена');
    await load();
  } catch (err) {
    showToast(err.message, true);
  }
}

function exportCsv() {
  if (!state.data) return;
  const series = [...getSeries(state.data, state.range)].reverse();
  const div = unitDivisor();
  const uLbl = unitLabel();
  const rows = [`Period,RX_${uLbl},TX_${uLbl},Total_${uLbl}`];
  series.forEach(entry => {
    const lbl = entryLabel(entry, state.range, true);
    const rx = (entry.rx / div).toFixed(4);
    const tx = (entry.tx / div).toFixed(4);
    const tot = ((entry.rx + entry.tx) / div).toFixed(4);
    rows.push(`${lbl},${rx},${tx},${tot}`);
  });
  const blob = new Blob([rows.join('\n')], { type: 'text/csv;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = `traffic-${state.data.iface}-${state.range}.csv`;
  a.click();
  URL.revokeObjectURL(url);
}

function toggleSettings(forceOpen) {
  const card = document.getElementById('settingsCard');
  const open = typeof forceOpen === 'boolean' ? forceOpen : !card.classList.contains('open');
  card.classList.toggle('open', open);
  card.setAttribute('aria-hidden', String(!open));
}

function openOffsetModal() {
  document.getElementById('offsetModal').classList.add('open');
}

function closeOffsetModal() {
  document.getElementById('offsetModal').classList.remove('open');
}

function setupAutoRefresh() {
  if (state.autoTimer) clearInterval(state.autoTimer);
  const enabled = document.getElementById('autoRefreshToggle').checked;
  if (enabled) {
    state.autoTimer = setInterval(() => {
      if (!document.hidden) load(true);
    }, 60000);
  }
}

document.getElementById('refreshBtn').addEventListener('click', forceRefresh);
document.getElementById('settingsBtn').addEventListener('click', () => toggleSettings());
document.getElementById('closeSettingsBtn').addEventListener('click', () => toggleSettings(false));
document.getElementById('offsetBtn').addEventListener('click', openOffsetModal);
document.getElementById('closeOffsetBtn').addEventListener('click', closeOffsetModal);
document.getElementById('cancelOffsetBtn').addEventListener('click', closeOffsetModal);
document.getElementById('offsetModal').addEventListener('click', e => {
  if (e.target.id === 'offsetModal') closeOffsetModal();
});
document.getElementById('saveOffsetBtn').addEventListener('click', saveOffset);
document.getElementById('saveBtn').addEventListener('click', saveSettings);
document.getElementById('testTgBtn').addEventListener('click', testTelegram);
document.getElementById('exportCsvBtn').addEventListener('click', exportCsv);
document.getElementById('autoRefreshToggle').addEventListener('change', setupAutoRefresh);

document.querySelectorAll('.tab-btn').forEach(btn => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab-btn').forEach(b => b.classList.remove('active'));
    btn.classList.add('active');
    state.range = btn.dataset.range;
    if (state.data) {
      renderChart(state.data);
      renderTable(state.data);
    }
  });
});

load();
setupAutoRefresh();
