// Pages of the administrator
import { api, esc, facts, figures, grade, longDate, main, money, notice, onSubmit, onTerm, options, showPassword, table, tag, termForm, values, when } from './ui.js';

const STATUSES = ['active', 'academic leave', 'expelled', 'graduated'];
const WHO = { uni_student: 'Student', uni_instructor: 'Instructor', uni_manager: 'Administrator' };

async function home() {
  const { terms, departments, counts } = await api('admin/home');
  return `<h1>Overview</h1><p class="sub">The university in numbers</p>
    ${figures([['Active students', counts.students], ['Instructors', counts.instructors], ['Courses', counts.courses], ['Debt of students', money(counts.debt), 'som, all terms']])}
    <h2>Terms</h2>${table(terms, [['Term', t => `<b>${esc(t.term)}</b>`], ['Dates', t => `${t.starts_on} – ${t.ends_on}`], ['Students', t => t.students, 'num'],
      ['Enrollments', t => t.enrollments, 'num'], ['Payments', t => t.payments, 'num'], ['Received, som', t => money(t.received), 'num']])}
    <h2>Departments</h2>${table(departments, [['Department', d => `<b>${esc(d.department)}</b>`], ['Faculty', d => esc(d.faculty)], ['Instructors', d => d.instructors, 'num'], ['Courses', d => d.courses, 'num'],
      ['Sections', d => d.sections, 'num'], ['Enrollments', d => d.enrollments, 'num'], ['Average grade', d => d.average_grade ?? '–', 'num']])}`;
}

async function students(query) {
  const search = query.get('search') || '';
  const data = await api(`admin/students?search=${encodeURIComponent(search)}&page=${query.get('page') || 1}`);
  const link = page => `#/students?search=${encodeURIComponent(search)}&page=${page}`;
  return [`<div class="top"><div><h1>Students</h1><p class="sub">${data.total} found</p></div><a class="button" href="#/new-student">Add a student</a></div>
    <form class="row" id="search"><label class="grow">Name or group<input name="search" type="search" value="${esc(search)}"></label><button class="second">Search</button></form>
    ${table(data.rows, [['Name', s => `<a href="#/students/${s.student_id}"><b>${esc(s.full_name)}</b></a>`], ['Group', s => esc(s.group_name)], ['Program', s => esc(s.program)],
      ['Funding', s => esc(s.funding)], ['Status', s => tag(s.status)]], 'No student has this name or group')}
    <div class="pages">${data.page > 1 ? `<a href="${link(data.page - 1)}">Previous</a>` : ''}<span class="muted">Page ${data.page} of ${data.pages}</span>
    ${data.page < data.pages ? `<a href="${link(data.page + 1)}">Next</a>` : ''}</div>`,
  () => onSubmit(document.getElementById('search'), v => { location.hash = `#/students?search=${encodeURIComponent(v.search)}`; })];
}

async function newStudent() {
  const groups = await api('admin/groups');
  return [`<h1>Add a student</h1><p class="sub">The portal creates the login and the password</p>
    <form class="panel pad stack" id="new"><label>Full name<input name="full_name" required></label><label>Email<input name="email" type="email" required></label>
    <label>Group<select name="group_id">${options(groups, g => g.group_id, g => g.name)}</select></label>
    <label>Funding<select name="funding"><option>contract</option><option>budget</option></select></label>
    <label>Date of birth<input name="birth_date" type="date" required></label><label>Phone<input name="phone" type="tel" required></label>
    <label>City<input name="city" required></label><div><button>Add the student</button></div></form>`,
  () => onSubmit(document.getElementById('new'), async v => {
    const s = await api('admin/students', 'POST', v);
    location.hash = `#/students/${s.student_id}`; showPassword(s.username, s.password);
  })];
}

const resetForm = username => username ? `<form data-login="${esc(username)}"><button class="second">New password</button></form>` : '';
const onReset = () => main.querySelectorAll('form[data-login]').forEach(f => onSubmit(f, async () => {
  if (!confirm(`Create a new password for ${f.dataset.login}? The old password will stop working.`)) return;
  showPassword(f.dataset.login, (await api('admin/reset-password', 'POST', { username: f.dataset.login })).password);
}));

