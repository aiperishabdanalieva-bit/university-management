// Pages of a student
import { api, esc, facts, figures, grade, longDate, main, money, notice, onSubmit, onTerm, table, tag, termForm, timetable, when } from './ui.js';

async function home() {
  const terms = await api('terms');
  const term = terms.find(t => t.current);
  const [p, courses, lessons] = await Promise.all([api('student/profile'), api('student/courses'), api('timetable?term=' + term.term_id)]);
  const today = lessons.filter(l => l.weekday === new Date().getDay());
  const now = courses.filter(c => c.term_id === term.term_id);
  return `<h1>Hello, ${esc(p.full_name.split(' ')[0])}</h1><p class="sub">${esc(p.program)}, group ${esc(p.group_name)}</p>
    ${figures([['Average grade', p.average === null ? '–' : Number(p.average), 'weighted by credits'], ['Credits earned', p.credits, 'passed courses'],
      ['Attendance', p.attendance === null ? '–' : p.attendance + '%', 'of marked classes'],
      ['Left to pay', `<span class="${p.debt > 0 ? 'bad' : ''}">${money(p.debt)}</span>`, 'som, <a href="#/tuition">see details</a>']])}
    <h2>Today</h2>${today.length ? `<ul class="today">${today.map(l => `<li><span class="pair">Pair ${l.pair}</span><b>${esc(l.title)}</b><span>${esc(l.room)}</span><span class="muted">${esc(l.instructor)}</span></li>`).join('')}</ul>`
      : '<div class="panel empty">You have no classes today</div>'}
    <h2>Courses, ${esc(term.name)}</h2>${table(now, [['Course', c => `<b>${esc(c.title)}</b><br><span class="muted">${esc(c.code)}</span>`], ['Instructor', c => esc(c.instructor)],
      ['Credits', c => c.credits, 'num'], ['Missed classes', c => c.classes > 0 ? `${c.missed} of ${c.classes}` : '–', 'num'], ['Grade', c => grade(c.grade), 'num']],
      'You have no courses in this term. <a href="#/registration">Choose courses</a>')}`;
}

export async function timetablePage(query) {
  const terms = await api('terms');
  const term = query.get('term') || terms.find(t => t.current).term_id;
  return [`<h1>Timetable</h1><p class="sub">Classes of the week</p>${termForm(terms, term)}${timetable(await api('timetable?term=' + encodeURIComponent(term)))}`,
    () => onTerm('timetable')];
}

async function grades() {
  const courses = await api('student/courses');
  const terms = [...new Set(courses.map(c => c.term))];
  return `<h1>Grades</h1><p class="sub">A course is passed with 50 points or more</p>
    ${terms.map(t => `<h2>${esc(t)}</h2>${table(courses.filter(c => c.term === t), [['Code', c => esc(c.code)], ['Course', c => esc(c.title)], ['Instructor', c => esc(c.instructor)],
      ['Credits', c => c.credits, 'num'], ['Missed classes', c => c.classes > 0 ? `${c.missed} of ${c.classes}` : '–', 'num'], ['Grade', c => grade(c.grade), 'num']])}`).join('')
      || '<div class="panel empty">You have no courses yet. <a href="#/registration">Choose courses</a></div>'}`;
}

async function registration(query, id, show) {
  const terms = (await api('terms')).filter(t => t.not_finished);
  if (!terms.length) return '<h1>Registration</h1><div class="panel empty">There is no term open for registration</div>';
  const term = query.get('term') || terms[0].term_id;
  const rows = await api('student/registration?term=' + encodeURIComponent(term));
  return [`<h1>Registration</h1><p class="sub">Choose courses for the term. The price is added to your tuition</p>${termForm(terms, term)}
    ${table(rows, [['Course', r => `<b>${esc(r.title)}</b><br><span class="muted">${esc(r.code)}, ${esc(r.instructor)}</span>`], ['Classes', r => when(r.schedule)], ['Credits', r => r.credits, 'num'],
      ['Free seats', r => `${r.free_seats} of ${r.capacity}`, 'num'],
      ['', r => r.enrolled ? '<span class="tag good">You are enrolled</span>' : r.problem ? `<span class="reason">${esc(r.problem)}</span>`
        : `<form data-section="${r.section_id}"><button aria-label="Enroll in ${esc(r.title)}">Enroll</button></form>`, 'act']], 'There are no open sections in this term')}`,
  () => {
    onTerm('registration');
    main.querySelectorAll('form[data-section]').forEach(f => onSubmit(f, async () => {
      // the page is drawn again also after an error: the last seat could be taken by another student
      try { await api('student/enroll', 'POST', { section_id: f.dataset.section }); } catch (e) { await show(); throw e; }
      await show(); notice('You are enrolled');
    }));
  }];
}

async function tuition() {
  const { accounts, payments } = await api('student/tuition');
  return `<h1>Tuition</h1><p class="sub">Payments are added by the administrator</p>
    ${table(accounts, [['Term', a => esc(a.term)], ['Charged, som', a => money(a.charged), 'num'], ['Paid, som', a => money(a.paid), 'num'],
      ['Left to pay, som', a => a.balance > 0 ? `<b class="bad">${money(a.balance)}</b>` : a.balance < 0 ? `0 <span class="muted">(${money(-a.balance)} overpaid)</span>` : '0', 'num']], 'Nothing is charged yet')}
    <h2>Payments</h2>${table(payments, [['Date', p => longDate(p.paid_on)], ['Term', p => esc(p.term)], ['Method', p => esc(p.pay_method)], ['Amount, som', p => money(p.amount), 'num']], 'There are no payments yet')}`;
}

async function profile() {
  const p = await api('student/profile');
  return `<h1>${esc(p.full_name)}</h1><p class="sub">${esc(p.program)}, ${esc(p.degree)}</p>
    <div class="panel pad">${facts([['Group', esc(p.group_name)], ['Status', tag(p.status)], ['Funding', esc(p.funding)], ['Admitted', longDate(p.admitted_on)], ['Email', esc(p.email)],
      ['Phone', esc(p.phone || '–')], ['Date of birth', p.birth_date ? longDate(p.birth_date) : '–'], ['City', esc(p.city || '–')]])}</div>`;
}

export default {
  links: [['/', 'Home', 'home'], ['/timetable', 'Timetable', 'calendar'], ['/grades', 'Grades', 'book'], ['/registration', 'Registration', 'plus'], ['/tuition', 'Tuition', 'card'], ['/profile', 'Profile', 'person']],
  routes: [[/^\/$/, home], [/^\/timetable$/, timetablePage], [/^\/grades$/, grades], [/^\/registration$/, registration], [/^\/tuition$/, tuition], [/^\/profile$/, profile]]
};
