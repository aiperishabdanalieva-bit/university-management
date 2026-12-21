// University portal. The browser asks this server, the server asks PostgreSQL.
// Enrollment, seats, grades and payments are checked by the database, the site shows its answer.
import express from 'express';
import crypto from 'node:crypto';
import { exec } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { pools, state, setup, hash, matches, newPassword, studentLogin } from './accounts.js';

const PORT = Number(process.env.PORT || 3000);
const PAGE_SIZE = 20;
const SESSION_HOURS = 8;
const folder = path.dirname(fileURLToPath(import.meta.url));
const app = express();
const sessions = new Map();                                // session id -> person
const failures = new Map();                                // login -> { count, until }

// The site works only on this computer
app.use((req, res, next) => {
  const allowed = [`localhost:${PORT}`, `127.0.0.1:${PORT}`];
  if (!allowed.includes(req.headers.host)) return res.status(403).send('Forbidden');
  const origin = req.headers.origin;
  if (req.method !== 'GET' && origin && !allowed.includes(origin.replace('http://', ''))) return res.status(403).json({ error: 'Forbidden' });
  res.set({ 'Content-Security-Policy': "default-src 'self'; img-src 'self' data:; frame-ancestors 'self'", 'X-Content-Type-Options': 'nosniff' });
  next();
});
app.use(express.json());
app.use(express.static(path.join(folder, 'public')));
app.use('/fonts', express.static(path.join(folder, 'node_modules/@fontsource-variable/onest/files')));
app.use('/api', (req, res, next) => { res.set('Cache-Control', 'no-store'); next(); });

// ---------- first start ----------
let settingUp = false;
app.post('/api/setup', async (req, res) => {
  if (settingUp || await state() !== 'setup') return res.status(400).json({ error: 'The portal is already set up' });
  settingUp = true;
  try {
    res.json({ created: await setup(String(req.body?.password || '')) });
    sessions.clear();
  } catch (e) {
    const text = { '28P01': 'Wrong password', '3D000': 'Create the database "university" first', '3F000': 'Create the tables first: run install.ps1', '42P01': 'Create the tables first: run install.ps1',
      42704: 'Create the roles first: run 12_security.sql', ECONNREFUSED: 'PostgreSQL is not running', EBUSY: 'Close the file logins.csv and try again', EPERM: 'Close the file logins.csv and try again' }[e.code];
    if (!text) console.error(e);
    res.status(400).json({ error: text || 'The setup failed: ' + e.message });
  } finally { settingUp = false; }
});

// ---------- login ----------
const sessionId = req => /(?:^|; )sid=([a-f0-9]+)/.exec(req.headers.cookie || '')?.[1];
function person(req) {
  const p = sessions.get(sessionId(req));
  if (p && p.until < Date.now()) { sessions.delete(sessionId(req)); return null; }
  return p;
}
const visible = p => p && { role: p.role, name: p.name, username: p.username };

app.get('/api/me', async (req, res) => {
  const now = await state();
  res.json({ state: now, user: now === 'ready' ? visible(person(req)) : null });
});

app.post('/api/login', async (req, res) => {
  if (await state() !== 'ready') return res.status(400).json({ error: 'The portal is not ready. Refresh the page' });
  const username = String(req.body?.username || '').trim().toLowerCase();
  const fail = failures.get(username);
  if (fail?.count >= 5 && fail.until > Date.now()) return res.status(429).json({ error: 'Too many attempts. Try again in a minute' });
  const { rows: [a] } = await pools.portal.query('SELECT * FROM portal.accounts WHERE username = $1', [username]);
  if (!await matches(String(req.body?.password || ''), a?.password_hash) || !a) {
    if (failures.size > 1000) failures.clear();
    failures.set(username, { count: (fail?.until > Date.now() ? fail.count : 0) + 1, until: Date.now() + 60000 });
    return res.status(401).json({ error: 'Wrong login or password' });
  }
  failures.delete(username);
  let name = 'Administrator';
  if (a.role !== 'administrator') {
    const [table, key] = a.role === 'student' ? ['students', 'student_id'] : ['instructors', 'instructor_id'];
    name = (await pools[a.role].query(`SELECT full_name FROM ${table} WHERE ${key} = $1`, [a[key]])).rows[0].full_name;
  }
  const id = crypto.randomBytes(24).toString('hex');
  const p = { account: a.account_id, role: a.role, me: a.student_id || a.instructor_id, name, username, until: Date.now() + SESSION_HOURS * 3600000 };
  sessions.set(id, p);
  res.set('Set-Cookie', `sid=${id}; HttpOnly; SameSite=Strict; Path=/`);
  res.json(visible(p));
});

