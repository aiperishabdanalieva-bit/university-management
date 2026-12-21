-- 13. Tests
-- Every test executes a real command. The changes are cancelled, only the result is saved.
DROP SCHEMA IF EXISTS testing CASCADE;
CREATE SCHEMA testing;
SET search_path = uni, public;

CREATE TABLE testing.results (
    no integer PRIMARY KEY, operation text NOT NULL, expected text NOT NULL,
    actual text NOT NULL, status text NOT NULL
);

-- p_code is the expected SQLSTATE: '00000' is success.
-- p_check is an optional query that must return true after the command.
CREATE OR REPLACE PROCEDURE testing.run(p_no integer, p_operation text, p_expected text,
                                        p_command text, p_code text, p_check text DEFAULT 'SELECT true')
LANGUAGE plpgsql AS $$
DECLARE
    v_code text := '00000'; v_text text := 'Success'; v_ok boolean := true; v_name text;
BEGIN
    BEGIN
        EXECUTE p_command;
        EXECUTE p_check INTO v_ok;
        RAISE EXCEPTION 'cancel' USING ERRCODE = 'TST00';
    EXCEPTION
        WHEN SQLSTATE 'TST00' THEN
            IF NOT COALESCE(v_ok, false) THEN v_text := 'The check returned false'; END IF;
        WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_code = RETURNED_SQLSTATE, v_text = MESSAGE_TEXT, v_name = CONSTRAINT_NAME;
            v_text := 'Error ' || v_code || ': ' || CASE WHEN v_name <> '' THEN v_name ELSE v_text END;
    END;
    INSERT INTO testing.results
    VALUES (p_no, p_operation, p_expected, v_text,
            CASE WHEN v_code = p_code AND COALESCE(v_ok, false) THEN 'PASS' ELSE 'FAIL' END);
END $$;

CALL testing.run(1, 'Valid record', 'Success',
    $q$INSERT INTO rooms (building, room_no, seat_count) VALUES ('Test', '1', 30)$q$, '00000');
CALL testing.run(2, 'Duplicate PRIMARY KEY', 'Error 23505',
    $q$INSERT INTO enrollments (student_id, section_id) SELECT student_id, section_id FROM enrollments LIMIT 1$q$, '23505');
CALL testing.run(3, 'FOREIGN KEY violation: no such student', 'Error 23503',
    $q$INSERT INTO enrollments (student_id, section_id) VALUES (999999, 165)$q$, '23503');
CALL testing.run(4, 'NOT NULL violation', 'Error 23502',
    $q$INSERT INTO courses (department_id, code, credits) VALUES (1, 'CS999', 4)$q$, '23502');
CALL testing.run(5, 'CHECK violation: grade = 101', 'Error 23514',
    $q$UPDATE enrollments SET grade = 101 WHERE section_id = 164$q$, '23514');
CALL testing.run(6, 'UNIQUE violation: course code', 'Error 23505',
    $q$INSERT INTO courses (department_id, code, title, credits) VALUES (1, 'CS101', 'Copy', 4)$q$, '23505');
CALL testing.run(7, 'Deletion of a related record: course with sections', 'Error 23001 (RESTRICT)',
    $q$DELETE FROM courses WHERE course_id = 1$q$, '23001');
CALL testing.run(8, 'Negative payment', 'Error 23514',
    $q$INSERT INTO payments (student_id, term_id, amount) VALUES (1, 5, -100)$q$, '23514');
CALL testing.run(9, 'Trigger: the payment changes the account', 'paid + 100',
    $q$CREATE TEMP TABLE t9 ON COMMIT DROP AS SELECT paid FROM tuition_accounts WHERE student_id = 1 AND term_id = 5;
       INSERT INTO payments (student_id, term_id, amount) VALUES (1, 5, 100)$q$, '00000',
    $q$SELECT a.paid = t9.paid + 100 FROM tuition_accounts a, t9 WHERE a.student_id = 1 AND a.term_id = 5$q$);
CALL testing.run(10, 'Function: average weighted by credits', 'Same as the manual sum',
    $q$SELECT 1$q$, '00000',
    $q$SELECT fn_student_average(1, 1) = (SELECT ROUND(SUM(e.grade * c.credits) / SUM(c.credits), 2)
       FROM enrollments e JOIN sections s USING (section_id) JOIN courses c USING (course_id)
       WHERE e.student_id = 1 AND s.term_id = 1 AND e.grade IS NOT NULL)$q$);
