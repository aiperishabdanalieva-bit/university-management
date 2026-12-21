-- 04. Queries 1 - 35
SET search_path = uni, public;

-- ===== SELECT, WHERE, DISTINCT, ORDER BY =====

-- Query 1. Active contract students of the group CS-24
SELECT s.student_id, s.full_name, s.email, s.admitted_on
FROM students s
WHERE s.group_id = (SELECT group_id FROM student_groups WHERE name = 'CS-24')
  AND s.status = 'active' AND s.funding = 'contract'
ORDER BY s.full_name;

-- Query 2. Cities the students come from
SELECT DISTINCT city
FROM student_profiles
ORDER BY city;

-- Query 3. Courses with 5 credits
SELECT code, title, credits
FROM courses
WHERE credits = 5
ORDER BY code;

-- Query 4. Ten best-paid instructors
SELECT full_name, position, salary, hired_on
FROM instructors
ORDER BY salary DESC, full_name
LIMIT 10;

-- Query 5. Students who are not active now
SELECT student_id, full_name, status, admitted_on
FROM students
WHERE status <> 'active'
ORDER BY status, full_name
LIMIT 12;

-- ===== INSERT, UPDATE, DELETE =====

-- Query 6. Add a new student
INSERT INTO students (group_id, full_name, email, funding, admitted_on)
SELECT group_id, 'Test Student', 'test.student@student.example.edu', 'contract', DATE '2026-08-20'
FROM student_groups WHERE name = 'SE-26'
RETURNING student_id, full_name, status, funding;

-- Query 7. Add the personal data of this student
INSERT INTO student_profiles (student_id, birth_date, phone, city)
SELECT student_id, DATE '2008-04-15', '+996 555 000000', 'Bishkek'
FROM students WHERE email = 'test.student@student.example.edu'
RETURNING *;

-- Query 8. Move the student to another group
UPDATE students
SET group_id = (SELECT group_id FROM student_groups WHERE name = 'CS-26')
WHERE email = 'test.student@student.example.edu'
RETURNING student_id, full_name, group_id;

-- Query 9. Change the phone, the student is found by email (UPDATE ... FROM)
UPDATE student_profiles p
SET phone = '+996 700 111222'
FROM students s
WHERE s.student_id = p.student_id AND s.email = 'test.student@student.example.edu'
RETURNING s.full_name, p.phone;

-- Query 10. Delete the student. The profile is deleted with it (ON DELETE CASCADE)
DELETE FROM students
WHERE email = 'test.student@student.example.edu'
RETURNING student_id, full_name;

-- ===== BETWEEN, IN, LIKE, CASE, COALESCE =====

-- Query 11. Payments of October 2026 between 5,000 and 8,000
SELECT payment_id, student_id, amount, paid_on, pay_method
FROM payments
WHERE amount BETWEEN 5000 AND 8000
  AND paid_on BETWEEN '2026-10-01' AND '2026-10-31'
ORDER BY amount DESC, payment_id
LIMIT 10;

-- Query 12. Professors and associate professors
SELECT full_name, position, salary
FROM instructors
WHERE position IN ('Professor', 'Associate Professor')
ORDER BY full_name
LIMIT 10;

-- Query 13. Courses with "Management" or "Analysis" in the title
SELECT code, title
FROM courses
WHERE title LIKE '%Management%' OR title LIKE '%Analysis%'
ORDER BY code;

-- Query 14. Letter grades of one section
SELECT student_id, grade,
       CASE WHEN grade >= 87 THEN 'A' WHEN grade >= 74 THEN 'B'
            WHEN grade >= 61 THEN 'C' WHEN grade >= 50 THEN 'D' ELSE 'F' END AS letter
FROM enrollments
WHERE section_id = 1
ORDER BY grade DESC, student_id
LIMIT 12;

-- Query 15. Departments with their phones, NULL is replaced with a text
SELECT name, COALESCE(phone, 'no phone') AS phone
FROM departments
ORDER BY name;

-- ===== COUNT, SUM, AVG, MIN, MAX =====

-- Query 16. Number of students, all and active
SELECT COUNT(*) AS all_students,
       COUNT(*) FILTER (WHERE status = 'active') AS active_students
FROM students;

-- Query 17. Total charged and paid in Fall 2026
SELECT SUM(charged) AS charged, SUM(paid) AS paid, SUM(charged) - SUM(paid) AS difference
FROM tuition_accounts
WHERE term_id = (SELECT term_id FROM terms WHERE name = 'Fall 2026');

-- Query 18. Average grade. NULL grades are not counted by AVG
SELECT COUNT(*) AS enrollments, COUNT(grade) AS graded, ROUND(AVG(grade), 2) AS average_grade
FROM enrollments;

-- Query 19. Lowest and highest salary
SELECT MIN(salary) AS lowest, MAX(salary) AS highest, MAX(salary) - MIN(salary) AS difference
FROM instructors;

-- Query 20. First and last payment
SELECT MIN(paid_on) AS first_payment, MAX(paid_on) AS last_payment, COUNT(*) AS payments
FROM payments;

-- ===== GROUP BY, HAVING =====

-- Query 21. Number of students by status and funding
SELECT status, funding, COUNT(*) AS students
FROM students
GROUP BY status, funding
ORDER BY status, funding;