async function student(query, id, show) {
  const { student: s, courses, accounts, payments, open, username } = await api('admin/students/' + id);
  return [`<div class="top"><div><h1>${esc(s.full_name)}</h1><p class="sub">${esc(s.group_name)}, ${esc(s.program)}</p></div>${resetForm(username)}</div>
    <div class="panel pad">${facts([['Login', `<code>${esc(username || '–')}</code>`], ['Average grade', s.average ?? 'no grades'], ['Funding', esc(s.funding)], ['Email', esc(s.email)], ['Phone', esc(s.phone || '–')], ['City', esc(s.city || '–')]])}
    <form class="row line" id="status"><label>Status<select name="status">${options(STATUSES, x => x, x => x, s.status)}</select></label><button class="second">Save status</button></form></div>
    <h2>Courses</h2>${open.length ? `<form class="row" id="enroll"><label class="grow">Open section<select name="section_id">${options(open, x => x.section_id, x => `${x.term}: ${x.code} ${x.title}, section ${x.section_id}, free seats: ${x.free_seats}`)}</select></label>
      <label>First payment, som<input name="payment" type="number" min="0" step="0.01" value="0"></label><button>Enroll</button></form>` : ''}
    ${table(courses, [['Term', c => esc(c.term)], ['Code', c => esc(c.code)], ['Course', c => `<a href="#/sections/${c.section_id}">${esc(c.title)}</a>`], ['Credits', c => c.credits, 'num'], ['Grade', c => grade(c.grade), 'num']], 'The student has no courses yet')}
    <h2>Tuition</h2>${table(accounts, [['Term', a => esc(a.term)], ['Charged, som', a => money(a.charged), 'num'], ['Paid, som', a => money(a.paid), 'num'],
      ['Left to pay, som', a => `<span class="${a.balance > 0 ? 'bad' : ''}">${money(a.balance)}</span>`, 'num']], 'Nothing is charged yet')}
    ${accounts.length ? `<h2>Payments</h2><form class="row" id="pay"><label>Term<select name="term_id">${options(accounts, a => a.term_id, a => a.term)}</select></label>
      <label>Amount, som<input name="amount" type="number" step="0.01" required></label><label>Method<select name="pay_method"><option>card</option><option>bank</option><option>cash</option></select></label><button>Add payment</button></form>
      ${table(payments, [['Date', p => longDate(p.paid_on)], ['Term', p => esc(p.term)], ['Method', p => esc(p.pay_method)], ['Amount, som', p => money(p.amount), 'num']], 'There are no payments yet')}` : ''}`,
  () => {
    const send = (form, url, method, text) => onSubmit(document.getElementById(form), async v => {
      const answer = await api(url, method, { ...v, student_id: id });
      await show(); notice(answer.message || text);
    });
    send('status', 'admin/students/' + id, 'PATCH', 'The status is saved');
    send('enroll', 'admin/enrollments', 'POST');
    send('pay', 'admin/payments', 'POST', 'The payment is added');
    onReset();
  }];
}

async function instructors() {
  const rows = await api('admin/instructors');
  return [`<h1>Instructors</h1><p class="sub">${rows.length} people</p>
    ${table(rows, [['Name', i => `<b>${esc(i.full_name)}</b><br><span class="muted">${esc(i.position)}</span>`], ['Department', i => esc(i.department)], ['Email', i => esc(i.email)],
      ['Sections', i => i.sections, 'num'], ['Login', i => `<code>${esc(i.username || '–')}</code>`], ['', i => resetForm(i.username), 'act']])}`, onReset];
}

async function sections(query) {
  const terms = await api('terms');
  const term = query.get('term') || terms.find(t => t.current).term_id, free = query.get('free') === '1';
  const rows = await api(`admin/sections?term=${encodeURIComponent(term)}&free=${free ? 1 : 0}`);
  return [`<h1>Sections</h1><p class="sub">${rows.length} found</p>
    ${termForm(terms, term, `<label class="check"><input type="checkbox" name="free" value="1"${free ? ' checked' : ''}>Only with free seats</label>`)}
    ${table(rows, [['Code', s => esc(s.code)], ['Course', s => `<a href="#/sections/${s.section_id}"><b>${esc(s.title)}</b></a>`], ['Instructor', s => esc(s.instructor)],
      ['Status', s => tag(s.status)], ['Students', s => `${s.enrolled} of ${s.capacity}`, 'num'], ['Free seats', s => s.free_seats, 'num']])}`,
  () => onTerm('sections', v => '&free=' + (v.free || 0))];
}