// Everything below is only for people who are logged in
app.use('/api', (req, res, next) => {
  const p = person(req);
  if (!p) return res.status(401).json({ error: 'Please log in' });
  req.person = p;
  req.me = p.me;                                           // number of the student or the instructor, never taken from the browser
  req.rows = async (sql, params) => (await pools[p.role].query(sql, params)).rows;
  next();
});
const only = role => (req, res, next) => req.person.role === role ? next() : res.status(403).json({ error: 'This page is for another role' });

app.post('/api/logout', (req, res) => {
  sessions.delete(sessionId(req));
  res.set('Set-Cookie', 'sid=; Max-Age=0; Path=/').json({});
});

function endSessions(account, except) {
  for (const [id, p] of sessions) if (p.account === account && id !== except) sessions.delete(id);
}

app.post('/api/password', async (req, res) => {
  const { current = '', next = '' } = req.body;
  if (String(next).length < 8) return res.status(400).json({ error: 'The new password must have at least 8 characters' });
  const { rows: [a] } = await pools.portal.query('SELECT password_hash FROM portal.accounts WHERE account_id = $1', [req.person.account]);
  if (!a || !await matches(String(current), a.password_hash)) return res.status(400).json({ error: 'The current password is wrong' });
  await pools.portal.query('UPDATE portal.accounts SET password_hash = $2 WHERE account_id = $1', [req.person.account, await hash(String(next))]);
  endSessions(req.person.account, sessionId(req));
  res.json({});
});

// ---------- for everybody ----------
// The current term is the one that goes on today, or the last one that has started
app.get('/api/terms', async (req, res) => {
  res.json(await req.rows(
    `SELECT term_id, name, ends_on >= CURRENT_DATE AS not_finished,
            term_id = (SELECT term_id FROM terms ORDER BY starts_on <= CURRENT_DATE DESC, abs(starts_on - CURRENT_DATE) LIMIT 1) AS current
     FROM terms ORDER BY starts_on DESC`));
});

const SCHEDULE_TEXT = `(SELECT json_agg(json_build_object('weekday', sc.weekday, 'pair', sc.pair_no, 'room', r.building || ' ' || r.room_no) ORDER BY sc.weekday, sc.pair_no)
  FROM schedule sc JOIN rooms r ON r.room_id = sc.room_id WHERE sc.section_id = s.section_id) AS schedule`;

app.get('/api/timetable', async (req, res) => {
  if (!req.me) return res.status(403).json({ error: 'This page is for another role' });
  const mine = req.person.role === 'student'
    ? 'EXISTS (SELECT 1 FROM enrollments e WHERE e.section_id = s.section_id AND e.student_id = $1)' : 's.instructor_id = $1';
  res.json(await req.rows(
    `SELECT s.section_id, c.code, c.title, i.full_name AS instructor, sc.weekday, sc.pair_no AS pair, r.building || ' ' || r.room_no AS room
     FROM sections s JOIN courses c ON c.course_id = s.course_id JOIN instructors i ON i.instructor_id = s.instructor_id
     JOIN schedule sc ON sc.section_id = s.section_id JOIN rooms r ON r.room_id = sc.room_id
     WHERE ${mine} AND s.term_id = $2 ORDER BY sc.weekday, sc.pair_no, c.code`, [req.me, req.query.term]));
});

// ---------- student ----------
const student = express.Router();
app.use('/api/student', only('student'), student);

student.get('/profile', async (req, res) => {
  res.json((await req.rows(
    `SELECT st.full_name, st.email, st.status, st.funding, st.admitted_on, g.name AS group_name, p.name AS program, p.degree,
            sp.birth_date, sp.phone, sp.city, fn_student_average(st.student_id) AS average,
            (SELECT COALESCE(SUM(q.credits), 0) FROM (SELECT DISTINCT c.course_id, c.credits FROM enrollments e JOIN sections s ON s.section_id = e.section_id
              JOIN courses c ON c.course_id = s.course_id WHERE e.student_id = st.student_id AND e.grade >= 50) q) AS credits,
            (SELECT ROUND(100.0 * COUNT(*) FILTER (WHERE mark <> 'absent') / NULLIF(COUNT(*), 0)) FROM attendance a WHERE a.student_id = st.student_id) AS attendance,
            (SELECT COALESCE(SUM(GREATEST(charged - paid, 0)), 0) FROM tuition_accounts a WHERE a.student_id = st.student_id) AS debt
     FROM students st JOIN student_groups g ON g.group_id = st.group_id JOIN programs p ON p.program_id = g.program_id
     LEFT JOIN student_profiles sp ON sp.student_id = st.student_id WHERE st.student_id = $1`, [req.me]))[0]);
});

