-- 03. Synthetic data
-- All people, phones and payments are invented.
-- The function r() returns a number from 0 to 1 that depends only on the text key,
-- so the script always creates the same data.

SET search_path = uni, public;

TRUNCATE audit_log, department_summary, payments, tuition_accounts, attendance, enrollments,
         schedule, sections, rooms, terms, program_courses, prerequisites, courses,
         student_profiles, students, student_groups, programs, instructors, departments, faculties
         RESTART IDENTITY CASCADE;

CREATE OR REPLACE FUNCTION pg_temp.r(p_key text) RETURNS numeric LANGUAGE sql IMMUTABLE AS
$$ SELECT (hashtextextended(p_key, 42) & 1048575)::numeric / 1048576 $$;

-- ---------- reference tables ----------
INSERT INTO faculties (name, dean_name) VALUES
('Information Technology', 'Nurlan Asanov'),
('Natural Sciences', 'Gulnara Isaeva'),
('Economics and Business', 'Talant Osmonov'),
('Humanities', 'Elena Morozova'),
('Engineering', 'Bakyt Sydykov');

INSERT INTO departments (faculty_id, name, phone) VALUES
(1, 'Computer Science', '0312-10-01'), (1, 'Software Engineering', '0312-10-02'),
(2, 'Mathematics', '0312-10-03'),      (2, 'Physics', '0312-10-04'),
(3, 'Economics', '0312-10-05'),        (3, 'Management', '0312-10-06'),
(3, 'Finance', '0312-10-07'),          (4, 'Foreign Languages', '0312-10-08'),
(4, 'History and Philosophy', NULL),   (5, 'Electrical Engineering', '0312-10-10');

-- 4 instructors in each department
INSERT INTO instructors (department_id, full_name, email, position, salary, hired_on)
SELECT d.department_id, n.name, 'instructor' || n.no || '@example.edu',
       (ARRAY['Professor', 'Associate Professor', 'Senior Lecturer', 'Lecturer'])[k.k],
       round((ARRAY[92000, 74000, 58000, 45000])[k.k] * (0.9 + 0.25 * pg_temp.r('salary' || n.no)), -2),
       DATE '2005-09-01' + ((k.k - 1) * 1500 + floor(1400 * pg_temp.r('hired' || n.no)))::int
FROM departments d
CROSS JOIN generate_series(1, 4) AS k(k)
JOIN unnest(ARRAY[
 'Azamat Bekov','Ainura Toktogulova','Ruslan Kim','Meerim Sadykova','Marat Dzhumabaev','Olga Petrova','Daniyar Alymov','Begimai Usenova',
 'Viktor Sokolov','Cholpon Mamytova','Emil Karimov','Zarina Abdyldaeva','Kubanych Nurmatov','Irina Volkova','Adilet Moldoev','Asel Ryskulova',
 'Sergei Lebedev','Nargiza Ergeshova','Ulan Tashiev','Dinara Kasymova','Almaz Shamshiev','Tatiana Orlova','Kanat Baisalov','Aizada Mukanbetova',
 'Timur Ibraimov','Jyldyz Akmatova','Oleg Romanov','Nurgul Satybaldieva','Janybek Orozov','Marina Belova','Erlan Kudaibergenov','Saltanat Omurova',
 'Pavel Zaitsev','Kunduz Alieva','Mirlan Toktosunov','Anna Smirnova','Askar Jumaliev','Rahat Kydyrova','Igor Novikov','Altynai Bekbolotova'])
 WITH ORDINALITY AS n(name, no) ON n.no = (d.department_id - 1) * 4 + k.k
ORDER BY n.no;

-- supervisors: lecturer -> associate professor -> head of department -> head of the first department of the faculty
UPDATE instructors i SET supervisor_id = CASE (i.instructor_id - 1) % 4
        WHEN 0 THEN NULL WHEN 3 THEN i.instructor_id - 2 ELSE i.instructor_id - (i.instructor_id - 1) % 4 END;
UPDATE instructors i SET supervisor_id = f.first_head
FROM departments d,
     (SELECT faculty_id, (min(department_id) - 1) * 4 + 1 AS first_head FROM departments GROUP BY faculty_id) f
WHERE d.department_id = i.department_id AND f.faculty_id = d.faculty_id
  AND (i.instructor_id - 1) % 4 = 0 AND i.instructor_id <> f.first_head;
UPDATE departments SET head_id = (department_id - 1) * 4 + 1;

