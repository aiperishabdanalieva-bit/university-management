-- 05. Queries 36 - 60
SET search_path = uni, public;

-- ===== Subqueries =====

-- Query 36. Instructors with a salary above the average of their department (tasks 4 and 12, correlated subquery)
SELECT i.full_name, i.department_id, i.salary
FROM instructors i
WHERE i.salary > (SELECT AVG(x.salary) FROM instructors x WHERE x.department_id = i.department_id)
ORDER BY i.department_id, i.salary DESC
LIMIT 12;

-- Query 37. Second-highest salary without LIMIT (task 5)
SELECT MAX(salary) AS second_salary
FROM instructors
WHERE salary < (SELECT MAX(salary) FROM instructors);

-- Query 38. Students of the course "Database Systems", three levels of subqueries (task 13)
SELECT student_id, full_name
FROM students
WHERE student_id IN (
    SELECT student_id FROM enrollments
    WHERE section_id IN (
        SELECT section_id FROM sections
        WHERE course_id = (SELECT course_id FROM courses WHERE title = 'Database Systems')))
ORDER BY full_name
LIMIT 10;

-- Query 39. Students who study in Fall 2026 but have not paid anything (EXISTS and NOT EXISTS, task 14)
SELECT st.student_id, st.full_name
FROM students st
WHERE st.funding = 'contract'
  AND EXISTS (SELECT 1 FROM enrollments e JOIN sections s ON s.section_id = e.section_id
              WHERE e.student_id = st.student_id AND s.term_id = 5)
  AND NOT EXISTS (SELECT 1 FROM payments p
                  WHERE p.student_id = st.student_id AND p.term_id = 5)
ORDER BY st.student_id
LIMIT 10;

-- Query 40. Sections with a better average grade than all sections together (subquery in FROM)
SELECT q.section_id, c.title, q.average_grade
FROM (SELECT section_id, ROUND(AVG(grade), 2) AS average_grade
      FROM enrollments GROUP BY section_id) q
JOIN sections s ON s.section_id = q.section_id
JOIN courses c ON c.course_id = s.course_id
WHERE q.average_grade > (SELECT AVG(grade) FROM enrollments)
ORDER BY q.average_grade DESC
LIMIT 10;

-- ===== UNION, INTERSECT, EXCEPT =====

-- Query 41. One list of contacts: instructors of department 1 and students of CS-24 (UNION ALL)
SELECT 'instructor' AS person, full_name, email FROM instructors WHERE department_id = 1
UNION ALL
SELECT 'student', full_name, email FROM students WHERE group_id = 1
ORDER BY person, full_name;

-- Query 42. Instructors who are heads of departments or curators (UNION removes duplicates)
SELECT head_id AS instructor_id FROM departments WHERE head_id IS NOT NULL
UNION
SELECT curator_id FROM student_groups WHERE curator_id IS NOT NULL
ORDER BY instructor_id
LIMIT 12;

-- Query 43. Courses given both in Fall 2025 and in Fall 2026 (INTERSECT)
SELECT c.code, c.title FROM sections s JOIN courses c ON c.course_id = s.course_id WHERE s.term_id = 3
INTERSECT
SELECT c.code, c.title FROM sections s JOIN courses c ON c.course_id = s.course_id WHERE s.term_id = 5
ORDER BY code
LIMIT 12;

-- Query 44. Active students who have never enrolled (EXCEPT)
SELECT student_id, full_name FROM students WHERE status = 'active'
EXCEPT
SELECT st.student_id, st.full_name FROM students st JOIN enrollments e ON e.student_id = st.student_id
ORDER BY student_id;

-- Query 45. Courses that nobody has failed (EXCEPT)
SELECT s.course_id, c.title FROM sections s JOIN courses c ON c.course_id = s.course_id
JOIN enrollments e ON e.section_id = s.section_id WHERE e.grade IS NOT NULL
EXCEPT
SELECT s.course_id, c.title FROM sections s JOIN courses c ON c.course_id = s.course_id
JOIN enrollments e ON e.section_id = s.section_id WHERE e.grade < 50
ORDER BY course_id;

-- ===== CTE =====