student.get('/courses', async (req, res) => {
  res.json(await req.rows(
    `SELECT s.section_id, t.term_id, t.name AS term, c.code, c.title, c.credits, i.full_name AS instructor, e.grade,
            (SELECT COUNT(*) FROM attendance a WHERE a.student_id = e.student_id AND a.section_id = e.section_id) AS classes,
            (SELECT COUNT(*) FROM attendance a WHERE a.student_id = e.student_id AND a.section_id = e.section_id AND a.mark = 'absent') AS missed
     FROM enrollments e JOIN sections s ON s.section_id = e.section_id JOIN courses c ON c.course_id = s.course_id
     JOIN terms t ON t.term_id = s.term_id JOIN instructors i ON i.instructor_id = s.instructor_id
     WHERE e.student_id = $1 ORDER BY t.starts_on DESC, c.code`, [req.me]));
});

student.get('/registration', async (req, res) => {
  res.json(await req.rows(
    `SELECT s.section_id, v.code, v.title, v.instructor, v.free_seats, v.capacity, c.credits, ${SCHEDULE_TEXT},
            EXISTS (SELECT 1 FROM enrollments e WHERE e.section_id = s.section_id AND e.student_id = $1) AS enrolled,
            fn_enrollment_problem($1, s.section_id) AS problem
     FROM sections s JOIN v_section_info v ON v.section_id = s.section_id JOIN courses c ON c.course_id = s.course_id
     JOIN terms t ON t.term_id = s.term_id
     WHERE s.term_id = $2 AND s.status = 'open' AND t.ends_on >= CURRENT_DATE ORDER BY v.code, v.section_no`, [req.me, req.query.term]));
});

student.post('/enroll', async (req, res) => {
  const [open] = await req.rows('SELECT 1 FROM sections s JOIN terms t ON t.term_id = s.term_id WHERE s.section_id = $1 AND t.ends_on >= CURRENT_DATE', [req.body.section_id]);
  if (!open) return res.status(400).json({ error: 'This term is finished' });
  await req.rows('CALL sp_enroll_student($1::bigint, $2::bigint, 0, NULL)', [req.me, req.body.section_id]);
  res.json({});
});

const accountsOf = (req, id) => req.rows(
  `SELECT a.term_id, t.name AS term, a.charged, a.paid, a.charged - a.paid AS balance
   FROM tuition_accounts a JOIN terms t ON t.term_id = a.term_id WHERE a.student_id = $1 ORDER BY t.starts_on DESC`, [id]);
const paymentsOf = (req, id) => req.rows(
  `SELECT p.paid_on, t.name AS term, p.amount, p.pay_method FROM payments p JOIN terms t ON t.term_id = p.term_id
   WHERE p.student_id = $1 ORDER BY p.paid_on DESC, p.payment_id DESC`, [id]);

student.get('/tuition', async (req, res) => {
  const [accounts, payments] = await Promise.all([accountsOf(req, req.me), paymentsOf(req, req.me)]);
  res.json({ accounts, payments });
});

// ---------- instructor: only own sections ----------
const instructor = express.Router();
app.use('/api/instructor', only('instructor'), instructor);

instructor.get('/sections', async (req, res) => {
  res.json(await req.rows(
    `SELECT s.section_id, s.term_id, v.term, v.code, v.title, v.enrolled, v.capacity, v.status, ${SCHEDULE_TEXT},
            (SELECT COUNT(*) FROM enrollments e WHERE e.section_id = s.section_id AND e.grade IS NULL) AS no_grade
     FROM sections s JOIN v_section_info v ON v.section_id = s.section_id JOIN terms t ON t.term_id = s.term_id
     WHERE s.instructor_id = $1 ORDER BY t.starts_on DESC, v.code, v.section_no`, [req.me]));
});

// days of the classes that have already been, by the schedule
const CLASS_DATES = `SELECT d::date AS day FROM sections s JOIN terms t ON t.term_id = s.term_id
  CROSS JOIN LATERAL generate_series(t.starts_on, LEAST(t.ends_on, CURRENT_DATE), interval '1 day') d
  WHERE s.section_id = $1 AND s.instructor_id = $2
    AND EXISTS (SELECT 1 FROM schedule sc WHERE sc.section_id = s.section_id AND sc.weekday = EXTRACT(isodow FROM d))`;