INSERT INTO programs (department_id, name, degree, price_per_credit) VALUES
(1, 'Computer Science', 'Bachelor', 1500), (2, 'Software Engineering', 'Bachelor', 1600),
(3, 'Applied Mathematics', 'Bachelor', 1100), (4, 'Physics', 'Bachelor', 1000),
(5, 'Economics', 'Bachelor', 1300), (6, 'Management', 'Bachelor', 1250),
(7, 'Finance and Accounting', 'Bachelor', 1350), (8, 'Linguistics', 'Bachelor', 1200),
(9, 'History', 'Bachelor', 900), (10, 'Electrical Engineering', 'Bachelor', 1150);

INSERT INTO courses (department_id, code, title, credits, description)
SELECT (n.no - 1) / 4 + 1,
       (ARRAY['CS','SE','MATH','PHYS','ECON','MGMT','FIN','LANG','HIST','EE'])[(n.no - 1) / 4 + 1] || (101 + 100 * ((n.no - 1) % 4)),
       n.title, 3 + floor(3 * pg_temp.r('credits' || n.no))::int,
       CASE WHEN pg_temp.r('descr' || n.no) < 0.7 THEN 'Level ' || ((n.no - 1) % 4 + 1) || ' course' END
FROM unnest(ARRAY[
 'Introduction to Programming','Data Structures and Algorithms','Database Systems','Operating Systems',
 'Fundamentals of Software Engineering','Web Development','Software Testing','Software Architecture',
 'Calculus I','Linear Algebra','Probability and Statistics','Numerical Methods',
 'General Physics','Mechanics','Electromagnetism','Quantum Physics',
 'Microeconomics','Macroeconomics','Econometrics','International Economics',
 'Principles of Management','Organizational Behavior','Project Management','Strategic Management',
 'Financial Accounting','Corporate Finance','Investment Analysis','Audit',
 'English I','English II','Academic Writing','Professional Communication',
 'History of Kyrgyzstan','Philosophy','World History','Ethics',
 'Electric Circuits','Digital Electronics','Signals and Systems','Power Systems'])
 WITH ORDINALITY AS n(title, no)
ORDER BY n.no;

-- every next course of a department requires the previous one, plus several links between departments
INSERT INTO prerequisites
SELECT course_id, course_id - 1 FROM courses WHERE (course_id - 1) % 4 <> 0;
INSERT INTO prerequisites VALUES (12, 1), (19, 9), (4, 1);

-- each program studies 4 departments in semesters 1-4 and 4 other departments in semesters 5-6
INSERT INTO program_courses (program_id, course_id, semester_no, is_required)
SELECT p.program_id, (s.dep - 1) * 4 + l.lvl,
       CASE WHEN s.pos <= 4 THEN l.lvl ELSE 4 + l.lvl END, s.pos NOT IN (4, 8)
FROM (VALUES (1, ARRAY[1,3,8,2,10,4,5,9]), (2, ARRAY[2,1,3,8,10,6,5,9]), (3, ARRAY[3,4,1,8,5,7,2,9]),
             (4, ARRAY[4,3,8,10,1,2,9,5]), (5, ARRAY[5,3,7,8,6,9,1,2]),  (6, ARRAY[6,5,8,9,7,3,1,2]),
             (7, ARRAY[7,5,3,8,6,1,9,2]),  (8, ARRAY[8,9,6,1,2,5,7,3]),  (9, ARRAY[9,8,5,6,1,7,2,3]),
             (10, ARRAY[10,4,3,1,8,2,5,9])) AS p(program_id, deps)
CROSS JOIN LATERAL unnest(p.deps) WITH ORDINALITY AS s(dep, pos)
CROSS JOIN generate_series(1, 4) AS l(lvl)
WHERE s.pos <= 4 OR l.lvl <= 2;

INSERT INTO terms (name, starts_on, ends_on) VALUES
('Fall 2024',   '2024-09-02', '2024-12-28'), ('Spring 2025', '2025-01-20', '2025-05-31'),
('Fall 2025',   '2025-09-01', '2025-12-27'), ('Spring 2026', '2026-01-19', '2026-05-30'),
('Fall 2026',   '2026-09-01', '2026-12-30'), ('Spring 2027', '2027-01-18', '2027-05-29');

INSERT INTO rooms (building, room_no, seat_count, room_type)
SELECT (ARRAY['Main', 'North', 'Lab'])[(n - 1) / 5 + 1], (100 * ((n - 1) % 5 / 2 + 1) + n)::text,
       (ARRAY[120, 90, 60, 60, 45, 40, 40, 36, 36, 30, 30, 30, 30, 32, 32])[n],
       (ARRAY['lecture', 'seminar', 'laboratory'])[(n - 1) / 5 + 1]
