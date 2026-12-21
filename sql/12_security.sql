-- 12. Roles and access rights
-- The roles belong to the whole server, so their names start with "uni_".
-- They have no password and cannot connect: they are tested with SET ROLE.
SET search_path = uni, public;

DO $$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['uni_admin', 'uni_manager', 'uni_operator', 'uni_viewer'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r);
        END IF;
    END LOOP;
END $$;
ALTER ROLE uni_admin CREATEROLE;

-- nobody has access by default
REVOKE ALL ON SCHEMA uni FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA uni FROM PUBLIC, uni_manager, uni_operator, uni_viewer;
REVOKE ALL ON ALL ROUTINES IN SCHEMA uni FROM PUBLIC, uni_manager, uni_operator, uni_viewer;
GRANT USAGE ON SCHEMA uni TO uni_manager, uni_operator, uni_viewer;

-- Administrator: the owner of the schema and of all objects in it
ALTER SCHEMA uni OWNER TO uni_admin;
DO $$
DECLARE o record;
BEGIN
    FOR o IN SELECT c.oid::regclass AS name, c.relkind FROM pg_class c
             WHERE c.relnamespace = 'uni'::regnamespace AND c.relkind IN ('r', 'v') LOOP
        EXECUTE format('ALTER %s %s OWNER TO uni_admin', CASE o.relkind WHEN 'v' THEN 'VIEW' ELSE 'TABLE' END, o.name);
    END LOOP;
    FOR o IN SELECT p.oid::regprocedure AS name FROM pg_proc p WHERE p.pronamespace = 'uni'::regnamespace LOOP
        EXECUTE format('ALTER ROUTINE %s OWNER TO uni_admin', o.name);
    END LOOP;
END $$;

-- Manager: reads, inserts and updates everything except the audit log,
--          deletes only the schedule, the attendance and enrollments without a grade (trigger 4)
GRANT SELECT ON ALL TABLES IN SCHEMA uni TO uni_manager;
GRANT INSERT, UPDATE ON ALL TABLES IN SCHEMA uni TO uni_manager;
REVOKE INSERT, UPDATE ON audit_log FROM uni_manager;
GRANT DELETE ON schedule, attendance, enrollments TO uni_manager;
GRANT EXECUTE ON ALL ROUTINES IN SCHEMA uni TO uni_manager;

-- Operator: adds students, payments and attendance, updates only several columns.
--           Enrollment is possible only with the procedure
GRANT SELECT ON ALL TABLES IN SCHEMA uni TO uni_operator;
REVOKE SELECT ON audit_log, instructors FROM uni_operator;
GRANT SELECT (instructor_id, department_id, full_name, email, position) ON instructors TO uni_operator;
GRANT INSERT ON students, student_profiles, payments, attendance TO uni_operator;
GRANT UPDATE (phone, city, address) ON student_profiles TO uni_operator;
GRANT UPDATE (mark) ON attendance TO uni_operator;
GRANT UPDATE (grade) ON enrollments TO uni_operator;
GRANT EXECUTE ON FUNCTION fn_enrollment_problem(bigint, bigint), fn_student_average(bigint, integer) TO uni_operator;
GRANT EXECUTE ON PROCEDURE sp_enroll_student(bigint, bigint, numeric, text) TO uni_operator;

-- Viewer: only the catalog and the views without personal data
GRANT SELECT ON faculties, departments, programs, courses, prerequisites, program_courses, terms, rooms,
                sections, schedule, v_section_info, v_department_statistics, v_term_activity, v_student_directory
      TO uni_viewer;

-- ------------------------------------------------------------------
-- Check: every operation is really executed by every role and then cancelled
-- ------------------------------------------------------------------
CREATE TEMP TABLE IF NOT EXISTS access_check (no integer, operation text, role_name text, result text);
TRUNCATE access_check;
DO $$
DECLARE
    r text; q record; v_result text;
BEGIN
    FOREACH r IN ARRAY ARRAY['uni_admin', 'uni_manager', 'uni_operator', 'uni_viewer'] LOOP
        FOR q IN SELECT * FROM (VALUES
            (1,  'SELECT courses',             'SELECT 1 FROM uni.courses LIMIT 1'),
            (2,  'SELECT student_profiles',    'SELECT 1 FROM uni.student_profiles LIMIT 1'),
            (3,  'SELECT v_student_directory', 'SELECT 1 FROM uni.v_student_directory LIMIT 1'),
            (4,  'INSERT payments',            'INSERT INTO uni.payments (student_id, term_id, amount) VALUES (1, 5, 100)'),
            (5,  'UPDATE attendance.mark',     'UPDATE uni.attendance SET mark = ''late'' WHERE student_id = 1'),
            (6,  'UPDATE students.status',     'UPDATE uni.students SET status = ''graduated'' WHERE student_id = 1'),
            (7,  'DELETE attendance',          'DELETE FROM uni.attendance WHERE student_id = 1'),
            (8,  'DELETE payments',            'DELETE FROM uni.payments WHERE payment_id = 1'),
            (9,  'CREATE TABLE',               'CREATE TABLE uni.test_table (id integer)'),
            (10, 'ALTER TABLE',                'ALTER TABLE uni.rooms ADD COLUMN test_column text'),
            (11, 'DROP TABLE',                 'DROP TABLE uni.department_summary'),
            (12, 'CREATE ROLE',                'CREATE ROLE uni_test_role')) AS v(no, operation, command)
        LOOP
            BEGIN
                EXECUTE format('SET LOCAL ROLE %I', r);
                EXECUTE q.command;
                RAISE EXCEPTION 'cancel' USING ERRCODE = 'TST00';   -- the change is not kept
            EXCEPTION
                WHEN SQLSTATE 'TST00' THEN v_result := '+';
                WHEN insufficient_privilege THEN v_result := '-';
            END;
            RESET ROLE;
            INSERT INTO access_check VALUES (q.no, q.operation, r, v_result);
        END LOOP;
    END LOOP;
END $$;

SELECT operation,
       MAX(result) FILTER (WHERE role_name = 'uni_admin') AS administrator,
       MAX(result) FILTER (WHERE role_name = 'uni_manager') AS manager,
       MAX(result) FILTER (WHERE role_name = 'uni_operator') AS operator,
       MAX(result) FILTER (WHERE role_name = 'uni_viewer') AS viewer
FROM access_check GROUP BY no, operation ORDER BY no;

-- An example of a forbidden operation. Run these three lines together, then RESET ROLE
-- SET ROLE uni_viewer;
-- SELECT * FROM uni.student_profiles;
-- RESET ROLE;
