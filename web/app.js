// Rappo 웹: 메인 맥의 Rappo 서버에 접속해서 라포 홈 · 할 일 · PARA · 연락 · 메일 · 검색 · AI 를 본다.
// 글은 전부 textContent 로만 넣는다 (노트·메일 내용이 화면 코드로 바뀌지 않게).
'use strict';
const $root = document.getElementById('app');
const PRIO_RANK = { 높음: 0, 보통: 1, '': 1, 낮음: 2 };
const PRIO_CLS = { 높음: 'p0', 보통: 'p1', '': 'p1', 낮음: 'p2' };
const SRC = { call: '통화', kakao: '카톡', mail: '메일', me: '직접' };
const WEEK = '일월화수목금토';
// ---------- 화면 설정: 메인 맥 서버에 사용자별로 두고 모든 기기가 같이 씀 (끈 캘린더 · 강조색) ----------
// 먼저 이 기기에 기억한 값으로 그리고, 서버 값이 오면 맞춘다. 못 보낸 변경은 'rappo-prefs-dirty' 에 두었다가 다시 연결되면 보낸다.
const PREF_LS = { calHidden: 'rappo-cal-hidden', accent: 'rappo-accent' };
function prefLocal(k) {
  try { const v = localStorage.getItem(PREF_LS[k]); return k === 'calHidden' ? JSON.parse(v || '[]') : v; } catch (e) { return k === 'calHidden' ? [] : null; }
}
function prefStore(k, v) { try { localStorage.setItem(PREF_LS[k], k === 'calHidden' ? JSON.stringify(v) : v); } catch (e) { /* 사생활 모드 */ } }
function prefDirty(o) {
  try {
    if (o === undefined) return JSON.parse(localStorage.getItem('rappo-prefs-dirty') || '{}');
    if (Object.keys(o).length) localStorage.setItem('rappo-prefs-dirty', JSON.stringify(o)); else localStorage.removeItem('rappo-prefs-dirty');
  } catch (e) { /* */ }
  return o || {};
}
async function prefPush() {
  const d = prefDirty();
  if (!Object.keys(d).length) return true;
  try { await rawApi('/api/prefs', { method: 'POST', body: d }); } catch (e) { return false; }
  const now = prefDirty();
  for (const k of Object.keys(d)) if (JSON.stringify(now[k]) === JSON.stringify(d[k])) delete now[k];   // 보내는 사이 또 바꾼 건 남김
  prefDirty(now);
  return true;
}
function setPref(k, v) { prefStore(k, v); prefDirty({ ...prefDirty(), [k]: v }); prefPush(); }
/** 서버 값으로 맞추기 (바뀐 게 있으면 true). 오프라인이면 이 기기 값 그대로. */
async function prefSync() {
  try {   // 서버에 맞추기 전, 이 기기에서 끈 캘린더가 있으면 한 번 올려 둔다 (예전 기기별 설정 옮기기)
    if (!localStorage.getItem('rappo-prefs-synced') && prefLocal('calHidden').length && !('calHidden' in prefDirty())) prefDirty({ ...prefDirty(), calHidden: prefLocal('calHidden') });
  } catch (e) { /* */ }
  if (!(await prefPush())) return false;
  let p;
  try { p = (await rawApi('/api/prefs')).prefs || {}; } catch (e) { return false; }
  try { localStorage.setItem('rappo-prefs-synced', '1'); } catch (e) { /* */ }
  if (Object.keys(prefDirty()).length) return false;      // 그새 또 바꿈 → 다음 차례에
  let changed = false;
  for (const k of Object.keys(PREF_LS)) if (k in p && JSON.stringify(p[k]) !== JSON.stringify(prefLocal(k))) { prefStore(k, p[k]); changed = true; }
  if (changed) applyAccent(prefLocal('accent') || 'purple');
  return changed;
}
// 강조색: 보라(기본) · 빨강
const applyAccent = (a) => { if (a === 'red') document.documentElement.dataset.accent = 'red'; else delete document.documentElement.dataset.accent; };
const setAccent = (a) => { applyAccent(a); setPref('accent', a); };
applyAccent(prefLocal('accent') || 'purple');
let page = 'home', taskView = 'open', me = {}, cache = {};

// ---------- 작은 도구 ----------
function h(tag, attrs, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (k === 'cls') e.className = v;
    else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null && v !== false) e.setAttribute(k, v === true ? '' : v);
  }
  for (const c of kids.flat(Infinity)) if (c !== null && c !== undefined && c !== false) e.append(c.nodeType ? c : String(c));
  return e;
}
async function rawApi(path, opt = {}) {
  const r = await fetch(path, { ...opt, headers: { 'Content-Type': 'application/json', 'X-Rappo': '1' },
    body: opt.body ? JSON.stringify(opt.body) : undefined, credentials: 'same-origin' });
  const j = await r.json().catch(() => ({}));
  if (r.status === 401 && !/\/api\/(login|setup)$/.test(path)) { snapClear(); snapFirst = false; await start(); throw new Error('login'); }
  if (!r.ok) throw new Error(j.error || r.statusText);
  return j;
}
// ---------- 열자마자 보이기 (폰 앱만): 마지막에 받은 화면 데이터를 이 앱 안에 기억해 두었다가 ----------
// 열 때 그걸로 먼저 그리고(오른쪽 위 '최신화 중'), 새것이 오면 바뀐 경우에만 다시 그린다. 로그아웃·로그인 풀림이면 지운다.
const SNAP = /RappoAndroid\//.test(navigator.userAgent);
const SNAP_RE = /^\/api\/(home|tasks|para|favorites|contacts|spend|calendar|mail)(\?.*)?$/;
let snapFirst = SNAP, snapWait = [];
const snapFresh = new Map();
const snapKey = (p) => 'rappo-snap:' + (me.user || '') + ':' + p;
function snapGet(p) { try { const v = localStorage.getItem(snapKey(p)); return v ? JSON.parse(v) : null; } catch (e) { return null; } }
function snapPut(p, j) { try { localStorage.setItem(snapKey(p), JSON.stringify(j)); } catch (e) { /* 가득 참 · 사생활 모드 */ } }
function snapClear() { try { for (const k of Object.keys(localStorage)) if (k.startsWith('rappo-snap:')) localStorage.removeItem(k); } catch (e) { /* */ } }
async function api(path, opt = {}) {
  const get = !opt.method || opt.method === 'GET';
  if (!SNAP || !get || !SNAP_RE.test(path)) return rawApi(path, opt);
  const old = snapFirst ? snapGet(path) : null;
  if (snapFresh.has(path)) {
    if (old) return old;                                                       // 같은 첫 화면에서 또 부름
    return snapFresh.get(path);                                                // 먼저 그린 뒤 받아 둔 새것 (다시 그리기가 끝나면 비움)
  }
  const live = rawApi(path, opt).then((j) => { snapPut(path, j); return j; });
  if (!old) return live;
  live.catch(() => {});
  snapFresh.set(path, live);
  snapWait.push(live.then((j) => JSON.stringify(j) !== JSON.stringify(old), () => false));
  return old;
}
/** 먼저 그린 화면을 새 데이터로: 바뀐 게 있으면 (편집 중이 아니면) 다시 그린다 */
async function snapSettle() {
  if (!snapFirst) return;
  snapFirst = false;
  const w = snapWait; snapWait = [];
  const changed = (await Promise.all(w)).some(Boolean);
  document.querySelectorAll('.sync-tag').forEach((e) => e.remove());
  if (changed && !busyNow()) { cache.host = null; await keepScroll(render); }
  snapFresh.clear();
}
function toast(t, ms) {
  document.querySelectorAll('.toast').forEach((x) => x.remove());          // 쌓이지 않게: 새 알림이 이전 것을 바꾼다
  const e = h('div', { cls: 'toast' }, t); document.body.append(e); setTimeout(() => e.remove(), ms || 1800);
}

// ---------- 아이콘: 가는 선 아이콘 (이모지 대신) ----------
const ICON = {
  home: 'M3 10.5 12 3l9 7.5V20a1 1 0 0 1-1 1h-5v-6h-6v6H4a1 1 0 0 1-1-1z',
  check: 'M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18zM8.5 12.2l2.4 2.4 4.6-4.8',
  layers: 'M12 3 3 7.5l9 4.5 9-4.5L12 3zM3 12l9 4.5 9-4.5M3 16.5 12 21l9-4.5',
  users: 'M15.5 20v-1.5a3.5 3.5 0 0 0-3.5-3.5H7a3.5 3.5 0 0 0-3.5 3.5V20M9.5 11a3.5 3.5 0 1 0 0-7 3.5 3.5 0 0 0 0 7zM20.5 20v-1.5a3.5 3.5 0 0 0-2.5-3.35M15 4.15a3.5 3.5 0 0 1 0 6.7',
  mail: 'M4 5h16a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1zM3.5 6.5 12 13l8.5-6.5',
  search: 'M11 18a7 7 0 1 0 0-14 7 7 0 0 0 0 14zM20 20l-4-4',
  spark: 'M12 3.5l1.7 4.8 4.8 1.7-4.8 1.7L12 16.5l-1.7-4.8L5.5 10l4.8-1.7zM18.5 15.5l.6 1.6 1.6.6-1.6.6-.6 1.6-.6-1.6-1.6-.6 1.6-.6z',
  calendar: 'M5 5h14a1 1 0 0 1 1 1v13a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1zM4 10h16M8 3v4M16 3v4',
  card: 'M5 5h14a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2zM3 10h18M7 15h3',
  phone: 'M6.5 4h2.6l1.6 4.2-2.1 1.3a10.5 10.5 0 0 0 5.9 5.9l1.3-2.1 4.2 1.6v2.6a1.5 1.5 0 0 1-1.6 1.5A15.5 15.5 0 0 1 5 5.6 1.5 1.5 0 0 1 6.5 4z',
  chat: 'M20.5 11.5a8 8 0 0 1-11.7 7.1L4 20l1.3-4.4a8 8 0 1 1 15.2-4.1z',
  mic: 'M12 3a3 3 0 0 0-3 3v5.5a3 3 0 0 0 6 0V6a3 3 0 0 0-3-3zM5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21',
  user: 'M12 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM4.5 21a7.5 7.5 0 0 1 15 0',
  file: 'M14 3H7a1 1 0 0 0-1 1v16a1 1 0 0 0 1 1h10a1 1 0 0 0 1-1V7zM14 3v4h4M9 13h6M9 17h4',
  flag: 'M5 21V4M5 4h11.5l-2.2 4 2.2 4H5',
  pen: 'M4 20h4L19 9a2.8 2.8 0 0 0-4-4L4 16zM13.5 6.5l4 4',
  clock: 'M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18zM12 7.5V12l3 2',
  inbox: 'M3 13l3-8h12l3 8v6a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1zM3 13h5l1.2 2h5.6L16 13h5',
  plus: 'M12 5v14M5 12h14',
  pause: 'M9 5.5v13M15 5.5v13',
  wallet: 'M4 7a2 2 0 0 1 2-2h11v4M4 7v11a2 2 0 0 0 2 2h14V9H6a2 2 0 0 1-2-2zM16.5 14.5h.01',
  gift: 'M4 11h16v9a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1zM3 7h18v4H3zM12 7v14M12 7S10.5 3 8 3.8 9 7 12 7zM12 7s1.5-4 4-3.2S15 7 12 7z',
  arrow: 'M5 12h14M13 6l6 6-6 6',
  arrowup: 'M12 19V5M6 11l6-6 6 6',
  book: 'M5 4.5A1.5 1.5 0 0 1 6.5 3H19v15H6.5A1.5 1.5 0 0 0 5 19.5zM5 19.5A1.5 1.5 0 0 0 6.5 21H19v-3',
  box: 'M3.5 7.5 12 3l8.5 4.5v9L12 21l-8.5-4.5zM3.5 7.5 12 12l8.5-4.5M12 12v9',
  external: 'M14 4h6v6M20 4l-9 9M18 14v5a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1h5',
  x: 'M6 6l12 12M18 6 6 18',
  trash: 'M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13M10 11v6M14 11v6',
  h1: 'M4 6v12M12 6v12M4 12h8M17 10l2-1.5V18', h2: 'M4 6v12M11 6v12M4 12h7M15.5 10.5a2.2 2.2 0 1 1 4 1.3L15.5 18h4.5', h3: 'M4 6v12M11 6v12M4 12h7M15.5 9h4l-2.5 3a2.5 2.5 0 1 1-1.6 4.4',
  list: 'M9 6h11M9 12h11M9 18h11M4.5 6h.01M4.5 12h.01M4.5 18h.01', listnum: 'M10 6h10M10 12h10M10 18h10M4 5l1.5-1v5M3.5 14.5a1.4 1.4 0 1 1 2.4 1L3.5 19H6',
  quote: 'M5 6v12M10 8h9M10 12h9M10 16h6', minus: 'M4 12h16', code: 'M9 8l-5 4 5 4M15 8l5 4-5 4',
  table: 'M4 5h16v14H4zM4 10h16M4 15h16M10 5v14', database: 'M12 4c4.4 0 8 1.3 8 3s-3.6 3-8 3-8-1.3-8-3 3.6-3 8-3zM4 7v10c0 1.7 3.6 3 8 3s8-1.3 8-3V7M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3',
  back: 'M19 12H5M11 6l-6 6 6 6',
  logout: 'M15 4h3a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1h-3M10 16l4-4-4-4M14 12H4',
  gear: 'M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6zM19.4 13.5l1.6 1.2-2 3.4-1.9-.7a7 7 0 0 1-2.3 1.3L14.5 21h-4l-.3-2.3a7 7 0 0 1-2.3-1.3l-1.9.7-2-3.4 1.6-1.2a7 7 0 0 1 0-3L4 9.3l2-3.4 1.9.7a7 7 0 0 1 2.3-1.3L10.5 3h4l.3 2.3a7 7 0 0 1 2.3 1.3l1.9-.7 2 3.4-1.6 1.2a7 7 0 0 1 0 3z',
};
const KIND_ICON = { call: 'phone', kakao: 'chat', meeting: 'mic', contact: 'user', spend: 'card', note: 'file', mail: 'mail', project: 'flag', area: 'layers', resource: 'book', pnote: 'pen', archive: 'box' };
const KIND_NAME = { call: '통화', kakao: '카톡', meeting: '회의', contact: '연락처', spend: '소비', note: '노트', mail: '메일', project: '프로젝트', area: '영역', resource: '리소스', pnote: '노트', archive: '아카이브' };
function icon(name, size) {
  const NS = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(NS, 'svg');
  svg.setAttribute('viewBox', '0 0 24 24'); svg.setAttribute('width', size || 14); svg.setAttribute('height', size || 14);
  svg.setAttribute('class', 'svg-i'); svg.setAttribute('aria-hidden', 'true');
  const p = document.createElementNS(NS, 'path');
  p.setAttribute('d', ICON[name] || ICON.file);
  svg.append(p);
  return svg;
}
const tile = (name, col) => h('span', { cls: 'ic ' + (col || 'c-gray') }, icon(name, 13));
const lic = (name) => h('span', { cls: 'li-ic' }, icon(name, 15));
const pad = (v) => String(v).padStart(2, '0');
function today() { const x = new Date(); return `${x.getFullYear()}-${pad(x.getMonth() + 1)}-${pad(x.getDate())}`; }
function daysTo(d) { return Math.round((new Date(d.slice(0, 10) + 'T00:00:00') - new Date(today() + 'T00:00:00')) / 864e5); }
function dday(d) {
  const n = daysTo(d);
  return h('span', { cls: 'pill ' + (n < 0 ? 'red' : n <= 3 ? 'amber' : '') }, n < 0 ? `${-n}일 지남` : n === 0 ? '오늘' : `D-${n}`);
}
function ago(w) {
  if (!w) return '';
  const n = -daysTo(w);
  return n <= 0 ? '오늘' : n === 1 ? '어제' : n < 7 ? `${n}일 전` : n < 31 ? `${Math.floor(n / 7)}주 전` : n < 365 ? `${Math.floor(n / 30)}달 전` : `${Math.floor(n / 365)}년 전`;
}
const won = (n) => `${Math.round(n).toLocaleString('ko-KR')}원`;
const COLORS = ['#5b5bd6', '#8e4ec6', '#e5484d', '#e38f00', '#2f9e66', '#3a7bf0', '#d6409f', '#0d9488'];
function avatar(name, cls) {
  let x = 0; for (const c of name || '?') x = (x * 31 + c.charCodeAt(0)) >>> 0;
  return h('div', { cls: 'av ' + (cls || ''), style: `background:${COLORS[x % COLORS.length]}` }, /^[\d+(][\d\s()+-]{6,}$/.test(name || '') ? icon('phone', 14) : ((name || '?').replace(/[^\p{L}\p{N}]/gu, '').slice(0, 1) || '?'));
}
// 안드로이드 앱(웹뷰) 안: 새 창이 없으니 '새창 열기'는 숨기고 같은 화면에서 연다
const IN_APP = /RappoAndroid\//.test(navigator.userAgent);
const go = (p, extra) => () => { page = p; Object.assign(cache, extra || {}); render(); };
function card(title, count, more, ...body) {
  return h('div', { cls: 'card' },
    title ? h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, title),
      count !== null && count !== undefined ? h('span', { cls: 'cnt' }, count) : null,
      more ? h('a', { cls: 'more', onclick: more }, '전체 보기 →') : null) : null, ...body);
}
const TONE = { red: 'c-red', amber: 'c-orange', blue: 'c-blue', green: 'c-green', violet: 'c-violet' };
function kpi(ic, label, value, hint, tone, on) {
  return h('div', { cls: `card kpi t-${tone || ''}`, onclick: on },
    h('div', { cls: 'k-top' }, tile(ic, TONE[tone]), h('span', {}, label)),
    h('div', { cls: 'k-v' }, value), h('div', { cls: 'k-h' }, hint));
}
const plain = (t) => String(t || '').replace(/<[^>]{0,400}>/g, ' ').replace(/<[^>]*$/, '').replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&').replace(/\[\[(?:[^\]|]+\|)?([^\]]+)\]\]/g, '$1').replace(/\*\*|__|`/g, '').replace(/<br\s*\/?>/gi, ' ').replace(/\s+/g, ' ').trim();
const empty = (t) => h('div', { cls: 'empty' }, t);
function head(title, sub, ...acts) {
  return h('div', { cls: 'head' }, h('div', {}, h('h1', {}, title), sub ? h('div', { cls: 'sub' }, sub) : null), h('div', { cls: 'acts' }, ...acts));
}

// ---------- 틀: 사이드바 + 본문 ----------
const NAV = [
  ['home', 'home', '라포 홈', 'c-accent'], ['para', 'layers', 'PARA', 'c-blue'], ['people', 'users', '연락', 'c-violet'], ['spend', 'card', '소비', 'c-green'],
];
function sideNav() {
  const b = cache.badges || {};
  const favs = cache.favs || [];
  const FAV_IC = { project: 'flag', area: 'layers', resource: 'book', note: 'pen' };
  return h('nav', { cls: 'side' },
    h('div', { cls: 'brand' }, h('div', { cls: 'logo' }, 'R'), 'Rappo'),
    NAV.map(([k, ic, t, col], i) => [
      i === 1 ? h('div', { cls: 'side-group' }, '노트') : null,
      h('button', { cls: 'nav' + (page === k || (k === 'people' && page === 'person') || (k === 'home' && page === 'tasks') ? ' on' : ''), onclick: go(k), title: `${t} (${i + 1})` },
        tile(ic, col), h('span', {}, t), b[k] ? h('span', { cls: 'badge' }, b[k]) : null, h('kbd', { cls: 'key' }, String(i + 1)))]),
    h('div', { cls: 'side-group fav-h' }, '즐겨찾기'),
    favs.length ? favs.map((f) => h('button', { cls: 'nav fav' + (cache.curNote === f.path ? ' on' : ''), onclick: () => openNote(f.path), title: f.name },
        h('span', { cls: 'fav-ic' }, icon(FAV_IC[f.type] || 'file', 12)), h('span', { cls: 'fav-t' }, f.name)))
      : h('div', { cls: 'fav-empty' }, '노트를 열고 ☆ 를 누르면 여기에 모여요'),
    h('div', { cls: 'side-foot' },
      h('div', { cls: 'host' }, `${cache.host || '메인 맥'} 에 연결됨`),
      h('div', { cls: 'me' }, avatar(me.user || '?'), h('span', { cls: 'who' }, me.user || ''),
        h('button', { cls: 'icon-btn', title: '내 계정', 'aria-label': '내 계정', onclick: go('account') }, icon('gear', 14)),
        h('button', { cls: 'icon-btn', title: '로그아웃', 'aria-label': '로그아웃', onclick: async () => { await api('/api/logout', { method: 'POST' }); snapClear(); await start(); } }, icon('logout', 14)))));
}
async function toggleFav(path, on) {
  const r = await api('/api/favorites', { method: 'POST', body: { path, on } });
  cache.favs = r.items;
  document.querySelector('.side')?.replaceWith(sideNav());
  toast(on ? '즐겨찾기에 넣었어요' : '즐겨찾기에서 뺐어요');
}
/** 폰 앱(0.9+) 안에서 열었을 때만: 앱의 주소·오프라인 설정을 여는 톱니 */
function appSettings() {
  const m = navigator.userAgent.match(/RappoAndroid\/(\d+)\.(\d+)/);
  return !!m && (+m[1] > 0 || +m[2] >= 9);
}
/** 폰 앱(0.15+): 지문으로 메인 맥 잠금 풀기 */
function canUnlock(min = 15) {
  const m = navigator.userAgent.match(/RappoAndroid\/(\d+)\.(\d+)/);
  return !!m && (+m[1] > 0 || +m[2] >= min);
}
function shell(content) {
  const side = sideNav();
  const top = h('div', { cls: 'topbar' }, h('button', { cls: 'cmdk', onclick: () => palette() },
    icon('search', 15), h('span', { cls: 'q' }, '검색하거나 AI 에게 묻기…'), h('kbd', {}, '⌘'), h('kbd', {}, 'K')),
    h('button', { cls: 'ai-toggle' + (aiOpen ? ' on' : ''), title: 'AI 패널 (⌘J)', onclick: () => toggleAI() }, icon('spark', 15), 'AI', h('kbd', {}, '⌘J')),
    me.offline ? h('button', { cls: 'offline-tag', title: '오프라인 · 이 기기의 동기화 폴더로 열었어요',
      onclick: () => toast('오프라인 · 이 기기의 동기화 폴더로 열었어요. 고친 내용은 NAS 가 메인 맥에 맞춰 줘요. 정리·AI 는 메인 맥이 켜지면 돼요') },
      h('span', { cls: 'dot' }), '오프라인') : null,
    me.offline && me.wake ? h('button', { cls: 'offline-tag wake-tag', title: '잠든 메인 맥을 NAS 가 깨워요',
      onclick: async (e) => { if (canUnlock(19)) { location.href = 'rappo://wake'; return; }      // 폰 앱 0.19+: 지문 창을 바로 띄우고 앱이 깨운다
        const b = e.currentTarget; b.disabled = true;
        try { const r = await api('/api/wake', { method: 'POST', body: {} }); toast(r.msg || (r.ok ? '깨우는 중이에요' : '못 깨웠어요')); if (r.ok && appSettings()) location.href = 'rappo://woke'; }
        catch (x) { toast(x.message); } finally { setTimeout(() => { b.disabled = false; }, 10000); } } }, '⏰ 맥 깨우기') : null,
    snapFirst ? h('span', { cls: 'sync-tag', title: '마지막에 본 내용이에요 · 새 내용을 받는 중' }, '최신화 중') : null,
    appSettings() ? h('button', { cls: 'icon-btn app-set', title: '앱 설정 (주소 · 오프라인)', 'aria-label': '앱 설정', onclick: () => { location.href = 'rappo://settings'; } }, icon('gear', 17)) : null);
  return h('div', { cls: 'shell' + (aiOpen ? ' ai-open' : '') }, side, h('main', { cls: 'main' }, top, ...content), aiPanel());
}