CALL testing.run(11, 'Procedure: enroll with the first payment', 'Enrollment and payment are created',
    $q$CALL sp_enroll_student(237, 166, 2000)$q$, '00000',
    $q$SELECT EXISTS (SELECT 1 FROM enrollments WHERE student_id = 237 AND section_id = 166)
          AND EXISTS (SELECT 1 FROM payments WHERE student_id = 237 AND term_id = 6 AND amount = 2000)$q$);

-- Tests 12 - 14 need real COMMIT and ROLLBACK
BEGIN;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('TX', 'commit', 10);
COMMIT;
BEGIN;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('TX', 'rollback', 10);
ROLLBACK;
BEGIN;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('TX', 'before', 10);
SAVEPOINT s1;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('TX', 'after', 10);
ROLLBACK TO SAVEPOINT s1;
COMMIT;
INSERT INTO testing.results
SELECT v.no, v.operation, v.expected, CASE WHEN v.ok THEN v.good ELSE 'Wrong result' END, CASE WHEN v.ok THEN 'PASS' ELSE 'FAIL' END
FROM (VALUES
    (12, 'COMMIT', 'Changes saved', 'The row is found', EXISTS (SELECT 1 FROM rooms WHERE room_no = 'commit')),
    (13, 'ROLLBACK', 'Changes undone', 'The row is not found', NOT EXISTS (SELECT 1 FROM rooms WHERE room_no = 'rollback')),
    (14, 'SAVEPOINT', 'Partial rollback', 'Only the first row is found',
         EXISTS (SELECT 1 FROM rooms WHERE room_no = 'before') AND NOT EXISTS (SELECT 1 FROM rooms WHERE room_no = 'after'))
) AS v(no, operation, expected, good, ok);
DELETE FROM rooms WHERE building = 'TX';

CALL testing.run(15, 'Viewer reads personal data', 'Error 42501',
    $q$SET LOCAL ROLE uni_viewer; SELECT * FROM uni.student_profiles$q$, '42501');
CALL testing.run(16, 'View: enrolled + free seats = capacity', 'Correct data',
    $q$SELECT 1$q$, '00000',
    $q$SELECT bool_and(enrolled + free_seats = capacity) AND SUM(enrolled) = (SELECT COUNT(*) FROM enrollments) FROM v_section_info$q$);
CALL testing.run(17, 'Audit log: change of a student', 'UPDATE is recorded',
    $q$UPDATE students SET status = 'graduated' WHERE student_id = 1$q$, '00000',
    $q$SELECT operation_type = 'UPDATE' AND old_values ->> 'status' = 'active' AND new_values ->> 'status' = 'graduated'
       FROM audit_log ORDER BY operation_id DESC LIMIT 1$q$);
CALL testing.run(18, 'JOIN of seven tables', 'No rows are lost',
    $q$SELECT 1$q$, '00000',
    $q$SELECT COUNT(*) = (SELECT COUNT(*) FROM enrollments) FROM enrollments e
       JOIN students st USING (student_id) JOIN student_groups g USING (group_id) JOIN programs p USING (program_id)
       JOIN sections s USING (section_id) JOIN courses c USING (course_id) JOIN terms t USING (term_id)$q$);

-- Tests 19 and 20 (backup and recovery) are added by backup/backup_and_restore.ps1

CALL testing.run(21, 'Enrollment in a full section', 'Error P0001',
    $q$INSERT INTO enrollments (student_id, section_id) VALUES (2, 178)$q$, 'P0001');
CALL testing.run(22, 'Cycle of prerequisites', 'Error P0001',
    $q$INSERT INTO prerequisites VALUES (1, 3)$q$, 'P0001');
CALL testing.run(23, 'Report on an empty section', 'enrolled = 0',
    $q$SELECT 1$q$, '00000', $q$SELECT enrolled = 0 FROM v_section_info WHERE section_id = 183$q$);
CALL testing.run(24, 'Deletion of an enrollment with a grade', 'Error P0001',
    $q$DELETE FROM enrollments WHERE student_id = 1 AND section_id = 1$q$, 'P0001');

SELECT * FROM testing.results ORDER BY no;
