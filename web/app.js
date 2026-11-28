// Rappo 웹: 메인 맥의 Rappo 서버에 접속해서 라포 홈 · 할 일 · 확인할 메일 · 검색을 본다.
// 글은 전부 textContent 로만 넣는다 (노트·메일 내용이 화면 코드로 바뀌지 않게).
'use strict';
const $app = document.getElementById('app');
const PRIO = { 높음: '⏫', 보통: '🔼', 낮음: '🔽' };
const PRIO_RANK = { 높음: 0, 보통: 1, '': 1, 낮음: 2 };
const SRC = { call: '📞', kakao: '💬', mail: '📧', me: '✍️' };
let tab = 'home', taskView = 'open';

function h(tag, attrs, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (k === 'cls') e.className = v;
    else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null && v !== false) e.setAttribute(k, v === true ? '' : v);
  }
  for (const c of kids.flat()) if (c !== null && c !== undefined && c !== false) e.append(c.nodeType ? c : String(c));
  return e;
}
async function api(path, opt = {}) {
  const r = await fetch(path, { ...opt, headers: { 'Content-Type': 'application/json', 'X-Rappo': '1', ...(opt.headers || {}) },
    body: opt.body ? JSON.stringify(opt.body) : undefined, credentials: 'same-origin' });
  const j = await r.json().catch(() => ({}));
  if (r.status === 401 && path !== '/api/login') { login(); throw new Error('login'); }
  if (!r.ok) throw new Error(j.error || r.statusText);
  return j;
}
function toast(t) { const e = h('div', { cls: 'toast' }, t); document.body.append(e); setTimeout(() => e.remove(), 2200); }
function today() { const x = new Date(); return `${x.getFullYear()}-${String(x.getMonth() + 1).padStart(2, '0')}-${String(x.getDate()).padStart(2, '0')}`; }
function dday(d) {
  const n = Math.round((new Date(d + 'T00:00:00') - new Date(today() + 'T00:00:00')) / 864e5);
  return h('span', { cls: 'dd' + (n < 0 ? ' over' : n <= 3 ? ' soon' : '') }, n < 0 ? `${-n}일 지남` : n === 0 ? '오늘' : `D-${n}`);
}

// ---------- 로그인 ----------
function login() {
  const err = h('div', { cls: 'err' });
  const inp = h('input', { placeholder: 'abcd-efgh-jkmn', autocomplete: 'off', autofocus: true, 'aria-label': '접속 코드' });
  $app.replaceChildren(h('div', { cls: 'login' },
    h('div', { cls: 'title' }, '🏠 라포'),
    h('div', { cls: 'sub' }, '메인 맥의 Rappo 에 접속해요. 메인 맥에서 서버를 켤 때 나온 접속 코드를 적어 주세요.'),
    h('form', { onsubmit: async (e) => {
      e.preventDefault(); err.textContent = '';
      try { await api('/api/login', { method: 'POST', body: { code: inp.value } }); render(); }
      catch (x) { err.textContent = x.message; }
    } }, inp, h('button', { cls: 'cta', type: 'submit' }, '접속'), err)));
  inp.focus();
}

// ---------- 머리 · 탭 ----------
function frame(d) {
  const tabs = [['home', '🏠 홈'], ['tasks', '✅ 할 일'], ['mail', '📧 확인할 메일'], ['search', '🔍 검색']];
  return [
    h('div', { cls: 'top' },
      h('div', {}, h('div', { cls: 'title' }, '🏠 라포 홈', h('span', { cls: 'conn' }, `${d.host} 에 연결됨`)),
        h('div', { cls: 'sub' }, `${d.label} · 연락 · 할 일 · 메일`)),
      h('div', { cls: 'acts' },
        h('button', { cls: 'cta', onclick: () => { tab = 'tasks'; render().then(() => document.querySelector('.add input')?.focus()); } }, '＋ 할 일'),
        h('button', { onclick: async () => { await api('/api/logout', { method: 'POST' }); login(); } }, '접속 끊기'))),
    h('div', { cls: 'tabs' }, tabs.map(([k, t]) => h('button', { cls: tab === k ? 'on' : '', onclick: () => { tab = k; render(); } }, t))),
  ];
}
function section(title, count, more) {
  const body = h('div', {});
  const s = h('div', { cls: 'sec' }, h('div', { cls: 'sec-h' }, h('span', { cls: 'sec-t' }, title),
    count !== null && count !== undefined ? h('span', { cls: 'cnt' }, count) : null,
    more ? h('a', { cls: 'more', onclick: more }, '전체 보기 ›') : null), body);
  return [s, body];
}
const go = (k) => () => { tab = k; render(); };