instructor.get('/sections/:id', async (req, res) => {
  const [section] = await req.rows(
    `SELECT v.*, ${SCHEDULE_TEXT} FROM sections s JOIN v_section_info v ON v.section_id = s.section_id
     WHERE s.section_id = $1 AND s.instructor_id = $2`, [req.params.id, req.me]);
  if (!section) return res.status(404).json({ error: 'You do not have this section' });
  const dates = (await req.rows(CLASS_DATES + ' ORDER BY 1 DESC', [req.params.id, req.me])).map(r => r.day);
  const date = dates.includes(req.query.date) ? req.query.date : dates[0] || null;
  const students = await req.rows(
    `SELECT e.student_id, st.full_name, g.name AS group_name, st.email, e.grade, a.mark,
            (SELECT COUNT(*) FROM attendance x WHERE x.student_id = e.student_id AND x.section_id = e.section_id AND x.mark = 'absent') AS missed
     FROM enrollments e JOIN students st ON st.student_id = e.student_id JOIN student_groups g ON g.group_id = st.group_id
     LEFT JOIN attendance a ON a.student_id = e.student_id AND a.section_id = e.section_id AND a.class_date = $2
     WHERE e.section_id = $1 ORDER BY st.full_name`, [req.params.id, date]);
  res.json({ section, dates, date, students });
});

instructor.patch('/grades', async (req, res) => {
  const b = req.body;
  const rows = await req.rows(
    `UPDATE enrollments e SET grade = $3 FROM sections s
     WHERE e.student_id = $1 AND e.section_id = $2 AND s.section_id = e.section_id AND s.instructor_id = $4 RETURNING e.grade`,
    [b.student_id, b.section_id, b.grade === '' ? null : b.grade, req.me]);
  if (!rows.length) return res.status(404).json({ error: 'This student is not in your section' });
  res.json(rows[0]);
});

instructor.put('/attendance', async (req, res) => {
  const { section_id, date, marks = {} } = req.body;
  const [day] = await req.rows(`SELECT 1 FROM (${CLASS_DATES}) q WHERE day = $3`, [section_id, req.me, date]);
  if (!day) return res.status(400).json({ error: 'Your section has no class on this day' });
  const saved = await req.rows(
    `INSERT INTO attendance (student_id, section_id, class_date, mark)
     SELECT e.student_id, e.section_id, $2, m.mark FROM unnest($3::bigint[], $4::text[]) AS m(student_id, mark)
     JOIN enrollments e ON e.student_id = m.student_id AND e.section_id = $1
     ON CONFLICT (student_id, section_id, class_date) DO UPDATE SET mark = EXCLUDED.mark RETURNING student_id`,
    [section_id, date, Object.keys(marks), Object.values(marks)]);
  res.json({ saved: saved.length });
});

// ---------- administrator ----------
const admin = express.Router();
app.use('/api/admin', only('administrator'), admin);

admin.get('/home', async (req, res) => {
  const [terms, departments, [counts]] = await Promise.all([
    req.rows('SELECT * FROM v_term_activity ORDER BY term_id DESC'),
    req.rows('SELECT * FROM v_department_statistics ORDER BY department'),
    req.rows(`SELECT (SELECT COUNT(*) FROM students WHERE status = 'active') AS students, (SELECT COUNT(*) FROM instructors) AS instructors,
                     (SELECT COUNT(*) FROM courses) AS courses, (SELECT SUM(GREATEST(charged - paid, 0)) FROM tuition_accounts) AS debt`)
  ]);
  res.json({ terms, departments, counts });
});

admin.get('/students', async (req, res) => {
  const search = `%${String(req.query.search || '').replace(/[\\%_]/g, '\\$&')}%`;
  const page = Math.max(1, Math.min(100000, parseInt(req.query.page, 10) || 1));
  const rows = await req.rows(
    `SELECT st.student_id, st.full_name, g.name AS group_name, p.name AS program, st.status, st.funding, COUNT(*) OVER () AS total
     FROM students st JOIN student_groups g ON g.group_id = st.group_id JOIN programs p ON p.program_id = g.program_id
     WHERE st.full_name ILIKE $1 OR g.name ILIKE $1 ORDER BY st.full_name, st.student_id LIMIT ${PAGE_SIZE} OFFSET $2`, [search, (page - 1) * PAGE_SIZE]);
  const total = Number(rows[0]?.total || 0);
  res.json({ rows, page, pages: Math.max(1, Math.ceil(total / PAGE_SIZE)), total });
});

