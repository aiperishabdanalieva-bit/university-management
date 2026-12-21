// Pages of an instructor
import { api, esc, facts, longDate, main, notice, onSubmit, options, table, tag, when } from './ui.js';
import { timetablePage } from './student.js';

const columns = [['Course', s => `<a href="#/sections/${s.section_id}"><b>${esc(s.title)}</b></a><br><span class="muted">${esc(s.code)}, section ${s.section_id}</span>`], ['Classes', s => when(s.schedule)],
  ['Status', s => tag(s.status)], ['Students', s => `${s.enrolled} of ${s.capacity}`, 'num'], ['Without a grade', s => s.no_grade, 'num']];

async function home() {
  const terms = await api('terms');
  const term = terms.find(t => t.current);
  const [sections, lessons, me] = await Promise.all([api('instructor/sections'), api('timetable?term=' + term.term_id), api('me')]);
  const today = lessons.filter(l => l.weekday === new Date().getDay());
  const before = sections.filter(s => s.term_id !== term.term_id);
  return `<h1>Hello, ${esc(me.user.name.split(' ')[0])}</h1><p class="sub">${esc(term.name)}</p>
    <h2>Today</h2>${today.length ? `<ul class="today">${today.map(l => `<li><span class="pair">Pair ${l.pair}</span><b><a href="#/sections/${l.section_id}">${esc(l.title)}</a></b><span>${esc(l.room)}</span></li>`).join('')}</ul>`
      : '<div class="panel empty">You have no classes today</div>'}
    <h2>My sections</h2>${table(sections.filter(s => s.term_id === term.term_id), columns, 'You have no sections in this term')}
    ${before.length ? `<h2>Other terms</h2>${table(before, [['Term', s => esc(s.term)], ...columns])}` : ''}`;
}

const MARKS = ['present', 'late', 'absent'];
async function section(query, id, show) {
  const { section: s, dates, date, students } = await api(`instructor/sections/${id}?date=${encodeURIComponent(query.get('date') || '')}`);
  const attendance = !students.length ? '' : !dates.length ? '<div class="panel empty">The classes have not started yet</div>'
    : `<form class="row" id="day"><label>Class<select name="date">${options(dates, d => d, longDate, date)}</select></label></form>
      <form id="marks">${table(students, [['Student', x => esc(x.full_name)], ['Missed classes', x => x.missed, 'num'],
        ['Mark', x => `<fieldset class="marks"><legend>${esc(x.full_name)}</legend>${MARKS.map(m => `<label><input type="radio" name="${x.student_id}" value="${m}"${x.mark === m ? ' checked' : ''}><span>${m}</span></label>`).join('')}</fieldset>`, 'act']])}
      <div class="after"><button type="button" class="second" id="all">Mark the rest as present</button><button>Save attendance</button></div></form>`;
  return [`<h1>${esc(s.title)}</h1><p class="sub">${esc(s.code)}, ${esc(s.term)}, section ${s.section_id}</p>
    <div class="panel pad">${facts([['Classes', when(s.schedule)], ['Status', tag(s.status)], ['Students', `${s.enrolled} of ${s.capacity}`]])}</div>
    <h2>Grades</h2>${table(students, [['Student', x => `${esc(x.full_name)}<br><span class="muted">${esc(x.email)}</span>`], ['Group', x => esc(x.group_name)],
      ['Grade, 0 to 100', x => `<form class="grade" data-student="${x.student_id}"><input name="grade" inputmode="decimal" aria-label="Grade of ${esc(x.full_name)}" value="${x.grade === null ? '' : Number(x.grade)}"><button class="second">Save</button></form>`, 'act']], 'Nobody is enrolled yet')}
    ${attendance ? `<h2>Attendance</h2>${attendance}` : ''}`,
  () => {
    main.querySelectorAll('form[data-student]').forEach(f => onSubmit(f, async v => {
      try { await api('instructor/grades', 'PATCH', { ...v, student_id: f.dataset.student, section_id: id }); f.grade.defaultValue = f.grade.value; notice('The grade is saved'); }
      catch (e) { f.grade.value = f.grade.defaultValue; throw e; }
    }));
    document.getElementById('day')?.addEventListener('change', e => { history.replaceState(null, '', `#/sections/${id}?date=${e.target.value}`); show(); });
    document.getElementById('all')?.addEventListener('click', () => main.querySelectorAll('.marks').forEach(m => {
      if (!m.querySelector(':checked')) m.querySelector('[value=present]').checked = true;
    }));
    onSubmit(document.getElementById('marks'), async marks => {
      if (!Object.keys(marks).length) throw new Error('Choose at least one mark');
      const { saved } = await api('instructor/attendance', 'PUT', { section_id: id, date, marks });
      await show(); notice(`Attendance is saved: ${saved} students`);
    });
  }];
}

export default {
  links: [['/', 'My sections', 'home'], ['/timetable', 'Timetable', 'calendar']],
  routes: [[/^\/$/, home], [/^\/timetable$/, timetablePage], [/^\/sections\/(\d+)$/, section]]
};