// ---------- 홈 ----------
async function homeView() {
  const [d, ts] = await Promise.all([api('/api/home'), api('/api/tasks')]);
  const open = ts.items.filter((t) => t.status === ' ');
  const tile = (label, v, cls, hint, on) => h('div', { cls: `kpi ${cls || ''}`, onclick: on },
    h('div', { cls: 'v' }, v), h('div', { cls: 'l' }, label), h('div', { cls: 'h' }, hint));
  const ti = d.todayItems;
  const kpis = h('div', { cls: 'kpis' },
    tile('남은 할 일', d.tasks.open, d.tasks.late ? 'over' : d.tasks.soon ? 'todo' : '', `마감 지남 ${d.tasks.late} · 3일 내 ${d.tasks.soon}`, go('tasks')),
    tile('오늘 일정', ti.length, ti.length ? 'todo' : '', ti[0] ? `${ti[0].time ? ti[0].time + ' ' : ''}${ti[0].text}` : '오늘은 정해진 일정이 없어요', go('tasks')),
    tile('확인할 메일', d.mailCount, d.mailCount ? 'todo' : '', d.mails[0] ? `${d.mails[0].name || d.mails[0].from} · ${d.mails[0].why || d.mails[0].subject}` : '안 읽은 메일 중 챙길 게 없어요', go('mail')),
    tile('최근 기록', d.recent.length, 'doing', d.recent[0] ? `${d.recent[0].kind} ${d.recent[0].title}` : '아직 없어요', go('search')));

  const [s1, b1] = section('✅ 할 일', open.length, go('tasks'));
  const sorted = [...open].sort((a, b) => (PRIO_RANK[a.prio] - PRIO_RANK[b.prio]) || (a.due || '9999').localeCompare(b.due || '9999'));
  if (!sorted.length) b1.append(h('div', { cls: 'empty' }, '남은 할 일이 없어요'));
  sorted.slice(0, 7).forEach((t) => b1.append(taskRow(t, true)));

  const [s2, b2] = section('📅 오늘', ti.length);
  if (!ti.length) b2.append(h('div', { cls: 'empty' }, '오늘은 정해진 일정이 없어요'));
  ti.forEach((x) => b2.append(h('div', { cls: 'li' }, h('span', { cls: 'm' }, x.time || '종일'), h('span', { cls: 't' }, x.text))));

  const [s3, b3] = section('📧 확인할 메일', d.mailCount, go('mail'));
  if (!d.mails.length) b3.append(h('div', { cls: 'empty' }, '안 읽은 메일 중 챙길 게 없어요'));
  d.mails.forEach((m) => b3.append(mailRow(m)));

  const [s4, b4] = section('🕘 최근 기록', null, go('search'));
  if (!d.recent.length) b4.append(h('div', { cls: 'empty' }, '아직 기록이 없어요'));
  d.recent.forEach((n) => b4.append(h('div', { cls: 'li' }, h('span', {}, n.kind), h('a', { cls: 't', onclick: () => openNote(n.path) }, n.title), h('span', { cls: 'm' }, n.when.slice(5)))));

  return [...frame(d), kpis, h('div', { cls: 'row' }, s1, s2), h('div', { cls: 'row', style: 'margin-top:14px' }, s3, s4)];
}

// ---------- 할 일 ----------
function taskRow(t, compact) {
  const cb = h('input', { type: 'checkbox', checked: t.status === 'x', 'aria-label': '끝냄',
    onchange: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { status: cb.checked ? 'x' : ' ' } }); toast(cb.checked ? '끝냈어요 ✓' : '되돌렸어요'); render(); } });
  const row = h('div', { cls: 'li' + (t.status !== ' ' ? ' done' : '') }, cb,
    h('span', { cls: 'pr', title: t.prio || '보통' }, PRIO[t.prio] || '🔼'),
    h('span', { cls: 't', title: [t.text, t.ctx].filter(Boolean).join(' — ') }, t.text),
    t.who ? h('span', { cls: 'm' }, `👤 ${t.who}`) : null,
    h('span', { cls: 'm', title: '출처' }, SRC[t.src] || ''),
    t.due ? dday(t.due) : null);
  if (!compact && t.status === ' ') {
    const sel = h('select', { 'aria-label': '우선순위', onchange: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { prio: sel.value } }); render(); } },
      ['높음', '보통', '낮음'].map((p) => h('option', { value: p, selected: (t.prio || '보통') === p }, `${PRIO[p]} ${p}`)));
    row.append(sel, h('button', { title: '지우기 (다시 생기지 않게 남겨 둠)', onclick: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { status: '-' } }); toast('지웠어요'); render(); } }, '🗑'));
  }
  return row;
}
async function tasksView() {
  const [d, ts] = await Promise.all([api('/api/home'), api('/api/tasks')]);
  const text = h('input', { placeholder: '할 일 (예: 견적서 수정본 메일로 보내기)', required: true });
  const prio = h('select', {}, ['높음', '보통', '낮음'].map((p) => h('option', { value: p, selected: p === '보통' }, `${PRIO[p]} ${p}`)));
  const due = h('input', { type: 'date' });
  const who = h('input', { placeholder: '👤 누구와' });
  const form = h('form', { cls: 'add', onsubmit: async (e) => {
    e.preventDefault();
    try { await api('/api/tasks', { method: 'POST', body: { text: text.value, prio: prio.value, due: due.value, who: who.value } }); toast('할 일을 더했어요'); render(); }
    catch (x) { toast(x.message); }
  } }, text, prio, due, who, h('button', { cls: 'cta', type: 'submit' }, '더하기'));
  const views = [['open', '남은 것'], ['x', '끝낸 것'], ['-', '지운 것']];
  const filters = h('div', { cls: 'filters' }, views.map(([k, t]) => h('button', { cls: taskView === k ? 'on' : '', onclick: () => { taskView = k; render(); } }, t)));
  const list = ts.items.filter((t) => (taskView === 'open' ? t.status === ' ' : taskView === 'x' ? /[xX]/.test(t.status) : t.status === '-'))
    .sort((a, b) => (PRIO_RANK[a.prio] - PRIO_RANK[b.prio]) || (a.due || '9999').localeCompare(b.due || '9999'));
  const [s, b] = section('✅ 할 일', list.length);
  if (!list.length) b.append(h('div', { cls: 'empty' }, '없어요'));
  list.forEach((t) => b.append(taskRow(t, false)));
  return [...frame(d), form, filters, s];
}

