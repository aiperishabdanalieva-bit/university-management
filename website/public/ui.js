// Small helpers that are used by all pages
export const DAYS = ['', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
export const main = document.getElementById('main');

export const esc = v => String(v ?? '').replace(/[&<>"']/g, c => `&#${c.charCodeAt(0)};`);
export const money = v => Number(v).toLocaleString('en-US', { minimumFractionDigits: v % 1 ? 2 : 0, maximumFractionDigits: 2 });
export const grade = v => v === null ? '<span class="muted">not yet</span>' : `<b class="${v < 50 ? 'bad' : ''}">${Number(v)}</b>`;
export const options = (list, value, text, chosen) => list.map(x =>
  `<option value="${esc(value(x))}"${String(value(x)) === String(chosen) ? ' selected' : ''}>${esc(text(x))}</option>`).join('');
export const values = form => Object.fromEntries(new FormData(form));
export const tag = v => `<span class="tag ${{ active: 'good', open: 'good', expelled: 'bad', closed: 'off', graduated: 'off' }[v] || ''}">${esc(v)}</span>`;
export const when = list => (list || []).map(x => `${DAYS[x.weekday].slice(0, 3)}, pair ${x.pair}, ${esc(x.room)}`).join('<br>') || '<span class="muted">not ready</span>';
export const longDate = d => new Date(d + 'T00:00').toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'long', year: 'numeric' });

export const events = { logout: () => {} };
export async function api(url, method = 'GET', body) {
  const res = await fetch('/api/' + url, { method, headers: body ? { 'Content-Type': 'application/json' } : {}, body: body && JSON.stringify(body) })
    .catch(() => { throw new Error('The site does not answer. Start it again.'); });
  const data = await res.json();
  if (res.status === 401 && url !== 'login') events.logout();
  if (!res.ok) throw new Error(data.error);
  return data;
}

// columns: [title, function that returns HTML, 'num' for numbers]
export function table(rows, columns, empty = 'Nothing found') {
  if (!rows.length) return `<div class="panel empty">${empty}</div>`;
  return `<div class="panel scroll"><table><thead><tr>${columns.map(c => `<th class="${c[2] || ''}">${c[0]}</th>`).join('')}</tr></thead>
    <tbody>${rows.map(r => `<tr>${columns.map(c => `<td class="${c[2] || ''}">${c[1](r)}</td>`).join('')}</tr>`).join('')}</tbody></table></div>`;
}

export const facts = list => `<dl class="facts">${list.map(([name, value]) => `<div><dt>${name}</dt><dd>${value}</dd></div>`).join('')}</dl>`;
export const figures = list => `<dl class="figures">${list.map(([name, value, note]) => `<div><dt>${name}</dt><dd>${value}</dd>${note ? `<p>${note}</p>` : ''}</div>`).join('')}</dl>`;

// Every course always has the same colour
const colour = code => 'c' + [...code].reduce((a, c) => a * 7 + c.charCodeAt(0), 0) % 5;
export function timetable(rows) {
  if (!rows.length) return '<div class="panel empty">There are no classes in this term</div>';
  const today = new Date().getDay();
  const cell = (day, pair) => rows.filter(r => r.weekday === day && r.pair === pair).map(r =>
    `<div class="lesson ${colour(r.code)}"><b>${esc(r.title)}</b><span>${esc(r.room)}</span></div>`).join('');
  const days = [1, 2, 3, 4, 5, 6], pairs = [1, 2, 3, 4, 5, 6];
  return `<div class="panel scroll week"><table><thead><tr><th>Pair</th>${days.map(d => `<th class="${d === today ? 'today' : ''}">${DAYS[d]}</th>`).join('')}</tr></thead>
    <tbody>${pairs.map(p => `<tr><th>${p}</th>${days.map(d => `<td class="${d === today ? 'today' : ''}">${cell(d, p)}</td>`).join('')}</tr>`).join('')}</tbody></table></div>
    <div class="days">${days.filter(d => rows.some(r => r.weekday === d)).map(d => `<section><h3>${DAYS[d]}</h3>${rows.filter(r => r.weekday === d).map(r =>
      `<div class="lesson ${colour(r.code)}"><b>${esc(r.title)}</b><span>Pair ${r.pair}, ${esc(r.room)}</span></div>`).join('')}</section>`).join('')}</div>`;
}

export const termForm = (terms, chosen, more = '') => `<form class="row" id="term"><label>Term<select name="term">${options(terms, t => t.term_id, t => t.name, chosen)}</select></label>${more}</form>`;
export const onTerm = (page, extra = () => '') => document.getElementById('term').addEventListener('change', e => {
  location.hash = `#/${page}?term=${values(e.currentTarget).term}${extra(values(e.currentTarget))}`;
});

let timer;
export function notice(text, bad = false) {
  const n = document.getElementById('notice');
  n.textContent = text; n.className = bad ? 'error' : ''; n.hidden = false;
  clearTimeout(timer); timer = setTimeout(() => { n.hidden = true; }, 6000);
}

// Sends a form. The button is switched off until the answer comes
export function onSubmit(form, action) {
  form?.addEventListener('submit', async e => {
    e.preventDefault();
    const button = form.querySelector('button:not([type=button])');
    button.disabled = true;
    try { await action(values(form), form); } catch (err) { notice(err.message, true); }
    button.disabled = false;
  });
}

// The new password is shown only once
export function showPassword(username, password) {
  const d = document.createElement('dialog');
  d.innerHTML = `<h2>Login and password</h2><p>Give them to the person. The password is not shown again.</p>
    ${facts([['Login', `<code>${esc(username)}</code>`], ['Password', `<code>${esc(password)}</code>`]])}<form method="dialog"><button>Done</button></form>`;
  document.body.append(d);
  d.addEventListener('close', () => d.remove());
  d.showModal();
}