admin.get('/groups', async (req, res) => res.json(await req.rows('SELECT group_id, name FROM student_groups ORDER BY name')));

admin.get('/students/:id', async (req, res) => {
  const id = [req.params.id];
  const [s] = await req.rows(
    `SELECT st.*, g.name AS group_name, p.name AS program, sp.birth_date, sp.phone, sp.city, fn_student_average(st.student_id) AS average
     FROM students st JOIN student_groups g ON g.group_id = st.group_id JOIN programs p ON p.program_id = g.program_id
     LEFT JOIN student_profiles sp ON sp.student_id = st.student_id WHERE st.student_id = $1`, id);
  if (!s) return res.status(404).json({ error: 'This student does not exist' });
  const [courses, accounts, payments, open, account] = await Promise.all([
    req.rows(`SELECT e.section_id, t.name AS term, c.code, c.title, c.credits, e.grade
              FROM enrollments e JOIN sections s ON s.section_id = e.section_id JOIN courses c ON c.course_id = s.course_id
              JOIN terms t ON t.term_id = s.term_id WHERE e.student_id = $1 ORDER BY t.starts_on DESC, c.title`, id),
    accountsOf(req, id[0]), paymentsOf(req, id[0]),
    req.rows(`SELECT v.section_id, v.term, v.code, v.title, v.free_seats FROM v_section_info v JOIN sections s ON s.section_id = v.section_id
              JOIN terms t ON t.term_id = s.term_id
              WHERE v.status = 'open' AND t.ends_on >= CURRENT_DATE AND NOT EXISTS (SELECT 1 FROM enrollments e WHERE e.section_id = v.section_id AND e.student_id = $1)
              ORDER BY s.term_id DESC, v.code, v.section_no`, id),
    pools.portal.query('SELECT username FROM portal.accounts WHERE student_id = $1', id)
  ]);
  res.json({ student: s, courses, accounts, payments, open, username: account.rows[0]?.username });
});

// The student, the personal data and the account are saved together: one transaction
admin.post('/students', async (req, res) => {
  const b = req.body, password = newPassword(), passwordHash = await hash(password);
  const client = await pools.portal.connect();
  try {
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE uni_manager');
    const { rows: [s] } = await client.query(
      'INSERT INTO students (group_id, full_name, email, funding, admitted_on) VALUES ($1, $2, $3, $4, CURRENT_DATE) RETURNING student_id',
      [b.group_id, b.full_name, b.email, b.funding]);
    await client.query('INSERT INTO student_profiles (student_id, birth_date, phone, city) VALUES ($1, $2, $3, $4)', [s.student_id, b.birth_date, b.phone, b.city]);
    await client.query('RESET ROLE');
    const username = studentLogin(s.student_id);
    await client.query("INSERT INTO portal.accounts (username, password_hash, role, student_id) VALUES ($1, $2, 'student', $3)", [username, passwordHash, s.student_id]);
    await client.query('COMMIT');
    res.json({ student_id: s.student_id, username, password });
  } catch (e) {
    await client.query('ROLLBACK');
    throw e;
  } finally { client.release(); }
});

admin.patch('/students/:id', async (req, res) => {
  const rows = await req.rows('UPDATE students SET status = $2 WHERE student_id = $1 RETURNING status', [req.params.id, req.body.status]);
  if (!rows.length) return res.status(404).json({ error: 'This student does not exist' });
  res.json(rows[0]);
});

admin.get('/instructors', async (req, res) => {
  const [people, { rows: accounts }] = await Promise.all([
    req.rows(`SELECT i.instructor_id, i.full_name, i.position, i.email, d.name AS department, COUNT(s.section_id) AS sections
              FROM instructors i JOIN departments d ON d.department_id = i.department_id LEFT JOIN sections s ON s.instructor_id = i.instructor_id
              GROUP BY i.instructor_id, d.department_id ORDER BY i.full_name`),
    pools.portal.query('SELECT instructor_id, username FROM portal.accounts WHERE instructor_id IS NOT NULL')]);
  const logins = new Map(accounts.map(a => [a.instructor_id, a.username]));
  res.json(people.map(p => ({ ...p, username: logins.get(p.instructor_id) })));
});