FROM generate_series(1, 15) AS n;

-- ---------- groups and students ----------
INSERT INTO student_groups (program_id, curator_id, name, start_year)
SELECT p.program_id, CASE WHEN pg_temp.r('curator' || p.program_id || y) < 0.9
                          THEN (p.department_id - 1) * 4 + 2 + floor(3 * pg_temp.r('c' || p.program_id || y))::int END,
       (ARRAY['CS','SE','AM','PH','EC','MG','FA','LN','HS','EE'])[p.program_id] || '-' || (y % 100), y
FROM programs p CROSS JOIN generate_series(2024, 2026) AS y
ORDER BY y, p.program_id;

INSERT INTO students (group_id, full_name, email, status, funding, admitted_on)
SELECT x.group_id, x.first_name || ' ' || x.last_name,
       lower(x.first_name || '.' || x.last_name) || x.n || '@student.example.edu',
       CASE WHEN x.start_year < 2026 AND pg_temp.r('st' || x.n) < 0.04 THEN 'expelled'
            WHEN x.start_year < 2026 AND pg_temp.r('st' || x.n) < 0.09 THEN 'academic leave' ELSE 'active' END,
       CASE WHEN pg_temp.r('fund' || x.n) < 0.25 THEN 'budget' ELSE 'contract' END,
       make_date(x.start_year, 8, 10 + floor(18 * pg_temp.r('adm' || x.n))::int)
FROM (
    SELECT n, g.group_id, g.start_year,
           CASE WHEN n % 2 = 0
                THEN (ARRAY['Aibek','Nursultan','Bektur','Islam','Eldar','Tilek','Artem','Dastan','Maksim','Syimyk','Chyngyz','Alikhan','Amir','Denis','Nurdin','Samat'])[1 + floor(16 * pg_temp.r('fn' || n))::int]
                ELSE (ARRAY['Aigerim','Nurai','Bermet','Aliya','Kamila','Sofia','Elina','Aidai','Darya','Perizat','Aruuke','Jibek','Madina','Polina','Gulzat','Nazik'])[1 + floor(16 * pg_temp.r('fn' || n))::int] END AS first_name,
           (ARRAY['Abdyrakhmanov','Asanbekov','Bakirov','Choroev','Duishenov','Ermekov','Galiev','Imanaliev','Jakypov','Kadyrov','Kozlov','Matveev','Niyazov','Osmonaliev','Pak','Rakhimov','Saparov','Toktomushev','Turgunov','Zhunusov'])[1 + floor(20 * pg_temp.r('ln' || n))::int]
           || CASE WHEN n % 2 = 1 THEN 'a' ELSE '' END AS last_name
    FROM generate_series(1, 360) AS n
    JOIN student_groups g ON g.group_id = (n - 1) / 12 + 1
) x
ORDER BY x.n;
UPDATE students SET full_name = replace(full_name, ' Paka', ' Pak'), email = replace(email, '.paka', '.pak');

INSERT INTO student_profiles (student_id, birth_date, phone, city, address)
SELECT s.student_id, make_date(extract(year FROM s.admitted_on)::int - 18, 1, 1) - floor(500 * pg_temp.r('b' || s.student_id))::int,
       '+996 555 ' || lpad((100000 + s.student_id * 37)::text, 6, '0'),
       (ARRAY['Bishkek','Bishkek','Bishkek','Osh','Karakol','Naryn','Talas','Jalal-Abad','Tokmok'])[1 + floor(9 * pg_temp.r('city' || s.student_id))::int],
       CASE WHEN pg_temp.r('adr' || s.student_id) < 0.8 THEN 'Building ' || (1 + s.student_id % 90) END
FROM students s;