// ---------- 로그인 (NAS 처럼 아이디 · 비밀번호) ----------
function login() {
  navEls.clear();
  const setup = me.setup;
  const err = h('div', { cls: 'err' });
  const id = h('input', { placeholder: '아이디', autocomplete: 'username', autocapitalize: 'off', 'aria-label': '아이디' });
  const pw = h('input', { type: 'password', placeholder: setup ? '비밀번호 (8자 이상)' : '비밀번호', autocomplete: setup ? 'new-password' : 'current-password', 'aria-label': '비밀번호' });
  const pw2 = setup ? h('input', { type: 'password', placeholder: '비밀번호 한 번 더', autocomplete: 'new-password', 'aria-label': '비밀번호 확인' }) : null;
  const canForm = !setup || me.local;
  // 로그인 상태 유지 (자동 로그인) — 이 기기에서 마지막에 고른 값을 기억, 처음엔 켜짐
  const keep = h('input', { type: 'checkbox', checked: localStorage.getItem('rappo-keep') !== '0', 'aria-label': '로그인 상태 유지' });
  const sub = setup
    ? (me.local ? '처음이에요. 이 서버에 접속할 관리자 계정을 만들어 주세요. 다른 기기에서는 이 아이디·비밀번호로 들어와요.'
                : '아직 계정이 없어요. 메인 맥에서 http://127.0.0.1:8790 을 열어 계정을 먼저 만들어 주세요.')
    : '메인 맥의 Rappo 에 로그인해요.';
  $root.replaceChildren(h('div', { cls: 'login-wrap' }, h('div', { cls: 'login' },
    h('div', { cls: 'brand' }, h('div', { cls: 'logo' }, 'R'), setup ? 'Rappo 서버 시작하기' : 'Rappo'),
    h('div', { cls: 'sub' }, sub),
    canForm ? h('form', { onsubmit: async (e) => {
      e.preventDefault(); err.textContent = '';
      if (setup && pw.value !== pw2.value) { err.textContent = '두 비밀번호가 달라요'; return; }
      try { localStorage.setItem('rappo-keep', keep.checked ? '1' : '0'); } catch (x2) { /* 사생활 모드 */ }
      try { await api(setup ? '/api/setup' : '/api/login', { method: 'POST', body: { id: id.value.trim(), pw: pw.value, keep: keep.checked } }); await start(); }
      catch (x) { err.textContent = x.message; }
    } }, id, pw, pw2,
      setup ? null : h('label', { cls: 'keep' }, keep, h('span', {}, '로그인 상태 유지'), h('span', { cls: 'm' }, '— 다음부터 자동으로 들어와요')),
      h('button', { cls: 'btn pri', type: 'submit' }, setup ? '계정 만들고 시작' : '로그인'), err) : null)));
  if (canForm) id.focus();
}

// ---------- 🏠 라포 홈 ----------
async function homePage() {
  const [d, ts, PA] = await Promise.all([api('/api/home'), api('/api/tasks'), api('/api/para').catch(() => null)]);
  const open = ts.items.filter((t) => t.status === ' ');
  const hr = new Date().getHours();
  const hello = hr < 6 ? '늦은 밤이에요' : hr < 12 ? '좋은 아침이에요' : hr < 18 ? '좋은 오후예요' : '좋은 저녁이에요';
  const ti = d.todayItems, sp = d.spend || { total: 0, count: 0, recent: [] };
  if (sp.cats) spendCats = sp.cats;
  const kpis = h('div', { cls: 'grid g4' },
    kpi('check', '남은 할 일', d.tasks.open, `마감 지남 ${d.tasks.late} · 3일 안 ${d.tasks.soon}`, d.tasks.late ? 'red' : 'amber', go('tasks')),
    kpi('calendar', '오늘 일정', ti.length, ti[0] ? `${ti[0].time || '종일'} ${ti[0].text}` : '정해진 일정이 없어요', 'blue', null),
    kpi('mail', '확인할 메일', d.mailCount, d.mails[0] ? `${d.mails[0].name || d.mails[0].from} · ${d.mails[0].why || d.mails[0].subject}` : '챙길 메일이 없어요', 'violet', go('people')),
    kpi('card', '이번 달 지출', won(sp.total), `${sp.count}건 · ${sp.month || ''}`, 'green', go('spend')));

  // ---- 지금 할 것: 노트를 보고 고른다 — 진행 중이거나, 시작 전인데 마감이 7일 안(지난 것 포함)
  const statusDot = (it) => {
    const doing = it.status === '진행 중', next = doing ? '완료' : '진행 중';
    return h('button', { cls: 'sdot ' + (doing ? 'doing' : 'todo'), title: `${it.status || '시작 전'} — 누르면 ${next}(으)로`, 'aria-label': `${next}(으)로`, onclick: async (e) => {
      e.stopPropagation();
      try { await api('/api/note/props', { method: 'POST', body: { path: 'vault:' + it.path, status: next } }); toast(`${it.name} → ${next}`); render(); } catch (x) { toast(x.message); }
    } });
  };
  const isNow = (end) => !!end && daysTo(end) <= 7;
  const live = (n) => !n.path.startsWith('4. Archive/');
  const waiting = PA ? PA.board['시작 전'].filter(live) : [];
  const later = waiting.filter((n) => !isNow(n.end)).length;
  const items = [
    ...(PA ? PA.board['진행 중'].filter(live) : []).map((n) => ({ kind: 'note', n, end: n.end, rank: 0 })),
    ...waiting.filter((n) => isNow(n.end)).map((n) => ({ kind: 'note', n, end: n.end, rank: 1 })),
    // PARA 를 쓰지 않는 볼트에는 할 일 노트가 없어서 할 일 목록에서 같은 기준으로
    ...(d.paraVault === false ? open.filter((t) => isNow(t.due)) : []).map((t) => ({ kind: 'task', t, end: t.due, rank: 1 + PRIO_RANK[t.prio] })),
  ].sort((a, b) => (a.end || '9999').localeCompare(b.end || '9999') || a.rank - b.rank);
  const nowRow = (x) => {
    if (x.kind === 'task') {
      const t = x.t;
      const cb = h('input', { type: 'checkbox', 'aria-label': '끝냄', onclick: (e) => e.stopPropagation(),
        onchange: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { status: 'x' } }); toast('끝냈어요'); render(); } });
      const whos = (t.who ? t.who.split(/\s*,\s*/) : t.noteWith || []).filter(Boolean);
      return h('div', { cls: 'hrow click', onclick: () => openTaskNote(t) }, cb,
        h('div', { cls: 'hmain' }, h('div', { cls: 'htitle' }, h('span', { cls: 'prio ' + PRIO_CLS[t.prio] }), t.text),
          propChips({ end: t.due, projects: t.projects, areas: t.areas, with: whos, status: t.status }, 'task', saveTask(t))),
        h('span', { cls: 'hkind' }, '할 일'));
    }
    const n = x.n;
    const cb = n.status === '진행 중' ? statusDot(n) : h('input', { type: 'checkbox', 'aria-label': '끝냄', onclick: (e) => e.stopPropagation(), onchange: async () => {
      try { await api('/api/note/props', { method: 'POST', body: { path: 'vault:' + n.path, status: '완료' } }); toast('끝냈어요'); } catch (e) { toast(e.message); }
      render();
    } });
    return h('div', { cls: 'hrow click', onclick: () => openNote('vault:' + n.path) }, cb,
      h('div', { cls: 'hmain' }, h('div', { cls: 'htitle' }, n.name), propChips(n, 'note', saveNote(n))),
      editBtn(n, 'note'), h('span', { cls: 'hkind' }, n.status));
  };
  const LIMIT = 14;
  const nowCard = card('지금 할 것', items.length, go('para'), h('div', { cls: 'hlist fill' },
    items.length ? items.slice(0, LIMIT).map(nowRow) : [empty(PA ? '진행 중이거나 일주일 안에 마감인 노트가 없어요' : '노트를 읽지 못했어요. 잠시 뒤 새로고침해 주세요')],
    items.length > LIMIT ? h('a', { cls: 'more-line', onclick: go('para') }, `+ ${items.length - LIMIT}개 더 보기`) : null,
    later ? h('a', { cls: 'more-line', onclick: go('para') }, `나중에 할 것 ${later}개 더 보기`) : null));
  // ---- 진행 중 프로젝트: 진척 막대 + 속성
  const pprojs = PA ? [...PA.doing, ...PA.backlog] : [];
  const projRow = (p) => h('div', { cls: 'hrow click', onclick: () => openNote('vault:' + p.path) }, statusDot(p),
    h('div', { cls: 'hmain' }, h('div', { cls: 'htitle' }, p.name),
      p.progress !== null && p.progress !== undefined && p.status === '진행 중' ? h('div', { cls: 'hbar' }, h('div', { cls: 'bar' }, h('i', { style: `width:${p.progress}%` })), h('span', { cls: 'm' }, `${p.progress}%`)) : null,
      propChips(p, 'project', saveNote(p))), editBtn(p, 'project'));
  const projCard = card('진행 중 프로젝트', PA ? PA.doing.length : 0, go('para'), h('div', { cls: 'hlist fill' },
    pprojs.length ? pprojs.slice(0, 7).map(projRow) : [empty('진행 중·시작 전 프로젝트가 없어요')],
    pprojs.length > 7 ? h('a', { cls: 'more-line', onclick: go('para') }, `+ ${pprojs.length - 7}개 더 (대기 중 포함)`) : null));
  // ---- 영역: 타일 (눌러서 열기 · ✎ 편집)
  const areas = PA ? PA.areas : [];
  const AREA_TOP = 12;
  const areaTile = (a) => h('div', { cls: 'atile click', onclick: () => openNote('vault:' + a.path) },
    h('div', { cls: 'at-top' }, lic('layers'), h('span', { cls: 'at-name' }, a.name), editBtn({ ...a, type: 'area' }, 'area')),
    h('div', { cls: 'at-sub' }, `프로젝트 ${a.active || 0} · 노트 ${a.noteCount || 0}`));
  const areaCard = card('영역', areas.length, go('para'), h('div', { cls: 'atiles' },
    areas.length ? areas.slice(0, AREA_TOP).map(areaTile) : [empty('영역이 없어요')],
    h('button', { cls: 'atile add', onclick: () => newItemModal('area') }, icon('plus', 13), '새 영역')));
  // ---- 리소스: 영역과 같은 타일
  const ress = PA ? PA.resources : [];
  const resTile = (a) => h('div', { cls: 'atile click', onclick: () => openNote('vault:' + a.path) },
    h('div', { cls: 'at-top' }, lic('book'), h('span', { cls: 'at-name' }, a.name), editBtn({ ...a, type: 'resource' }, 'resource')),
    h('div', { cls: 'at-sub' }, `노트 ${a.noteCount || 0}`));
  const resCard = card('리소스', ress.length, go('para'), h('div', { cls: 'atiles' },
    ress.length ? ress.slice(0, AREA_TOP).map(resTile) : [empty('리소스가 없어요')]));
  // 최근 연락: 통화 · 카톡 · 메일을 시간 순으로 한 목록
  const contactsAll = [
    ...d.recent.map((n) => ({ when: n.when, el: h('div', { cls: 'row click crow', onclick: () => openNote(n.path) }, lic(KIND_ICON[n.kind]),
      h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, n.title, h('span', { cls: 'kindtag' }, KIND_NAME[n.kind] || '')), h('div', { cls: 'gist' }, n.summary || '')),
      h('span', { cls: 'm' }, ago(n.when)), sumBtn(n.path, n.title)) })),
    ...(d.recentMail || []).map((m) => ({ when: m.when, el: h('div', { cls: 'row click crow', onclick: () => openMail(m.id) }, lic('mail'),
      h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, m.name, h('span', { cls: 'kindtag' }, '메일')), h('div', { cls: 'gist' }, m.why || m.subject)),
      h('span', { cls: 'm' }, ago(m.when)), h('span', { cls: 'sumgap' })) })),
  ].sort((a, b) => String(b.when).localeCompare(String(a.when)));
  const recentCard = card('최근 연락', null, go('people'), h('div', { cls: 'list fill' }, contactsAll.slice(0, 12).map((x) => x.el)));
  const mailCard = card('확인할 메일', d.mailCount, go('people'), h('div', { cls: 'list' }, d.mails.length ? d.mails.map(mailRow) : [empty('안 읽은 메일 중 챙길 게 없어요')]));
  // ---- 이번 달 소비: 분류별 도넛 (조각·분류를 누르면 소비 화면에서 그 분류만)
  const cats = sp.byCat || [...(sp.recent || []).reduce((m, r) => m.set(r.cat, (m.get(r.cat) || 0) + r.amount), new Map())].filter(([, v]) => v > 0).sort((x, y) => y[1] - x[1]);   // 예전 서버: 최근 결제로
  const pickCat = (c) => { spendCat = c; spendMonth = ''; page = 'spend'; render(); };
  const csum = cats.reduce((a, x) => a + x[1], 0) || 1;
  const spendCard = card('이번 달 소비 · 분류별', sp.count, go('spend'), cats.length ? h('div', { cls: 'donut-wrap home-donut' }, linkDonut(donut(cats, sp.total, pickCat),
    h('div', { cls: 'list donut-legend' }, cats.map(([c, v]) => h('div', { cls: 'sp-cat', onclick: () => pickCat(c) },
      h('div', { cls: 'sp-cat-top' }, h('span', { cls: 'dot', style: `background:${CAT_COL[c] || '#8a8a93'}` }), h('span', { cls: 't' }, CAT_NAME[c] || c), h('b', {}, won(v)), h('span', { cls: 'm' }, `${Math.round(v / csum * 100)}%`)))))))
    : empty('이번 달 결제가 없어요'));
  const now = new Date();
  return [head(hello, `${now.getMonth() + 1}월 ${now.getDate()}일 ${WEEK[now.getDay()]}요일 · 연락 · 할 일 · 메일 · 소비`,
      h('button', { cls: 'btn pri', onclick: newTask }, icon('plus', 14), '할 일', h('kbd', {}, 'N'))),
    kpis,
    h('div', { cls: 'mt' }), await calendarCard(false),
    h('div', { cls: 'grid g2 mt home-eq' }, nowCard, projCard),
    h('div', { cls: 'mt' }), areaCard,
    h('div', { cls: 'mt' }), resCard,
    d.mailCount ? h('div', { cls: 'grid g3 mt home-eq' }, recentCard, mailCard, spendCard) : h('div', { cls: 'grid g2 mt home-eq' }, recentCard, spendCard)];
}

// ---------- 사람 고르기: 한 글자만 쳐도 맞는 사람 목록 (초성도), 없으면 새 사람 추가 ----------
const CHO = 'ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ';
const chosung = (s) => [...s].map((ch) => { const c = ch.charCodeAt(0) - 0xac00; return c >= 0 && c < 11172 ? CHO[Math.floor(c / 588)] : ch; }).join('');
const matchName = (name, q) => { const n = name.toLowerCase().replace(/\s+/g, ''), k = q.toLowerCase().replace(/\s+/g, ''); return !k || n.includes(k) || (/^[ㄱ-ㅎ]+$/.test(k) && chosung(n).includes(k)); };
let peopleCache = null;
async function peopleList(force) { if (!peopleCache || force) peopleCache = (await api('/api/people/names').catch(() => ({ items: [] }))).items; return peopleCache; }
function whoInput(value) {
  const inp = h('input', { placeholder: '누구와', value: value || '', autocomplete: 'off' });
  const box = h('div', { cls: 'suggest' });
  const wrap = h('div', { cls: 'who-wrap' }, inp, box);
  let sel = 0, items = [];
  const close = () => { box.classList.remove('open'); if (!inp.isConnected) box.remove(); };
  const pickIt = (it) => { if (it.add) return addPerson(it.name); inp.value = it.name; close(); };
  const addPerson = (name) => {
    close();
    const nm = h('input', { value: name, placeholder: '이름' }), ph = h('input', { placeholder: '전화번호 (없어도 돼요)' }), memo = h('input', { placeholder: '메모 (예: 거래처 대표)' });
    const err = h('div', { cls: 'err' });
    formModal('새 사람 추가', [field('이름', nm), field('전화번호', ph), field('메모', memo), err, h('div', { cls: 'm' }, '메인 맥 볼트의 연락처 폴더에 연락처 노트를 만들어요.')],
      (c) => [h('button', { cls: 'btn', onclick: c }, '취소'), h('button', { cls: 'btn pri', onclick: async () => {
        try { const r = await api('/api/person/new', { method: 'POST', body: { name: nm.value, phone: ph.value, memo: memo.value } }); inp.value = r.name; peopleCache = null; c(); toast(`${r.name} 님을 연락처에 넣었어요`); inp.focus(); }
        catch (x) { err.textContent = x.message; }
      } }, '추가')]);
  };
  const draw = async () => {
    const q = inp.value.trim();
    if (!q) { close(); return; }
    const all = await peopleList();
    items = all.filter((p) => matchName(p.name, q)).sort((a, b) => (b.name.startsWith(q) ? 1 : 0) - (a.name.startsWith(q) ? 1 : 0) || String(b.last || '').localeCompare(String(a.last || ''))).slice(0, 8);
    if (!all.some((p) => p.name === q)) items.push({ name: q, add: true });
    sel = Math.min(sel, items.length - 1);
    box.replaceChildren(...items.map((it, i) => h('div', { cls: 'sg-it' + (i === sel ? ' on' : ''), onmousedown: (e) => { e.preventDefault(); pickIt(it); } },
      it.add ? h('span', { cls: 'ic c-accent', style: 'width:20px;height:20px' }, icon('plus', 11)) : avatar(it.name, 'sm'),
      h('span', { cls: 't' }, it.add ? `새 사람 추가: ${it.name}` : it.name), it.add ? null : h('span', { cls: 'm' }, it.sub || ''))));
    box.classList.toggle('open', items.length > 0);
    // 창(폼) 안에서도 잘리지 않게: 목록은 페이지 맨 위층(body)에 두고 화면 기준으로 띄우기
    if (box.parentElement !== document.body) document.body.append(box);
    const r = inp.getBoundingClientRect();
    Object.assign(box.style, { position: 'fixed', left: r.left + 'px', top: (r.bottom + 4) + 'px', width: Math.max(r.width, 240) + 'px', right: 'auto' });
  };
  inp.addEventListener('input', () => { sel = 0; draw(); });
  inp.addEventListener('focus', () => { peopleList(); if (inp.value) draw(); });
  inp.addEventListener('blur', () => setTimeout(() => { close(); if (box.parentElement === document.body && !box.classList.contains('open')) box.remove(); }, 150));
  inp.addEventListener('keydown', (e) => {
    if (!box.classList.contains('open')) return;
    if (e.key === 'ArrowDown') { e.preventDefault(); sel = (sel + 1) % items.length; draw(); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); sel = (sel - 1 + items.length) % items.length; draw(); }
    else if (e.key === 'Enter' && !e.isComposing && items[sel]) { e.preventDefault(); pickIt(items[sel]); }
    else if (e.key === 'Escape') close();
  });
  return { el: wrap, input: inp };
}