// ---------- 메일 ----------
function mailRow(m) {
  return h('div', { cls: 'li' }, h('span', { cls: 't', title: m.snippet || '' }, `${m.name || m.from} · ${m.why || m.subject}`),
    m.due ? dday(m.due) : h('span', { cls: 'm' }, String(m.when || '').slice(5, 10)),
    h('button', { title: '할 일로', onclick: async () => {
      await api('/api/tasks', { method: 'POST', body: { text: m.task || m.subject, due: m.due || '', who: m.name || '', ctx: `메일: ${m.subject}`.slice(0, 120) } });
      toast('할 일로 옮겼어요');
    } }, '＋ 할 일'));
}
async function mailView() {
  const [d, ml] = await Promise.all([api('/api/home'), api('/api/mail')]);
  const [s, b] = section('📧 확인할 메일', ml.items.length);
  if (!ml.items.length) b.append(h('div', { cls: 'empty' }, '안 읽은 메일 중 챙길 게 없어요'));
  ml.items.forEach((m) => b.append(mailRow(m)));
  return [...frame(d), s, h('div', { cls: 'sub', style: 'margin-top:8px' }, ml.updated ? `메인 맥에서 ${String(ml.updated).replace('T', ' ').slice(0, 16)} 에 정리` : '')];
}

// ---------- 검색 · 노트 ----------
let lastQ = '';
async function searchView() {
  const d = await api('/api/home');
  const out = h('div', {});
  const q = h('input', { placeholder: '통화·카톡·회의 노트에서 찾기 (두 글자 이상)', value: lastQ, style: 'width:100%' });
  const run = async () => {
    lastQ = q.value;
    const r = await api('/api/search?q=' + encodeURIComponent(q.value));
    out.replaceChildren(...(r.items.length ? r.items.map((n) => h('div', { cls: 'li' }, h('span', {}, n.kind),
      h('div', { cls: 't' }, h('a', { onclick: () => openNote(n.path) }, n.title), h('div', { cls: 'snip' }, n.snippet)))) : [h('div', { cls: 'empty' }, q.value.length < 2 ? '' : '찾은 게 없어요')]));
  };
  let tm; q.addEventListener('input', () => { clearTimeout(tm); tm = setTimeout(run, 250); });
  if (lastQ) run();
  setTimeout(() => q.focus(), 0);
  const [s, b] = section('🔍 대화 검색', null);
  b.append(q, out);
  return [...frame(d), s];
}
async function openNote(path) {
  const n = await api('/api/note?path=' + encodeURIComponent(path));
  const d = await api('/api/home');
  $app.replaceChildren(...frame(d), h('div', { cls: 'sec' }, h('div', { cls: 'sec-h' }, h('span', { cls: 'sec-t' }, n.title), h('a', { cls: 'more', onclick: () => render() }, '‹ 돌아가기')),
    h('div', { cls: 'note' }, n.text.replace(/^---[\s\S]*?\n---\n/, ''))));
}

async function render() {
  try {
    const v = { home: homeView, tasks: tasksView, mail: mailView, search: searchView }[tab];
    $app.replaceChildren(...(await v()));
  } catch (e) { if (e.message !== 'login') $app.replaceChildren(h('div', { cls: 'empty' }, `불러오지 못했어요: ${e.message}`)); }
}
(async () => { const me = await api('/api/me').catch(() => ({})); me.ok ? render() : login(); })();