-- Query 22. Payments by method
SELECT pay_method, COUNT(*) AS payments, SUM(amount) AS total, ROUND(AVG(amount), 2) AS average
FROM payments
GROUP BY pay_method
ORDER BY total DESC;

-- Query 23. Courses with an average grade below 70
SELECT c.code, c.title, COUNT(e.grade) AS grades, ROUND(AVG(e.grade), 2) AS average_grade
FROM enrollments e
JOIN sections s ON s.section_id = e.section_id
JOIN courses c ON c.course_id = s.course_id
GROUP BY c.course_id
HAVING AVG(e.grade) < 70
ORDER BY average_grade;

-- Query 24. Students who missed 10 or more classes in Fall 2026
SELECT student_id, COUNT(*) AS absences
FROM attendance
WHERE mark = 'absent'
GROUP BY student_id
HAVING COUNT(*) >= 10
ORDER BY absences DESC, student_id
LIMIT 10;

-- Query 25. Duplicate payments (task 11)
SELECT student_id, term_id, amount, paid_on, COUNT(*) AS copies, array_agg(payment_id) AS payment_ids
FROM payments
GROUP BY student_id, term_id, amount, paid_on, pay_method
HAVING COUNT(*) > 1
ORDER BY paid_on;

-- ===== JOIN =====

-- Query 26. Students with their group and program (INNER JOIN)
SELECT st.full_name, g.name AS group_name, p.name AS program
FROM students st
JOIN student_groups g ON g.group_id = st.group_id
JOIN programs p ON p.program_id = g.program_id
ORDER BY st.student_id
LIMIT 10;

-- Query 27. Courses, terms, instructors and sections: four tables (task 1)
SELECT s.section_id, c.title, t.name AS term, i.full_name AS instructor, s.capacity
FROM sections s
JOIN courses c ON c.course_id = s.course_id
JOIN terms t ON t.term_id = s.term_id
JOIN instructors i ON i.instructor_id = s.instructor_id
WHERE t.name = 'Fall 2026'
ORDER BY c.title, s.section_no
LIMIT 10;

-- Query 28. Grades of a student: seven tables (task 2)
SELECT st.full_name, g.name AS group_name, t.name AS term, c.title, d.name AS department, e.grade
FROM students st
JOIN student_groups g ON g.group_id = st.group_id
JOIN enrollments e ON e.student_id = st.student_id
JOIN sections s ON s.section_id = e.section_id
JOIN courses c ON c.course_id = s.course_id
JOIN departments d ON d.department_id = c.department_id
JOIN terms t ON t.term_id = s.term_id
WHERE st.student_id = 1
ORDER BY t.starts_on, c.title;

-- Query 29. Sections without students (LEFT JOIN, task 3)
SELECT s.section_id, c.code, c.title, s.capacity
FROM sections s
JOIN courses c ON c.course_id = s.course_id
LEFT JOIN enrollments e ON e.section_id = s.section_id
WHERE e.student_id IS NULL
ORDER BY s.section_id;

-- Query 30. Groups and curators, the groups without a curator are included (LEFT JOIN)
SELECT g.name AS group_name, g.start_year, COALESCE(i.full_name, 'not assigned') AS curator
FROM student_groups g
LEFT JOIN instructors i ON i.instructor_id = g.curator_id
ORDER BY i.full_name NULLS FIRST, g.name
LIMIT 10;

-- Query 31. Instructors and the number of sections in Fall 2026 (RIGHT JOIN)
SELECT i.full_name, COUNT(s.section_id) AS sections
FROM sections s
RIGHT JOIN instructors i ON i.instructor_id = s.instructor_id AND s.term_id = 5
GROUP BY i.instructor_id
ORDER BY sections, i.full_name
LIMIT 10;

-- Query 32. Charged tuition and payments by term (FULL JOIN)
SELECT COALESCE(a.term_id, p.term_id) AS term_id, a.charged, COALESCE(p.received, 0) AS received
FROM (SELECT term_id, SUM(charged) AS charged FROM tuition_accounts GROUP BY term_id) a
FULL JOIN (SELECT term_id, SUM(amount) AS received FROM payments GROUP BY term_id) p
       ON p.term_id = a.term_id
ORDER BY term_id;

-- Query 33. Instructor and supervisor (SELF JOIN)
SELECT i.full_name AS instructor, i.position, b.full_name AS supervisor
FROM instructors i
JOIN instructors b ON b.instructor_id = i.supervisor_id
ORDER BY b.full_name, i.full_name
LIMIT 10;

-- Query 34. Free classrooms on Monday, first pair, Fall 2026 (CROSS JOIN and LEFT JOIN)
SELECT r.building, r.room_no, r.seat_count
FROM rooms r
CROSS JOIN (SELECT term_id FROM terms WHERE name = 'Fall 2026') t
LEFT JOIN (schedule sch JOIN sections s ON s.section_id = sch.section_id)
       ON sch.room_id = r.room_id AND s.term_id = t.term_id AND sch.weekday = 1 AND sch.pair_no = 1
WHERE sch.schedule_id IS NULL
ORDER BY r.seat_count DESC, r.room_no;

-- Query 35. Courses and their prerequisites (two JOINs with one table)
SELECT c.code, c.title, r.code AS required_code, r.title AS required_title
FROM prerequisites p
JOIN courses c ON c.course_id = p.course_id
JOIN courses r ON r.course_id = p.required_course_id
ORDER BY c.code
LIMIT 10;