// ---------- 속성 칩: 마감 · 프로젝트 · 영역 · 누구와 — 눌러서 바로 고치기, 없으면 + 로 넣기 ----------
let paraNamesCache = null;
async function paraNames() { if (!paraNamesCache) paraNamesCache = await api('/api/paranames').catch(() => ({ areas: [], projects: [] })); return paraNamesCache; }
/** 창을 기다리게 하지 않는 이름 목록: 기억해 둔 것을 바로 돌려주고, 새 목록은 받아서 datalist(ids) 를 채운다 */
function namesQuick(ids) {
  rawApi('/api/paranames').then((n) => {
    paraNamesCache = n;
    for (const [id, k] of ids || []) { const d = document.getElementById(id); if (d) d.replaceChildren(...n[k].map((x) => h('option', { value: x }))); }
  }).catch(() => {});
  return paraNamesCache || { areas: [], projects: [] };
}
/** 저장은 뒤에서: 창·화면은 바로 바꾸고, 다 되면 화면을 조용히 새로, 실패하면 알리고 다시 불러온다 */
function saveBg(job, okMsg) {
  if (okMsg) toast(okMsg, 1100);
  const run = (async () => { try { await job(); } catch (x) { if (x.message !== 'login') toast('저장하지 못했어요: ' + x.message, 4000); } })();
  run.then(() => { if (!busyNow()) { cache.host = null; keepScroll(render); } });
  return run;
}
const PROP = {
  end: { label: '마감', icon: 'calendar' },
  project: { label: '프로젝트', icon: 'flag', cls: 'violet' },
  area: { label: '영역', icon: 'layers', cls: '' },
  with: { label: '누구와', icon: 'user', cls: 'blue' },
};
// it: { end, projects, areas, with } · kind: 'task' | 'note' | 'project' · save(setObj) → Promise
function propChips(it, kind, save, after) {
  const box = h('div', { cls: 'chipline', onclick: (e) => e.stopPropagation() });
  const keys = kind === 'project' ? ['end', 'area', 'with'] : ['end', 'project', 'area', 'with'];
  const vals = { end: it.end ? [it.end] : [], project: it.projects || [], area: it.areas || [], with: it.with || [] };
  const missing = keys.filter((k) => !vals[k].length);
  for (const k of keys) {
    const P = PROP[k], v = vals[k];
    const open = (e) => { e.stopPropagation(); propPop(e.currentTarget, k, v, kind, save, after); };
    if (!v.length) continue;
    if (k === 'end') {
      const n = daysTo(it.end), done = it.status === 'x' || it.status === '완료';
      box.append(h('button', { cls: 'pchip ' + (done ? '' : n < 0 ? 'red' : n <= 3 ? 'amber' : ''), onclick: open, title: `마감 ${it.end} — 눌러서 바꾸기` },
        icon('calendar', 10), done ? it.end.slice(5).replace('-', '/') : n < 0 ? `${-n}일 지남` : n === 0 ? '오늘' : `D-${n}`));
    } else for (const x of v) box.append(h('button', { cls: 'pchip ' + P.cls, onclick: open, title: `${P.label} — 눌러서 바꾸기` }, icon(P.icon, 10), x));
  }
  // 없는 속성: + 하나 → 넣을 속성 고르기
  if (missing.length) box.append(h('button', { cls: 'pchip add', title: `속성 넣기: ${missing.map((k) => PROP[k].label).join(' · ')}`, onclick: (e) => {
    e.stopPropagation();
    const anchor = e.currentTarget;
    document.querySelector('.pop')?.remove();
    const menu = h('div', { cls: 'pop menu' }, h('div', { cls: 'pop-t' }, '속성 넣기'), ...missing.map((k) => h('div', { cls: 'sg-it', onmousedown: (ev) => { ev.preventDefault(); menu.remove(); propPop(anchor, k, [], kind, save, after); } },
      h('span', { cls: 'li-ic', style: 'width:20px;height:20px' }, icon(PROP[k].icon, 11)), h('span', { cls: 't' }, PROP[k].label))));
    document.body.append(menu);
    const r = anchor.getBoundingClientRect();
    menu.style.left = Math.max(8, Math.min(r.left, window.innerWidth - menu.offsetWidth - 8)) + 'px';
    menu.style.top = (r.bottom + 6 + menu.offsetHeight > window.innerHeight ? r.top - menu.offsetHeight - 6 : r.bottom + 6) + 'px';
    const off = (ev) => { if (!menu.contains(ev.target)) { menu.remove(); document.removeEventListener('mousedown', off, true); } };
    setTimeout(() => document.addEventListener('mousedown', off, true), 0);
  } }, icon('plus', 10), vals.end.length + vals.project.length + vals.area.length + vals.with.length ? '' : '속성'));
  return box;
}
// 작은 창: 마감은 날짜, 나머지는 여러 개 고르기(지우기 ×, 찾아서 넣기, 없는 이름은 새로)
async function propPop(anchor, k, current, kind, save, after) {
  document.querySelector('.pop')?.remove();
  const P = PROP[k];
  const pop = h('div', { cls: 'pop', onclick: (e) => e.stopPropagation() });
  const close = () => { pop.remove(); document.removeEventListener('mousedown', outside, true); document.removeEventListener('keydown', esc); };
  const outside = (e) => { if (!pop.contains(e.target)) close(); };
  const esc = (e) => { if (e.key === 'Escape') close(); };
  const commit = async (set) => { try { await save(set); toast(`${P.label} 바꿨어요 — 메인 맥에 저장`); close(); after ? after() : render(); } catch (x) { toast(x.message); } };
  if (k === 'end') {
    const d = h('input', { type: 'date', value: current[0] || '' });
    pop.append(h('div', { cls: 'pop-t' }, icon('calendar', 12), P.label), d,
      h('div', { cls: 'pop-foot' }, current.length ? h('button', { cls: 'btn sm ghost', onclick: () => commit({ end: '' }) }, '지우기') : null, h('span', { style: 'flex:1' }),
        h('button', { cls: 'btn sm pri', onclick: () => commit({ end: d.value }) }, '저장')));
    d.addEventListener('keydown', (e) => { if (e.key === 'Enter') commit({ end: d.value }); });
  } else {
    let vals = [...current];
    const opts = k === 'with' ? (await peopleList()).map((p) => ({ name: p.name, sub: p.sub })) : ((await paraNames())[k === 'project' ? 'projects' : 'areas'] || []).map((n) => ({ name: n }));
    const tags = h('div', { cls: 'pop-tags' });
    const inp = h('input', { placeholder: `${P.label} 찾기 · 한 글자만 쳐도 돼요`, autocomplete: 'off' });
    const list = h('div', { cls: 'pop-list' });
    let sel = 0, shown = [];
    const drawTags = () => tags.replaceChildren(...(vals.length ? vals.map((v) => h('span', { cls: 'pchip ' + (P.cls || '') }, icon(P.icon, 10), v,
      h('button', { cls: 'x', 'aria-label': `${v} 빼기`, onclick: () => { vals = vals.filter((x) => x !== v); drawTags(); drawList(); } }, icon('x', 9)))) : [h('span', { cls: 'm' }, '없음')]));
    const drawList = () => {
      const q = inp.value.trim();
      shown = opts.filter((o) => !vals.includes(o.name) && matchName(o.name, q)).slice(0, 7);
      if (q && !opts.some((o) => o.name === q) && !vals.includes(q)) shown.push({ name: q, add: true });
      sel = Math.min(sel, Math.max(0, shown.length - 1));
      list.replaceChildren(...shown.map((o, i) => h('div', { cls: 'sg-it' + (i === sel ? ' on' : ''), onmousedown: (e) => { e.preventDefault(); pick(o); } },
        o.add ? h('span', { cls: 'ic c-accent', style: 'width:18px;height:18px' }, icon('plus', 10)) : k === 'with' ? avatar(o.name, 'sm') : h('span', { cls: 'li-ic', style: 'width:18px;height:18px' }, icon(P.icon, 10)),
        h('span', { cls: 't' }, o.add ? `새로: ${o.name}` : o.name), o.sub ? h('span', { cls: 'm' }, o.sub) : null)));
    };
    const pick = (o) => { if (!vals.includes(o.name)) vals.push(o.name); inp.value = ''; sel = 0; drawTags(); drawList(); inp.focus(); };
    inp.addEventListener('input', () => { sel = 0; drawList(); });
    inp.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowDown') { e.preventDefault(); sel = Math.min(sel + 1, shown.length - 1); drawList(); }
      else if (e.key === 'ArrowUp') { e.preventDefault(); sel = Math.max(sel - 1, 0); drawList(); }
      else if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); if (shown[sel] && inp.value.trim()) pick(shown[sel]); else commit({ [k]: vals }); }
      else if (e.key === 'Backspace' && !inp.value && vals.length) { vals.pop(); drawTags(); drawList(); }
    });
    drawTags(); drawList();
    pop.append(h('div', { cls: 'pop-t' }, icon(P.icon, 12), P.label, k === 'with' ? h('span', { cls: 'm', style: 'margin-left:auto' }, '연락처에서 고르기') : null), tags, inp, list,
      h('div', { cls: 'pop-foot' }, h('span', { cls: 'm' }, '↵ 저장 · esc 닫기'), h('span', { style: 'flex:1' }), h('button', { cls: 'btn sm', onclick: close }, '취소'),
        h('button', { cls: 'btn sm pri', onclick: () => commit({ [k]: vals }) }, '저장')));
    setTimeout(() => inp.focus(), 0);
  }
  document.body.append(pop);
  const r = anchor.getBoundingClientRect();
  pop.style.left = Math.max(8, Math.min(r.left, window.innerWidth - pop.offsetWidth - 8)) + 'px';
  pop.style.top = (r.bottom + 6 + pop.offsetHeight > window.innerHeight ? Math.max(8, r.top - pop.offsetHeight - 6) : r.bottom + 6) + 'px';
  setTimeout(() => { document.addEventListener('mousedown', outside, true); document.addEventListener('keydown', esc); }, 0);
  pop.querySelector('input')?.focus();
}
const saveTask = (t) => (set) => api(`/api/tasks/${t.key}/props`, { method: 'POST', body: { set } });
const saveNote = (it) => (set) => api('/api/note/props', { method: 'POST', body: { path: 'vault:' + it.path, set } });

// ---------- ✅ 할 일 ----------
function taskRow(t, compact) {
  const cb = h('input', { type: 'checkbox', checked: t.status === 'x', 'aria-label': '끝냄',
    onchange: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { status: cb.checked ? 'x' : ' ' } }); toast(cb.checked ? '끝냈어요' : '되돌렸어요'); render(); } });
  const meta = [SRC[t.src] || '', t.ctx || '', t.time && t.due ? `⏰ ${t.time}` : ''].filter(Boolean).join(' · ');
  const whos = (t.who ? t.who.split(/\s*,\s*/) : t.noteWith || []).filter(Boolean);
  const row = h('div', { cls: 'row' + (t.status !== ' ' ? ' done' : '') }, cb, h('span', { cls: 'prio ' + PRIO_CLS[t.prio], title: `우선순위 ${t.prio || '보통'}` }),
    h('div', { cls: 't2 click stacked', title: '눌러서 노트 열기 · 고치기', onclick: () => openTaskNote(t) }, h('div', { cls: 'a' }, t.text), meta ? h('div', { cls: 'b' }, meta) : null,
      propChips({ end: t.due, projects: t.projects, areas: t.areas, with: whos, status: t.status }, 'task', saveTask(t))));
  if (!compact && t.status === ' ') {
    const sel = h('select', { 'aria-label': '우선순위', onchange: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { prio: sel.value } }); render(); } },
      ['높음', '보통', '낮음'].map((p) => h('option', { value: p, selected: (t.prio || '보통') === p }, p)));
    row.append(sel, h('button', { cls: 'btn sm ghost', title: '지우기 (다시 생기지 않게 남겨 둠)', onclick: async () => { await api(`/api/tasks/${t.key}`, { method: 'POST', body: { status: '-' } }); toast('지웠어요'); render(); } }, '지우기'));
  }
  return row;
}
async function tasksPage() {
  const ts = await api('/api/tasks');
  const text = h('input', { placeholder: '할 일 (예: 견적서 수정본 메일로 보내기)', required: true });
  const prio = h('select', {}, ['높음', '보통', '낮음'].map((p) => h('option', { value: p, selected: p === '보통' }, `우선순위 ${p}`)));
  const due = h('input', { type: 'date' });
  const whoBox = whoInput(''), who = whoBox.input;
  const form = h('form', { cls: 'addbar', onsubmit: async (e) => {
    e.preventDefault();
    try { await api('/api/tasks', { method: 'POST', body: { text: text.value, prio: prio.value, due: due.value, who: who.value } }); toast('할 일을 더했어요'); render(); }
    catch (x) { toast(x.message); }
  } }, text, prio, due, whoBox.el, h('button', { cls: 'btn pri', type: 'submit' }, '더하기'));
  const n = (f) => ts.items.filter(f).length;
  const views = [['open', `남은 것 ${n((t) => t.status === ' ')}`], ['x', `끝낸 것 ${n((t) => /[xX]/.test(t.status))}`], ['-', `지운 것 ${n((t) => t.status === '-')}`]];
  const list = ts.items.filter((t) => (taskView === 'open' ? t.status === ' ' : taskView === 'x' ? /[xX]/.test(t.status) : t.status === '-'))
    .sort((a, b) => (PRIO_RANK[a.prio] - PRIO_RANK[b.prio]) || (a.due || '9999').localeCompare(b.due || '9999'));
  return [head('할 일', '통화·카톡·메일에서 Rappo 가 찾은 일과 직접 적은 일 — 메인 맥의 할 일.md 에 바로 저장돼요'),
    card(null, null, null, form,
      h('div', { cls: 'seg', style: 'margin-bottom:10px' }, views.map(([k, t]) => h('button', { cls: taskView === k ? 'on' : '', onclick: () => { taskView = k; render(); } }, t))),
      h('div', { cls: 'list' }, list.length ? list.map((t) => taskRow(t, false)) : [empty('없어요')]))];
}

// ---------- 🗂 PARA ----------
const ST_PILL = { '진행 중': 'blue', '시작 전': 'amber', '시작 안 함': '', '완료': 'green', '중단': 'red', '메모용': '' };
const vnote = (it) => () => openNote('vault:' + it.path);
// ---------- 대화 AI 요약 (작은 창) ----------
async function summaryPop(anchor, path, title) {
  document.querySelector('.pop')?.remove();
  const body = h('div', { cls: 'bubble pending' }, '로컬 AI 가 최근 대화를 요약하는 중…');
  const pop = h('div', { cls: 'pop sumpop', onclick: (e) => e.stopPropagation() }, h('div', { cls: 'pop-t' }, icon('spark', 12), title || '최근 대화 요약'), body,
    h('div', { cls: 'pop-foot' }, h('span', { style: 'flex:1' }), h('button', { cls: 'btn sm', onclick: () => openNote(path) }, '노트 열기')));
  document.body.append(pop);
  const r = anchor.getBoundingClientRect();
  pop.style.left = Math.max(8, Math.min(r.left - 200, innerWidth - 340)) + 'px';
  pop.style.top = (r.bottom + 6 + 220 > innerHeight ? Math.max(8, r.top - 230) : r.bottom + 6) + 'px';
  const off = (e) => { if (!pop.contains(e.target)) { pop.remove(); document.removeEventListener('mousedown', off, true); } };
  setTimeout(() => document.addEventListener('mousedown', off, true), 0);
  try { const s2 = await api('/api/convsum', { method: 'POST', body: { path } }); body.className = 'sumtext'; body.replaceChildren(...s2.summary.split('\n').filter((l) => l.trim()).map((l) => h('div', {}, l.replace(/^[-•]\s*/, '')))); }
  catch (x) { body.className = 'm'; body.textContent = x.message; }
}
const sumBtn = (path, title) => h('button', { cls: 'icon-btn sumbtn', title: 'AI 로 최근 대화 요약', 'aria-label': 'AI 요약', onclick: (e) => { e.stopPropagation(); summaryPop(e.currentTarget, path, title); } }, icon('spark', 12));

// ---------- 결제 한 건: 분류 · 메모 (플러그인과 같은 자리에 저장) ----------
const SPEND_CATS = ['생활', '의료', '사치', '여가', '사교', '기타'];
let spendCats = null;
function spendPop(anchor, r, after) {
  const CATS = [...new Set([...(spendCats || SPEND_CATS), r.cat].filter(Boolean))];
  document.querySelector('.pop')?.remove();
  let cat = r.cat || '기타';
  const cats = h('div', { cls: 'catpick' });
  const drawCats = () => cats.replaceChildren(...CATS.map((c) => h('button', { cls: 'catb' + (c === cat ? ' on' : ''), style: `--c:${CAT_COL[c] || '#8a8a93'}`, onclick: () => { cat = c; drawCats(); } }, h('span', { cls: 'dot', style: `background:var(--c)` }), c)));
  drawCats();
  const all = h('input', { type: 'checkbox' });
  const pm = h('input', { placeholder: '결제 메모 (예: 아이 선물)', value: r.payMemo || '' });
  const sm = h('input', { placeholder: `가게 메모 (예: 동네 빵집)`, value: r.shopMemo || '' });
  const pop = h('div', { cls: 'pop', onclick: (e) => e.stopPropagation() },
    h('div', { cls: 'pop-t' }, icon('card', 12), `${r.merchant} · ${won(r.amount)}`), h('div', { cls: 'm' }, '분류'), cats,
    h('label', { cls: 'fld chk', style: 'align-self:flex-start;padding:0' }, all, h('span', {}, '이 가게 결제 모두 이 분류로')), field('결제 메모', pm), field('가게 메모', sm),
    h('div', { cls: 'pop-foot' }, h('span', { cls: 'm' }, '메인 맥에 저장 · 옵시디언 소비 대시보드와 같이 써요'), h('span', { style: 'flex:1' }),
      h('button', { cls: 'btn sm', onclick: () => close() }, '취소'),
      h('button', { cls: 'btn sm pri', onclick: async () => {
        try { await api('/api/spend/edit', { method: 'POST', body: { payKey: r.payKey, merchant: r.merchant, cat, allShop: all.checked, payMemo: pm.value, shopMemo: sm.value } }); toast('저장했어요'); close(); after ? after() : render(); }
        catch (x) { toast(x.message); }
      } }, '저장')));
  const close = () => { pop.remove(); document.removeEventListener('mousedown', off, true); };
  const off = (e) => { if (!pop.contains(e.target)) close(); };
  document.body.append(pop);
  const b = anchor.getBoundingClientRect();
  pop.style.left = Math.max(8, Math.min(b.left, innerWidth - 310)) + 'px';
  pop.style.top = (b.bottom + 6 + pop.offsetHeight > innerHeight ? Math.max(8, b.top - pop.offsetHeight - 6) : b.bottom + 6) + 'px';
  setTimeout(() => document.addEventListener('mousedown', off, true), 0);
}
const shopName = (r) => (r.shopMemo ? `${r.merchant}(${r.shopMemo})` : r.merchant) || '결제';

// ---------- 고르는 상자: 안드로이드 앱에서는 라포가 직접 그린 목록으로 ----------
// 펼친 폰 같은 넓은 화면의 WebView 는 기본 목록에서 눌러도 고른 값이 화면에 전해지지 않는다 (상태를 바꿔도 그대로)
/** 누른 곳이 고르는 상자(또는 그 이름표)면 그 상자 */
function selectOf(el) {
  const s = el.closest && (el.closest('select') || (el.closest('label') || {}).control);
  return s && s.tagName === 'SELECT' && !s.disabled && !s.multiple ? s : null;
}
function selectMenu(sel) {
  document.querySelector('.pop.selm')?.remove();
  const close = () => { pop.remove(); window.removeEventListener('resize', place); window.removeEventListener('mousedown', outside, true); document.removeEventListener('keydown', esc, true); };
  const outside = (e) => { if (pop.contains(e.target)) e.stopPropagation(); else { if (selectOf(e.target) === sel) e.stopPropagation(); e.preventDefault(); close(); } };
  const esc = (e) => { if (e.key === 'Escape') { e.stopPropagation(); close(); } };
  const pick = (o) => { close(); if (o.value === sel.value) return; sel.value = o.value; sel.dispatchEvent(new Event('input', { bubbles: true })); sel.dispatchEvent(new Event('change', { bubbles: true })); };
  const pop = h('div', { cls: 'pop selm', role: 'listbox', onclick: (e) => e.stopPropagation() }, [...sel.options].map((o) =>
    h('button', { type: 'button', role: 'option', cls: 'selm-it' + (o.selected ? ' on' : ''), 'aria-selected': String(o.selected), onclick: () => pick(o) }, h('span', {}, o.textContent), o.selected ? icon('check', 14) : null)));
  pop.closePop = close;
  const place = () => {                                   // 키보드가 내려가며 창이 움직여도 상자에 붙어 있게
    const r = sel.getBoundingClientRect();
    pop.style.minWidth = Math.max(150, r.width) + 'px';
    pop.style.left = Math.max(8, Math.min(r.left, window.innerWidth - pop.offsetWidth - 8)) + 'px';
    pop.style.top = (r.bottom + 6 + pop.offsetHeight > window.innerHeight ? Math.max(8, r.top - pop.offsetHeight - 6) : r.bottom + 6) + 'px';
  };
  document.activeElement?.blur?.();                       // 글 쓰던 칸의 키보드는 내린다
  document.body.append(pop);
  place();
  window.addEventListener('resize', place);
  setTimeout(() => { if (pop.isConnected) { window.addEventListener('mousedown', outside, true); document.addEventListener('keydown', esc, true); } }, 0);
}
if (IN_APP) {
  document.addEventListener('mousedown', (e) => { const sel = selectOf(e.target); if (sel) { e.preventDefault(); selectMenu(sel); } });
  document.addEventListener('click', (e) => { if (selectOf(e.target)) e.preventDefault(); }, true);      // 이름표를 눌러 기본 목록이 열리는 것도 막기
}

// ---------- 창 (폼) ----------
function formModal(title, body, buttons, headActs) {
  const close = () => { bg.remove(); document.removeEventListener('keydown', esc); };
  const esc = (e) => { if (e.key === 'Escape') close(); };
  const bg = h('div', { cls: 'pal-bg', onclick: (e) => { if (e.target === bg) close(); } },
    h('div', { cls: 'pal form' }, h('div', { cls: 'pal-title' }, title, h('span', { style: 'margin-left:auto' }), ...(headActs ? headActs(() => close()) : []),
      h('button', { cls: 'icon-btn', onclick: () => close(), 'aria-label': '닫기' }, icon('x', 14))),
      h('div', { cls: 'form-body' }, body), h('div', { cls: 'form-foot' }, ...buttons(close))));
  document.addEventListener('keydown', esc);
  document.body.append(bg);
  setTimeout(() => bg.querySelector('input,textarea,select')?.focus(), 30);
  return close;
}
const field = (label, el) => h('label', { cls: 'fld' }, h('span', {}, label), el);

// ---------- 노트 · 프로젝트 · 영역 편집 (라포 홈 등에서 ✎) ----------
// 이름 바꾸기(볼트 안 [[링크]]도 함께) · 상태 · 마감 · 영역 · 프로젝트 · 누구와 · 지우기
async function editItemModal(it, kind, row) {
  kind = kind || (it.type === 'project' ? 'project' : it.type === 'area' ? 'area' : it.type === 'resource' ? 'resource' : 'note');
  const names = namesQuick([['dl-ed-areas', 'areas'], ['dl-ed-projects', 'projects']]);
  const KIND = { note: '노트', project: '프로젝트', area: '영역', resource: '리소스' };
  const opts = kind === 'note' ? ['메모용', '시작 전', '진행 중', '완료', '중단'] : kind === 'project' ? ['시작 안 함', '진행 중', '완료', '중단'] : kind === 'resource' ? ['자원', '아카이브'] : ['영역', '아카이브'];
  const flat = kind === 'area' || kind === 'resource';      // 영역·리소스: 이름 · 상태만
  const cur = it.status || opts[0];
  const name = h('input', { value: it.name });
  const st = h('select', {}, [...new Set([cur, ...opts])].map((o) => h('option', { value: o, selected: o === cur }, o)));
  const dl = (id, xs) => h('datalist', { id }, xs.map((x) => h('option', { value: x })));
  const area = !flat ? h('input', { placeholder: '영역 (쉼표로 여러 개)', list: 'dl-ed-areas', value: (it.areas || []).join(', ') }) : null;
  const proj = kind === 'note' ? h('input', { placeholder: '프로젝트 (쉼표로 여러 개)', list: 'dl-ed-projects', value: (it.projects || []).join(', ') }) : null;
  const end = !flat ? h('input', { type: 'date', value: it.end || '' }) : null;
  const whoBox = !flat ? whoInput((it.with || []).join(', ')) : null;
  const err = h('div', { cls: 'err' });
  const list = (el) => (el ? el.value.split(',').map((x) => x.trim()).filter(Boolean) : []);
  const save = async (close) => {
    err.textContent = '';
    const nm = name.value.trim();
    if (!nm) { err.textContent = '이름을 적어 주세요'; return; }
    // 바뀐 것만 (없던 속성을 빈 값으로 만들지 않게)
    const same = (a, b) => JSON.stringify(a || []) === JSON.stringify(b || []);
    const set = {};
    if (st.value !== cur) set.status = st.value;
    if (end && end.value !== (it.end || '')) set.end = end.value;
    if (area && !same(list(area), it.areas)) set.area = list(area);
    if (proj && !same(list(proj), it.projects)) set.project = list(proj);
    if (whoBox && !same(list(whoBox.input), it.with)) set.with = list(whoBox.input);
    close();
    if (nm === it.name && !Object.keys(set).length) return;
    // 화면에 바로: 이 항목의 이름·상태를 지금 보이는 곳에서 바꿔 둔다 (저장은 뒤에서)
    if (row && row.isConnected) {
      for (const el of row.querySelectorAll('*')) {
        if (el.children.length) continue;
        if (nm !== it.name && el.textContent === it.name) el.textContent = nm;
        else if (set.status && el.textContent === cur) el.textContent = set.status;
      }
      row.classList.add('saving');
    }
    saveBg(async () => {
      let path = 'vault:' + it.path;
      if (nm !== it.name) { const r = await api('/api/note/rename', { method: 'POST', body: { path, name: nm } }); path = r.path; }
      if (Object.keys(set).length) await api('/api/note/props', { method: 'POST', body: { path, set } });
    }, '저장됨');
  };
  const del = async (close) => {
    if (!window.confirm(`'${it.name}' ${KIND[kind]}을(를) 지울까요? 볼트의 .trash 로 옮겨져서 옵시디언에서 되살릴 수 있어요.`)) return;
    try { await api('/api/note/delete', { method: 'POST', body: { path: 'vault:' + it.path } }); close(); toast('지웠어요 (.trash)'); render(); } catch (x) { err.textContent = x.message; }
  };
  const body = [field('이름', name),
    h('div', { cls: 'fld-row' }, field('상태', st), end ? field('마감', end) : null),
    area || proj ? h('div', { cls: 'fld-row' }, area ? field('영역', area) : null, proj ? field('프로젝트', proj) : null) : null,
    whoBox ? field('누구와', whoBox.el) : null,
    flat ? h('div', { cls: 'm' }, '아카이브로 바꾸면 PARA Auto Mover 가 4. Archive 로 옮겨요.') : null,
    h('div', { cls: 'm' }, '이름을 바꾸면 볼트 안의 [[링크]]도 함께 고쳐요.'),
    dl('dl-ed-areas', names.areas), dl('dl-ed-projects', names.projects), err];
  formModal(`${KIND[kind]} 편집`, body, (close) => [
    h('button', { cls: 'btn ghost danger', onclick: () => del(close) }, icon('trash', 13), '지우기'),
    h('span', { style: 'flex:1' }),
    h('button', { cls: 'btn', onclick: () => { close(); openNote('vault:' + it.path); } }, '노트 열기'),
    h('button', { cls: 'btn pri', onclick: () => save(close) }, '저장')]);
}
const editBtn = (it, kind) => h('button', { cls: 'icon-btn row-edit', title: '편집 (이름 · 상태 · 속성 · 지우기)', 'aria-label': '편집',
  onclick: (e) => { e.stopPropagation(); editItemModal(it, kind, e.currentTarget.parentElement); } }, icon('pen', 13));