-- ---------- sections and enrollments, term by term ----------
DO $$
DECLARE t integer;
BEGIN
    FOR t IN 1..6 LOOP
        -- who wants to take which course in this term
        CREATE TEMP TABLE demand ON COMMIT DROP AS
        SELECT st.student_id, pc.course_id
        FROM students st
        JOIN student_groups g USING (group_id)
        JOIN program_courses pc ON pc.program_id = g.program_id
             AND pc.semester_no = t - 2 * (g.start_year - 2024)
        WHERE pg_temp.r('skip' || st.student_id || '-' || pc.course_id) > 0.06
          AND NOT (g.start_year = 2026 AND pg_temp.r('new' || st.student_id) < 0.07)       -- not registered yet
          AND (st.status = 'active' OR t <= 2 * (g.start_year - 2024) + 1 + floor(2 * pg_temp.r('stop' || st.student_id)))
          AND t < 6
        UNION
        -- half of the failed students repeat the course one year later
        SELECT e.student_id, s.course_id
        FROM enrollments e JOIN sections s USING (section_id) JOIN students st USING (student_id)
        WHERE s.term_id = t - 2 AND e.grade < 50 AND st.status = 'active' AND t < 6
          AND pg_temp.r('again' || e.student_id || '-' || s.course_id) < 0.5
        UNION
        -- early registration for Spring 2027
        SELECT st.student_id, pc.course_id
        FROM students st JOIN student_groups g USING (group_id)
        JOIN program_courses pc ON pc.program_id = g.program_id AND pc.semester_no = t - 2 * (g.start_year - 2024)
        WHERE t = 6 AND st.status = 'active' AND pg_temp.r('early' || st.student_id) < 0.35;

        -- the prerequisites must be passed
        DELETE FROM demand d
        WHERE EXISTS (SELECT 1 FROM prerequisites p
                      WHERE p.course_id = d.course_id AND NOT EXISTS (
                          SELECT 1 FROM enrollments e JOIN sections s USING (section_id)
                          WHERE e.student_id = d.student_id AND s.course_id = p.required_course_id AND e.grade >= 50));

        INSERT INTO sections (course_id, term_id, instructor_id, section_no, capacity, status)
        SELECT c.course_id, t,
               (c.department_id - 1) * 4 + 1 + floor(4 * pg_temp.r('teach' || c.course_id || '-' || t || '-' || k))::int,
               k, 20 + 5 * (c.course_id % 3),
               CASE WHEN t < 5 OR (t = 5 AND pg_temp.r('closed' || c.course_id || '-' || k) < 0.6) THEN 'closed' ELSE 'open' END
        FROM (SELECT course_id, count(*) AS cnt FROM demand GROUP BY course_id) q
        JOIN courses c USING (course_id)
        CROSS JOIN LATERAL generate_series(1, ceil(q.cnt / (20 + 5 * (c.course_id % 3))::numeric)::int) AS k
        ORDER BY c.course_id, k;

        INSERT INTO enrollments (student_id, section_id, enrolled_at, grade)
        SELECT q.student_id, s.section_id,
               (tr.starts_on - 10 + floor(17 * pg_temp.r('day' || q.student_id || '-' || t))::int
                  - CASE WHEN t = 6 THEN 26 ELSE 0 END)::timestamp
               + make_interval(mins => 480 + floor(600 * pg_temp.r('min' || q.student_id || '-' || s.section_id))::int),
               CASE WHEN s.status = 'closed' THEN
                    greatest(12, least(100, round(2 * (48 + 38 * pg_temp.r('ability' || q.student_id)
                        + 34 * (pg_temp.r('g1' || q.student_id || '-' || s.section_id) + pg_temp.r('g2' || q.student_id || '-' || s.section_id) - 1)
                        + 12 * pg_temp.r('hard' || s.course_id)
                        + 6 * (pg_temp.r('term' || t || '-' || s.course_id) - 0.5))) / 2)) END
        FROM (SELECT d.*, row_number() OVER (PARTITION BY d.course_id ORDER BY pg_temp.r('mix' || d.student_id || t), d.student_id) AS rn FROM demand d) q
        JOIN sections s ON s.term_id = t AND s.course_id = q.course_id
             AND s.section_no = (q.rn - 1) / s.capacity + 1
        JOIN terms tr ON tr.term_id = t;

        DROP TABLE demand;
    END LOOP;
END $$;

-- several open sections that nobody has chosen yet
INSERT INTO sections (course_id, term_id, instructor_id, section_no, capacity)
VALUES (3, 6, 2, 9, 1), (16, 5, 14, 9, 15), (28, 5, 27, 9, 15), (36, 6, 34, 9, 20), (40, 6, 38, 9, 20);

-- two classes a week. The room and the instructor are free at this time
INSERT INTO schedule (section_id, room_id, weekday, pair_no)
SELECT section_id, 1 + (n / 36 + tm) % 15, tm % 6 + 1, tm / 6 + 1
FROM (SELECT s.section_id, x.n, (x.n * 7) % 36 AS tm
      FROM (SELECT section_id, (row_number() OVER (PARTITION BY term_id ORDER BY instructor_id, section_id, w) - 1)::int AS n
            FROM sections CROSS JOIN generate_series(1, 2) AS w) x
      JOIN sections s USING (section_id)) y
ORDER BY section_id, 3, 4;

