// Rappo 노트 편집기 — 노션처럼: 쓰는 동안 바로 꾸며진 모습, 마크다운 단축 입력, '/' 메뉴, 표·데이터베이스.
// 파일은 마크다운 그대로 저장한다. 손대지 않은 줄은 원래 글자 그대로 둔다 (옵시디언과 다툼 없게).
'use strict';

// ---------- 마크다운 ↔ 블록 ----------
const LIST_RE = /^(\s*)([-*+]|\d+[.)])\s+(?:\[( |x|X)\]\s+)?(.*)$/;
function indentOf(ws) { return Math.floor(ws.replace(/\t/g, '  ').length / 2); }
function parseBlocks(md) {
  const L = md.replace(/\r/g, '').split('\n');
  if (L.length && L[L.length - 1] === '') L.pop();
  const out = [];
  for (let i = 0; i < L.length; i++) {
    const l = L[i];
    const fence = /^(\s*)(```+|~~~+)\s*([\w-]*)\s*$/.exec(l);
    if (fence) {
      let j = i + 1;
      while (j < L.length && !L[j].trim().startsWith(fence[2])) j++;
      const body = L.slice(i + 1, j).join('\n');
      out.push({ type: fence[3] === 'base' ? 'base' : 'code', lang: fence[3], text: body, src: L.slice(i, Math.min(j + 1, L.length)).join('\n') });
      i = j; continue;
    }
    if (/^\s*\|.*\|\s*$/.test(l) && i + 1 < L.length && /^\s*\|?\s*:?-{2,}/.test(L[i + 1])) {
      let j = i; const rows = [];
      while (j < L.length && /^\s*\|.*\|\s*$/.test(L[j])) { if (j !== i + 1) rows.push(splitRow(L[j])); j++; }
      out.push({ type: 'table', rows, src: L.slice(i, j).join('\n') }); i = j - 1; continue;
    }
    let m;
    if ((m = /^(#{1,6})\s+(.*)$/.exec(l))) { out.push({ type: 'h' + Math.min(3, m[1].length), text: m[2], src: l }); continue; }
    if (/^\s*([-*_])(\s*\1){2,}\s*$/.test(l)) { out.push({ type: 'hr', src: l }); continue; }
    if ((m = LIST_RE.exec(l))) {
      const num = /\d/.test(m[2]);
      out.push({ type: m[3] !== undefined ? 'todo' : num ? 'num' : 'bullet', checked: /x/i.test(m[3] || ''), indent: indentOf(m[1]), text: m[4], src: l });
      continue;
    }
    if ((m = /^>\s?(.*)$/.exec(l))) { out.push({ type: 'quote', text: m[1], src: l }); continue; }
    out.push({ type: 'p', text: l, src: l });
  }
  return out;
}
function splitRow(l) {
  const s = l.trim().replace(/^\|/, '').replace(/\|$/, '');
  const cells = []; let cur = '', esc = false;
  for (const ch of s) { if (ch === '|' && !esc) { cells.push(cur.trim()); cur = ''; } else { cur += ch; } esc = ch === '\\'; }
  cells.push(cur.trim());
  return cells;
}
function blockMd(b) {
  if (!b.dirty && b.src !== undefined) return b.src;
  const ind = '  '.repeat(b.indent || 0);
  switch (b.type) {
    case 'h1': return '# ' + b.text;
    case 'h2': return '## ' + b.text;
    case 'h3': return '### ' + b.text;
    case 'hr': return '---';
    case 'bullet': return `${ind}- ${b.text}`;
    case 'num': return `${ind}${b.n || 1}. ${b.text}`;
    case 'todo': return `${ind}- [${b.checked ? 'x' : ' '}] ${b.text}`;
    case 'quote': return '> ' + b.text;
    case 'code': return '```' + (b.lang || '') + '\n' + b.text + '\n```';
    case 'base': return '```base\n' + b.text.replace(/\n+$/, '') + '\n```';
    case 'table': {
      const w = Math.max(1, ...b.rows.map((r) => r.length));
      const row = (r) => '| ' + Array.from({ length: w }, (_, i) => (r[i] || '').replace(/\|/g, '\\|').replace(/\n/g, ' ')).join(' | ') + ' |';
      return [row(b.rows[0] || []), '| ' + Array(w).fill('---').join(' | ') + ' |', ...b.rows.slice(1).map(row)].join('\n');
    }
    default: return b.text;
  }
}
function blocksMd(blocks) {
  // 번호 목록은 들여쓰기별로 다시 번호 매기기 (고친 줄만)
  const cnt = {};
  for (const b of blocks) {
    if (b.type === 'num') { const k = b.indent || 0; cnt[k] = (cnt[k] || 0) + 1; b.n = cnt[k]; for (const x of Object.keys(cnt)) if (Number(x) > k) delete cnt[x]; }
    else if (b.type !== 'bullet' && b.type !== 'todo') for (const x of Object.keys(cnt)) delete cnt[x];
  }
  return blocks.map(blockMd).join('\n') + '\n';
}

// ---------- 줄 안 꾸밈: 마크다운 ↔ 화면 ----------
const escH = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
function inlineHtml(md) {
  const parts = [];
  const stash = (html) => { parts.push(html); return `\u0000${parts.length - 1}\u0000`; };
  let s = md;
  s = s.replace(/`([^`]+)`/g, (_, c) => stash(`<code>${escH(c)}</code>`));
  s = s.replace(/\[\[([^\]|#]+)(?:#[^\]|]*)?(?:\|([^\]]+))?\]\]/g, (_, t, a) => stash(`<a class="wl" data-t="${escH(t)}"${a ? ` data-a="${escH(a)}"` : ''}>${escH(a || t)}</a>`));
  s = s.replace(/\[([^\]]+)\]\(((?:https?:|mailto:)[^)\s]+)\)/g, (_, t, u) => stash(`<a class="ext" href="${escH(u)}" target="_blank" rel="noopener noreferrer">${escH(t)}</a>`));
  s = s.replace(/<br\s*\/?>/gi, () => stash('<br>'));
  s = escH(s);
  s = s.replace(/\*\*([^*]+)\*\*/g, '<b>$1</b>').replace(/__([^_]+)__/g, '<b>$1</b>')
    .replace(/(^|[^*])\*([^*\s][^*]*)\*/g, '$1<i>$2</i>').replace(/~~([^~]+)~~/g, '<s>$1</s>').replace(/==([^=]+)==/g, '<mark>$1</mark>')
    .replace(/(^|\s)(https?:\/\/[^\s<]+)/g, (m0, sp, u) => `${sp}<a class="ext" href="${u}" target="_blank" rel="noopener noreferrer">${u}</a>`);
  return s.replace(/\u0000(\d+)\u0000/g, (_, n) => parts[Number(n)]);
}
function nodeMd(n) {
  if (n.nodeType === 3) return n.nodeValue.replace(/ /g, ' ');
  if (n.nodeType !== 1) return '';
  const inner = () => [...n.childNodes].map(nodeMd).join('');
  const tag = n.tagName;
  if (tag === 'BR') return '<br>';
  if (tag === 'B' || tag === 'STRONG') { const t = inner(); return t.trim() ? `**${t}**` : t; }
  if (tag === 'I' || tag === 'EM') { const t = inner(); return t.trim() ? `*${t}*` : t; }
  if (tag === 'S' || tag === 'DEL' || tag === 'STRIKE') return `~~${inner()}~~`;
  if (tag === 'MARK') return `==${inner()}==`;
  if (tag === 'CODE') return '`' + n.textContent + '`';
  if (tag === 'A' && n.classList.contains('wl')) { const t = n.dataset.t, txt = n.textContent; return txt && txt !== t ? `[[${t}|${txt}]]` : `[[${t}]]`; }
  if (tag === 'A' && n.getAttribute('href')) { const u = n.getAttribute('href'), txt = n.textContent; return txt === u ? u : `[${txt}](${u})`; }
  if (tag === 'DIV' || tag === 'P') return (n.previousSibling ? '<br>' : '') + inner();
  return inner();
}
const elMd = (el) => [...el.childNodes].map(nodeMd).join('').replace(/(<br>)+$/, '');

// ---------- 캐럿 도우미 ----------
function caretOffset(el) {
  const sel = getSelection(); if (!sel.rangeCount) return 0;
  const r = sel.getRangeAt(0).cloneRange(); r.selectNodeContents(el); r.setEnd(sel.getRangeAt(0).endContainer, sel.getRangeAt(0).endOffset);
  return r.toString().length;
}
function setCaret(el, pos) {
  el.focus();
  const sel = getSelection(), r = document.createRange();
  if (pos === 'end' || pos === undefined) { r.selectNodeContents(el); r.collapse(false); sel.removeAllRanges(); sel.addRange(r); return; }
  let left = pos;
  const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
  let n;
  while ((n = walk.nextNode())) { if (left <= n.length) { r.setStart(n, left); r.collapse(true); sel.removeAllRanges(); sel.addRange(r); return; } left -= n.length; }
  r.selectNodeContents(el); r.collapse(false); sel.removeAllRanges(); sel.addRange(r);
}
function splitAtCaret(el) {
  const sel = getSelection(); const rng = sel.getRangeAt(0);
  const a = document.createRange(); a.selectNodeContents(el); a.setEnd(rng.startContainer, rng.startOffset);
  const b = document.createRange(); b.selectNodeContents(el); b.setStart(rng.endContainer, rng.endOffset);
  const wrap = (frag) => { const d = document.createElement('div'); d.append(frag); return elMd(d); };
  return [wrap(a.cloneContents()), wrap(b.cloneContents())];
}

// ---------- 편집기 ----------
const TEXT_TYPES = new Set(['p', 'h1', 'h2', 'h3', 'bullet', 'num', 'todo', 'quote']);
const SLASH = [
  ['p', '텍스트', 'file', '그냥 글'], ['h1', '제목 1', 'h1', '# '], ['h2', '제목 2', 'h2', '## '], ['h3', '제목 3', 'h3', '### '],
  ['bullet', '글머리 목록', 'list', '- '], ['num', '번호 목록', 'listnum', '1. '], ['todo', '할 일 목록', 'check', '[] '],
  ['quote', '인용', 'quote', '> '], ['hr', '구분선', 'minus', '---'], ['code', '코드', 'code', '```'],
  ['table', '표', 'table', '/표'], ['base', '데이터베이스 · 이어진 노트', 'database', '/데이터베이스'],
];
const BASE_TPL = `filters:
  and:
    - file.hasLink(this.file)
    - 'type == "note" || type == "subpage"'
views:
  - type: table
    name: 노트
    order:
      - file.name
      - status
      - created
    sort:
      - property: created
        direction: DESC`;

// 편집기 밖에서도 부르는 것: 지금 편집기의 밀린 저장 (앱을 떠날 때 바로) · 열어 본 노트 기억 (다시 열 때 바로)
let edFlush = null;
const noteMemo = new Map();
document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'hidden' && edFlush) edFlush(); });
window.addEventListener('pagehide', () => { if (edFlush) edFlush(); });
function openEditor(n, back) {
  if (edFlush) edFlush();
  cache.edDirty = false;
  const big = n.body.split('\n').length > 8000;
  const blocks = parseBlocks(n.body);
  let base = n.hash, saving = false, pending = false, timer = null, closed = false;
  const status = h('span', { cls: 'ed-status' }, '저장됨');
  const root = h('div', { cls: 'ed' + (big ? ' ro' : '') });

  // 저장 (입력이 멈추고 0.4초 뒤, 그사이 바뀌었으면 덮어쓰지 않음). 표시는 조용히: 0.8초 넘게 걸릴 때만 '저장 중…'
  const save = async () => {
    if (saving) { pending = true; return; }
    saving = true;
    const slow = setTimeout(() => { if (saving) { status.textContent = '저장 중…'; status.className = 'ed-status busy'; } }, 800);
    try {
      const r = await api('/api/note/save', { method: 'POST', body: { path: 'vault:' + n.vpath, base, body: blocksMd(blocks) } });
      base = r.hash; status.textContent = '저장됨'; status.className = 'ed-status';
      noteMemo.set('vault:' + n.vpath, { ...n, hash: base, body: blocksMd(blocks) });
      if (!pending) cache.edDirty = false;
    } catch (x) {
      status.className = 'ed-status err';
      status.replaceChildren(x.message.slice(0, 60), ' ', h('a', { onclick: () => openNote('vault:' + n.vpath) }, '다시 불러오기'));
      closed = true;
    }
    clearTimeout(slow);
    saving = false;
    if (pending && !closed) { pending = false; save(); }
  };
  const changed = (b) => { if (b) b.dirty = true; if (closed) return; cache.edDirty = true; clearTimeout(timer); timer = setTimeout(() => { timer = null; save(); }, 400); };
  const flush = () => { if (timer) { clearTimeout(timer); timer = null; return save(); } };
  edFlush = flush;

  const idx = (b) => blocks.indexOf(b);
  const focusBlock = (b, pos) => { const el = b && b.el && b.el.querySelector('.txt, textarea, [contenteditable="true"]'); if (el) (el.tagName === 'TEXTAREA' ? (el.focus(), el.setSelectionRange(pos === 0 ? 0 : el.value.length, pos === 0 ? 0 : el.value.length)) : setCaret(el, pos)); };
  const insertAfter = (b, nb) => { blocks.splice(b ? idx(b) + 1 : blocks.length, 0, nb); nb.dirty = true; const el = renderBlock(nb); if (b && b.el) b.el.after(el); else root.append(el); renumber(); changed(); return nb; };
  const remove = (b) => { const i = idx(b); if (i < 0) return; blocks.splice(i, 1); b.el.remove(); renumber(); changed(); };
  const replace = (b, nb) => { const i = idx(b); blocks[i] = nb; nb.dirty = true; const el = renderBlock(nb); b.el.replaceWith(el); renumber(); changed(); return nb; };
  const renumber = () => { const cnt = {}; for (const b of blocks) { if (b.type === 'num') { const k = b.indent || 0; cnt[k] = (cnt[k] || 0) + 1; for (const x of Object.keys(cnt)) if (Number(x) > k) delete cnt[x]; const m = b.el && b.el.querySelector('.mark'); if (m) m.textContent = cnt[k] + '.'; } else if (b.type !== 'bullet' && b.type !== 'todo') for (const x of Object.keys(cnt)) delete cnt[x]; } };

  function renderBlock(b) {
    let el;
    if (TEXT_TYPES.has(b.type)) {
      const txt = h('div', { cls: 'txt', contenteditable: big ? 'false' : 'true', spellcheck: 'false', 'data-ph': b.type === 'p' ? "'/' 로 블록 넣기 · 마크다운 그대로 써도 돼요" : '' });
      txt.innerHTML = inlineHtml(b.text);
      const mark = b.type === 'bullet' ? h('span', { cls: 'mark' }, '•') : b.type === 'num' ? h('span', { cls: 'mark' }, '1.') : b.type === 'todo'
        ? h('input', { type: 'checkbox', cls: 'mark', checked: b.checked, onchange: (e) => { b.checked = e.target.checked; el.classList.toggle('checked', b.checked); changed(b); } }) : null;
      el = h('div', { cls: `blk t-${b.type}${b.checked ? ' checked' : ''}`, style: b.indent ? `--ind:${b.indent}` : null }, mark, txt);
      if (!big) wireText(b, txt);
    } else if (b.type === 'hr') {
      el = h('div', { cls: 'blk t-hr', tabindex: '0', onkeydown: (e) => { if (e.key === 'Backspace' || e.key === 'Delete') { e.preventDefault(); const p = blocks[idx(b) - 1]; remove(b); focusBlock(p); } } }, h('hr', {}));
    } else if (b.type === 'code') {
      const ta = h('textarea', { cls: 'code', spellcheck: 'false', rows: 1 }); ta.value = b.text;
      const grow = () => { ta.style.height = 'auto'; ta.style.height = ta.scrollHeight + 'px'; };
      ta.addEventListener('input', () => { b.text = ta.value; grow(); changed(b); });
      ta.addEventListener('keydown', (e) => { if (e.key === 'Tab') { e.preventDefault(); document.execCommand('insertText', false, '  '); } if (e.key === 'Backspace' && !ta.value) { e.preventDefault(); const p = blocks[idx(b) - 1]; remove(b); focusBlock(p); } });
      const lang = h('input', { cls: 'lang', value: b.lang || '', placeholder: '언어', oninput: (e) => { b.lang = e.target.value.replace(/[^\w-]/g, ''); changed(b); } });
      el = h('div', { cls: 'blk t-code' }, lang, ta);
      setTimeout(grow, 0);
    } else if (b.type === 'table') el = renderTable(b);
    else if (b.type === 'base') el = renderBase(b);
    b.el = el;
    el.__b = b;
    return el;
  }

  // ---- 글 블록: 단축 입력 · Enter · Backspace · Tab · '/' 메뉴 · 붙여넣기
  function wireText(b, txt) {
    txt.addEventListener('input', () => {
      b.text = elMd(txt);
      if (b.type === 'p' || b.type === 'quote') {
        const t = txt.textContent;
        const conv = [[/^#\s/, 'h1'], [/^##\s/, 'h2'], [/^###\s/, 'h3'], [/^[-*+]\s/, 'bullet'], [/^1[.)]\s/, 'num'], [/^\[\s?\]\s/, 'todo'], [/^\[x\]\s/i, 'todo'], [/^>\s/, 'quote']];
        for (const [re, ty] of conv) {
          if (b.type === 'p' && re.test(t) || (b.type === 'quote' && ty !== 'quote' && re.test(t))) {
            const rest = b.text.replace(re, '');
            const nb = replace(b, { type: ty, text: rest, indent: 0, checked: /x/i.test(t.slice(0, 3)) && ty === 'todo' });
            focusBlock(nb, 0); return;
          }
        }
        if (/^(```|~~~)$/.test(t.trim())) { const nb = replace(b, { type: 'code', text: '', lang: '' }); focusBlock(nb); return; }
        if (/^---$/.test(t.trim())) { const hrb = replace(b, { type: 'hr' }); const nb = insertAfter(hrb, { type: 'p', text: '' }); focusBlock(nb, 0); return; }
      }
      // 줄 안 꾸밈 자동 변환: **굵게** *기울임* `코드` ~~취소~~ ==형광== [[링크]]
      if (/\*\*[^*]+\*\*|(^|[^*])\*[^*\s][^*]*\*(?!\*)|`[^`]+`|~~[^~]+~~|==[^=]+==|\[\[[^\]]+\]\]/.test(txt.textContent)) {
        const atEnd = caretOffset(txt) >= txt.textContent.length;
        txt.innerHTML = inlineHtml(b.text);
        if (atEnd) setCaret(txt, 'end');
      }
      slashCheck(b, txt);
      changed(b);
    });
    txt.addEventListener('keydown', (e) => {
      if (slashMenu && slashMenu.handle(e)) return;
      if (e.isComposing) return;
      const mod = e.metaKey || e.ctrlKey;
      if (mod && ['b', 'i', 'e', 'k'].includes(e.key.toLowerCase())) {
        e.preventDefault();
        if (e.key.toLowerCase() === 'b') document.execCommand('bold');
        else if (e.key.toLowerCase() === 'i') document.execCommand('italic');
        else if (e.key.toLowerCase() === 'e') { const s2 = getSelection().toString(); if (s2) document.execCommand('insertHTML', false, `<code>${escH(s2)}</code>`); }
        else if (e.key.toLowerCase() === 'k') { const s2 = getSelection().toString(); const u = window.prompt('링크 주소 (https://…) 또는 노트 이름', ''); if (u) document.execCommand('insertHTML', false, /^https?:|^mailto:/.test(u) ? `<a class="ext" href="${escH(u)}">${escH(s2 || u)}</a>` : `<a class="wl" data-t="${escH(u)}">${escH(s2 || u)}</a>`); }
        b.text = elMd(txt); changed(b); return;
      }
      if (mod && e.key === 'Enter' && b.type === 'todo') { e.preventDefault(); b.checked = !b.checked; b.el.querySelector('.mark').checked = b.checked; b.el.classList.toggle('checked', b.checked); changed(b); return; }
      if (e.key === 'Enter' && !e.shiftKey) {
        e.preventDefault();
        const [before, after] = splitAtCaret(txt);
        const list = ['bullet', 'num', 'todo'].includes(b.type);
        if (list && !before.trim() && !after.trim()) {     // 빈 목록 줄에서 Enter → 목록 끝
          if (b.indent) { b.indent--; b.el.style.setProperty('--ind', b.indent); changed(b); renumber(); return; }
          const nb = replace(b, { type: 'p', text: '' }); focusBlock(nb, 0); return;
        }
        b.text = before; txt.innerHTML = inlineHtml(before); changed(b);
        const nb = insertAfter(b, { type: list || b.type === 'quote' ? b.type : 'p', text: after, indent: b.indent || 0, checked: false });
        focusBlock(nb, 0); return;
      }
      if (e.key === 'Enter' && e.shiftKey) { e.preventDefault(); document.execCommand('insertLineBreak'); return; }
      if (e.key === 'Backspace' && caretOffset(txt) === 0 && !getSelection().toString()) {
        if (b.type !== 'p') { e.preventDefault(); if (b.indent) { b.indent--; b.el.style.setProperty('--ind', b.indent); changed(b); renumber(); return; } const nb = replace(b, { type: 'p', text: b.text }); focusBlock(nb, 0); return; }
        const prev = blocks[idx(b) - 1];
        if (!prev) return;
        e.preventDefault();
        if (TEXT_TYPES.has(prev.type)) { const ptxt = prev.el.querySelector('.txt'); const len = ptxt.textContent.length; prev.text = prev.text + b.text; ptxt.innerHTML = inlineHtml(prev.text); prev.dirty = true; remove(b); setCaret(ptxt, len); }
        else if (!b.text) { remove(b); focusBlock(prev); }
        else if (prev.type === 'hr') { remove(prev); }
        return;
      }
      if (e.key === 'Tab' && ['bullet', 'num', 'todo'].includes(b.type)) { e.preventDefault(); b.indent = Math.max(0, Math.min(6, (b.indent || 0) + (e.shiftKey ? -1 : 1))); b.el.style.setProperty('--ind', b.indent); changed(b); renumber(); return; }
      if (e.key === 'ArrowUp' && caretOffset(txt) === 0) { const p = blocks[idx(b) - 1]; if (p) { e.preventDefault(); focusBlock(p); } }
      if (e.key === 'ArrowDown' && caretOffset(txt) >= txt.textContent.length) { const nx = blocks[idx(b) + 1]; if (nx) { e.preventDefault(); focusBlock(nx, 0); } }
    });
    txt.addEventListener('paste', (e) => onPaste(e, b, txt));
    txt.addEventListener('click', (e) => {
      const a = e.target.closest('a');
      if (!a) return;
      if (a.classList.contains('wl') && (e.metaKey || e.ctrlKey || !txt.matches(':focus'))) { e.preventDefault(); openWiki(a.dataset.t); }
      else if (a.classList.contains('ext') && (e.metaKey || e.ctrlKey)) { e.preventDefault(); window.open(a.href, '_blank', 'noopener'); }
    });
  }

  // ---- 붙여넣기: 노션·엑셀·구글 시트 표 → 표, 여러 줄 마크다운 → 블록, 그 밖은 글자만
  function onPaste(e, b, txt) {
    const cd = e.clipboardData; if (!cd) return;
    const html = cd.getData('text/html'), text = cd.getData('text/plain');
    let rows = null;
    if (html && /<table/i.test(html)) {
      const doc = new DOMParser().parseFromString(html, 'text/html');
      const tb = doc.querySelector('table');
      if (tb) rows = [...tb.querySelectorAll('tr')].map((tr) => [...tr.children].map((td) => td.textContent.replace(/\s+/g, ' ').trim()));
    } else if (text && text.includes('\t') && text.includes('\n')) {
      rows = text.replace(/\r/g, '').replace(/\n$/, '').split('\n').map((l) => l.split('\t').map((c) => c.trim()));
    }
    if (rows && rows.length) { e.preventDefault(); const nb = insertAfter(b, { type: 'table', rows }); if (!b.text.trim() && b.type === 'p') remove(b); toast(`표를 붙여 넣었어요 (${rows.length}줄)`); return; }
    if (text && text.includes('\n')) {
      e.preventDefault();
      const nbs = parseBlocks(text);
      let after = b;
      if (!b.text.trim() && b.type === 'p' && nbs.length) { after = replace(b, nbs.shift()); }
      for (const x of nbs) after = insertAfter(after, x);
      focusBlock(after); return;
    }
    if (text) { e.preventDefault(); document.execCommand('insertText', false, text); }
  }

  // ---- '/' 메뉴
  let slashMenu = null;
  function slashCheck(b, txt) {
    const t = txt.textContent, pos = caretOffset(txt);
    const m = /(^|\s)\/([^\s/]*)$/.exec(t.slice(0, pos));
    if (!m) { slashMenu && slashMenu.close(); return; }
    const q = m[2];
    const items = SLASH.filter(([, label, , hint]) => !q || label.includes(q) || hint.includes(q));
    if (!items.length) { slashMenu && slashMenu.close(); return; }
    if (!slashMenu) slashMenu = makeSlash();
    slashMenu.show(b, txt, items, q);
  }
  function makeSlash() {
    const box = h('div', { cls: 'pop slash' });
    let items = [], sel = 0, cur = null, curTxt = null, q = '';
    const api2 = {
      show(b, txt, its, qq) {
        cur = b; curTxt = txt; items = its; q = qq; sel = Math.min(sel, items.length - 1);
        box.replaceChildren(h('div', { cls: 'pop-t' }, '블록 넣기'), ...items.map(([ty, label, ic, hint], i) => h('div', { cls: 'sg-it' + (i === sel ? ' on' : ''), onmousedown: (e) => { e.preventDefault(); api2.pick(i); } },
          h('span', { cls: 'li-ic' }, icon(ic, 12)), h('span', { cls: 't' }, label), h('span', { cls: 'm' }, hint))));
        if (!box.isConnected) document.body.append(box);
        const r = getSelection().getRangeAt(0).getBoundingClientRect(), tr = txt.getBoundingClientRect();
        const x = r.left || tr.left, y = (r.bottom || tr.bottom);
        box.style.left = Math.min(x, innerWidth - 270) + 'px';
        box.style.top = (y + 6 + box.offsetHeight > innerHeight ? y - box.offsetHeight - 24 : y + 6) + 'px';
      },
      close() { box.remove(); slashMenu = null; },
      handle(e) {
        if (!box.isConnected) return false;
        if (e.key === 'ArrowDown') { e.preventDefault(); sel = (sel + 1) % items.length; api2.show(cur, curTxt, items, q); return true; }
        if (e.key === 'ArrowUp') { e.preventDefault(); sel = (sel - 1 + items.length) % items.length; api2.show(cur, curTxt, items, q); return true; }
        if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); api2.pick(sel); return true; }
        if (e.key === 'Escape') { e.preventDefault(); api2.close(); return true; }
        return false;
      },
      pick(i) {
        const [ty] = items[i]; const b = cur;
        // '/검색어' 지우기
        b.text = b.text.replace(new RegExp('(^|\\s)/' + q.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '$'), '$1').replace(/\s+$/, (m) => m);
        curTxt.innerHTML = inlineHtml(b.text);
        api2.close();
        const empty = !b.text.trim();
        if (TEXT_TYPES.has(ty)) { const nb = replace(b, { type: ty, text: b.text, indent: 0 }); focusBlock(nb); return; }
        const nbData = ty === 'hr' ? { type: 'hr' } : ty === 'code' ? { type: 'code', text: '', lang: '' } : ty === 'table' ? { type: 'table', rows: [['', '', ''], ['', '', ''], ['', '', '']] } : { type: 'base', text: BASE_TPL };
        const nb = empty ? replace(b, nbData) : insertAfter(b, nbData);
        if (ty === 'hr') { const p2 = insertAfter(nb, { type: 'p', text: '' }); focusBlock(p2, 0); } else focusBlock(nb, 0);
      },
    };
    return api2;
  }

  // ---- 표: 칸을 바로 고치기, 행·열 넣기/빼기
  function renderTable(b) {
    const wrap = h('div', { cls: 'blk t-table' });
    let focus = [0, 0];
    const draw = () => {
      const w = Math.max(1, ...b.rows.map((r) => r.length));
      const tbl = h('table', {}, ...b.rows.map((r, ri) => h('tr', {}, ...Array.from({ length: w }, (_, ci) => {
        const cell = h('div', { contenteditable: big ? 'false' : 'true', spellcheck: 'false' }); cell.innerHTML = inlineHtml(r[ci] || '');
        cell.addEventListener('focus', () => { focus = [ri, ci]; });
        cell.addEventListener('input', () => { while (b.rows[ri].length <= ci) b.rows[ri].push(''); b.rows[ri][ci] = elMd(cell); changed(b); });
        cell.addEventListener('keydown', (e) => {
          if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); if (ri === b.rows.length - 1) { b.rows.push(Array(w).fill('')); changed(b); draw(); } focusCell(ri + 1, ci); }
          if (e.key === 'Tab') { e.preventDefault(); let r2 = ri, c2 = ci + (e.shiftKey ? -1 : 1); if (c2 >= w) { c2 = 0; r2++; } if (c2 < 0) { c2 = w - 1; r2--; } if (r2 >= b.rows.length) { b.rows.push(Array(w).fill('')); changed(b); draw(); } if (r2 >= 0) focusCell(r2, c2); }
        });
        cell.addEventListener('paste', (e) => { const t = e.clipboardData.getData('text/plain'); if (t) { e.preventDefault(); document.execCommand('insertText', false, t.replace(/\s*\n\s*/g, ' ')); } });
        return h(ri === 0 ? 'th' : 'td', {}, cell);
      }))));
      const act = (label, fn) => h('button', { cls: 'btn sm ghost', onmousedown: (e) => e.preventDefault(), onclick: () => { fn(); changed(b); draw(); } }, label);
      const tools = big ? null : h('div', { cls: 'tbl-tools' },
        act('+ 행', () => b.rows.splice(focus[0] + 1, 0, Array(w).fill(''))), act('+ 열', () => b.rows.forEach((r) => r.splice(focus[1] + 1, 0, ''))),
        act('행 빼기', () => { if (b.rows.length > 1 && focus[0] > 0) b.rows.splice(focus[0], 1); }), act('열 빼기', () => { if (w > 1) b.rows.forEach((r) => r.splice(focus[1], 1)); }),
        act('표 지우기', () => { if (window.confirm('이 표를 지울까요?')) { const p = blocks[idx(b) - 1]; remove(b); focusBlock(p); } }));
      wrap.replaceChildren(...[h('div', { cls: 'tbl-scroll' }, tbl), tools].filter(Boolean));
    };
    const focusCell = (r, c) => { const el = wrap.querySelectorAll('tr')[r]?.children[c]?.firstChild; if (el) setCaret(el, 'end'); };
    draw();
    return wrap;
  }

  // ---- 데이터베이스(```base): 실제 노트로 만든 표, 행을 누르면 노트로, 설정은 접어 둠
  function renderBase(b) {
    const wrap = h('div', { cls: 'blk t-base' });
    let view = 0, editing = false;
    const COLNAME = { 'file.name': '이름', 'file.ctime': '만든 날', 'file.mtime': '고친 날', 'file.folder': '폴더', status: '상태', created: '만든 날', end: '마감', area: '영역', project: '프로젝트', type: '종류', with: '누구와' };
    const draw = async () => {
      const headEl = h('div', { cls: 'db-head' }, h('span', { cls: 'ic c-blue', style: 'width:20px;height:20px' }, icon('database', 11)));
      wrap.replaceChildren(headEl, h('div', { cls: 'm', style: 'padding:8px' }, '불러오는 중…'));
      let r;
      try { r = await api('/api/base', { method: 'POST', body: { path: 'vault:' + n.vpath, src: b.text } }); }
      catch (x) { wrap.replaceChildren(headEl, h('div', { cls: 'err' }, x.message)); return; }
      const vs = r.views || [];
      const v = vs[Math.min(view, vs.length - 1)] || { columns: [], rows: [] };
      headEl.append(...vs.map((x, i) => h('button', { cls: 'db-tab' + (i === view ? ' on' : ''), onclick: () => { view = i; draw(); } }, x.name)),
        h('span', { cls: 'm' }, `${v.total ?? v.rows.length}개`), h('span', { style: 'flex:1' }),
        h('button', { cls: 'btn sm', onclick: () => newLinkedNote() }, icon('plus', 11), '새 노트'),
        big ? null : h('button', { cls: 'btn sm ghost', onclick: () => { editing = !editing; draw(); } }, editing ? '설정 닫기' : '설정'));
      const tbl = h('table', { cls: 'db' }, h('tr', {}, ...v.columns.map((c) => h('th', {}, COLNAME[c] || c.replace(/^note\./, '')))),
        ...(v.rows.length ? v.rows.map((row) => h('tr', { cls: 'click', onclick: () => openNote(row.path) }, ...v.columns.map((c, ci) => {
          const val = String(row.cells[c] ?? '');
          return h('td', {}, ci === 0 ? h('span', { cls: 'db-name' }, icon('file', 11), val) : c === 'status' && val ? h('span', { cls: 'pill ' + (ST_PILL[val] || '') }, val) : val);
        }))) : [h('tr', {}, h('td', { colspan: String(Math.max(1, v.columns.length)), cls: 'm' }, '조건에 맞는 노트가 없어요'))]));
      const cfg = editing ? (() => { const ta = h('textarea', { cls: 'code', spellcheck: 'false', rows: 10 }); ta.value = b.text; ta.addEventListener('input', () => { b.text = ta.value; changed(b); }); ta.addEventListener('blur', () => draw()); return h('div', { cls: 'db-cfg' }, h('div', { cls: 'm' }, '옵시디언 Bases 설정 (filters · views) — 고치면 표가 바로 바뀌어요'), ta); })() : null;
      wrap.replaceChildren(...[headEl, h('div', { cls: 'tbl-scroll' }, tbl), cfg].filter(Boolean));
    };
    draw();
    return wrap;
  }
  async function newLinkedNote() {
    await flush();
    const t = n.fm.type;
    newItemModal('note', '시작 전', t === 'project' ? { project: [n.title] } : t === 'area' ? { area: [n.title] } : { body: `[[${n.title}]]` });
  }
  async function openWiki(name) {
    await flush();
    const r = await api('/api/search?q=' + encodeURIComponent(name)).catch(() => ({ items: [] }));
    const hit = r.items.find((x) => x.title === name || x.path.endsWith('/' + name + '.md') || x.path === 'vault:' + name + '.md');
    if (hit) openNote(hit.path); else toast(`'${name}' 노트를 찾지 못했어요`);
  }

  // ---- 화면
  for (const b of blocks) root.append(renderBlock(b));
  setTimeout(renumber, 0);
  if (!blocks.length) { const nb = { type: 'p', text: '', dirty: true }; blocks.push(nb); root.append(renderBlock(nb)); }
  root.addEventListener('mousedown', (e) => {     // 빈 아래쪽을 누르면 마지막 블록 뒤에 새 줄
    if (e.target !== root || big) return;
    const last = blocks[blocks.length - 1];
    if (last && TEXT_TYPES.has(last.type) && !last.text) { e.preventDefault(); focusBlock(last); return; }
    e.preventDefault(); const nb = insertAfter(last, { type: 'p', text: '' }); focusBlock(nb, 0);
  });
  const isPara = n.vault && ['note', 'project', 'area', 'resource'].includes(n.fm.type);
  const it = { path: n.vpath, end: n.fm.end, projects: n.fm.project, areas: n.fm.area, with: n.fm.with || [], status: n.fm.status };
  // 상태 바꾸기: 바로 저장하고, 못 바꾸면 알리고 원래대로. 바꾸는 동안 본문 저장은 잠깐 기다린다
  const setStatus = async (sel) => {
    const v = sel.value, key = 'vault:' + n.vpath;
    await flush();
    while (saving) await new Promise((r) => setTimeout(r, 50));
    saving = true;
    try {
      await api('/api/note/props', { method: 'POST', body: { path: key, status: v } });
      n.fm.status = v; it.status = v;
      toast(`상태 → ${v}`);
      base = (await rawApi('/api/note?path=' + encodeURIComponent(key))).hash;
      noteMemo.set(key, { ...n, hash: base, body: blocksMd(blocks) });
    } catch (x) {
      sel.value = n.fm.status;
      toast('상태를 바꾸지 못했어요 — ' + (x instanceof TypeError ? '메인 맥에 연결되지 않아요' : x.message), 4000);
    }
    saving = false;
    if (pending && !closed) { pending = false; save(); }
  };
  const stSel = isPara ? h('select', { cls: 'st-sel', onchange: (e) => setStatus(e.target) },
    (n.fm.type === 'project' ? ['시작 안 함', '진행 중', '완료', '중단'] : ['메모용', '시작 전', '진행 중', '완료', '중단']).map((o) => h('option', { value: o, selected: o === n.fm.status }, o))) : null;
  const leave = async (fn) => { await flush(); fn(); };
  drawSeq++; cache.curNote = 'vault:' + n.vpath; cache.curMail = '';
  $root.replaceChildren(shell([
    h('div', { cls: 'head ed-head' }, h('div', {}, h('h1', {}, n.title), h('div', { cls: 'sub' }, n.vpath)),
      h('div', { cls: 'acts' }, status,
        (() => { const on = (cache.favs || []).some((f) => f.path === 'vault:' + n.vpath); const b = h('button', { cls: 'btn star' + (on ? ' on' : ''), title: on ? '즐겨찾기에서 빼기' : '즐겨찾기', 'aria-label': '즐겨찾기', onclick: async () => { const now = !b.classList.contains('on'); await toggleFav('vault:' + n.vpath, now); b.classList.toggle('on', now); b.textContent = now ? '★' : '☆'; } }, on ? '★' : '☆'); return b; })(),
        h('button', { cls: 'btn ghost danger', title: '노트 지우기 (옵시디언 휴지통으로)', 'aria-label': '노트 지우기', onclick: () => {
          formModal(`'${n.title}' 노트를 지울까요?`, [h('div', { cls: 'm' }, '메인 맥 볼트의 옵시디언 휴지통(.trash)으로 옮겨요. 옵시디언 휴지통에서 되살릴 수 있어요. 이 노트를 가리키던 링크는 그대로 남아요.')],
            (close) => [h('button', { cls: 'btn', onclick: close }, '취소'), h('button', { cls: 'btn pri danger-pri', onclick: async () => {
              try { clearTimeout(timer); closed = true; await api('/api/note/delete', { method: 'POST', body: { path: 'vault:' + n.vpath } }); close();
                cache.favs = null; toast('휴지통으로 옮겼어요'); page = back === 'note' ? 'home' : back; render(); } catch (x) { toast(x.message); }
            } }, '지우기')]);
        } }, icon('trash', 14)),
        h('button', { cls: 'btn', onclick: () => leave(() => navBack(back)) }, icon('back', 14), '돌아가기'))),
    isPara ? h('div', { cls: 'ed-props' }, stSel, propChips(it, n.fm.type === 'project' ? 'project' : 'note',
      async (set) => { await flush(); await api('/api/note/props', { method: 'POST', body: { path: 'vault:' + n.vpath, set } }); },
      () => openNote('vault:' + n.vpath))) : null,
    big ? h('div', { cls: 'm', style: 'margin:0 0 8px' }, '아주 긴 노트라 보기만 돼요') : null,
    h('div', { cls: 'card ed-card' }, root),
    h('div', { cls: 'ed-help m' }, "'/' 블록 넣기 · # 제목 · - 목록 · [] 할 일 · > 인용 · ``` 코드 · --- 구분선 · ⌘B 굵게 · ⌘I 기울임 · ⌘E 코드 · ⌘K 링크 · 표는 노션·엑셀에서 복사해 붙여 넣어도 돼요")]));
  window.scrollTo(0, 0);
  navMark();
  if (!big) setTimeout(() => {
    // 새로 만든 노트: 끝에 빈 줄을 하나 두고 거기서 바로 쓰기
    if (cache.focusEnd) {
      cache.focusEnd = false;
      let last = blocks[blocks.length - 1];
      if (!last || !TEXT_TYPES.has(last.type) || last.text) last = insertAfter(last, { type: 'p', text: '' });
      focusBlock(last, 0); return;
    }
    const first = blocks.find((x) => TEXT_TYPES.has(x.type)); if (first && blocks.length === 1 && !first.text) focusBlock(first, 0);
  }, 50);
}