// ---------- 끌어다 놓기 (PARA) ----------
let dragItem = null;
function draggable(el, it) {
  el.setAttribute('draggable', 'true');
  el.addEventListener('dragstart', (e) => { dragItem = it; e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', it.name); el.classList.add('dragging'); document.body.classList.add('is-dragging'); });
  el.addEventListener('dragend', () => { dragItem = null; el.classList.remove('dragging'); document.body.classList.remove('is-dragging'); document.querySelectorAll('.drop-over').forEach((x) => x.classList.remove('drop-over')); });
  return el;
}
function dropZone(el, accept, onDrop) {
  el.addEventListener('dragover', (e) => { if (dragItem && accept(dragItem)) { e.preventDefault(); el.classList.add('drop-over'); } });
  el.addEventListener('dragleave', (e) => { if (!el.contains(e.relatedTarget)) el.classList.remove('drop-over'); });
  el.addEventListener('drop', async (e) => {
    e.preventDefault(); el.classList.remove('drop-over');
    const it = dragItem; dragItem = null;
    if (!it || !accept(it)) return;
    try { await onDrop(it); render(); } catch (x) { toast(x.message); }
  });
  return el;
}
const setProps = (it, body, msg) => api('/api/note/props', { method: 'POST', body: { path: 'vault:' + it.path, ...body } }).then(() => toast(msg));

// 새 노트 · 프로젝트 · 영역 (메인 맥 볼트에 바로 — _Templates 서식 그대로)
async function newItemModal(kind, status, pre) {
  pre = pre || {};
  const names = namesQuick([['dl-areas', 'areas'], ['dl-projects', 'projects']]);
  const LABEL = { note: pre.task ? '새 할 일' : '새 노트', project: '새 프로젝트', area: '새 영역' };
  const opts = kind === 'note' ? ['시작 전', '진행 중', '메모용', '완료'] : kind === 'project' ? ['시작 안 함', '진행 중'] : [];
  const name = h('input', { placeholder: `이름 (비워 두면 「${LABEL[kind]} 날짜 시각」)` });
  const st = opts.length ? h('select', {}, opts.map((o) => h('option', { value: o, selected: o === (status || opts[0]) }, o))) : null;
  const dl = (id, xs) => h('datalist', { id }, xs.map((x) => h('option', { value: x })));
  const area = kind !== 'area' ? h('input', { placeholder: '영역 (쉼표로 여러 개)', list: 'dl-areas', value: (pre.area || []).join(', ') }) : null;
  const proj = kind === 'note' ? h('input', { placeholder: '프로젝트', list: 'dl-projects', value: (pre.project || []).join(', ') }) : null;
  const end = kind !== 'area' ? h('input', { type: 'date' }) : null;
  const body = h('textarea', { rows: 6, placeholder: '내용 (마크다운, 비워 둬도 돼요)' });
  body.value = pre.body || '';
  const whoBox = kind !== 'area' ? whoInput((pre.with || []).join(', ')) : null;
  const err = h('div', { cls: 'err' });
  const nowName = () => { const d = new Date(); return `${LABEL[kind]} ${today()} ${pad(d.getHours())}${pad(d.getMinutes())}`; };
  const create = async () => {
    const auto = !name.value.trim();
    const nm = name.value.trim() || nowName();
    return api('/api/note/new', { method: 'POST', body: { kind, name: nm, status: st ? st.value : '', end: end ? end.value : '',
      area: area ? area.value.split(',').map((x) => x.trim()).filter(Boolean) : [], project: proj && proj.value.trim() ? [proj.value.trim()] : [], body: body.value,
      with: whoBox ? whoBox.input.value.split(',').map((x) => x.trim()).filter(Boolean) : [], auto, task: !!pre.task } });
  };
  // 버튼은 '만들기' 하나(빠르게 만들고 그대로). 길게 쓰려면 아래 '편집기로 열기 · 새 창으로 열기'
  let closeRef = () => {};
  const run = async (mode) => {
    err.textContent = '';
    const w = mode === 'window' && !IN_APP ? window.open('about:blank', '_blank') : null;   // 창은 누르는 순간 열어야 막히지 않음
    try {
      const r = await create();
      closeRef();
      if (mode === 'window') {
        const url = `${location.origin}/#note=${encodeURIComponent(r.path)}&new=1`;
        if (w) { w.location.href = url; toast('만들었어요 — 새 창에서 이어 써요'); } else { cache.focusEnd = true; openNote(r.path); }
      } else if (mode === 'open') { cache.focusEnd = true; openNote(r.path); }
      else { toast(pre.task ? '할 일을 더했어요' : '메인 맥 볼트에 만들었어요'); render(); }
    } catch (x) { if (w) w.close(); err.textContent = x.message; }
  };
  closeRef = formModal(LABEL[kind], [name, h('div', { cls: 'fld-row' }, st ? field('상태', st) : null, end ? field('마감', end) : null),
    area || proj ? h('div', { cls: 'fld-row' }, area ? field('영역', area) : null, proj ? field('프로젝트', proj) : null) : null,
    whoBox ? field('누구와', whoBox.el) : null, kind === 'note' ? field('내용', body) : null, err,
    dl('dl-areas', names.areas), dl('dl-projects', names.projects),
    h('div', { cls: 'm' }, pre.task ? '할 일 목록에 넣고, 0. Inbox 에 할 일 노트도 함께 만들어요 — 영역·프로젝트를 정하면 PARA Auto Mover 가 옮겨 줘요.' : kind === 'note' ? '0. Inbox 에 만들어요 — 영역·프로젝트를 정하면 PARA Auto Mover 가 옮겨 줘요.' : `${kind === 'project' ? '1. Projects' : '2. Areas'}/이름/ 에 만들어요.`),
  ],
  (close) => [h('button', { cls: 'btn', onclick: close }, '취소'), h('button', { cls: 'btn pri', onclick: () => run('stay') }, '만들기', h('kbd', {}, '⌘↵'))],
  () => headOpenBtns(run));
  // ⌘↵ 로 만들기
  setTimeout(() => document.querySelector('.pal.form')?.addEventListener('keydown', (e) => { if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') { e.preventDefault(); run('stay'); } }), 0);
}

// 새로 만들기 창 오른쪽 위: 편집 열기 · 새창 열기 (만들고 바로 노션식 편집기로)
const headOpenBtns = (run) => [
  h('button', { cls: 'btn sm', title: '만들고 이 창에서 편집기로', onclick: () => run('open') }, icon('pen', 12), '편집 열기'),
  IN_APP ? null : h('button', { cls: 'btn sm', title: '만들고 새 창에서 편집기로', onclick: () => run('window') }, icon('external', 12), '새창 열기')];

// 새 할 일 (라포 홈 + 할 일 · N) — 새 노트와 같은 형식, 할 일 노트도 함께 만들어짐
async function newTaskModal(pre) {
  pre = pre || {};
  const text = h('input', { placeholder: '할 일 (예: 견적서 수정본 메일로 보내기) — 편집 열기 · 새창 열기는 비워 둬도 돼요', value: pre.text || '' });
  const prio = h('select', {}, ['높음', '보통', '낮음'].map((p) => h('option', { value: p, selected: p === '보통' }, p)));
  const due = h('input', { type: 'date', value: pre.due || '' });
  const whoBox = whoInput(pre.who || '');
  const ctx = h('input', { placeholder: '메모 (무슨 일 때문인지 한 줄)', value: pre.ctx || '' });
  const err = h('div', { cls: 'err' });
  let closeRef = () => {};
  const run = async (mode) => {
    err.textContent = '';
    if (!text.value.trim()) {
      if (mode === 'stay') { err.textContent = '할 일을 적어 주세요 — 비워 두고 쓰려면 오른쪽 위 편집 열기 · 새창 열기'; text.focus(); return; }
      const d = new Date(); text.value = `새 할 일 ${today()} ${pad(d.getHours())}${pad(d.getMinutes())}`;   // 이름 없이 바로 열기
    }
    const w = mode === 'window' && !IN_APP ? window.open('about:blank', '_blank') : null;
    try {
      const t = await api('/api/tasks', { method: 'POST', body: { text: text.value, prio: prio.value, due: due.value, who: whoBox.input.value, ctx: ctx.value } });
      closeRef();
      if (mode === 'stay') { toast('할 일을 더했어요'); render(); return; }
      const r = await api(`/api/tasks/${t.key}/note`, { method: 'POST', body: {} });
      if (mode === 'window') { const url = `${location.origin}/#note=${encodeURIComponent(r.path)}&new=1`; if (w) { w.location.href = url; toast('만들었어요 — 새 창에서 이어 써요'); } else { cache.focusEnd = true; openNote(r.path); } }
      else { cache.focusEnd = true; openNote(r.path); }
    } catch (x) { if (w) w.close(); err.textContent = x.message; }
  };
  closeRef = formModal('새 할 일', [text, h('div', { cls: 'fld-row' }, field('우선순위', prio), field('마감', due)), field('누구와', whoBox.el), field('메모', ctx), err,
      h('div', { cls: 'm' }, '할 일 목록(할 일.md)에 넣고, 0. Inbox 에 할 일 노트도 함께 만들어요.')],
    (close) => [h('button', { cls: 'btn', onclick: close }, '취소'), h('button', { cls: 'btn pri', onclick: () => run('stay') }, '만들기', h('kbd', {}, '⌘↵'))],
    () => headOpenBtns(run));
  setTimeout(() => {
    document.querySelector('.pal.form')?.addEventListener('keydown', (e) => { if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') { e.preventDefault(); run('stay'); } });
    text.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.isComposing && !e.metaKey) { e.preventDefault(); run('stay'); } });
  }, 0);
}

// 목록 창 (숫자 칸 · 전체 보기)
function listModal(title, groups) {
  const close = () => bg.remove();
  const bg = h('div', { cls: 'pal-bg', onclick: (e) => { if (e.target === bg) close(); } },
    h('div', { cls: 'pal' }, h('div', { cls: 'pal-title' }, title, h('button', { cls: 'icon-btn', style: 'margin-left:auto', onclick: close, 'aria-label': '닫기' }, icon('x', 14))),
      h('div', { cls: 'pal-list' }, groups.flatMap(([g, xs]) => [h('div', { cls: 'pal-g' }, `${g} · ${xs.length}`),
        ...(xs.length ? xs.map((x) => h('div', { cls: 'pal-it', onclick: () => { close(); openNote('vault:' + x.path); } },
          tile(x.type === 'project' ? 'flag' : x.type === 'area' ? 'layers' : x.type === 'resource' ? 'book' : 'pen', 'c-gray'),
          h('span', { cls: 't' }, x.name, h('span', { cls: 'sub' }, x.meta || [...(x.projects || []), ...(x.areas || [])].join(' · '))),
          x.end && x.status !== '완료' ? dday(x.end) : x.status ? h('span', { cls: 'pill ' + (ST_PILL[x.status] || '') }, x.status) : null)) : [empty('없어요')])]))));
  document.body.append(bg);
  const esc = (e) => { if (e.key === 'Escape') { close(); document.removeEventListener('keydown', esc); } };
  document.addEventListener('keydown', esc);
}
const agoDate = (d) => (d ? ago(d) : '');
let boardQ = '';
async function paraPage() {
  // 옵시디언 PARA 대시보드와 같은 순서: 숫자 칸 → 할 일 보드 | 최근 추가 · 마감 일정 · 체크리스트 → 진행 중 프로젝트 → 영역 · 리소스 · 아카이브
  const P = await api('/api/para');
  const c = P.counts, urgent = c.overdue + c.soon7;
  const kpis = h('div', { cls: 'grid g5' },
    kpi('pen', '해야 할 노트', c.todos, `진행 중 ${c.todoDoing}개 · 시작 전 ${c.todoWait}개`, 'amber', () => listModal('해야 할 노트', [['진행 중', P.board['진행 중']], ['시작 전', P.board['시작 전']]])),
    kpi('flag', '진행 중 프로젝트', c.doing, '지금 진행 중', 'blue', () => listModal('진행 중 프로젝트', [['진행 중', P.doing]])),
    kpi('clock', '마감 임박', urgent, `지남 ${c.overdue}개 · 7일 내 ${c.soon7}개`, c.overdue ? 'red' : urgent ? 'amber' : 'green', () => listModal('마감 임박', [['마감 지남', P.overdue], ['14일 안 마감', P.upcoming]])),
    kpi('pause', '대기 중 프로젝트', c.backlog, '시작 안 함', 'violet', () => listModal('대기 중 프로젝트', [['대기 중 (시작 안 함)', P.backlog]])),
    kpi('inbox', 'Inbox 정리', c.inbox, '분류가 필요한 노트', c.inbox ? 'green' : '', () => listModal('Inbox 정리', [['0. Inbox', P.inbox]])));

  // 할 일 보드 (시작 전 · 진행 중 · 완료 최근 2주) + 보드 안 찾기
  const tcard = (n) => draggable(h('div', { cls: 'tcard', onclick: vnote(n) }, h('div', { cls: 'a' }, n.name),
    h('div', { cls: 'b' }, n.end && n.status !== '완료' ? dday(n.end) : null, ...n.projects.map((x) => h('span', { cls: 'pill violet' }, x)), ...n.areas.map((x) => h('span', { cls: 'pill' }, x)))), { ...n, type: 'note' });
  const cols = h('div', { cls: 'board b3' });
  const drawBoard = () => {
    const q = boardQ.trim().toLowerCase();
    const hay = (n) => [n.name, ...n.projects, ...n.areas].join(' ').toLowerCase();
    cols.replaceChildren(...[['시작 전', ''], ['진행 중', ''], ['완료', '최근 2주']].map(([st, hint]) => {
      const xs = P.board[st].filter((n) => !q || hay(n).includes(q));
      return dropZone(h('div', { cls: 'col' }, h('div', { cls: 'col-h' }, h('span', { cls: 'pill ' + ST_PILL[st] }, st), h('span', { cls: 'cnt' }, xs.length), hint && !q ? h('span', { cls: 'm' }, hint) : null,
          h('button', { cls: 'icon-btn col-add', title: `'${st}' 노트 만들기`, 'aria-label': `'${st}' 노트 만들기`, onclick: () => newItemModal('note', st) }, icon('plus', 13))),
        xs.length ? xs.map(tcard) : empty('여기로 끌어다 놓을 수 있어요')),
        (it) => it.type === 'note' && it.status !== st, (it) => setProps(it, { status: st }, `${it.name} → ${st}`));
    }));
  };
  drawBoard();
  const bq = h('input', { cls: 'mini-search', placeholder: '노트·프로젝트·영역 검색', value: boardQ, oninput: (e) => { boardQ = e.target.value; drawBoard(); } });
  const board = h('div', { cls: 'card' }, h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, '할 일 보드'), h('span', { style: 'margin-left:auto' }, bq)), cols);

  const recent = card('최근 추가', null, null, h('div', { cls: 'list' }, P.recent.map((x) => draggable(h('div', { cls: 'row click', onclick: vnote(x) },
    h('span', { cls: 'pill ' + (x.type === 'project' ? 'violet' : ST_PILL[x.status] || '') }, x.type === 'project' ? '프로젝트' : x.status || '노트'),
    h('span', { cls: 't' }, x.name), h('span', { cls: 'm' }, agoDate(x.created))), x))));
  const dlRow = (x) => h('div', { cls: 'row click', onclick: vnote(x) }, dday(x.end), h('span', { cls: 't' }, x.name), h('span', { cls: 'm' }, x.end.slice(5).replace('-', '/')));
  const deadlines = card('마감 일정', P.overdue.length + P.upcoming.length, null, h('div', { cls: 'list' },
    !P.overdue.length && !P.upcoming.length ? [empty('2주 안에 마감이 없어요')] : [
      P.overdue.length ? h('div', { cls: 'sublabel over' }, '지난 마감') : null, ...P.overdue.map(dlRow),
      P.upcoming.length ? h('div', { cls: 'sublabel' }, '다가오는 마감') : null, ...P.upcoming.map(dlRow)]));
  const checklist = card('체크리스트', P.checklist.reduce((a, g) => a + g.tasks.length, 0), null, P.checklist.length
    ? h('div', { cls: 'list' }, P.checklist.flatMap((g) => [h('div', { cls: 'sublabel click', onclick: () => openNote('vault:' + g.path) }, g.name),
        ...g.tasks.map((t) => h('div', { cls: 'row' }, h('span', { cls: 'mdcb' }), h('span', { cls: 't' }, t)))]))
    : h('div', { cls: 'empty' }, '보고 싶은 체크리스트만 모아 볼 수 있어요. 노트 속성에 dashboard: true 를 넣거나, 할 일 줄 끝에 #대시보드 를 붙이세요.'));

  const projCard = (p) => dropZone(draggable(h('div', { cls: 'card proj', onclick: vnote(p) },
    h('div', { style: 'display:flex;justify-content:space-between;gap:8px;align-items:center' }, h('div', { cls: 'pn' }, p.name), p.end ? dday(p.end) : null),
    h('div', { cls: 'chips' }, p.areas.map((a) => h('span', { cls: 'pill' }, a)), h('span', { cls: 'pill blue' }, `노트 ${p.noteCount}`), p.openTasks ? h('span', { cls: 'pill amber' }, `할 일 ${p.openTasks}`) : null),
    h('div', {}, h('div', { style: 'display:flex;justify-content:space-between;font-size:12px;color:var(--mu);margin-bottom:4px' },
      h('span', {}, '진척'), h('span', {}, p.progress === null ? '—' : `${p.progress}%`)), h('div', { cls: 'bar' }, h('i', { style: `width:${p.progress || 0}%` }))),
    p.nextTodo ? h('div', { cls: 'nx' }, `다음 → ${p.nextTodo}`) : null), { ...p, type: 'project' }),
    (it) => it.type === 'note' && !(it.projects || []).includes(p.name), (it) => setProps(it, { project: p.name }, `${it.name} → 프로젝트 ${p.name}`));

  const KIND = { project: '프로젝트', area: '영역', resource: '리소스', archive: '아카이브' };
  // 영역 · 리소스 · 아카이브 · 진행 중 프로젝트 칸으로 끌어다 놓기 = 종류 바꾸기 (PARA 대시보드와 같은 규칙, 묻고 나서)
  const paraCat = (x) => (String(x.path || '').startsWith('4. Archive/') || x.type === 'archive' ? 'archive' : ['project', 'area', 'resource'].includes(x.type) ? x.type : null);
  const moveCat = (it, target) => {
    const NAME = { project: '진행 중 프로젝트', area: '영역', resource: '리소스', archive: '아카이브' };
    const from = NAME[paraCat(it)] || '노트';
    const choices = target === 'archive' && it.type === 'project'
      ? [[{ status: '완료' }, '완료로 보관'], [{ status: '중단' }, '중단으로 보관']]
      : [[target === 'project' ? { type: 'project', status: '진행 중' } : target === 'area' ? { type: 'area', status: '영역' } : target === 'resource' ? { type: 'resource', status: '자원' }
          : it.type === 'area' ? { status: '아카이브' } : { type: 'archive', status: '아카이브' }, `${NAME[target]}로 옮기기`]];
    formModal(`${it.name} — ${NAME[target]}로 옮길까요?`, [h('div', { cls: 'm' }, `${from} → ${NAME[target]}. 저장하면 PARA Auto Mover 가 몇 초 뒤 폴더도 옮겨요.`)],
      (close) => [h('button', { cls: 'btn', onclick: close }, '취소'), ...choices.map(([patch, label], i) => h('button', { cls: 'btn' + (i === choices.length - 1 ? ' pri' : ''), onclick: async () => {
        try { await api('/api/note/props', { method: 'POST', body: { path: 'vault:' + it.path, set: patch } }); close(); toast(`${it.name} → ${NAME[target]}`); render(); } catch (x) { toast(x.message); }
      } }, label))]);
  };
  const sectionDrop = (el, target) => dropZone(el, (x) => { const c = paraCat(x); return !!c && c !== target; }, (x) => moveCat(x, target));
  const tileGrid = (title, list, meta, droppable, target) => {
    const TOP = 8;
    const all = () => listModal(`${title} 전체 (최근 입력 순)`, [[title, list.map((x) => ({ ...x, meta: meta(x) }))]]);
    return sectionDrop(h('div', { cls: 'card mt' }, h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, title), h('span', { cls: 'cnt' }, list.length), h('span', { cls: 'm' }, '최근 입력 순 · 여기로 끌어다 놓으면 ' + title + '(으)로'),
        list.length ? h('a', { cls: 'more', onclick: all }, '전체 보기') : null),
      list.length ? h('div', { cls: 'tiles' }, ...list.slice(0, TOP).map((x) => {
          const t = draggable(h('div', { cls: 'card area', onclick: vnote(x) }, h('div', { cls: 'an' }, x.name),
            h('div', { cls: 'as' }, meta(x)), x.lastInput ? h('div', { cls: 'as faint' }, `최근 입력 ${agoDate(x.lastInput)}`) : null), x);
          return droppable ? dropZone(t, (it) => ['note', 'project', 'resource'].includes(it.type) && it.path !== x.path && !(it.areas || []).includes(x.name),
            (it) => setProps(it, { area: x.name }, `${it.name} → ${title} ${x.name}`)) : t;
        }),
        list.length > TOP ? h('div', { cls: 'card area more-tile', onclick: all }, `+ ${list.length - TOP}개 더 보기`) : null) : empty('없음 · 여기로 끌어다 놓을 수 있어요')), target);
  };
  return [head('PARA 대시보드', '오늘 할 일과 진행 상황 · 카드를 끌어다 상태·프로젝트·영역을 바꿀 수 있어요',
      h('button', { cls: 'btn pri', onclick: () => newItemModal('note') }, icon('plus', 14), '새 노트'),
      h('button', { cls: 'btn', onclick: () => newItemModal('project') }, icon('flag', 14), '새 프로젝트'),
      h('button', { cls: 'btn', onclick: () => newItemModal('area') }, icon('layers', 14), '새 영역')), kpis,
    h('div', { cls: 'grid g21 mt' }, board, h('div', { cls: 'stack' }, recent, deadlines, checklist)),
    sectionDrop(h('div', { cls: 'proj-sec' }, h('div', { cls: 'card-h', style: 'margin-top:22px' }, h('span', { cls: 'card-t' }, '진행 중 프로젝트'), h('span', { cls: 'cnt' }, P.doing.length), h('span', { cls: 'm' }, '대기 프로젝트·아카이브를 여기로 끌어 놓으면 진행 중으로')),
      P.doing.length ? h('div', { cls: 'grid g3' }, P.doing.map(projCard)) : card(null, null, null, empty('진행 중인 프로젝트가 없어요'))), 'project'),
    tileGrid('영역', P.areas, (a) => `프로젝트 ${a.active || 0} · 노트 ${a.noteCount || 0}`, true, 'area'),
    tileGrid('리소스', P.resources, (r) => `노트 ${r.noteCount || 0}`, true, 'resource'),
    tileGrid('아카이브', P.archives, (r) => [KIND[r.type] || '', r.type === 'project' ? r.status : '', `노트 ${r.noteCount || 0}`].filter(Boolean).join(' · '), false, 'archive')];
}