-- attendance of Fall 2026, eight weeks, first class of the week
INSERT INTO attendance (student_id, section_id, class_date, mark)
SELECT e.student_id, e.section_id, DATE '2026-08-31' + 7 * w + sch.weekday - 1,
       CASE WHEN x.v < 0.06 + 0.16 * pg_temp.r('lazy' || e.student_id) THEN 'absent'
            WHEN x.v > 0.94 THEN 'late' ELSE 'present' END
FROM enrollments e
JOIN sections s ON s.section_id = e.section_id AND s.term_id = 5
JOIN (SELECT section_id, min(weekday) AS weekday FROM schedule GROUP BY section_id) sch ON sch.section_id = e.section_id
CROSS JOIN generate_series(1, 8) AS w
CROSS JOIN LATERAL (SELECT pg_temp.r('att' || e.student_id || '-' || e.section_id || '-' || w) AS v) x;

-- ---------- money ----------
INSERT INTO tuition_accounts (student_id, term_id, charged, paid)
SELECT e.student_id, s.term_id,
       CASE WHEN st.funding = 'contract' THEN sum(c.credits * p.price_per_credit) ELSE 0 END, 0
FROM enrollments e
JOIN sections s USING (section_id) JOIN courses c USING (course_id)
JOIN students st USING (student_id) JOIN student_groups g USING (group_id) JOIN programs p USING (program_id)
GROUP BY e.student_id, s.term_id, st.funding;

INSERT INTO payments (student_id, term_id, amount, paid_on, pay_method)
SELECT a.student_id, a.term_id, round(a.charged * i.part, 2),
       t.starts_on + floor(20 * pg_temp.r('p' || a.student_id || '-' || a.term_id))::int + i.no * 32,
       (ARRAY['card', 'card', 'bank', 'bank', 'cash'])[1 + floor(5 * pg_temp.r('m' || a.student_id || '-' || a.term_id || '-' || i.no))::int]
FROM tuition_accounts a
JOIN terms t USING (term_id)
CROSS JOIN LATERAL (
    SELECT * FROM (VALUES (0, 1.0)) v(no, part) WHERE a.student_id % 3 = 0
    UNION ALL SELECT * FROM (VALUES (0, 0.5), (1, 0.3), (2, 0.2)) v(no, part) WHERE a.student_id % 3 = 1
    UNION ALL SELECT * FROM (VALUES (0, 0.6), (1, 0.4)) v(no, part) WHERE a.student_id % 3 = 2) i
WHERE a.charged > 0 AND a.term_id < 6
  AND pg_temp.r('debt' || a.student_id || '-' || a.term_id || '-' || i.no) > CASE WHEN a.term_id = 5 THEN 0.12 ELSE 0.02 END
ORDER BY 4, 1;

-- four payments were entered twice by mistake
INSERT INTO payments (student_id, term_id, amount, paid_on, pay_method)
SELECT student_id, term_id, amount, paid_on, pay_method FROM payments WHERE payment_id IN (100, 400, 700, 900);

UPDATE tuition_accounts a SET paid = p.total
FROM (SELECT student_id, term_id, sum(amount) AS total FROM payments GROUP BY student_id, term_id) p
WHERE p.student_id = a.student_id AND p.term_id = a.term_id;

ANALYZE;

-- ---------- number of records ----------
SELECT * FROM (
    SELECT 'faculties' AS table_name, count(*) AS records FROM faculties UNION ALL
    SELECT 'departments', count(*) FROM departments UNION ALL
    SELECT 'instructors', count(*) FROM instructors UNION ALL
    SELECT 'programs', count(*) FROM programs UNION ALL
    SELECT 'student_groups', count(*) FROM student_groups UNION ALL
    SELECT 'students', count(*) FROM students UNION ALL
    SELECT 'student_profiles', count(*) FROM student_profiles UNION ALL
    SELECT 'courses', count(*) FROM courses UNION ALL
    SELECT 'prerequisites', count(*) FROM prerequisites UNION ALL
    SELECT 'program_courses', count(*) FROM program_courses UNION ALL
    SELECT 'terms', count(*) FROM terms UNION ALL
    SELECT 'rooms', count(*) FROM rooms UNION ALL
    SELECT 'sections', count(*) FROM sections UNION ALL
    SELECT 'schedule', count(*) FROM schedule UNION ALL
    SELECT 'enrollments', count(*) FROM enrollments UNION ALL
    SELECT 'attendance', count(*) FROM attendance UNION ALL
    SELECT 'tuition_accounts', count(*) FROM tuition_accounts UNION ALL
    SELECT 'payments', count(*) FROM payments
) q ORDER BY records DESC;
