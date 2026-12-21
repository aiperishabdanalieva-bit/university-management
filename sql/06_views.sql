-- 06. Views
SET search_path = uni, public;

-- View 1. General information about sections (six tables)
CREATE OR REPLACE VIEW v_section_info AS
SELECT s.section_id, t.name AS term, c.code, c.title, s.section_no, d.name AS department,
       i.full_name AS instructor, s.status, s.capacity,
       COUNT(e.student_id) AS enrolled,
       s.capacity - COUNT(e.student_id) AS free_seats
FROM sections s
JOIN courses c ON c.course_id = s.course_id
JOIN departments d ON d.department_id = c.department_id
JOIN terms t ON t.term_id = s.term_id
JOIN instructors i ON i.instructor_id = s.instructor_id
LEFT JOIN enrollments e ON e.section_id = s.section_id
GROUP BY s.section_id, t.term_id, c.course_id, d.department_id, i.instructor_id;

-- View 2. Statistics by department
CREATE OR REPLACE VIEW v_department_statistics AS
SELECT d.department_id, d.name AS department, f.name AS faculty,
       (SELECT COUNT(*) FROM instructors i WHERE i.department_id = d.department_id) AS instructors,
       COUNT(DISTINCT c.course_id) AS courses,
       COUNT(DISTINCT s.section_id) AS sections,
       COUNT(e.student_id) AS enrollments,
       ROUND(AVG(e.grade), 2) AS average_grade
FROM departments d
JOIN faculties f ON f.faculty_id = d.faculty_id
LEFT JOIN courses c ON c.department_id = d.department_id
LEFT JOIN sections s ON s.course_id = c.course_id
LEFT JOIN enrollments e ON e.section_id = s.section_id
GROUP BY d.department_id, f.faculty_id;

-- View 3. Financial report by term and program
CREATE OR REPLACE VIEW v_tuition_report AS
SELECT t.term_id, t.name AS term, p.name AS program,
       COUNT(*) AS students, SUM(a.charged) AS charged, SUM(a.paid) AS paid,
       SUM(GREATEST(a.charged - a.paid, 0)) AS debt
FROM tuition_accounts a
JOIN terms t ON t.term_id = a.term_id
JOIN students st ON st.student_id = a.student_id
JOIN student_groups g ON g.group_id = st.group_id
JOIN programs p ON p.program_id = g.program_id
GROUP BY t.term_id, p.program_id;

-- View 4. Activity in every term. The tables are counted separately,
--         otherwise the JOIN would multiply the rows
CREATE OR REPLACE VIEW v_term_activity AS
SELECT t.term_id, t.name AS term, t.starts_on, t.ends_on,
       COALESCE(e.enrollments, 0) AS enrollments, COALESCE(e.students, 0) AS students,
       COALESCE(p.payments, 0) AS payments, COALESCE(p.received, 0) AS received
FROM terms t
LEFT JOIN (SELECT s.term_id, COUNT(*) AS enrollments, COUNT(DISTINCT e.student_id) AS students
           FROM enrollments e JOIN sections s ON s.section_id = e.section_id
           GROUP BY s.term_id) e ON e.term_id = t.term_id
LEFT JOIN (SELECT term_id, COUNT(*) AS payments, SUM(amount) AS received
           FROM payments GROUP BY term_id) p ON p.term_id = t.term_id;

-- View 5. Restricted access: no email, phone, address, funding and grades
CREATE OR REPLACE VIEW v_student_directory WITH (security_barrier) AS
SELECT st.student_id, st.full_name, g.name AS group_name, p.name AS program
FROM students st
JOIN student_groups g ON g.group_id = st.group_id
JOIN programs p ON p.program_id = g.program_id
WHERE st.status = 'active';

-- Check of view 1
SELECT section_id, term, code, instructor, status, capacity, enrolled, free_seats
FROM v_section_info WHERE term = 'Spring 2027' ORDER BY section_id LIMIT 8;

-- Check of view 2
SELECT * FROM v_department_statistics ORDER BY department_id;

-- Check of view 3
SELECT term, program, students, charged, paid, debt
FROM v_tuition_report WHERE term = 'Fall 2026' ORDER BY debt DESC;

-- Check of view 4
SELECT * FROM v_term_activity ORDER BY term_id;

-- Check of view 5
SELECT * FROM v_student_directory ORDER BY student_id LIMIT 8;