// ---------- 👥 연락 ----------
// 전체 보기 창: 위에 찾기, 아래 긴 목록. items 는 배열이나 (서버에서 받아 올) 함수. 줄을 누르면 창은 닫힘 (버튼은 그대로)
function fullList(title, items, row, text) {
  const esc = (e) => { if (e.key === 'Escape') close(); };
  const close = () => { bg.remove(); document.removeEventListener('keydown', esc); };
  const box = h('div', { cls: 'pal-list full-list', onclick: (e) => { if (!e.target.closest('button') && e.target.closest('.click')) close(); } }, h('div', { cls: 'empty' }, '불러오는 중…'));
  const cnt = h('span', { cls: 'cnt' }, '');
  let all = [];
  const draw = (qv) => {
    const k = (qv || '').toLowerCase();
    const xs = k ? all.filter((x) => text(x).toLowerCase().includes(k)) : all;
    cnt.textContent = k ? `${xs.length} / ${all.length}` : String(all.length);
    box.replaceChildren(...(xs.length ? xs.map(row) : [empty(k ? '찾는 것이 없어요' : '없어요')]));
  };
  const inp = h('input', { cls: 'pal-in', placeholder: `${title}에서 찾기`, oninput: (e) => draw(e.target.value.trim()) });
  const bg = h('div', { cls: 'pal-bg', onclick: (e) => { if (e.target === bg) close(); } },
    h('div', { cls: 'pal' }, h('div', { cls: 'pal-title' }, title, cnt, h('button', { cls: 'icon-btn', style: 'margin-left:auto', onclick: close, 'aria-label': '닫기' }, icon('x', 14))), inp, box));
  document.body.append(bg);
  document.addEventListener('keydown', esc);
  inp.focus();
  Promise.resolve(typeof items === 'function' ? items() : items).then((xs) => { all = xs || []; draw(inp.value.trim()); }, (x) => box.replaceChildren(empty(x.message)));
}
let peopleQ = '';
let mailAll = false;
async function peoplePage() {
  const [C, ML, TS] = await Promise.all([api('/api/contacts'), api('/api/mail'), api('/api/tasks')]);
  const c = C.counts;
  const grid = h('div', { cls: 'people' });
  const draw = () => {
    const q = peopleQ.trim();
    const xs = C.contacts.filter((p) => !q || p.name.includes(q) || (p.memo || '').includes(q));
    grid.replaceChildren(...(xs.length ? xs.map((p) => h('div', { cls: 'pcard', onclick: () => openPerson(p.name) }, avatar(p.name),
      h('div', { cls: 'nmw' }, h('span', { cls: 'nm' }, p.name), h('span', { cls: 'sb' }, p.memo || '')),
      p.calls ? h('span', { cls: 'pill ip' }, icon('phone', 11), String(p.calls)) : null, p.lastKakao ? h('span', { cls: 'pill ip' }, icon('chat', 11)) : null,
      h('span', { cls: 'm', style: 'min-width:52px;text-align:right' }, p.last ? ago(p.last) : '—'))) : [empty('찾는 사람이 없어요')]));
  };
  const q = h('input', { cls: 'search', placeholder: '이름이나 메모로 찾기', value: peopleQ, oninput: (e) => { peopleQ = e.target.value; draw(); } });
  draw();
  // ---- 위 카드: 내가 약속한 것 · 해야 할 것 — 사람별 / 통화에서 / 카톡에서 / 메일에서
  const open = TS.items.filter((t) => t.status === ' ').sort((x, y) => (x.due || '9999').localeCompare(y.due || '9999'));
  const whoOf = (t) => (t.who ? t.who.split(/\s*,\s*/) : t.noteWith || []).filter(Boolean);
  const promRow = (t, showWho) => h('div', { cls: 'prow click', onclick: () => openTaskNote(t) },
    h('span', { cls: 'prio ' + PRIO_CLS[t.prio] }),
    h('div', { cls: 'pmain' }, h('div', { cls: 'pt' }, t.text), showWho && whoOf(t).length ? h('div', { cls: 'ps' }, icon('user', 10), whoOf(t).join(', ')) : t.ctx ? h('div', { cls: 'ps' }, t.ctx) : null),
    t.due ? dday(t.due) : null);
  const promAll = (title, list, extra) => () => fullList(`${title} — 약속·할 일`, [...list.map((t) => ({ t })), ...(extra || []).map((m) => ({ m }))],
    (x) => (x.t ? promRow(x.t, true) : mailRow(x.m)), (x) => (x.t ? `${x.t.text} ${whoOf(x.t).join(' ')} ${x.t.ctx || ''}` : `${x.m.task || ''} ${x.m.why || ''} ${x.m.subject} ${x.m.name}`));
  const promCard = (ic, col, title, list, emptyText, extra) => {
    const n = list.length + (extra ? extra.length : 0);
    return h('div', { cls: 'card prom' },
      h('div', { cls: 'card-h' }, tile(ic, col), h('span', { cls: 'card-t' }, title), h('span', { cls: 'cnt' }, n), n ? h('a', { cls: 'more', onclick: promAll(title, list, extra) }, '전체 보기 →') : null),
      h('div', { cls: 'plist' }, ...(n ? [...list.slice(0, 5).map((t) => promRow(t, true)), ...(extra || []).slice(0, Math.max(0, 5 - list.length)).map(mailRow)] : [empty(emptyText)]),
        n > 5 ? h('a', { cls: 'more-line', onclick: promAll(title, list, extra) }, `+ ${n - 5}개 더 보기`) : null));
  };
  // 사람별: 사람마다 남은 약속 수 · 가장 가까운 마감
  const byWho = new Map();
  for (const t of open) for (const w of whoOf(t)) { if (!byWho.has(w)) byWho.set(w, []); byWho.get(w).push(t); }
  const people = [...byWho.entries()].sort((x, y) => (x[1][0].due || '9999').localeCompare(y[1][0].due || '9999') || y[1].length - x[1].length);
  const whoRow = ([w, ts]) => h('div', { cls: 'prow click', onclick: () => openPerson(w) }, avatar(w, 'sm'),
    h('div', { cls: 'pmain' }, h('div', { cls: 'pt' }, w, h('span', { cls: 'pcount' }, `${ts.length}건`)), h('div', { cls: 'ps' }, ts[0].text)),
    ts[0].due ? dday(ts[0].due) : null);
  const whoAll = () => fullList('사람별 약속', people, whoRow, ([w, ts]) => `${w} ${ts.map((t) => t.text).join(' ')}`);
  const personCard = h('div', { cls: 'card prom wide' },
    h('div', { cls: 'card-h' }, tile('users', 'c-violet'), h('span', { cls: 'card-t' }, '사람별 약속'), h('span', { cls: 'cnt' }, people.length), people.length ? h('a', { cls: 'more', onclick: whoAll }, '전체 보기 →') : null),
    h('div', { cls: 'plist cols' }, ...(people.length ? people.slice(0, 12).map(whoRow) : [empty('사람과 약속한 할 일이 없어요')]),
      people.length > 12 ? h('a', { cls: 'more-line', onclick: whoAll }, `+ ${people.length - 12}명 더 보기`) : null));
  const mailRow = (m) => h('div', { cls: 'prow click', onclick: () => openMail(m.id) }, h('span', { cls: 'prio p1' }),
    h('div', { cls: 'pmain' }, h('div', { cls: 'pt' }, m.task || m.why || m.subject), h('div', { cls: 'ps' }, icon('user', 10), m.name, ' · 확인할 메일')), m.due ? dday(m.due) : null);
  const mailExtra = ML.items;
  const promises = h('div', { cls: 'grid g3' },
    promCard('chat', 'c-orange', '카톡에서', open.filter((t) => t.src === 'kakao'), '카톡에서 정한 할 일이 없어요'),
    promCard('phone', 'c-green', '통화에서', open.filter((t) => t.src === 'call'), '통화에서 정한 할 일이 없어요'),
    promCard('mail', 'c-blue', '메일에서', open.filter((t) => t.src === 'mail' || /메일/.test(t.ctx || '')), '챙길 메일이 없어요', mailExtra));
  // ---- 카톡 · 통화 · 메일 한 줄 (같은 높이, 넘치면 칸 안에서 스크롤)
  const roomRow = (r) => h('div', { cls: 'row click crow', onclick: () => (r.path ? openNote(r.path) : openPerson(r.room)) }, lic('chat'),
    h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, r.room), h('div', { cls: 'gist' }, r.summary || `${r.months}개월 · ${String(r.last).slice(0, 10)}`)),
    h('span', { cls: 'm' }, ago(r.last)), r.path ? sumBtn(r.path, r.room) : null);
  const callRow = (x) => h('div', { cls: 'row click crow', onclick: () => openNote(x.path) }, lic('phone'),
    h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, x.title.replace(/ · \d{2}\/\d{2}$/, ''), x.duration ? h('span', { cls: 'kindtag' }, x.duration) : null), h('div', { cls: 'gist' }, x.summary || String(x.when).slice(0, 16))),
    h('span', { cls: 'm' }, ago(x.when)), sumBtn(x.path, x.title));
  const gists = new Map(C.rooms.map((r) => [r.room, r.summary]));
  const kakao = card('카톡', c.rooms, c.rooms && (() => fullList('카톡방', () => api('/api/contacts/all?kind=rooms').then((d) => d.items.map((r) => ({ ...r, summary: gists.get(r.room) || '' }))), roomRow, (r) => `${r.room} ${r.summary || ''}`)),
    h('div', { cls: 'list fill' }, C.rooms.length ? C.rooms.slice(0, 30).map(roomRow) : [empty('카톡 기록이 없어요')]));
  const calls = card('통화', (C.calls || []).length, (C.calls || []).length && (() => fullList('통화', () => api('/api/contacts/all?kind=calls').then((d) => d.items), callRow, (x) => `${x.title} ${x.summary || ''}`)),
    h('div', { cls: 'list fill' }, (C.calls || []).length ? C.calls.map(callRow) : [empty('통화 기록이 없어요')]));
  const MAILN = 6;
  const mlist = ML.recent.filter((m) => mailAll || m.kind === 'person').sort((x, y) => String(y.when).localeCompare(String(x.when)));
  const recvRow = (m) => h('div', { cls: 'row click crow', onclick: () => openMail(m.id) }, avatar(m.name, 'sm'),
    h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, m.name, m.kind !== 'person' ? h('span', { cls: 'kindtag' }, m.kind === 'promo' ? '광고' : '알림') : null), h('div', { cls: 'gist' }, m.subject)),
    h('span', { cls: 'm' }, ago(m.when)));
  const mailFull = () => fullList(mailAll ? '받은 메일 (알림·광고 포함)' : '사람이 보낸 메일', mlist, recvRow, (m) => `${m.name} ${m.subject} ${m.snippet || ''}`);
  const mailBox = h('div', { cls: 'card' }, h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, '메일'), h('span', { cls: 'cnt' }, mlist.length),
      h('div', { cls: 'seg', style: 'margin-left:auto' }, [[false, '사람'], [true, '알림·광고 포함']].map(([k, t]) => h('button', { cls: mailAll === k ? 'on' : '', onclick: () => { mailAll = k; render(); } }, t))),
      mlist.length ? h('a', { cls: 'more', style: 'margin-left:10px', onclick: mailFull }, '전체 보기 →') : null),
    h('div', { cls: 'list fill' }, ...(mlist.length ? mlist.slice(0, MAILN).map(recvRow) : [empty(mailAll ? '최근 받은 메일이 없어요' : '사람이 보낸 최근 메일이 없어요 — 알림·광고 포함을 눌러 보세요')]),
      mlist.length > MAILN ? h('a', { cls: 'more-line', onclick: mailFull }, `+ ${mlist.length - MAILN}통 더 보기`) : null));
  return [head('연락 대시보드', '내가 약속한 것 · 해야 할 것, 그리고 카톡 · 통화 · 메일'),
    promises,
    h('div', { cls: 'grid g3 mt home-eq' }, calls, kakao, mailBox),
    h('div', { cls: 'mt' }), personCard,
    h('div', { cls: 'mt' }), card('사람', C.contacts.length, C.contacts.length && (() => fullList('사람', C.contacts, (p) => h('div', { cls: 'row click crow', onclick: () => openPerson(p.name) }, avatar(p.name, 'sm'),
      h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, p.name), h('div', { cls: 'gist' }, p.memo || (p.calls ? `통화 ${p.calls}번` : ''))), h('span', { cls: 'm' }, p.last ? ago(p.last) : '—')), (p) => `${p.name} ${p.memo || ''}`)), q, h('div', { style: 'height:12px' }), grid)];
}
function openPerson(name) { cache.person = name; page = 'person'; render(); }
let personTab = 'all';
async function personPage() {
  const P = await api('/api/person?name=' + encodeURIComponent(cache.person || ''));
  const i = P.info || {};
  const openT = P.tasks.filter((t) => t.status === ' '), doneT = P.tasks.filter((t) => /[xX]/.test(t.status));
  const todo = card('함께 할 일', openT.length, null, h('div', { cls: 'list' }, openT.length ? openT.map((t) => taskRow(t, true)) : [empty('이 사람과 남은 할 일이 없어요')]));
  const done = card('했던 일', doneT.length, null, h('div', { cls: 'list' }, doneT.length ? doneT.slice(0, 12).map((t) => taskRow(t, true)) : [empty('끝낸 일이 아직 없어요')]));
  // 소통 기록: 통화 · 카톡 · 메일을 시간 순으로
  const items = [
    ...P.calls.map((x) => ({ k: 'call', when: x.when, el: h('div', { cls: 'row click crow', onclick: () => openNote(x.path) }, lic('phone'),
      h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, '통화', h('span', { cls: 'kindtag' }, [x.when.slice(0, 16), x.duration].filter(Boolean).join(' · '))), h('div', { cls: 'gist' }, x.summary || x.title)),
      sumBtn(x.path, '통화 요약')) })),
    ...P.talks.map((x) => ({ k: 'kakao', when: x.when, el: h('div', { cls: 'row click crow', onclick: () => openNote(x.path) }, lic('chat'),
      h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, x.title, h('span', { cls: 'kindtag' }, `카톡 · ${ago(x.when)}`)), h('div', { cls: 'gist' }, x.summary || '')),
      sumBtn(x.path, x.title)) })),
    ...(P.mails || []).map((m) => ({ k: 'mail', when: m.when, el: h('div', { cls: 'row click crow', onclick: () => openMail(m.id) }, lic('mail'),
      h('div', { cls: 't2 stacked' }, h('div', { cls: 'a' }, m.subject, h('span', { cls: 'kindtag' }, `메일 · ${ago(m.when)}`)), h('div', { cls: 'gist' }, m.why || plain(m.snippet).slice(0, 90)))) })),
  ].sort((x, y) => String(y.when).localeCompare(String(x.when)));
  const cnt = (k) => items.filter((x) => k === 'all' || x.k === k).length;
  const shown = items.filter((x) => personTab === 'all' || x.k === personTab);
  const log = h('div', { cls: 'card' }, h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, '소통 기록'), h('span', { cls: 'cnt' }, items.length),
      h('div', { cls: 'seg', style: 'margin-left:auto' }, [['all', '전체'], ['call', '통화'], ['kakao', '카톡'], ['mail', '메일']].map(([k, t]) => h('button', { cls: personTab === k ? 'on' : '', onclick: () => { personTab = k; render(); } }, `${t} ${cnt(k)}`)))),
    h('div', { cls: 'list' }, shown.length ? shown.map((x) => x.el) : [empty('기록이 없어요')]));
  // 메모: 한 줄 메모(목록에 보임) + 자세한 메모 — 연락처 노트에 저장 (멈추면 저장)
  const memoSt = h('span', { cls: 'm' }, P.hasContact ? '' : '연락처 노트가 없어요 — 적으면 새로 만들어요');
  let mt = null;
  const saveMemo = (body) => { memoSt.textContent = '고치는 중…'; clearTimeout(mt); mt = setTimeout(async () => {
    try { await api('/api/person/memo', { method: 'POST', body: { name: P.name, ...body } }); memoSt.textContent = '저장됨'; } catch (x) { memoSt.textContent = x.message; } }, 900); };
  const m1 = h('input', { cls: 'memo1', value: P.memo || '', placeholder: '한 줄 메모 (예: 거래처 대표 · 커피 좋아함)', oninput: (e) => saveMemo({ memo: e.target.value }) });
  const m2 = h('textarea', { cls: 'memo2', rows: 4, placeholder: '자세한 메모 — 만난 이야기, 챙길 것, 선물 아이디어…', oninput: (e) => { e.target.style.height = 'auto'; e.target.style.height = e.target.scrollHeight + 'px'; saveMemo({ notes: e.target.value }); } });
  m2.value = P.notes || '';
  setTimeout(() => { m2.style.height = 'auto'; m2.style.height = Math.max(96, m2.scrollHeight) + 'px'; }, 0);
  const memoCard = h('div', { cls: 'card memo-card' }, h('div', { cls: 'card-h' }, tile('pen', 'c-violet'), h('span', { cls: 'card-t' }, '메모'), h('span', { style: 'margin-left:auto' }, memoSt)), m1, m2);
  return [h('div', { cls: 'head' }, h('div', { style: 'display:flex;gap:14px;align-items:center' }, avatar(P.name, 'lg'),
      h('div', {}, h('h1', {}, P.name), h('div', { cls: 'sub' }, [i.last ? `마지막 연락 ${ago(i.last)}` : '', i.calls ? `통화 ${i.calls}번` : '', i.memo || ''].filter(Boolean).join(' · ') || '연락처 노트가 없는 대화방'))),
    h('div', { cls: 'acts' }, h('button', { cls: 'btn', onclick: go('people') }, icon('back', 14), '돌아가기'))),
    memoCard,
    h('div', { cls: 'grid g2 mt' }, todo, done),
    h('div', { cls: 'mt' }), log];
}

// ---------- 메일 (연락 안에서) ----------
function mailRow(m, todo) {
  const addTask = h('button', { cls: 'btn sm', title: '할 일로', onclick: async (e) => {
    e.stopPropagation();
    await api('/api/tasks', { method: 'POST', body: { text: m.task || m.subject, due: m.due || '', who: m.name || '', ctx: `메일: ${m.subject}`.slice(0, 120) } });
    toast('할 일로 옮겼어요');
  } }, icon('plus', 12), '할 일');
  return h('div', { cls: 'row click' + (m.read === false ? ' unread' : ''), onclick: () => openMail(m.id) }, avatar(m.name),
    h('div', { cls: 't2' }, h('div', { cls: 'a' }, todo ? (m.why || m.subject) : m.subject), h('div', { cls: 'b', title: m.snippet || '' }, todo ? `${m.name} · ${m.subject}` : `${m.name} · ${plain(m.snippet).slice(0, 80)}`)),
    m.replied ? h('span', { cls: 'pill green' }, '답장함') : null,
    m.due ? dday(m.due) : h('span', { cls: 'm' }, ago(m.when) || String(m.when || '').slice(5, 10)), todo ? addTask : null);
}
async function openMail(id) {
  const m = await noteWait(() => api('/api/mailone?id=' + encodeURIComponent(id)));
  if (!m) return;
  const back = page;
  drawSeq++; cache.curNote = ''; cache.curMail = id;
  const toTask = async () => { await api('/api/tasks', { method: 'POST', body: { text: m.task || m.subject, due: m.due || '', who: m.name || '', ctx: `메일: ${m.subject}`.slice(0, 120) } }); toast('할 일로 옮겼어요'); };
  const openApp = m.link ? h('a', { cls: 'btn', href: m.link, title: '메일 앱에서 이 메일 열기 (같은 계정이 있는 맥·아이폰)' }, icon('external', 14), '메일 앱에서 열기') : null;
  const sumBody = h('div', { cls: 'summary' }, h('div', { cls: 'bubble pending' }, '로컬 AI 가 요약하는 중…'));
  const body = h('div', { cls: 'note mailbody' }, h('div', { cls: 'bubble pending' }, '본문 불러오는 중…'));
  $root.replaceChildren(shell([
    head(m.subject || '(제목 없음)', `${m.name} · ${m.when}`, h('button', { cls: 'btn', onclick: () => navBack(back) }, icon('back', 14), '돌아가기'),
      h('button', { cls: 'btn', onclick: () => openPerson(m.name) }, icon('user', 14), m.name), openApp,
      h('button', { cls: 'btn pri', onclick: toTask }, icon('plus', 14), '할 일로')),
    h('div', { cls: 'props', style: 'margin:0 0 10px' }, m.why ? h('span', { cls: 'pill violet' }, m.why) : null, m.replied ? h('span', { cls: 'pill green' }, '답장함') : null, m.bulk ? h('span', { cls: 'pill' }, '광고·알림') : null),
    h('div', { cls: 'card ai-sum' }, h('div', { cls: 'card-h' }, h('span', { cls: 'ic c-accent' }, icon('spark', 12)), h('span', { cls: 'card-t' }, 'AI 요약')), sumBody),
    h('div', { cls: 'card mt' }, h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, '메일 내용')), body)]));
  window.scrollTo(0, 0);
  navMark();
  api('/api/mailbody?id=' + encodeURIComponent(id)).then((b) => {
    if (b.ok) body.replaceChildren(...b.body.split('\n').map((l) => (l.trim() ? h('p', {}, l) : h('div', { style: 'height:8px' }))), b.partial ? h('p', { cls: 'm' }, '메일 앱이 정리해 둔 내용이에요. 전체는 메일 앱에서 볼 수 있어요.') : null);
    else body.replaceChildren(h('p', {}, plain(m.snippet) || '(내용 없음)'), h('div', { cls: 'fallback' }, h('span', { cls: 'm' }, `메일 앞부분만 보여요. ${b.why || ''}`), openApp ? openApp.cloneNode(true) : null));
  }).catch((e) => body.replaceChildren(h('p', {}, plain(m.snippet)), h('p', { cls: 'm' }, e.message)));
  api('/api/mailsum', { method: 'POST', body: { id } }).then((r) => {
    sumBody.replaceChildren(r.summary ? h('div', { cls: 'sumtext' }, ...r.summary.split('\n').filter((l) => l.trim()).map((l) => h('div', {}, l.replace(/^[-•]\s*/, '')))) : empty('요약할 내용이 없어요'));
  }).catch((e) => sumBody.replaceChildren(empty(e.message)));
}

