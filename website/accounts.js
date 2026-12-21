// Accounts: the first setup, passwords and connections to the database.
import pg from 'pg';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';

const scrypt = promisify(crypto.scrypt);
const folder = path.dirname(fileURLToPath(import.meta.url));
const dataFolder = process.env.DATA_DIR || folder;
const CONFIG = path.join(dataFolder, 'config.json');       // password of the role uni_portal, made by the setup
const LOGINS = path.join(dataFolder, 'logins.csv');        // first passwords of all people
const DB = { host: process.env.PGHOST || 'localhost', port: Number(process.env.PGPORT || 5432), database: 'university' };
const DB_ROLES = { student: 'uni_student', instructor: 'uni_instructor', administrator: 'uni_manager' };

pg.types.setTypeParser(1082, v => v);                      // date stays as text: 2026-12-22

// ---------- passwords ----------
export function newPassword() {
  const letters = 'abcdefghjkmnpqrstuvwxyz', all = letters + '23456789';
  let p = letters[crypto.randomInt(letters.length)];
  while (p.length < 9) p += all[crypto.randomInt(all.length)];
  return p;
}
export async function hash(password) {
  const salt = crypto.randomBytes(16).toString('hex');
  return `${salt}:${(await scrypt(password, salt, 32)).toString('hex')}`;
}
export async function matches(password, saved) {
  const [salt, value] = (saved || `${'0'.repeat(32)}:${'0'.repeat(64)}`).split(':');
  return crypto.timingSafeEqual(await scrypt(password, salt, 32), Buffer.from(value, 'hex'));
}
export const studentLogin = id => 's' + String(id).padStart(3, '0');
const instructorLogin = id => 't' + String(id).padStart(3, '0');

// ---------- connections ----------
// One group of connections for every role, so the database itself limits what a person can do
export let pools = null;
function openPools() {
  const { password } = JSON.parse(fs.readFileSync(CONFIG, 'utf8'));
  const open = role => {
    const pool = new pg.Pool({ ...DB, user: 'uni_portal', password, max: 5,
      options: `${role ? `-c role=${role} ` : ''}-c search_path=uni -c client_encoding=UTF8` });
    pool.on('error', e => console.error('Database connection:', e.code || e.message));
    return pool;
  };
  pools = { portal: open(), ...Object.fromEntries(Object.entries(DB_ROLES).map(([k, r]) => [k, open(r)])) };
}

// 'ready', 'setup' (the accounts are not created yet) or 'offline' (PostgreSQL is stopped)
export async function state() {
  if (!fs.existsSync(CONFIG)) return 'setup';
  try {
    if (!pools) openPools();
    const { rows: [r] } = await pools.portal.query(
      `SELECT has_schema_privilege('uni_student', 'uni', 'USAGE') AND has_schema_privilege('uni_manager', 'uni', 'USAGE')
              AND EXISTS (SELECT 1 FROM portal.accounts) AS ok`);
    return r.ok ? 'ready' : 'setup';
  } catch (e) {
    return ['ECONNREFUSED', '57P03', '57P01'].includes(e.code) ? 'offline' : 'setup';
  }
}

// ---------- the first setup ----------
export async function setup(postgresPassword) {
  const client = new pg.Client({ ...DB, user: process.env.PGUSER || 'postgres', password: postgresPassword });
  client.on('error', () => {});
  try {
    await client.connect();
    await client.query('BEGIN');
    await client.query(fs.readFileSync(path.join(folder, 'setup.sql'), 'utf8'));
    const portalPassword = crypto.randomBytes(24).toString('hex');
    await client.query(`ALTER ROLE uni_portal PASSWORD '${portalPassword}'`);

    // without the list of passwords nobody can log in, so then all passwords are made again
    const fresh = !fs.existsSync(LOGINS);
    if (fresh) await client.query('DELETE FROM portal.accounts');
    const { rows: people } = await client.query(
      `SELECT 'administrator' AS role, NULL::bigint AS id, 'Administrator' AS name, '' AS unit
       WHERE NOT EXISTS (SELECT 1 FROM portal.accounts WHERE role = 'administrator')
       UNION ALL
       SELECT 'instructor', i.instructor_id, i.full_name, d.name FROM uni.instructors i JOIN uni.departments d ON d.department_id = i.department_id
       WHERE NOT EXISTS (SELECT 1 FROM portal.accounts a WHERE a.instructor_id = i.instructor_id)
       UNION ALL
       SELECT 'student', s.student_id, s.full_name, g.name FROM uni.students s JOIN uni.student_groups g ON g.group_id = s.group_id
       WHERE NOT EXISTS (SELECT 1 FROM portal.accounts a WHERE a.student_id = s.student_id)
       ORDER BY 1, 2`);
    await Promise.all(people.map(async p => {
      p.username = p.role === 'student' ? studentLogin(p.id) : p.role === 'instructor' ? instructorLogin(p.id) : 'admin';
      p.password = newPassword();
      p.hash = await hash(p.password);
    }));
    await client.query(
      `INSERT INTO portal.accounts (username, password_hash, role, student_id, instructor_id)
       SELECT u, h, r, CASE WHEN r = 'student' THEN i END, CASE WHEN r = 'instructor' THEN i END
       FROM unnest($1::text[], $2::text[], $3::text[], $4::bigint[]) AS x(u, h, r, i)`,
      [people.map(p => p.username), people.map(p => p.hash), people.map(p => p.role), people.map(p => p.id)]);

    const lines = people.map(p => [p.role, p.name, p.unit, p.username, p.password].map(v => String(v).replace(/[;\r\n]/g, ' ')).join(';') + '\r\n').join('');
    if (fresh) fs.writeFileSync(LOGINS, '\ufeffRole;Name;Group or department;Login;First password\r\n' + lines);
    else if (lines) fs.appendFileSync(LOGINS, lines);
    fs.writeFileSync(CONFIG, JSON.stringify({ password: portalPassword }));
    await client.query('COMMIT');
    for (const p of Object.values(pools || {})) p.end();
    openPools();
    return people.length;
  } finally {
    await client.end().catch(() => {});
  }
}