// A new password is shown to the administrator only once
admin.post('/reset-password', async (req, res) => {
  const password = newPassword();
  const { rows: [a] } = await pools.portal.query(
    "UPDATE portal.accounts SET password_hash = $2 WHERE username = $1 AND role <> 'administrator' RETURNING account_id", [req.body.username, await hash(password)]);
  if (!a) return res.status(404).json({ error: 'This account does not exist' });
  endSessions(a.account_id);
  res.json({ password });
});

admin.get('/sections', async (req, res) => {
  res.json(await req.rows(
    `SELECT v.* FROM v_section_info v JOIN sections s ON s.section_id = v.section_id
     WHERE s.term_id = $1 AND (NOT $2::boolean OR (v.free_seats > 0 AND v.status = 'open')) ORDER BY v.code, v.section_no`,
    [req.query.term, req.query.free === '1']));
});

admin.get('/sections/:id', async (req, res) => {
  const [section] = await req.rows(`SELECT v.*, ${SCHEDULE_TEXT} FROM sections s JOIN v_section_info v ON v.section_id = s.section_id WHERE s.section_id = $1`, [req.params.id]);
  if (!section) return res.status(404).json({ error: 'This section does not exist' });
  const students = await req.rows(
    `SELECT e.student_id, st.full_name, g.name AS group_name, e.grade FROM enrollments e JOIN students st ON st.student_id = e.student_id
     JOIN student_groups g ON g.group_id = st.group_id WHERE e.section_id = $1 ORDER BY st.full_name`, [req.params.id]);
  res.json({ section, students });
});

admin.post('/enrollments', async (req, res) => {
  const b = req.body;
  const [answer] = await req.rows('CALL sp_enroll_student($1::bigint, $2::bigint, $3::numeric, NULL)', [b.student_id, b.section_id, b.payment || 0]);
  res.json({ message: answer.p_message });
});

admin.post('/payments', async (req, res) => {
  const b = req.body;
  await req.rows('INSERT INTO payments (student_id, term_id, amount, pay_method) VALUES ($1, $2, $3, $4)', [b.student_id, b.term_id, b.amount, b.pay_method]);
  res.json({});
});

admin.get('/reports/tuition', async (req, res) => {
  res.json(await req.rows('SELECT program, students, charged, paid, debt FROM v_tuition_report WHERE term_id = $1 ORDER BY debt DESC', [req.query.term]));
});
admin.get('/reports/period', async (req, res) => {
  res.json((await req.rows('SELECT * FROM fn_period_statistics($1, $2)', [req.query.from, req.query.to]))[0]);
});
admin.get('/audit', async (req, res) => {
  res.json(await req.rows(
    `SELECT operation_id, to_char(changed_at, 'YYYY-MM-DD HH24:MI:SS') AS time, table_name, operation_type, changed_by, old_values, new_values
     FROM audit_log ORDER BY operation_id DESC LIMIT 50`));
});

// ---------- errors ----------
// The rules of the project (P0001) already have a clear text
app.use('/api', (req, res) => res.status(404).json({ error: 'Not found' }));
app.use((e, req, res, next) => {
  const constraint = {
    students_email_key: 'A student with this email already exists',
    enrollments_grade_check: 'The grade must be from 0 to 100',
    payments_amount_positive: 'The payment must be larger than zero',
    payments_student_id_term_id_fkey: 'The student has no account for this term'
  }[e.constraint];
  const text = constraint || {
    P0001: e.message, 42501: 'Your role does not have the right to do this',
    23505: 'This record already exists', 23514: 'The value breaks a rule of the database', 23503: 'The related record does not exist',
    23502: 'Fill in all the fields', '22P02': 'Wrong number or value', 22007: 'Wrong date', 22008: 'Wrong date', 22003: 'The number is too large'
  }[e.code];
  if (!text) console.error(e.code || '', e.message);
  res.status(text ? 400 : 500).json({ error: text || 'Something went wrong. Check that PostgreSQL is running.' });
});

const server = app.listen(PORT, '127.0.0.1');
server.on('listening', () => {
  console.log(`The site works: http://localhost:${PORT}`);
  console.log('Close this window to stop the site.');
  if (process.argv.includes('--open')) exec(`start http://localhost:${PORT}`);
});
server.on('error', e => {
  console.log(e.code === 'EADDRINUSE' ? `Port ${PORT} is busy. Maybe the site is already open: http://localhost:${PORT}` : e.message);
  process.exit(1);
});