// ---------- 🔍 검색 · 노트 ----------
let lastQ = '';
async function searchPage() {
  const out = h('div', { cls: 'list' });
  const q = h('input', { cls: 'search', placeholder: '노트 · 프로젝트 · 영역 · 통화 · 카톡 · 메일에서 찾기', value: lastQ });
  const run = async () => {
    lastQ = q.value;
    const r = await api('/api/search?q=' + encodeURIComponent(q.value));
    out.replaceChildren(...(r.items.length ? r.items.map((n) => h('div', { cls: 'row click', onclick: () => openNote(n.path) }, lic(KIND_ICON[n.kind]),
      h('div', { cls: 't2' }, h('div', { cls: 'a' }, n.title), h('div', { cls: 'b' }, plain(n.snippet))), h('span', { cls: 'm' }, n.where || KIND_NAME[n.kind] || ''))) : [empty(q.value.length < 2 ? '' : '찾은 게 없어요')]));
  };
  let tm; q.addEventListener('input', () => { clearTimeout(tm); tm = setTimeout(run, 250); });
  q.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.isComposing && q.value.trim().length >= 2) { e.preventDefault(); clearTimeout(tm); run(); askAI(q.value.trim()); } });
  if (lastQ) run();
  setTimeout(() => q.focus(), 0);
  return [head('검색', '글자를 치면 통화·카톡·회의, PARA 노트·프로젝트·영역, 메일에서 찾고, ↵ 를 누르면 오른쪽 AI 가 같은 질문에 답해요'),
    card(null, null, null, h('div', { cls: 'search-wrap' }, icon('search', 16), q, h('span', { cls: 'hint' }, 'AI 에게 묻기', h('kbd', {}, '↵'))), h('div', { style: 'height:8px' }), out)];
}
function md(text) {
  // 아주 단순한 마크다운: 제목 · 목록 · 인용 · 문단 (모두 글자로만)
  const box = h('div', { cls: 'note' });
  let ul = null;
  for (const raw of text.replace(/<br\s*\/?>/gi, '\n').split('\n')) {
    const l = raw.replace(/\[\[(?:[^\]|]+\|)?([^\]]+)\]\]/g, '$1').replace(/\*\*(.+?)\*\*/g, '$1').replace(/`([^`]+)`/g, '$1').replace(/\s\^[\w-]+$/, '');
    const hm = /^(#{1,3})\s+(.*)$/.exec(l), li = /^\s*[-*+]\s+(?:\[(.)\]\s+)?(.*)$/.exec(l);
    if (li) { if (!ul) { ul = h('ul', {}); box.append(ul); } ul.append(h('li', {}, li[1] ? h('span', { cls: 'mdcb' + (li[1] === ' ' ? '' : ' on') }) : '', li[2])); continue; }
    ul = null;
    if (hm) box.append(h('h' + hm[1].length, {}, hm[2]));
    else if (/^>\s?/.test(l)) box.append(h('div', { cls: 'q' }, l.replace(/^>\s?/, '')));
    else if (l.trim()) box.append(h('p', {}, l));
  }
  return box;
}
let noteSeq = 0;
/** 노트를 여는 동안: 늦으면 '여는 중'을 알리고, 못 열면 왜인지 알린다. 그새 다른 것을 눌렀으면 null */
async function noteWait(job) {
  const seq = ++noteSeq, from = page;
  let told = false;
  const t = setTimeout(() => { if (seq === noteSeq) { told = true; toast('노트 여는 중…', 30000); } }, 250);
  try {
    const r = await job();
    return seq === noteSeq && page === from ? r : null;
  } catch (x) {
    if (seq === noteSeq && x.message !== 'login') { told = false; toast('노트를 열지 못했어요 — ' + (x.message === '없어요' ? '메인 맥에서 찾을 수 없어요' : x instanceof TypeError ? '메인 맥에 연결되지 않아요' : x.message), 4000); }
    return null;
  } finally {
    clearTimeout(t);
    if (told && seq === noteSeq) document.querySelectorAll('.toast').forEach((e) => e.remove());
  }
}
async function openNote(path) {
  if (String(path).startsWith('mail:')) return openMail(path.slice(5));
  noteKey = null;
  const back = page === 'note' ? 'home' : page;
  const url = '/api/note?path=' + encodeURIComponent(path);
  const old = noteMemo.get(path);
  if (!old) {
    const n = await noteWait(() => rawApi(url));
    if (!n) return;
    noteMemo.set(path, n);
    return openEditor(n, back);
  }
  // 열어 봤던 노트: 기억한 내용으로 바로 열고, 새 내용이 다르면 (아직 손대지 않았을 때) 바꿔 연다
  noteSeq++;
  openEditor(old, back);
  const n = await rawApi(url).catch(() => null);
  if (!n) return;
  noteMemo.set(path, n);
  if (n.hash !== old.hash && cache.curNote === 'vault:' + n.vpath && !cache.edDirty) openEditor(n, back);
}
let noteKey = null;
document.addEventListener('keydown', (e) => { if (noteKey && !e.metaKey && !e.ctrlKey && document.querySelector('.note')) noteKey(e); });

// 노트 고치기: 본문 + 속성 → 메인 맥 파일에 저장 (그사이 옵시디언에서 바뀌었으면 덮어쓰지 않음)
async function openTaskNote(t) {
  const r = await noteWait(() => api(`/api/tasks/${t.key}/note`, { method: 'POST', body: {} }));
  if (r) return openNote(r.path);
}
async function editNote(n, back) {
  noteKey = null;
  const names = await api('/api/paranames').catch(() => ({ areas: [], projects: [] }));
  const isPara = n.vault && ['note', 'project', 'area', 'resource'].includes(n.fm.type);
  const opts = n.fm.type === 'project' ? ['시작 안 함', '진행 중', '완료', '중단'] : ['메모용', '시작 전', '진행 중', '완료', '중단'];
  const st = h('select', {}, [h('option', { value: '' }, '—'), ...opts.map((o) => h('option', { value: o, selected: o === n.fm.status }, o))]);
  const end = h('input', { type: 'date', value: n.fm.end || '' });
  const area = h('input', { value: (n.fm.area || []).join(', '), list: 'dl-areas', placeholder: '영역 (쉼표로 여러 개)' });
  const proj = h('input', { value: (n.fm.project || []).join(', '), list: 'dl-projects', placeholder: '프로젝트' });
  const ta = h('textarea', { cls: 'editor', spellcheck: 'false' });
  ta.value = n.body;
  const err = h('div', { cls: 'err' });
  let base = n.hash;
  const save = async () => {
    err.textContent = '';
    const body = { path: 'vault:' + n.vpath, base, body: ta.value };
    if (isPara) body.props = { status: st.value, end: end.value, area: area.value, project: n.fm.type === 'note' ? proj.value : undefined };
    if (body.props && body.props.project === undefined) delete body.props.project;
    try { const r = await api('/api/note/save', { method: 'POST', body }); base = r.hash; toast('메인 맥에 저장했어요'); openNote('vault:' + n.vpath); }
    catch (x) { err.textContent = x.message; }
  };
  ta.addEventListener('keydown', (e) => { if ((e.metaKey || e.ctrlKey) && e.key === 's') { e.preventDefault(); save(); } });
  $root.replaceChildren(shell([
    head(n.title, '고치는 중 · ⌘S 로 저장 · 메인 맥 파일에 바로 반영돼요', h('button', { cls: 'btn', onclick: () => openNote('vault:' + n.vpath) }, '취소'),
      h('button', { cls: 'btn pri', onclick: save }, icon('check', 14), '저장', h('kbd', {}, '⌘S'))),
    isPara ? h('div', { cls: 'card edit-props' }, h('div', { cls: 'fld-row' }, field('상태', st), field('마감', end), field('영역', area),
      n.fm.type === 'note' ? field('프로젝트', proj) : null), h('datalist', { id: 'dl-areas' }, names.areas.map((x) => h('option', { value: x }))),
      h('datalist', { id: 'dl-projects' }, names.projects.map((x) => h('option', { value: x })))) : null,
    h('div', { cls: 'card mt' }, ta, err)]));
  ta.focus();
}

// ---------- AI: 오른쪽 패널 (화면을 옮겨도 대화가 남아 있음) ----------
const chat = [];
let aiOpen = false, aiEl = null, aiDraw = null, aiInput = null, aiBusy = false;
try { aiOpen = localStorage.getItem('rappo-ai-open') === '1'; } catch (e) { /* */ }
function aiPanel() {
  if (aiEl) return aiEl;
  const log = h('div', { cls: 'chat' });
  aiDraw = () => {
    log.replaceChildren(...(chat.length ? chat.map((m) => h('div', { cls: 'msg ' + m.role },
      h('div', { cls: 'bubble' + (m.pending ? ' pending' : '') }, m.text),
      m.sources && m.sources.length ? h('div', { cls: 'srcs' }, m.sources.map((n) => h('a', { cls: 'pill ip', onclick: () => openNote(n.path) }, icon(KIND_ICON[n.kind], 11), n.title))) : null,
      m.meta ? h('div', { cls: 'm', style: 'margin-top:4px' }, m.meta) : null))
      : [h('div', { cls: 'ai-empty' }, h('span', { cls: 'ic c-accent', style: 'width:34px;height:34px;border-radius:10px' }, icon('spark', 17)),
          h('div', { cls: 'ai-empty-t' }, '무엇이든 물어보세요'),
          h('div', { cls: 'm', style: 'white-space:normal;text-align:center' }, '메인 맥의 로컬 AI 가 통화·카톡·회의 노트, 메일, 할 일·캘린더를 찾아보고 답해요. 내용은 메인 맥 밖으로 나가지 않아요.'),
          ...['이번 주 마감인 할 일 정리해 줘', '최근에 누구랑 가장 많이 연락했어?', '다음 주 일정 알려줘'].map((t) => h('button', { cls: 'chip-q', onclick: () => askAI(t) }, t)))]));
    log.scrollTop = log.scrollHeight;
  };
  aiInput = h('textarea', { rows: 1, placeholder: '로컬 AI 에게 묻기…', onkeydown: (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); askAI(aiInput.value); }
  }, oninput: () => { aiInput.style.height = 'auto'; aiInput.style.height = Math.min(aiInput.scrollHeight, 140) + 'px'; } });
  aiEl = h('aside', { cls: 'ai-panel' },
    h('div', { cls: 'ai-head' }, h('span', { cls: 'ic c-accent' }, icon('spark', 13)), h('span', { cls: 'ai-title' }, 'AI'),
      h('span', { cls: 'm' }, '로컬 모델 · 내 노트만 근거'),
      h('button', { cls: 'icon-btn', title: '새 대화', 'aria-label': '새 대화', onclick: () => { if (!aiBusy) { chat.length = 0; aiDraw(); } } }, icon('pen', 14)),
      h('button', { cls: 'icon-btn', title: '닫기 (⌘J)', 'aria-label': '닫기', onclick: () => toggleAI(false) }, icon('x', 14))),
    log,
    h('div', { cls: 'ai-input' }, aiInput, h('button', { cls: 'send', title: '보내기 (↵)', 'aria-label': '보내기', onclick: () => askAI(aiInput.value) }, icon('arrowup', 14))));
  aiDraw();
  return aiEl;
}
function toggleAI(open) {
  aiOpen = open === undefined ? !aiOpen : open;
  try { localStorage.setItem('rappo-ai-open', aiOpen ? '1' : '0'); } catch (e) { /* */ }
  document.querySelector('.shell')?.classList.toggle('ai-open', aiOpen);
  document.querySelector('.ai-toggle')?.classList.toggle('on', aiOpen);
  if (aiOpen) setTimeout(() => aiInput?.focus(), 160);
  navAI = aiOpen; navLayer();
}
async function askAI(text) {
  text = String(text || '').trim();
  if (!text || aiBusy) return;
  aiPanel(); toggleAI(true);
  const history = chat.filter((m) => !m.pending).map((m) => ({ role: m.role, text: m.text }));
  chat.push({ role: 'user', text });
  const wait = { role: 'ai', text: '노트를 찾아보는 중… (처음엔 모델을 띄우느라 20초쯤 걸려요)', pending: true };
  chat.push(wait);
  aiInput.value = ''; aiBusy = true; aiDraw();
  try {
    const r = await api('/api/ai', { method: 'POST', body: { q: text, history } });
    Object.assign(wait, { text: r.answer || '(빈 답)', sources: r.sources, meta: `${r.model} · ${r.secs}초`, pending: false });
  } catch (x) { Object.assign(wait, { text: x.message, pending: false }); }
  aiBusy = false; aiDraw(); aiInput.focus();
}

// ---------- 👤 내 계정 ----------
async function accountPage() {
  const err = h('div', { cls: 'err' });
  const old = h('input', { type: 'password', placeholder: '지금 비밀번호', autocomplete: 'current-password' });
  const nw = h('input', { type: 'password', placeholder: '새 비밀번호 (8자 이상)', autocomplete: 'new-password' });
  const nw2 = h('input', { type: 'password', placeholder: '새 비밀번호 한 번 더', autocomplete: 'new-password' });
  const accent = document.documentElement.dataset.accent === 'red' ? 'red' : 'purple';
  const theme = card('강조색', null, null, h('div', { style: 'padding:0 6px' }, h('div', { cls: 'seg' },
    [['purple', '블랙 퍼플', '#8b5cf6'], ['red', '블랙 레드', '#ff6363']].map(([k, t, c]) => h('button', { cls: accent === k ? 'on' : '', onclick: () => { setAccent(k); render(); } }, h('span', { cls: 'swatch', style: `background:${c}` }), t))),
    h('div', { cls: 'm', style: 'margin-top:6px' }, '이 브라우저에만 저장돼요')));
  return [head('내 계정', `${me.user} · 비밀번호를 바꾸면 다른 기기의 로그인은 모두 끊겨요`),
    card('비밀번호 바꾸기', null, null, h('form', { cls: 'pwform', onsubmit: async (e) => {
      e.preventDefault(); err.textContent = '';
      if (nw.value !== nw2.value) { err.textContent = '새 비밀번호 두 개가 달라요'; return; }
      try { await api('/api/password', { method: 'POST', body: { old: old.value, new: nw.value } }); toast('비밀번호를 바꿨어요'); page = 'home'; render(); }
      catch (x) { err.textContent = x.message; }
    } }, old, nw, nw2, h('button', { cls: 'btn pri', type: 'submit' }, '비밀번호 바꾸기'), err)), h('div', { cls: 'mt' }), theme];
}

// ---------- 그리기 ----------

// ---------- ⌘K 명령 창: 화면 이동 · 할 일 · 사람 · 노트 검색 · AI 에게 묻기 · 할 일 더하기 ----------
function newTask() { newItemModal('note', '시작 전', { task: true }); }
let palOpen = false;
async function palette(initial) {
  if (palOpen) return;
  palOpen = true;
  const [ts, cs] = await Promise.all([api('/api/tasks').catch(() => ({ items: [] })), api('/api/contacts').catch(() => ({ contacts: [] }))]);
  const inp = h('input', { cls: 'pal-in', placeholder: '무엇을 할까요? 화면 · 할 일 · 사람 · 노트 검색', value: initial || '' });
  const list = h('div', { cls: 'pal-list' });
  const close = () => { palOpen = false; bg.remove(); };
  const bg = h('div', { cls: 'pal-bg', onclick: (e) => { if (e.target === bg) close(); } },
    h('div', { cls: 'pal' }, inp, list, h('div', { cls: 'pal-foot' }, h('div', { cls: 'sp' }, h('span', { cls: 'logo', style: 'width:16px;height:16px;font-size:9px;border-radius:4px' }, 'R'), 'Rappo'),
      h('span', {}, '이동', h('kbd', {}, '↑'), h('kbd', {}, '↓')), h('span', {}, '열기', h('kbd', {}, '↵')), h('span', {}, '닫기', h('kbd', {}, 'esc')))));
  document.body.append(bg);
  let items = [], sel = 0, notes = [], tm;
  // 창이 열릴 때 마우스가 목록 위에 그냥 놓여 있으면 고르지 않는다 (실제로 움직였을 때만)
  let lastXY = null;
  const mouseMoved = (e) => { const xy = e.screenX + ',' + e.screenY; if (lastXY === null) { lastXY = xy; return false; } if (xy === lastXY) return false; lastXY = xy; return true; };
  const build = () => {
    const q = inp.value.trim().toLowerCase();
    const has = (x) => !q || String(x).toLowerCase().includes(q);
    const groups = [];
    const pages = NAV.filter(([, , t]) => has(t)).map(([k, ic, t, col], i) => ({ ic, col, t, kind: '화면', key: String(NAV.findIndex((n) => n[0] === k) + 1), run: go(k) }));
    const acts = [];
    const askT = inp.value.trim();
    if (q) acts.push({ ic: 'spark', col: 'c-accent', t: `AI 에게 묻기: ${askT}`, kind: '오른쪽 AI', run: () => askAI(askT) });
    if (q) acts.push({ ic: 'plus', col: 'c-orange', t: `할 일로 더하기: ${inp.value.trim()}`, kind: '할 일', run: async () => { await api('/api/tasks', { method: 'POST', body: { text: inp.value.trim() } }); toast('할 일을 더했어요'); render(); } });
    if (!q) acts.push({ ic: 'plus', col: 'c-orange', t: '새 할 일', kind: '할 일', key: 'N', run: newTask });
    if (q) { if (acts.length) groups.push(['명령', acts]); if (pages.length) groups.push(['화면', pages]); }
    else { if (pages.length) groups.push(['화면', pages]); if (acts.length) groups.push(['명령', acts]); groups.push(['AI', [{ ic: 'spark', col: 'c-accent', t: 'AI 패널 열기', kind: '', key: '⌘J', run: () => toggleAI(true) }]]); }
    const tk = ts.items.filter((t) => t.status === ' ' && q && (has(t.text) || has(t.who))).slice(0, 5)
      .map((t) => ({ ic: 'check', col: 'c-orange', t: t.text, sub: t.who, kind: t.due ? `마감 ${t.due.slice(5)}` : '할 일', run: go('tasks') }));
    if (tk.length) groups.push(['할 일', tk]);
    const ps = (cs.contacts || []).filter((p) => q && (has(p.name) || has(p.memo))).slice(0, 5)
      .map((p) => ({ ic: 'user', col: 'c-violet', t: p.name, sub: p.memo, kind: p.last ? ago(p.last) : '사람', run: () => openPerson(p.name) }));
    if (ps.length) groups.push(['사람', ps]);
    if (notes.length) groups.push(['노트 · 메일', notes.slice(0, 8).map((n) => ({ ic: KIND_ICON[n.kind], col: 'c-gray', t: n.title, sub: plain(n.snippet), kind: KIND_NAME[n.kind] || '', run: () => openNote(n.path) }))]);
    items = groups.flatMap(([, xs]) => xs);
    sel = Math.min(sel, Math.max(0, items.length - 1));
    let i = 0;
    list.replaceChildren(...(items.length ? groups.flatMap(([g, xs]) => [h('div', { cls: 'pal-g' }, g), ...xs.map((it) => {
      const idx = i++;
      return h('div', { cls: 'pal-it' + (idx === sel ? ' on' : ''), onmousemove: (e) => { if (!mouseMoved(e)) return; if (sel !== idx) { sel = idx; build(); } }, onclick: () => { close(); it.run(); } },
        tile(it.ic, it.col), h('span', { cls: 't' }, it.t, it.sub ? h('span', { cls: 'sub' }, it.sub) : null),
        it.key ? h('kbd', {}, it.key) : h('span', { cls: 'kind' }, it.kind || ''));
    })]) : [empty('찾는 게 없어요')]));
    list.querySelector('.pal-it.on')?.scrollIntoView({ block: 'nearest' });
  };
  inp.addEventListener('input', () => {
    sel = 0; build();
    clearTimeout(tm);
    const q = inp.value.trim();
    if (q.length < 2) { notes = []; return; }
    tm = setTimeout(async () => { notes = (await api('/api/search?q=' + encodeURIComponent(q)).catch(() => ({ items: [] }))).items; if (inp.value.trim() === q) build(); }, 220);
  });
  inp.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown') { e.preventDefault(); sel = (sel + 1) % Math.max(1, items.length); build(); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); sel = (sel - 1 + items.length) % Math.max(1, items.length); build(); }
    else if (e.key === 'Enter') { e.preventDefault(); const it = items[sel]; if (it) { close(); it.run(); } }
    else if (e.key === 'Escape') close();
  });
  build(); inp.focus();
}
document.addEventListener('keydown', (e) => {
  if (!me.ok) return;
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') { e.preventDefault(); palette(); return; }
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'j') { e.preventDefault(); toggleAI(); return; }
  const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement?.tagName || '') || !!document.activeElement?.isContentEditable;
  if (typing || palOpen || e.metaKey || e.ctrlKey || e.altKey) return;
  if (/^[1-9]$/.test(e.key) && NAV[Number(e.key) - 1]) { page = NAV[Number(e.key) - 1][0]; render(); }
  else if (e.key === 'n') { e.preventDefault(); newTask(); }
  else if (e.key === '/') { e.preventDefault(); palette(); }
});

// ---------- 📆 캘린더 (맥·구글 캘린더 — Rappo 앱이 내보낸 일정, 고치면 Rappo 앱이 캘린더에 반영) ----------
let calOff = 0, calPick = false;
const calHidden = () => new Set(prefLocal('calHidden'));   // 서버에 두고 모든 기기가 같이 (위 '화면 설정')
const ymd = (x) => `${x.getFullYear()}-${pad(x.getMonth() + 1)}-${pad(x.getDate())}`;
const hm = (t) => `${Number(t.slice(0, 2)) < 12 ? '오전' : '오후'} ${((Number(t.slice(0, 2)) + 11) % 12) + 1}${t.slice(3) === '00' ? '시' : ':' + t.slice(3)}`;
async function calendarCard(big) {
  const data = await api('/api/calendar').catch(() => ({ connected: false, events: [] }));
  const hidden = calHidden();
  const evs = data.events.filter((e) => !hidden.has(e.calId)).map((e) => ({ ...e, d: e.start.slice(0, 10), de: e.end.slice(0, 10), t: e.allDay ? '' : e.start.slice(11, 16), te: e.allDay ? '' : e.end.slice(11, 16) }))
    .sort((a, b) => a.start.localeCompare(b.start));
  const now = new Date(), td = today();
  const base = new Date(now.getFullYear(), now.getMonth() + calOff, 1), y = base.getFullYear(), m = base.getMonth();
  const wrap = h('div', { cls: 'card cal' + (big ? ' big' : '') });
  const redraw = async () => { const nw = await calendarCard(big); wrap.replaceWith(nw); };
  const nav = (d) => () => { calOff = d === 0 ? 0 : calOff + d; redraw(); };
  const pick = data.connected && data.allCalendars.length ? h('div', { cls: 'cal-pick-wrap' },
    h('button', { cls: 'btn sm' + (hidden.size ? ' on' : ''), onclick: () => { calPick = !calPick; redraw(); } }, hidden.size ? `캘린더 ${data.allCalendars.length - hidden.size}/${data.allCalendars.length}` : '캘린더', ' ▾'),
    calPick ? h('div', { cls: 'cal-pick' }, data.allCalendars.map((c) => h('div', { cls: 'cal-pick-row' + (hidden.has(c.id) ? '' : ' on'), onclick: () => {
        const s2 = calHidden(); if (s2.has(c.id)) s2.delete(c.id); else s2.add(c.id); setPref('calHidden', [...s2]); redraw();
      } }, h('span', { cls: 'cal-box', style: `--c:${c.color || '#8b5cf6'}` }), h('span', {}, c.title || '(이름 없음)'), c.source ? h('span', { cls: 'm' }, c.source) : null)),
      h('div', { cls: 'cal-pick-foot' }, h('a', { onclick: () => { setPref('calHidden', []); redraw(); } }, '모두 보기'), h('a', { onclick: () => { calPick = false; redraw(); } }, '닫기'))) : null) : null;
  const headEl = h('div', { cls: 'cal-head' },
    h('button', { cls: 'icon-btn', onclick: nav(-1), 'aria-label': '이전 달' }, icon('back', 14)),
    h('span', { cls: 'cal-title' }, `${y}년 ${m + 1}월`),
    h('button', { cls: 'icon-btn', onclick: nav(1), 'aria-label': '다음 달' }, icon('arrow', 14)),
    calOff ? h('button', { cls: 'btn sm', onclick: nav(0) }, '오늘') : null,
    h('span', { style: 'flex:1' }), pick,
    data.connected ? h('button', { cls: 'btn sm pri', onclick: () => eventModal(null, td, data, redraw) }, icon('plus', 12), '일정') : h('span', { cls: 'm' }, '캘린더 연결 전 (Rappo 설정 › 캘린더 › 접근 허용)'));
  const grid = h('div', { cls: 'cal-grid' }, ...WEEK.split('').map((w, i) => h('div', { cls: 'cal-wh' + (i === 0 || i === 6 ? ' we' : '') }, w)));
  const first = new Date(y, m, 1), startD = new Date(y, m, 1 - first.getDay());
  const per = big || matchMedia('(max-width: 820px)').matches ? 3 : 2;   // 폰은 칸마다 3개
  for (let i = 0; i < 42; i++) {
    const d = new Date(startD); d.setDate(startD.getDate() + i);
    const ds = ymd(d), inM = d.getMonth() === m;
    const day = evs.filter((e) => e.allDay ? (e.d <= ds && ds < (e.de > e.d ? e.de : ymd(new Date(new Date(e.d + 'T12:00:00').getTime() + 864e5)))) : e.d === ds);
    const cell = h('div', { cls: 'cal-cell' + (inM ? '' : ' out') + (ds === td ? ' today' : ''), title: data.connected ? '빈 곳을 누르면 이 날 일정 추가' : '',
      onclick: (e) => { if (data.connected && !e.target.closest('.chip')) eventModal(null, ds, data, redraw); } },
      h('div', { cls: 'cal-num' }, d.getDate() === 1 && !inM ? `${d.getMonth() + 1}월 1일` : String(d.getDate())),
      ...day.slice(0, per).map((e) => h('div', { cls: 'chip' + (e.allDay ? ' all' : ''), style: `--c:${e.color || '#8b5cf6'}`, title: `${e.title}${e.allDay ? '' : ' · ' + hm(e.t)}${e.location ? ' · ' + e.location : ''}`, onclick: () => eventModal(e, e.d, data, redraw) },
        h('span', { cls: 'chip-t' }, e.title || '(제목 없음)'), e.allDay ? null : h('span', { cls: 'chip-h' }, e.t))),
      day.length > per ? h('div', { cls: 'cal-more' }, `+${day.length - per}`) : null);
    grid.append(cell);
  }
  const nowHM = `${pad(now.getHours())}:${pad(now.getMinutes())}`;
  const list = h('div', { cls: 'cal-list' });
  const evRow = (e) => h('div', { cls: 'cal-ev', style: `--c:${e.color || '#8b5cf6'}`, onclick: () => eventModal(e, e.d, data, redraw) },
    h('div', { cls: 'cal-ev-t' }, e.title || '(제목 없음)'), e.allDay ? h('div', { cls: 'm' }, '하루 종일') : h('div', { cls: 'm' }, `${hm(e.t)}~${hm(e.te)}${e.location ? ' · ' + e.location : ''}`));
  const todays = evs.filter((e) => e.d === td && (e.allDay || e.te > nowHM));
  if (todays.length) list.append(h('div', { cls: 'cal-day' }, '오늘'), ...todays.slice(0, 4).map(evRow));
  let last = '', shown = 0;
  for (const e of evs.filter((x) => x.d > td && x.d <= ymd(new Date(now.getTime() + 14 * 864e5)))) {
    if (shown >= (big ? 12 : 6)) break;
    if (e.d !== last) { last = e.d; const dd = new Date(e.d + 'T12:00:00'); list.append(h('div', { cls: 'cal-day' }, `${dd.getMonth() + 1}월 ${dd.getDate()}일 ${WEEK[dd.getDay()]}요일`)); }
    list.append(evRow(e)); shown++;
  }
  if (!list.childNodes.length) list.append(empty('2주 안에 일정이 없어요'));
  wrap.append(headEl, h('div', { cls: 'cal-body' }, grid, list));
  return wrap;
}
function eventModal(e, dateStr, data, done) {
  const editable = !e || e.editable !== false;
  const title = h('input', { placeholder: '제목', value: e ? e.title : '' });
  const date = h('input', { type: 'date', value: e ? e.d : dateStr });
  const all = h('input', { type: 'checkbox' }); all.checked = e ? !!e.allDay : false;
  const st = h('input', { type: 'time', value: e && !e.allDay ? e.t : '10:00' });
  const en = h('input', { type: 'time', value: e && !e.allDay ? e.te : '11:00' });
  const loc = h('input', { placeholder: '장소', value: e ? e.location || '' : '' });
  const memo = h('textarea', { rows: 3, placeholder: '메모' }); memo.value = e ? (e.notes || '').replace(/\n— Rappo$/, '') : '';
  const cal = !e && (data.calendars || []).length ? h('select', {}, data.calendars.map((k) => h('option', { value: k.id, selected: k.id === data.defaultCal }, k.title))) : null;
  const sync = () => { st.disabled = en.disabled = all.checked || !editable; };
  all.addEventListener('change', sync); sync();
  [title, date, all, loc, memo].forEach((x) => { x.disabled = !editable; });
  const err = h('div', { cls: 'err' });
  const push = async (op, msg, close) => {
    try { await api('/api/calendar/edit', { method: 'POST', body: op }); close(); toast(msg); setTimeout(done, 3500); }
    catch (x) { err.textContent = x.message; }
  };
  formModal(e ? (editable ? '일정 고치기' : '일정 보기') : '새 일정', [title, h('div', { cls: 'fld-row' }, field('날짜', date), h('label', { cls: 'fld chk' }, all, h('span', {}, '하루 종일')), field('시작', st), field('끝', en)),
    loc, memo, cal ? field('캘린더', cal) : null, e ? h('div', { cls: 'm' }, `캘린더: ${e.calendar || ''}${editable ? '' : ' (읽기 전용)'}`) : null, err,
    h('div', { cls: 'm' }, '저장하면 메인 맥의 Rappo 가 맥 캘린더(구글 캘린더 포함)에 넣어요.')],
  (close) => [
    e && editable ? h('button', { cls: 'btn ghost danger', onclick: () => { if (window.confirm(`'${e.title}' 일정을 캘린더에서 지울까요? 구글 캘린더에서도 지워져요.`)) push({ op: 'delete', id: e.id }, '일정을 지웠어요 (곧 캘린더에 반영)', close); } }, '삭제') : null,
    h('span', { style: 'flex:1' }),
    h('button', { cls: 'btn', onclick: close }, '닫기'),
    editable ? h('button', { cls: 'btn pri', onclick: () => {
      if (!title.value.trim() || !date.value) { title.focus(); return; }
      const nx = (d) => { const x = new Date(d + 'T12:00:00'); x.setDate(x.getDate() + 1); return ymd(x); };
      push({ op: e ? 'update' : 'add', id: e ? e.id : undefined, title: title.value.trim(), allDay: all.checked,
        start: all.checked ? `${date.value}T00:00` : `${date.value}T${st.value || '10:00'}`, end: all.checked ? `${nx(date.value)}T00:00` : `${date.value}T${en.value || st.value || '11:00'}`,
        location: loc.value, notes: memo.value, calId: cal ? cal.value : undefined }, e ? '일정을 고쳤어요 (곧 캘린더에 반영)' : '일정을 넣었어요 (곧 캘린더에 반영)', close);
    } }, '저장') : null]);
}
async function calendarPage() {
  return [head('캘린더', '맥 캘린더 · 구글 캘린더 — 메인 맥의 Rappo 가 가져오고, 여기서 고치면 다시 넣어요'), await calendarCard(true)];
}

// 막대에 마우스를 올리면(폰은 누르면) 바로 위에 금액 말풍선. tips[i] = [이름, 금액, 건수(모르면 undefined)]
function barTips(box, cols, bar, tips) {
  const tip = document.createElement('div'); tip.className = 'sp-tip';
  const off = () => { tip.classList.remove('show'); cols.forEach((c) => c.classList.remove('hot')); };
  cols.forEach((col, i) => col.addEventListener('mouseenter', () => {
    const [name, v, n] = tips[i];
    off(); col.classList.add('hot');
    tip.textContent = '';
    for (const [tag, txt] of [['span', name], ['b', won(v)], ['span', n ? `${n}건` : v || n === undefined ? '' : '결제 없음']]) if (txt) { const e = document.createElement(tag); e.textContent = txt; tip.append(e); }
    let top = 0;                                   // 화면 배율(zoom)에 흔들리지 않게 offset 으로 잰다
    for (let e = col.querySelector(bar); e && e !== box; e = e.offsetParent) top += e.offsetTop;
    const w = tip.offsetWidth / 2;
    tip.style.left = Math.max(w, Math.min(box.clientWidth - w, col.offsetLeft + col.offsetWidth / 2)) + 'px';
    tip.style.top = top - 6 + 'px';
    tip.classList.add('show');
  }));
  box.addEventListener('mouseleave', off);
  box.append(tip);
  return box;
}
// 도넛 옆 분류 목록에 올려도 같은 조각이 가운데에 보이게
function linkDonut(svg, legend) {
  [...legend.children].forEach((el, i) => { el.addEventListener('mouseenter', () => svg.hot(i)); el.addEventListener('mouseleave', () => svg.hot(-1)); });
  return [svg, legend];
}

// 도넛 차트 (분류별) — 누르면 그 분류만, 마우스를 올리면 가운데에 그 분류의 금액·비율·건수. cats = [분류, 금액, 건수?]
function donut(cats, total, onPick) {
  const NS = 'http://www.w3.org/2000/svg', R = 54, C = 2 * Math.PI * R, sum = cats.reduce((a, x) => a + x[1], 0) || 1;
  const svg = document.createElementNS(NS, 'svg'); svg.setAttribute('viewBox', '0 0 140 140'); svg.setAttribute('class', 'donut');
  const bg = document.createElementNS(NS, 'circle'); bg.setAttribute('cx', 70); bg.setAttribute('cy', 70); bg.setAttribute('r', R); bg.setAttribute('class', 'donut-bg'); svg.append(bg);
  let off = 0;
  const segs = [];
  for (const [c, v] of cats) {
    const i = segs.length, len = v / sum * C, seg = document.createElementNS(NS, 'circle');
    seg.setAttribute('cx', 70); seg.setAttribute('cy', 70); seg.setAttribute('r', R);
    seg.setAttribute('stroke', CAT_COL[c] || '#8a8a93'); seg.setAttribute('class', 'donut-seg' + (spendCat && spendCat !== c ? ' dim' : ''));
    seg.setAttribute('stroke-dasharray', `${Math.max(0, len - 1.5)} ${C}`); seg.setAttribute('stroke-dashoffset', String(-off));
    seg.setAttribute('aria-label', `${c} ${won(v)} (${Math.round(v / sum * 100)}%)`);
    seg.addEventListener('mouseenter', () => svg.hot(i)); seg.addEventListener('mouseleave', () => svg.hot(-1)); segs.push(seg);
    seg.addEventListener('click', () => { if (onPick) return onPick(c); spendCat = spendCat === c ? '' : c; render(); });
    svg.append(seg); off += len;
  }
  const tx = (y, txt, cls) => { const e = document.createElementNS(NS, 'text'); e.setAttribute('x', 70); e.setAttribute('y', y); e.setAttribute('class', cls); e.textContent = txt; svg.append(e); };
  const sel = spendCat && cats.find((x) => x[0] === spendCat);
  svg.hot = (i) => {
    svg.querySelectorAll('text').forEach((e) => e.remove());
    segs.forEach((e, k) => { e.classList.toggle('hot', k === i); e.classList.toggle('fade', i >= 0 && k !== i); });
    if (i < 0) { tx(64, sel ? spendCat : '이번 달', 'donut-l'); tx(84, won(sel ? sel[1] : total), 'donut-v'); return; }
    const [c, v, n] = cats[i];
    tx(56, CAT_NAME[c] || c, 'donut-l'); tx(75, won(v), 'donut-v'); tx(91, `${Math.round(v / sum * 100)}%${n ? ` · ${n}건` : ''}`, 'donut-l');
  };
  svg.hot(-1);
  return svg;
}
// ---------- 💳 소비 대시보드 (현대카드 승인 문자·이용내역 — Rappo 가 소비/YYYY-MM.md 로) ----------
let spendMonth = '', spendCat = '', spendPay = '';
const payKind = (p) => (/페이머니/.test(p.card) ? '카카오페이 페이머니' : /현대카드/.test(p.card) ? '현대카드' : /신한/.test(p.card) ? '신한카드' : p.card && p.card !== '-' ? p.card : '기타');
const CAT_NAME = { 생활: '생활', 의료: '의료', 사치: '사치', 여가: '여가', 사교: '사교', 기타: '기타' };
const CAT_COL = { 생활: '#5ea2ff', 의료: '#4cd387', 사치: '#b78cff', 여가: '#ffb340', 사교: '#ff7eb6', 기타: '#8a8a93', 업무: '#3fd1c7' };
async function spendPage() {
  const d = await api('/api/spend?month=' + encodeURIComponent(spendMonth));
  spendMonth = d.month;
  if (d.allCats) spendCats = d.allCats;
  const [y, m] = d.month.split('-').map(Number);
  const nav = (k) => () => { spendMonth = k; spendCat = ''; spendPay = ''; render(); };
  const diff = d.lastSame ? Math.round((d.total - d.lastSame) / Math.abs(d.lastSame) * 100) : null;
  const left = d.budget ? d.budget - d.total : 0;
  const kpis = h('div', { cls: 'grid g4' },
    kpi('card', `${m}월 지출`, won(d.total), `${d.count}건`, d.budget && d.total > d.budget ? 'red' : 'violet', null),
    kpi('wallet', d.budget ? '예산 남음' : '예산', d.budget ? won(left) : '—', d.budget ? `예산 ${won(d.budget)} · ${Math.round(d.total / d.budget * 100)}% 씀` : '옵시디언 소비 대시보드에서 정해요', d.budget && left < 0 ? 'red' : 'green', null),
    kpi('clock', '지난달 같은 날까지', won(d.lastSame), diff === null ? '지난달 기록 없음' : `${diff >= 0 ? diff + '% 더' : -diff + '% 덜'} 썼어요`, diff > 0 ? 'amber' : 'blue', null),
    kpi('calendar', '하루 평균', won(d.count ? d.total / Math.max(1, d.isNow ? d.dayN : d.days) : 0), d.isNow ? `${d.dayN}일 기준` : `${d.days}일 기준`, 'blue', null));
  // 날짜별 막대
  const perDay = {}, dayN = {}, catN = {};         // 금액·건수: 취소된 결제와 취소는 빼고 (옵시디언과 같게)
  for (const p of d.list) if (p.amount > 0 && !p.canceledBy) { const k = Number(p.date.slice(8)); perDay[k] = (perDay[k] || 0) + p.amount; dayN[k] = (dayN[k] || 0) + 1; catN[p.cat] = (catN[p.cat] || 0) + 1; }
  const vals = Object.values(perDay), max = Math.max(1, ...vals);
  const chart = h('div', { cls: 'sp-chart' }, ...Array.from({ length: d.days }, (_, i) => {
    const day = i + 1, v = perDay[day] || 0;
    return h('div', { cls: 'sp-col' + (d.isNow && day === d.dayN ? ' today' : '') + (d.isNow && day > d.dayN ? ' future' : ''), 'aria-label': `${m}/${day} ${won(v)}` },
      h('div', { cls: 'sp-bar' }, h('i', { style: `height:${v > 0 ? Math.max(3, v / max * 100) : 0}%` })), h('div', { cls: 'sp-lab' }, day === 1 || day % 5 === 0 ? String(day) : ''));
  }));
  barTips(chart, [...chart.children], '.sp-bar > i', Array.from({ length: d.days }, (_, i) => [`${m}월 ${i + 1}일 (${WEEK[new Date(y, m - 1, i + 1).getDay()]})`, perDay[i + 1] || 0, dayN[i + 1] || 0]));
  const byDay = card('날짜별', null, null, chart);
  const cmax = Math.max(1, ...d.cats.map((c) => c[1]));
  const byCat = card('분류별', d.cats.length, null, d.cats.length ? h('div', { cls: 'donut-wrap' }, linkDonut(donut(d.cats.map(([c, v]) => [c, v, catN[c]]), d.total),
    h('div', { cls: 'list donut-legend' }, d.cats.map(([c, v]) => h('div', { cls: 'sp-cat' + (spendCat === c ? ' on' : ''), onclick: () => { spendCat = spendCat === c ? '' : c; render(); } },
      h('div', { cls: 'sp-cat-top' }, h('span', { cls: 'dot', style: `background:${CAT_COL[c] || '#8a8a93'}` }), h('span', { cls: 't' }, CAT_NAME[c] || c), h('b', {}, won(v)), h('span', { cls: 'm' }, `${Math.round(v / Math.max(1, d.cats.reduce((a, x) => a + x[1], 0)) * 100)}%`))))))) : empty('이 달 결제가 없어요'));
  const shops = card('많이 쓴 곳', d.shops.length, null, d.shops.length ? h('div', { cls: 'list' }, d.shops.map(([nm, v, n], i) => h('div', { cls: 'row' },
    h('span', { cls: 'rank' }, String(i + 1)), h('span', { cls: 't' }, nm), h('span', { cls: 'm' }, `${n}건`), h('b', {}, won(v))))) : empty('이 달 결제가 없어요'));
  // 무엇으로 냈는지: 현대카드 · 신한카드 · 카카오페이 페이머니 따로
  const pk = {};
  for (const p of d.list) { const e = pk[payKind(p)] = pk[payKind(p)] || { v: 0, n: 0 }; e.v += p.amount; if (p.amount > 0 && !p.canceledBy) e.n++; }
  if (spendPay && !pk[spendPay]) spendPay = '';
  const byPay = Object.keys(pk).length > 1 ? card('결제 수단별', null, null, h('div', { cls: 'list' }, Object.entries(pk).sort((a, b) => b[1].v - a[1].v).map(([k, e]) =>
    h('div', { cls: 'row click' + (spendPay === k ? ' on' : ''), title: '눌러서 이것만 보기', onclick: () => { spendPay = spendPay === k ? '' : k; render(); } },
      h('span', { cls: 'dot', style: `background:${/카카오페이/.test(k) ? '#ffd400' : k === '현대카드' ? '#5ea2ff' : k === '신한카드' ? '#4cd387' : '#8a8a93'}` }), h('span', { cls: 't' }, k), h('span', { cls: 'm' }, `${e.n}건`), h('b', {}, won(e.v)))))) : null;
  const lst = d.list.filter((p) => (!spendCat || p.cat === spendCat) && (!spendPay || payKind(p) === spendPay));
  const list = h('div', { cls: 'card' }, h('div', { cls: 'card-h' }, h('span', { cls: 'card-t' }, `결제 내역 ${lst.length}건`),
      spendCat || spendPay ? h('a', { cls: 'more', onclick: () => { spendCat = ''; spendPay = ''; render(); } }, `${[spendPay, CAT_NAME[spendCat] || spendCat].filter(Boolean).join(' · ')} 만 보는 중 · 모두 보기`) : null),
    h('div', { cls: 'list' }, lst.length ? lst.map((p) => h('div', { cls: 'row click' + (p.canceledBy || p.cancels ? ' canceled' : ''), title: '눌러서 분류 · 메모', onclick: (e) => spendPop(e.currentTarget, p) },
      h('span', { cls: 'm', style: 'min-width:74px' }, `${p.date.slice(5).replace('-', '/')} ${p.time}`),
      h('span', { cls: 'dot', style: `background:${CAT_COL[p.cat] || '#8a8a93'}` }),
      h('div', { cls: 't2' }, h('div', { cls: 'a' }, shopName(p)), h('div', { cls: 'b' }, [CAT_NAME[p.cat] || p.cat, p.payMemo, p.memo, p.card].filter(Boolean).join(' · '))),
      p.canceledBy ? h('span', { cls: 'pill' }, '취소됨') : p.cancels ? h('span', { cls: 'pill green' }, '결제 취소') : null,
      h('b', { cls: p.amount < 0 ? 'neg' : '' }, won(p.amount)))) : [empty('결제가 없어요')]));
  const ymax = Math.max(1, ...d.year.map((x) => x[1]));
  const ybars = h('div', { cls: 'sp-year' }, d.year.map(([k, v]) => h('div', { cls: 'sp-ycol' + (k === d.month ? ' on' : ''), 'aria-label': `${k} ${won(v)}`, onclick: nav(k) },
    h('div', { cls: 'sp-yv' }, v ? `${Math.round(v / 10000)}만` : ''), h('div', { cls: 'sp-bar' }, h('i', { style: `height:${v > 0 ? Math.max(3, v / ymax * 100) : 0}%` })), h('div', { cls: 'sp-lab' }, `${Number(k.slice(5))}월`))));
  const year = card(`${y}년 달마다`, null, null, barTips(ybars, [...ybars.children], '.sp-bar > i', d.year.map(([k, v, n]) => [`${Number(k.slice(5))}월`, v, n])));
  return [head('소비 대시보드', '현대카드 승인 문자·이용내역, 신한카드 카톡 알림, 카카오페이 페이머니 결제에서 모았어요',
      h('button', { cls: 'btn', onclick: nav(d.prev), 'aria-label': '이전 달' }, icon('back', 14)),
      h('span', { cls: 'sp-month' }, `${y}년 ${m}월`),
      h('button', { cls: 'btn', onclick: nav(d.next), 'aria-label': '다음 달' }, icon('arrow', 14)),
      d.isNow ? null : h('button', { cls: 'btn', onclick: nav('') }, '이번 달')),
    d.hasAny ? kpis : card(null, null, null, empty('아직 결제 내역이 없어요. 현대카드 이용내역(엑셀)을 메인 맥의 「소비/가져오기」 폴더에 넣으면 다음 정리 때 들어가요.')),
    h('div', { cls: 'grid g21 mt' }, byDay, byCat),
    h('div', { cls: 'grid g12 mt' }, h('div', { cls: 'stack' }, byPay, shops, year), list)];
}

// ---------- 🖥 맥 관리 (관리자만): Mac mini 의 Rappo 앱 — 상태 · 정리하기 · 설정 · 화면 끄기 · 잠 안 자기 ----------
// 서버는 명령을 파일로 앱에 넘기고, 앱이 확인한 뒤 한다 (설정은 앱이 저장). 이 화면에 있는 동안 5초마다 새로.
let macTimer = null;
const MAC_SEL = {
  kakaoMode: [[0, '변경 감지'], [1, '정해진 주기'], [2, '둘 다']],
  intervalMin: [10, 15, 30, 60, 120, 240].map((v) => [v, v < 60 ? `${v}분마다` : `${v / 60}시간마다`]),
  recordMode: [[0, '자동'], [1, '변경 감지'], [2, '주기 확인'], [3, '둘 다']],
  pollMin: [1, 2, 5, 10, 15, 30].map((v) => [v, `${v}분마다`]),
  runMode: [[0, '실시간'], [1, '받아 적기는 바로 · AI 는 정한 시간'], [2, '모두 정한 시간에']],
  winStart: Array.from({ length: 24 }, (_, i) => [i, `${i}시`]),
  winEnd: Array.from({ length: 24 }, (_, i) => [i, `${i}시`]),
  busyCpu: [30, 40, 50, 60, 70, 80, 90].map((v) => [v, `${v}%`]),
  busyGpu: [20, 30, 40, 50, 60, 70, 80].map((v) => [v, `${v}%`]),
};
async function macCmd(body, btn) {
  if (btn) btn.disabled = true;
  try { const r = await api('/api/mac', { method: 'POST', body }); toast(r.msg || (r.ok ? '했어요' : '못 했어요')); }
  catch (x) { toast(x.message); }
  finally { if (btn) btn.disabled = false; }
  if (page === 'mac') render();
}
async function macPage() {
  clearInterval(macTimer);
  macTimer = setInterval(() => {
    if (page !== 'mac') { clearInterval(macTimer); return; }
    const a = document.activeElement;
    if (document.querySelector('.pal-bg') || (a && /^(INPUT|SELECT|TEXTAREA)$/.test(a.tagName))) return;
    const y = document.scrollingElement.scrollTop; render().then(() => { document.scrollingElement.scrollTop = y; });
  }, 5000);
  const st = await api('/api/mac').catch((x) => ({ ok: false, error: x.message }));
  const top = head('맥 관리', 'Mac mini 의 Rappo 앱 — 정리하기 · 설정 · 화면 끄기');
  if (!st.ok) return [top, card(null, null, null, empty(st.error || '상태를 못 받았어요'))];
  const S = st.settings || {}, L = st.load || {};
  const STATE = { running: ['정리 중', 'blue'], idle: ['대기 중', 'green'], busy: ['바빠서 미룸', 'amber'], deferred: ['정한 시간에 몰아서', 'violet'] };
  const [stT, stC] = st.stale ? ['앱 응답 없음', 'red'] : STATE[st.state] || [st.state, ''];
  const pct = (v) => (v === null || v === undefined ? '—' : `${Math.round(v)}%`);
  const meter = (label, v, max) => h('div', { cls: 'mac-meter' }, h('div', { cls: 'mm-top' }, h('span', {}, label), h('b', {}, pct(v)), max ? h('span', { cls: 'm' }, `기준 ${Math.round(max)}%`) : null),
    h('div', { cls: 'bar' + (v > max ? ' over' : '') }, h('i', { style: `width:${Math.min(100, v || 0)}%` }), max ? h('em', { style: `left:${max}%` }) : null));
  const stateCard = card('상태', null, null,
    h('div', { cls: 'mac-state' }, h('span', { cls: 'pill ' + stC }, stT), ((line) => (line && line.replace(/…$/, '') !== stT ? h('span', { cls: 'mac-line' }, line) : null))((st.statusLine || '').replace(/^[●⚠️]\s*/u, ''))),
    st.busyReason ? h('div', { cls: 'm' }, `미룬 이유: ${st.busyReason} — 2분마다 다시 봐요`) : null,
    h('div', { cls: 'mac-kv' },
      h('span', {}, '마지막 정리'), h('b', {}, st.lastRun ? st.lastRun + (st.lastError ? ' (문제 있음)' : '')
        : ((m) => (m ? `${m[1].slice(5).replace('-', '/')} ${m[2]} (로그)` : '아직 없음'))([...(st.logTail || [])].reverse().map((l) => /^─+ (\d{4}-\d{2}-\d{2}) (\d{2}:\d{2})/.exec(l)).find(Boolean))),
      h('span', {}, '전체 디스크 접근'), h('b', { cls: st.fullDiskAccess ? '' : 'neg' }, st.fullDiskAccess ? '있음' : '없음 — 카톡을 못 읽어요'),
      h('span', {}, '다른 기기 접속'), h('b', {}, st.server ? '켜짐' : '꺼짐'),
      h('span', {}, '상태 받은 때'), h('b', {}, `${st.age}초 전`)),
    meter('CPU (1분 평균)', L.cpu, L.cpuMax), meter('GPU (1분 평균)', L.gpu, L.gpuMax),
    h('div', { cls: 'mac-kv' }, h('span', {}, '메모리'), h('b', { cls: L.pressure >= 2 ? 'neg' : '' }, L.pressure >= 4 ? '위험' : L.pressure >= 2 ? '경고 (정리를 미뤄요)' : '정상')));
  const btn = (label, ic, body, pri) => { const b = h('button', { cls: 'btn' + (pri ? ' pri' : ''), onclick: () => macCmd(body, b) }, icon(ic, 14), label); return b; };
  const awake = h('input', { type: 'checkbox', checked: !!st.keepAwake, onchange: (e) => macCmd({ op: 'keepAwake', on: e.target.checked }) });
  const actCard = card('지금 하기', null, null,
    h('div', { cls: 'mac-acts' }, btn('지금 정리하기', 'spark', { op: 'run' }, true), btn('녹취만 정리', 'mic', { op: 'runRecord' }), btn('화면 끄기', 'pause', { op: 'displayOff' }),
      h('button', { cls: 'btn', onclick: (e) => { if (window.confirm('메인 맥을 잠재울까요?\n자는 동안 카톡·녹취 정리와 라포 서버가 멈춰요. 폰 라포 앱의 ⏰ 맥 깨우기로 다시 켤 수 있어요.')) macCmd({ op: 'sleep' }, e.currentTarget); } }, icon('clock', 14), '잠자기'),
      canUnlock() ? h('button', { cls: 'btn', onclick: () => { location.href = 'rappo://unlock'; } }, icon('check', 14), '잠금 풀기') : null),
    h('label', { cls: 'mac-toggle' }, awake, h('span', {}, h('b', {}, '잠 안 자기'), h('span', { cls: 'm' }, '컴퓨터는 깨어 있고(정리 · 서버 계속) 화면만 꺼질 수 있어요'))));
  const sel = (key) => h('select', { onchange: (e) => macCmd({ op: 'set', key, value: Number(e.target.value) }) },
    MAC_SEL[key].map(([v, t]) => h('option', { value: v, selected: Number(S[key]) === v }, t)).concat(MAC_SEL[key].some(([v]) => v === Number(S[key])) ? [] : [h('option', { value: S[key], selected: true }, String(S[key]))]));
  const tgl = (key) => h('input', { type: 'checkbox', checked: !!S[key], onchange: (e) => macCmd({ op: 'set', key, value: e.target.checked }) });
  const row = (label, ctl, hint) => h('div', { cls: 'mac-row' }, h('div', {}, h('div', {}, label), hint ? h('div', { cls: 'm' }, hint) : null), ctl);
  const setCard = card('Rappo 앱 설정', null, null,
    row('카톡 정리', tgl('kakaoOn')), row('AI 요약', tgl('summary'), '끄면 받아 적기만'),
    row('카톡 반영', sel('kakaoMode')), row('카톡 주기', sel('intervalMin'), '정해진 주기일 때'),
    row('녹취 감시', sel('recordMode'), '자동 = 나스면 주기 확인'), row('녹취 확인 주기', sel('pollMin')),
    row('정리 시간', sel('runMode')), row('몰아서 정리 시작', sel('winStart')), row('몰아서 정리 끝', sel('winEnd')),
    row('바쁘면 미루기', tgl('busyCheck'), '게임 등으로 바쁘면 자동 정리를 미뤄요'), row('CPU 기준', sel('busyCpu')), row('GPU 기준', sel('busyGpu')),
    row('화면 끄기 단축키', tgl('hotkeyOn'), S.hotkeyError ? '⚠️ ' + S.hotkeyError : `맥에서 ${S.hotkeyText || '⌥L'} — 키 조합은 맥의 Rappo 설정에서 바꿔요`));
  const pre = h('pre', { cls: 'mac-log' }, (st.logTail || []).join('\n') || '로그가 없어요');
  setTimeout(() => { pre.scrollTop = pre.scrollHeight; }, 0);      // 최신 줄이 보이게
  const logCard = card('마지막 정리 로그', null, null, pre);
  return [top, h('div', { cls: 'grid g2 mac-grid' }, h('div', { cls: 'stack' }, stateCard, actCard), setCard), h('div', { cls: 'mt' }), logCard];
}
const PAGES = { mac: macPage, spend: spendPage, home: homePage, tasks: tasksPage, calendar: calendarPage, para: paraPage, people: peoplePage, person: personPage, search: searchPage, account: accountPage };
let drawSeq = 0;
/** quiet === true: 이미 보이는 화면을 새 내용으로만 (쓰는 중이면 다음 차례로 · 그사이 움직인 자리 그대로) */
async function render(quiet) {
  quiet = quiet === true;
  const seq = ++drawSeq;
  if (!$root.querySelector('.shell')) $root.replaceChildren(shell([h('div', { cls: 'skel' }, '불러오는 중…')]));
  try {
    if (!cache.host) {
      const d = await api('/api/home');
      cache.host = d.host;
      cache.badges = { home: d.tasks.open || '', people: d.mailCount || '' };
    }
    if (!cache.favs) cache.favs = (await api('/api/favorites').catch(() => ({ items: [] }))).items;
    if (seq !== drawSeq) return;
    cache.curNote = ''; cache.curMail = '';
    const content = await PAGES[page]();
    if (seq !== drawSeq) return;
    if (quiet) {
      const a = document.activeElement;
      if (navTop() || document.querySelector('.suggest:not(:empty)') || (a && (/^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName) || a.isContentEditable))) { liveAgain = true; return; }
    }
    const y = quiet ? navY() : null;
    $root.replaceChildren(shell(content));
    if (y) navScroll(y);
  } catch (e) {
    if (e.message === 'login' || seq !== drawSeq || quiet) return;
    $root.replaceChildren(shell([empty(`불러오지 못했어요: ${e.message}`)]));
  }
  navMark();
}
// ---------- 바로 반영: 30초마다 메인 맥의 데이터가 바뀌었는지 보고, 바뀌었으면 지금 화면을 다시 그린다 ----------
// 노트 편집 중이거나 창·작은 창이 열려 있거나 글자를 치는 중이면 다음 차례로 미룸. 스크롤 위치는 그대로.
let liveStamp = '';
const LIVE_PAGES = new Set(['home', 'para', 'people', 'person', 'spend', 'tasks', 'calendar']);
async function liveTick() {
  if (document.visibilityState !== 'visible' || !me || !me.ok) return;
  prefSync().then((ch) => { if (ch) prefRedraw(); });   // 다른 기기에서 바꾼 화면 설정
  let v = '';
  try { v = (await api('/api/stamp')).v; } catch (e) { return; }
  if (!liveStamp) { liveStamp = v; return; }
  if (v === liveStamp && !liveAgain) return;
  if (busyNow()) return;              // liveStamp 를 그대로 둬서 다음 차례에 다시 시도
  liveAgain = v !== liveStamp;        // 서버가 새로 읽는 중이면 먼저 본 것을 줄 수 있어 한 번 더
  liveStamp = v;
  cache.host = null;                  // 배지(남은 할 일 · 메일 수)도 새로
  await keepScroll(render);
}
let liveAgain = false;
function busyNow() {
  const a = document.activeElement;
  return !!(cache.curNote || cache.curMail || !LIVE_PAGES.has(page) || document.querySelector('.pal-bg, .pop, .suggest:not(:empty)')
    || (a && (/^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName) || a.isContentEditable)));
}
async function keepScroll(fn) {
  const sc = document.scrollingElement, main = document.querySelector('.main'), y = sc.scrollTop, my = main ? main.scrollTop : 0;
  await fn();
  sc.scrollTop = y;
  const m2 = document.querySelector('.main'); if (m2) m2.scrollTop = my;
}
setInterval(liveTick, 30000);
window.addEventListener('online', liveTick);   // 다시 연결되면 못 보낸 설정부터
/** 화면 설정이 서버 값으로 바뀌었을 때: 쓰는 중이 아니면 다시 그림 */
function prefRedraw() {
  const a = document.activeElement;
  if (cache.curNote || document.querySelector('.pal-bg, .pop') || (a && (/^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName) || a.isContentEditable))) return;
  keepScroll(render);
}
document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') liveTick(); });

// ---------- 뒤로 가기: 화면 · 노트 · 메일을 옮길 때마다 기록을 남겨, 폰의 뒤로 가기로 바로 앞 화면에 (보던 자리 그대로) ----------
// 창(새 할 일 · 속성 · 검색 · 폰의 AI 패널)이 떠 있으면 뒤로 = 그 창만 닫기. 맨 처음 화면에서 뒤로 = 앱 나가기.
// history.state.nav = { i 깊이, key 화면, prev 바로 앞 화면, page · person · note · mail 다시 열 것, y 보던 자리, layer 창 }
try { history.scrollRestoration = 'manual'; } catch (e) { /* */ }
let navCur = null, navBusy = 0, navTodo = false, navAI = false, navTimer = null;
const navKey = () => (cache.curNote ? 'n:' + cache.curNote : cache.curMail ? 'm:' + cache.curMail : 'p:' + page + (page === 'person' ? ':' + cache.person : ''));
const navY = () => { const m = document.querySelector('.main'); return [document.scrollingElement.scrollTop, m ? m.scrollTop : 0]; };
const navScroll = (y) => { document.scrollingElement.scrollTop = y[0]; const m = document.querySelector('.main'); if (m) m.scrollTop = y[1]; };
const navEls = new Map();      // 그려 둔 화면: 뒤로 가면 기다리지 않고 바로 보여 준다 (새 내용은 뒤이어)
const navTop = () => { const l = document.querySelectorAll('body > .pal-bg, body > .pop:not(.slash)'); return l[l.length - 1] || (navAI && aiOpen && matchMedia('(max-width: 820px)').matches ? 'ai' : null); };
function navPut(st, push) {
  if (push && navCur) history.replaceState({ nav: navCur }, '');      // 떠나는 화면의 보던 자리
  navCur = st; history[push ? 'pushState' : 'replaceState']({ nav: st }, '');
}
/** 기록만 n 칸 되돌린다 (화면은 이미 그려져 있음) */
function navDrop(n) { navBusy = n; history.go(-n); setTimeout(() => { if (navBusy) { navBusy = 0; navFlush(); } }, 800); }
function navFlush() { if (navTodo) { navTodo = false; navMark(); } navLayer(); }
/** 화면을 그린 뒤마다: 다른 화면이 됐으면 기록을 남긴다 */
function navMark() {
  if (!cache.curNote && !cache.curMail) {
    navEls.delete(navKey()); navEls.set(navKey(), $root.firstElementChild);
    if (navEls.size > 6) navEls.delete(navEls.keys().next().value);
  }
  if (navBusy) { navTodo = true; return; }
  const key = navKey(), st = { i: 0, key, prev: null, page, person: cache.person, note: cache.curNote, mail: cache.curMail, y: [0, 0] };
  if (!navCur) return navPut({ ...st, i: history.state && history.state.nav ? history.state.nav.i : 0 }, false);
  if (!history.state || !history.state.nav) return key === navCur.key ? navDrop(1) : navPut({ ...st, i: navCur.i + 1, prev: navCur.key }, false);   // 위젯이 #view=… 로 연 화면
  if (key === navCur.key) return;
  if (navCur.layer) {                                                     // 창에서 바로 다른 화면으로: 창이 쓰던 칸을 그 화면이 쓴다
    if (navTop()) return;
    clearTimeout(navTimer); navTimer = null;
    if (key === navCur.prev) return navDrop(2);
    return navPut({ ...st, i: navCur.i, prev: navCur.key }, false);
  }
  if (key === navCur.prev && navCur.i > 0) return navDrop(1);             // 바로 앞 화면으로 돌아온 것
  navPut({ ...st, i: navCur.i + 1, prev: navCur.key }, true);
}
/** 창이 열리고 닫힐 때 */
function navLayer() {
  if (!navCur || navBusy) return;
  const on = !!navTop();
  if (on) { clearTimeout(navTimer); navTimer = null; }
  if (on && !navCur.layer) navPut({ ...navCur, i: navCur.i + 1, layer: true }, true);
  else if (!on && navCur.layer && !navTimer) navTimer = setTimeout(() => { navTimer = null; if (navCur.layer && !navTop() && !navBusy) navDrop(1); }, 80);
}
new MutationObserver(navLayer).observe(document.body, { childList: true });
for (const ev of ['scroll', 'pointerdown', 'click']) document.addEventListener(ev, () => { if (navCur && !navBusy) navCur.y = navY(); }, true);   // 보던 자리
/** 화면 안의 '돌아가기' 단추 */
function navBack(back) {
  if (navCur && navCur.i > 0 && !navCur.layer && !navBusy) return history.back();
  page = back; navCur = null; render();
}
window.addEventListener('popstate', async (e) => {
  const st = e.state && e.state.nav;
  if (!st || !me.ok) return;
  const from = navCur;
  navCur = st;
  if (navBusy) { navBusy = 0; return navFlush(); }
  if (from && from.layer) {                                              // 창만 닫기
    const top = navTop();
    if (top === 'ai') toggleAI(false);
    else if (top && top.classList.contains('pal-bg')) top.click();
    else if (top && top.closePop) top.closePop();
    else if (top) { document.body.dispatchEvent(new MouseEvent('mousedown', { bubbles: true })); if (top.isConnected) top.remove(); }
    if (from.key === st.key) return navLayer();
  }
  if (st.layer && !navTop()) { navCur = { ...navCur, layer: false }; }   // '앞으로'로 닫힌 창에 온 것
  noteSeq++; noteKey = null;
  document.querySelectorAll('body > .pal-bg, body > .pop').forEach((x) => x.remove());
  if (edFlush) await edFlush();
  if (navCur.key !== st.key) return;
  const y = st.y || [0, 0];
  page = st.page; cache.person = st.person;
  if (st.note) { await openNote(st.note); if (navCur.key === st.key && cache.curNote !== st.note) await render(); }
  else if (st.mail) { await openMail(st.mail); if (navCur.key === st.key && cache.curMail !== st.mail) await render(); }
  else {
    const old = navEls.get(st.key);
    if (old && !old.isConnected) {
      cache.curNote = ''; cache.curMail = '';
      old.append(aiPanel()); old.classList.toggle('ai-open', aiOpen); old.querySelector('.ai-toggle')?.classList.toggle('on', aiOpen);
      $root.replaceChildren(old); navScroll(y);
      return render(true);
    }
    await render();
  }
  if (navCur.key === st.key) navScroll(y);
});

// 주소에 #note=… 가 있으면 그 노트를 바로 편집기로 (새 창에서 쓰기 · 노트 링크 공유)
function noteFromHash() {
  const m = /#note=([^&]+)(&new=1)?/.exec(location.hash);
  if (!m) return null;
  history.replaceState(null, '', location.pathname);
  if (m[2]) cache.focusEnd = true;
  return decodeURIComponent(m[1]);
}
// 주소에 #view=para 같은 게 있으면 그 화면으로 (폰 위젯에서 바로 열기)
function viewFromHash() {
  const m = /#view=(\w+)/.exec(location.hash);
  if (!m) return null;
  history.replaceState(null, '', location.pathname);
  // 메뉴에 없는 화면도 위젯에서 바로: 할 일 목록 · 연락 · 캘린더 · 찾기 (맥 관리는 관리자 메뉴에 있을 때만)
  return NAV.some((x) => x[0] === m[1]) || ['tasks', 'people', 'calendar', 'search'].includes(m[1]) ? m[1] : null;
}
window.addEventListener('hashchange', () => {
  if (!me.ok) return;
  const v = viewFromHash(); if (v) { page = v; return render(); }
  const p2 = noteFromHash(); if (p2) openNote(p2);
});
async function start() {
  me = await api('/api/me').catch(() => ({}));
  if (!me.ok) return login();
  prefSync().then((ch) => { if (ch) prefRedraw(); });   // 화면 설정을 서버 값으로 (기다리지 않고 먼저 그림)
  if (me.admin && !NAV.some((x) => x[0] === 'mac')) NAV.push(['mac', 'gear', '맥 관리', 'c-orange']);   // 관리자만
  const v = viewFromHash(); if (v) page = v;
  const path = noteFromHash();
  if (path) { await render(); snapSettle(); return openNote(path); }
  await render();
  snapSettle();
}
start();
