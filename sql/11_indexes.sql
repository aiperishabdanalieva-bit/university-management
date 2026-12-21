-- 11. Indexes and performance
-- The test table is a large copy of enrollments in a separate schema: 300,000 records.
DROP SCHEMA IF EXISTS perf CASCADE;
CREATE SCHEMA perf;
SET search_path = perf, uni, public;

CREATE TABLE enrollments_test (
    record_id   bigint GENERATED ALWAYS AS IDENTITY,
    student_id  bigint NOT NULL,
    section_id  integer NOT NULL,
    ticket_code text NOT NULL,
    email       text NOT NULL,
    enrolled_at timestamp NOT NULL,
    grade       numeric(5,2),
    status      text NOT NULL
);

-- 50,000 students, 6 sections for each of them
INSERT INTO enrollments_test (student_id, section_id, ticket_code, email, enrolled_at, grade, status)
SELECT st, 1 + (st * 7 + k * 31) % 185, md5(st || '-' || k),
       'Student' || st || '@Example.edu',
       timestamp '2021-09-01' + make_interval(mins => (abs(hashtext(st || 'd' || k)) % 2628000)),
       CASE WHEN n.w THEN NULL ELSE 30 + abs(hashtext(st || 'g' || k)) % 141 / 2.0 END,
       CASE WHEN n.w THEN 'waiting' ELSE 'finished' END
FROM generate_series(1, 50000) AS st
CROSS JOIN generate_series(1, 6) AS k
CROSS JOIN LATERAL (SELECT abs(hashtext(st || 'w' || k)) % 100 < 2 AS w) n
ORDER BY hashtext(st || 'order' || k);   -- the rows are mixed, as in real work
VACUUM ANALYZE enrollments_test;