-- Query 46. Average grade weighted by credits, ten best students
WITH graded AS (
    SELECT e.student_id, e.grade, c.credits
    FROM enrollments e
    JOIN sections s ON s.section_id = e.section_id
    JOIN courses c ON c.course_id = s.course_id
    WHERE e.grade IS NOT NULL
)
SELECT st.full_name, COUNT(*) AS courses, ROUND(SUM(g.grade * g.credits) / SUM(g.credits), 2) AS weighted_grade
FROM graded g
JOIN students st ON st.student_id = g.student_id
GROUP BY st.student_id
HAVING COUNT(*) >= 5
ORDER BY weighted_grade DESC
LIMIT 10;

-- Query 47. Who reports to whom: recursive CTE (task 15)
WITH RECURSIVE tree AS (
    SELECT instructor_id, full_name, 1 AS level, full_name AS path
    FROM instructors WHERE supervisor_id IS NULL
    UNION ALL
    SELECT i.instructor_id, i.full_name, t.level + 1, t.path || ' > ' || i.full_name
    FROM instructors i JOIN tree t ON t.instructor_id = i.supervisor_id
)
SELECT level, full_name, path
FROM tree
ORDER BY path
LIMIT 10;

-- Query 48. All prerequisites of "Numerical Methods", direct and indirect (recursive CTE)
WITH RECURSIVE chain AS (
    SELECT p.required_course_id, 1 AS step
    FROM prerequisites p JOIN courses c ON c.course_id = p.course_id
    WHERE c.title = 'Numerical Methods'
    UNION
    SELECT p.required_course_id, ch.step + 1
    FROM prerequisites p JOIN chain ch ON ch.required_course_id = p.course_id
)
SELECT ch.step, c.code, c.title
FROM chain ch JOIN courses c ON c.course_id = ch.required_course_id
ORDER BY ch.step, c.code;

-- Query 49. Cycles in the prerequisites. An empty result means that there are no cycles
WITH RECURSIVE reach(src, dst) AS (
    SELECT course_id, required_course_id FROM prerequisites
    UNION
    SELECT r.src, p.required_course_id
    FROM reach r JOIN prerequisites p ON p.course_id = r.dst
)
SELECT DISTINCT src AS cyclic_course
FROM reach WHERE src = dst;

-- Query 50. Share of students by program (task 7)
WITH counted AS (
    SELECT p.name AS program, COUNT(*) AS students
    FROM students st
    JOIN student_groups g ON g.group_id = st.group_id
    JOIN programs p ON p.program_id = g.program_id
    WHERE st.status = 'active'
    GROUP BY p.program_id
)
SELECT program, students, ROUND(100.0 * students / (SELECT SUM(students) FROM counted), 2) AS percent
FROM counted
ORDER BY percent DESC, program;

-- ===== Window functions =====

-- Query 51. Number the students inside every group (ROW_NUMBER, task 16)
SELECT g.name AS group_name, ROW_NUMBER() OVER (PARTITION BY g.group_id ORDER BY st.full_name) AS no, st.full_name
FROM students st
JOIN student_groups g ON g.group_id = st.group_id
ORDER BY g.name, no
LIMIT 14;

-- Query 52. Places in a section: RANK and DENSE_RANK (task 17)
SELECT st.full_name, e.grade,
       RANK() OVER (ORDER BY e.grade DESC) AS rank,
       DENSE_RANK() OVER (ORDER BY e.grade DESC) AS dense_rank
FROM enrollments e
JOIN students st ON st.student_id = e.student_id
WHERE e.section_id = 1
ORDER BY rank, st.full_name
LIMIT 14;

-- Query 53. Three best-paid instructors of every faculty (task 6)
SELECT faculty, place, full_name, salary
FROM (SELECT f.name AS faculty, i.full_name, i.salary,
             ROW_NUMBER() OVER (PARTITION BY f.faculty_id ORDER BY i.salary DESC, i.instructor_id) AS place
      FROM instructors i
      JOIN departments d ON d.department_id = i.department_id
      JOIN faculties f ON f.faculty_id = d.faculty_id) q
WHERE place <= 3
ORDER BY faculty, place;