async function section(query, id) {
  const { section: s, students: list } = await api('admin/sections/' + id);
  return `<h1>${esc(s.title)}</h1><p class="sub">${esc(s.code)}, ${esc(s.term)}, section ${s.section_id}</p>
    <div class="panel pad">${facts([['Instructor', esc(s.instructor)], ['Department', esc(s.department)], ['Classes', when(s.schedule)], ['Status', tag(s.status)], ['Students', `${s.enrolled} of ${s.capacity}`]])}</div>
    <h2>Students</h2>${table(list, [['Name', x => `<a href="#/students/${x.student_id}">${esc(x.full_name)}</a>`], ['Group', x => esc(x.group_name)], ['Grade', x => grade(x.grade), 'num']], 'Nobody is enrolled yet')}`;
}

async function reports(query) {
  const terms = await api('terms');
  const term = query.get('term') || terms.find(t => t.current).term_id;
  const from = query.get('from') || '2026-09-01', to = query.get('to') || '2026-09-30';
  const rows = await api('admin/reports/tuition?term=' + encodeURIComponent(term));
  let period;
  try {
    const p = await api(`admin/reports/period?from=${encodeURIComponent(from)}&to=${encodeURIComponent(to)}`);
    period = figures([['New enrollments', p.new_enrollments], ['Payments', p.payments_count], ['Received', money(p.received), 'som'], ['Missed classes', p.absent_percent === null ? '–' : p.absent_percent + '%', `of ${p.classes_marked} marks`]]);
  } catch (e) { period = `<p class="error">${esc(e.message)}</p>`; }
  const sum = k => money(rows.reduce((a, r) => a + Number(r[k]), 0));
  return [`<h1>Reports</h1><p class="sub">Money and activity</p><h2>Tuition by program</h2>${termForm(terms, term)}
    ${table(rows, [['Program', r => `<b>${esc(r.program)}</b>`], ['Students', r => r.students, 'num'], ['Charged, som', r => money(r.charged), 'num'], ['Paid, som', r => money(r.paid), 'num'], ['Debt, som', r => money(r.debt), 'num']], 'Nothing is charged in this term')}
    ${rows.length ? `<p>All programs: charged ${sum('charged')} som, paid ${sum('paid')} som, debt ${sum('debt')} som.</p>` : ''}
    <h2>Activity in a period</h2><form class="row" id="period"><label>From<input type="date" name="from" value="${esc(from)}" required></label><label>To<input type="date" name="to" value="${esc(to)}" required></label><button class="second">Show</button></form>${period}`,
  () => {
    const go = v => { location.hash = `#/reports?term=${v.term || term}&from=${v.from || from}&to=${v.to || to}`; };
    document.getElementById('term').addEventListener('change', e => go(values(e.currentTarget)));
    onSubmit(document.getElementById('period'), go);
  }];
}

async function audit() {
  const rows = await api('admin/audit');
  // only the fields that were changed are shown for UPDATE
  const changes = r => {
    const a = r.old_values || {}, b = r.new_values || {}, update = r.operation_type === 'UPDATE';
    const lines = Object.keys({ ...a, ...b }).filter(k => !update || a[k] !== b[k] || k === 'student_id')
      .map(k => update && a[k] !== b[k] ? `${k}: ${a[k] ?? 'empty'} → ${b[k] ?? 'empty'}` : `${k}: ${(r.new_values ? b : a)[k] ?? 'empty'}`);
    return lines.join('\n');
  };
  return `<h1>History</h1><p class="sub">Last 50 changes, the triggers of the database write them</p>
    ${table(rows, [['Time', r => r.time], ['Who', r => esc(WHO[r.changed_by] || r.changed_by)], ['Table', r => esc(r.table_name)], ['Operation', r => r.operation_type], ['Values', r => `<pre>${esc(changes(r))}</pre>`]], 'There are no changes yet')}`;
}

export default {
  links: [['/', 'Overview', 'home'], ['/students', 'Students', 'person'], ['/instructors', 'Instructors', 'people'], ['/sections', 'Sections', 'book'], ['/reports', 'Reports', 'chart'], ['/audit', 'History', 'clock']],
  routes: [[/^\/$/, home], [/^\/students$/, students], [/^\/new-student$/, newStudent], [/^\/students\/(\d+)$/, student], [/^\/instructors$/, instructors],
    [/^\/sections$/, sections], [/^\/sections\/(\d+)$/, section], [/^\/reports$/, reports], [/^\/audit$/, audit]]
};
