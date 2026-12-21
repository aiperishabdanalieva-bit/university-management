// Start of the site: login, menu and opening of pages
import { api, esc, events, main, notice, onSubmit, values } from './ui.js';
import studentPages from './student.js';
import instructorPages from './instructor.js';
import adminPages from './admin.js';

const ROLES = { student: ['Student', studentPages], instructor: ['Instructor', instructorPages], administrator: ['Administrator', adminPages] };
const ICONS = {
  home: 'M4 11l8-7 8 7v9h-5v-6H9v6H4z', calendar: 'M4 6h16v14H4zM4 10h16M8 3v5M16 3v5', book: 'M12 6c-2-2-5-2-8-2v14c3 0 6 0 8 2 2-2 5-2 8-2V4c-3 0-6 0-8 2zM12 6v14',
  plus: 'M12 5v14M5 12h14', card: 'M3 6h18v12H3zM3 10h18M7 15h4', person: 'M12 12a4 4 0 100-8 4 4 0 000 8zM4 21c0-4 4-6 8-6s8 2 8 6',
  people: 'M9 11a3.5 3.5 0 100-7 3.5 3.5 0 000 7zM2 20c0-4 3-6 7-6s7 2 7 6M16 4.5a3.5 3.5 0 010 6.5M18 14.5c2.500.8 4 2.500 4 5.5',
  chart: 'M4 20h16M7 16v-5M12 16V6M17 16v-8', clock: 'M12 21a9 9 0 100-18 9 9 0 000 18zM12 7v5l3 2', key: 'M8 15a4 4 0 100-8 4 4 0 000 8zM12 11h9v4M17 11v3'
};
const icon = name => `<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${ICONS[name]}"/></svg>`;
const shell = document.getElementById('shell'), gate = document.getElementById('gate');
let user = null;

// ---------- before the login ----------
function arches() {   // the picture on the login page: three floors of windows
  let s = '';
  for (let floor = 0; floor < 5; floor++) for (let i = 0; i < 6; i++) {
    const x = 20 + i * 96, y = 30 + floor * 170, lit = (i * 5 + floor * 3) % 7 === 0;
    s += `<path class="${lit ? 'lit' : ''}" d="M${x} ${y + 130}V${y + 36}a36 36 0 0172 0v94z"/>`;
  }
  return `<svg class="arches" viewBox="0 0 600 880" preserveAspectRatio="xMidYMid slice" aria-hidden="true">${s}</svg>`;
}

function gatePage(title, text, form) {
  shell.hidden = true; gate.hidden = false; main.innerHTML = '';
  gate.innerHTML = `<div class="art">${arches()}<p>University <br>Portal</p></div><div class="enter"><div><h1>${title}</h1><p class="sub">${text}</p>${form}</div></div>`;
  const f = gate.querySelector('form');
  f?.querySelector('input').focus();
  return f;
}

function onGate(form, action) {
  form.addEventListener('submit', async e => {
    e.preventDefault();
    const button = form.querySelector('button'), label = button.textContent;
    button.disabled = true; form.querySelector('.error').textContent = '';
    try { await action(values(form), button); }
    catch (err) { form.querySelector('.error').textContent = err.message; }
    button.disabled = false; button.textContent = label;
  });
}

function login() {
  user = null;
  onGate(gatePage('Log in', 'Use the login and password from the university', `<form class="stack"><label>Login<input name="username" autocomplete="username" autocapitalize="none" spellcheck="false" required></label>
    <label>Password<input name="password" type="password" autocomplete="current-password" required></label><p class="error" role="alert"></p><button>Log in</button></form>`),
  async v => { user = await api('login', 'POST', v); location.hash = '#/'; start(); });
}

function firstStart() {
  onGate(gatePage('First start', 'The portal creates a login and a password for every student and instructor and saves the list in the file <b>website/logins.csv</b>. It is done only once.',
    `<form class="stack"><label>Password of the PostgreSQL user postgres<input name="password" type="password" autocomplete="off"></label><p class="error" role="alert"></p><button>Create accounts</button></form>`),
  async (v, button) => {
    button.textContent = 'Creating accounts…';
    const { created } = await api('setup', 'POST', v);
    login(); notice(`${created} accounts are created. The passwords are in website/logins.csv`);
  });
}

// ---------- pages ----------
async function password() {
  return ['<h1>Change password</h1><p class="sub">At least 8 characters</p>' +
    `<form class="panel pad stack" id="password"><input type="hidden" name="username" autocomplete="username" value="${esc(user.username)}"><label>Current password<input name="current" type="password" autocomplete="current-password" required></label>
    <label>New password<input name="next" type="password" minlength="8" autocomplete="new-password" required></label>
    <label>New password again<input name="again" type="password" autocomplete="new-password" required></label><div><button>Change password</button></div></form>`,
  () => onSubmit(document.getElementById('password'), async (v, form) => {
    if (v.next !== v.again) throw new Error('The new passwords are different');
    await api('password', 'POST', v); form.reset(); notice('The password is changed');
  })];
}

let turn = 0;
async function show(scrollUp = false) {
  if (!user) return;
  const my = ++turn;
  const [path, query] = (location.hash.slice(1) || '/').split('?');
  document.querySelectorAll('#nav a').forEach(a => {
    const p = a.getAttribute('href').slice(1);
    const here = p === '/' ? path === '/' || (user.role === 'instructor' && path.startsWith('/sections')) : path.startsWith(p) || (p === '/students' && path === '/new-student');
    if (here) a.setAttribute('aria-current', 'page'); else a.removeAttribute('aria-current');
  });
  const found = [...ROLES[user.role][1].routes, [/^\/password$/, password]].map(([r, page]) => [r.exec(path), page]).find(x => x[0]);
  try {
    if (!found) throw new Error('This page does not exist');
    const answer = await found[1](new URLSearchParams(query), found[0][1], show);
    if (my !== turn || !user) return;                          // another page was opened
    const [html, after] = [].concat(answer);
    main.innerHTML = html; after?.();
    if (scrollUp) window.scrollTo(0, 0);
  } catch (e) {
    if (my === turn && user) main.innerHTML = `<h1>The page cannot be shown</h1><p class="error">${esc(e.message)}</p>`;
  }
}

function start() {
  const [title, pages] = ROLES[user.role];
  gate.hidden = true; gate.innerHTML = ''; shell.hidden = false;
  document.getElementById('nav').innerHTML = [...pages.links, ['/password', 'Password', 'key']].map(l => `<a href="#${l[0]}">${icon(l[2])}${l[1]}</a>`).join('');
  document.getElementById('name').textContent = user.name;
  document.getElementById('role').textContent = user.name === title ? user.username : title;
  show(true);
}

document.getElementById('logout').addEventListener('click', async () => { await api('logout', 'POST').catch(() => {}); if (user) login(); });
events.logout = () => { if (user) { login(); notice('Please log in again', true); } };
window.addEventListener('hashchange', () => show(true));

api('me').then(({ state, user: u }) => {
  if (state === 'setup') firstStart();
  else if (state === 'offline') gatePage('The database is off', 'Start PostgreSQL and refresh this page.', '');
  else if (u) { user = u; start(); } else login();
}).catch(e => gatePage('The site does not answer', esc(e.message), ''));