-- Query 54. Running total of the payments in September 2026 (task 8)
SELECT paid_on, SUM(amount) AS day_total,
       SUM(SUM(amount)) OVER (ORDER BY paid_on) AS running_total
FROM payments
WHERE paid_on BETWEEN '2026-09-01' AND '2026-09-30'
GROUP BY paid_on
ORDER BY paid_on
LIMIT 12;

-- Query 55. Payments of every month of 2026 compared with the previous month (LAG, tasks 9 and 10)
SELECT month, total, previous_month, total - previous_month AS difference,
       ROUND(100 * (total - previous_month) / NULLIF(previous_month, 0), 1) AS percent
FROM (SELECT to_char(m, 'YYYY-MM') AS month, COALESCE(SUM(p.amount), 0) AS total,
             LAG(COALESCE(SUM(p.amount), 0)) OVER (ORDER BY m) AS previous_month
      FROM generate_series(DATE '2026-01-01', DATE '2026-12-01', INTERVAL '1 month') AS m
      LEFT JOIN payments p ON date_trunc('month', p.paid_on) = m
      GROUP BY m) q
ORDER BY month;

-- Query 56. Previous and next class of a section (LAG and LEAD, task 18)
SELECT class_date, COUNT(*) FILTER (WHERE mark <> 'absent') AS came,
       LAG(class_date) OVER (ORDER BY class_date) AS previous_class,
       LEAD(class_date) OVER (ORDER BY class_date) AS next_class
FROM attendance
WHERE section_id = (SELECT MIN(section_id) FROM sections WHERE term_id = 5)
GROUP BY class_date
ORDER BY class_date;

-- Query 57. Moving average of the daily payments, 3 days (task 19)
SELECT paid_on, SUM(amount) AS day_total,
       ROUND(AVG(SUM(amount)) OVER (ORDER BY paid_on ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS moving_average
FROM payments
WHERE paid_on BETWEEN '2026-09-01' AND '2026-09-30'
GROUP BY paid_on
ORDER BY paid_on
LIMIT 12;

-- Query 58. Four groups of students by the average grade (NTILE)
SELECT quarter, COUNT(*) AS students, MIN(average_grade) AS lowest, MAX(average_grade) AS highest
FROM (SELECT student_id, ROUND(AVG(grade), 2) AS average_grade,
             NTILE(4) OVER (ORDER BY AVG(grade) DESC) AS quarter
      FROM enrollments WHERE grade IS NOT NULL GROUP BY student_id) q
GROUP BY quarter
ORDER BY quarter;

-- Query 59. Difference from the best grade of the section (FIRST_VALUE)
SELECT section_id, student_id, grade,
       FIRST_VALUE(grade) OVER w AS best_grade,
       FIRST_VALUE(grade) OVER w - grade AS difference
FROM enrollments
WHERE section_id IN (1, 2) AND grade IS NOT NULL
WINDOW w AS (PARTITION BY section_id ORDER BY grade DESC)
ORDER BY section_id, grade DESC, student_id
LIMIT 12;

-- Query 60. Report on departments: CTE, JOIN, aggregate and window functions (task 20)
WITH results AS (
    SELECT d.name AS department, t.term_id, t.name AS term, COUNT(e.student_id) AS enrolled,
           ROUND(AVG(e.grade), 2) AS average_grade,
           ROUND(100.0 * COUNT(*) FILTER (WHERE e.grade >= 50) / NULLIF(COUNT(e.grade), 0), 1) AS passed_percent
    FROM departments d
    JOIN courses c ON c.department_id = d.department_id
    JOIN sections s ON s.course_id = c.course_id
    JOIN terms t ON t.term_id = s.term_id
    JOIN enrollments e ON e.section_id = s.section_id
    WHERE t.term_id IN (4, 5)
    GROUP BY d.department_id, t.term_id
)
SELECT term, department, enrolled, average_grade, passed_percent,
       RANK() OVER (PARTITION BY term_id ORDER BY average_grade DESC) AS place,
       ROUND(100.0 * enrolled / SUM(enrolled) OVER (PARTITION BY term_id), 1) AS share
FROM results
ORDER BY term_id, place;