-- ------------------------------------------------------------------
-- Test queries
-- ------------------------------------------------------------------
CREATE TABLE test_queries (no integer PRIMARY KEY, title text NOT NULL, query_text text NOT NULL);
INSERT INTO test_queries VALUES
(1, 'Enrollments of one week by department (B-tree)',
 'SELECT d.name, COUNT(*), ROUND(AVG(e.grade), 2) FROM perf.enrollments_test e
  JOIN uni.sections s ON s.section_id = e.section_id JOIN uni.courses c ON c.course_id = s.course_id
  JOIN uni.departments d ON d.department_id = c.department_id
  WHERE e.enrolled_at >= ''2026-03-02'' AND e.enrolled_at < ''2026-03-09'' GROUP BY d.name ORDER BY 2 DESC'),
(2, 'Search by ticket code (Hash)',
 'SELECT e.record_id, e.student_id, c.title FROM perf.enrollments_test e
  JOIN uni.sections s ON s.section_id = e.section_id JOIN uni.courses c ON c.course_id = s.course_id
  WHERE e.ticket_code = md5(''2-1'')'),
(3, 'Ten best grades of a section (composite)',
 'SELECT e.student_id, e.grade, RANK() OVER (ORDER BY e.grade DESC) FROM perf.enrollments_test e
  WHERE e.section_id = 150 AND e.grade IS NOT NULL ORDER BY e.grade DESC LIMIT 10'),
(4, 'Waiting list of 2026 by month (partial)',
 'SELECT date_trunc(''month'', enrolled_at) AS month, COUNT(*) FROM perf.enrollments_test
  WHERE status = ''waiting'' AND enrolled_at >= ''2026-01-01'' GROUP BY 1 ORDER BY 1'),
(5, 'Grades of the students of group CS-25 (unique)',
 'SELECT st.full_name, COUNT(*), ROUND(AVG(e.grade), 2) FROM uni.students st
  JOIN uni.student_groups g ON g.group_id = st.group_id
  JOIN perf.enrollments_test e ON e.student_id = st.student_id
  WHERE g.name = ''CS-25'' GROUP BY st.student_id, st.full_name ORDER BY 3 DESC NULLS LAST'),
(6, 'Search by email, letter case is ignored (expression)',
 'SELECT record_id, section_id, grade FROM perf.enrollments_test WHERE lower(email) = ''student777@example.edu'''),
(7, 'Average of most of the grades (index does not help)',
 'SELECT status, COUNT(*), ROUND(AVG(grade), 2) FROM perf.enrollments_test WHERE grade >= 40 GROUP BY status');

-- Every query is executed 7 times with EXPLAIN ANALYZE, the median time is saved
CREATE TABLE measurements (
    stage text, no integer REFERENCES test_queries, median_ms numeric(10,3), scan text,
    PRIMARY KEY (stage, no)
);
CREATE OR REPLACE PROCEDURE measure(p_stage text) LANGUAGE plpgsql AS $$
DECLARE
    q record; v_plan json; v_times numeric[]; v_scan text;
BEGIN
    FOR q IN SELECT * FROM perf.test_queries ORDER BY no LOOP
        v_times := '{}';
        FOR i IN 1..7 LOOP
            EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || q.query_text INTO v_plan;
            v_times := v_times || (v_plan -> 0 ->> 'Execution Time')::numeric;
        END LOOP;
        -- how the test table was read
        SELECT string_agg(DISTINCT x ->> 'Node Type', ', ') INTO v_scan
        FROM jsonb_path_query(v_plan::jsonb, 'strict $.**') AS x
        WHERE jsonb_typeof(x) = 'object' AND x ->> 'Relation Name' = 'enrollments_test';
        INSERT INTO perf.measurements
        SELECT p_stage, q.no, percentile_cont(0.5) WITHIN GROUP (ORDER BY t), v_scan FROM unnest(v_times) AS t
        ON CONFLICT (stage, no) DO UPDATE SET median_ms = EXCLUDED.median_ms, scan = EXCLUDED.scan;
    END LOOP;
END $$;

SET max_parallel_workers_per_gather = 0;   -- one process, the results are easier to compare
CALL measure('before');

-- ------------------------------------------------------------------
-- Six indexes
-- ------------------------------------------------------------------
CREATE INDEX idx_test_date ON enrollments_test (enrolled_at);                               -- 1. B-tree
CREATE INDEX idx_test_ticket ON enrollments_test USING hash (ticket_code);                  -- 2. Hash
CREATE INDEX idx_test_section_grade ON enrollments_test (section_id, grade DESC);           -- 3. composite
CREATE UNIQUE INDEX idx_test_student_section ON enrollments_test (student_id, section_id);  -- 4. unique
CREATE INDEX idx_test_waiting ON enrollments_test (enrolled_at) WHERE status = 'waiting';   -- 5. partial
CREATE INDEX idx_test_email ON enrollments_test (lower(email));                             -- 6. expression
ANALYZE enrollments_test;

CALL measure('after');

SELECT q.no, q.title, b.median_ms AS without_index, a.median_ms AS with_index,
       ROUND(100 * (a.median_ms - b.median_ms) / b.median_ms, 1) AS change_percent,
       b.scan AS scan_before, a.scan AS scan_after
FROM perf.test_queries q
JOIN perf.measurements b ON b.no = q.no AND b.stage = 'before'
JOIN perf.measurements a ON a.no = q.no AND a.stage = 'after'
ORDER BY q.no;

-- Size of the indexes
SELECT indexrelname AS index_name, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes WHERE schemaname = 'perf' AND relname = 'enrollments_test'
ORDER BY pg_relation_size(indexrelid) DESC;

-- ------------------------------------------------------------------
-- Indexes of the working tables. PostgreSQL does not create them for foreign keys
-- ------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_enrollments_section ON uni.enrollments (section_id);
CREATE INDEX IF NOT EXISTS idx_sections_term_course ON uni.sections (term_id, course_id);
CREATE INDEX IF NOT EXISTS idx_payments_account ON uni.payments (student_id, term_id);

-- ------------------------------------------------------------------
-- Execution plans
-- ------------------------------------------------------------------
-- Plan 1. Bitmap Heap Scan and Hash Join: one week of 2026
EXPLAIN (ANALYZE, BUFFERS)
SELECT s.instructor_id, COUNT(*), ROUND(AVG(e.grade), 2)
FROM perf.enrollments_test e
JOIN uni.sections s ON s.section_id = e.section_id
WHERE e.enrolled_at >= '2026-03-02' AND e.enrolled_at < '2026-03-09'
GROUP BY s.instructor_id;

-- Plan 2. Nested Loop and Index Scan: grades of one student
EXPLAIN (ANALYZE, BUFFERS)
SELECT st.full_name, e.section_id, e.grade
FROM uni.students st
JOIN perf.enrollments_test e ON e.student_id = st.student_id
WHERE st.email = 'madina.duishenova1@student.example.edu';

-- Plan 3. Merge Join: one side is read in the order of the index, the other one is sorted
EXPLAIN (ANALYZE, BUFFERS)
SELECT st.student_id, st.full_name, e.section_id
FROM uni.students st
JOIN perf.enrollments_test e ON e.student_id = st.student_id
ORDER BY st.student_id;

-- Plan 4. Seq Scan: the index does not help, because the query needs most of the table
EXPLAIN (ANALYZE, BUFFERS)
SELECT status, COUNT(*), ROUND(AVG(grade), 2)
FROM perf.enrollments_test WHERE grade >= 40
GROUP BY status;
