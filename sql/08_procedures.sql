-- 08. Procedures
SET search_path = uni, public;

-- Procedure 1. Enroll a student and take the first payment.
-- Tables: students, sections, enrollments, tuition_accounts, payments.
-- The tuition account is changed by the triggers from 09_triggers.sql.
CREATE OR REPLACE PROCEDURE sp_enroll_student(p_student bigint, p_section bigint,
                                              p_first_payment numeric DEFAULT 0,
                                              INOUT p_message text DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = uni, pg_temp AS $$
DECLARE
    v_problem text;
    v_term    integer;
    v_debt    numeric;
BEGIN
    IF p_student IS NULL OR p_section IS NULL THEN
        RAISE EXCEPTION 'The student and the section are required';
    ELSIF p_first_payment IS NULL OR p_first_payment < 0 THEN
        RAISE EXCEPTION 'The payment cannot be negative';
    END IF;

    -- the row is locked, so two people cannot take the last seat together
    SELECT term_id INTO v_term FROM sections WHERE section_id = p_section FOR UPDATE;
    v_problem := fn_enrollment_problem(p_student, p_section);
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION '%', v_problem;
    END IF;

    INSERT INTO enrollments (student_id, section_id) VALUES (p_student, p_section);
    IF p_first_payment > 0 THEN
        INSERT INTO payments (student_id, term_id, amount) VALUES (p_student, v_term, p_first_payment);
    END IF;

    SELECT charged - paid INTO v_debt FROM tuition_accounts WHERE student_id = p_student AND term_id = v_term;
    p_message := format('Student %s is enrolled in section %s, left to pay: %s', p_student, p_section, v_debt);
EXCEPTION
    WHEN unique_violation THEN
        RAISE EXCEPTION 'Student % is already enrolled in section %', p_student, p_section;
END $$;

-- Procedure 2. Update the summary by departments for one term
CREATE OR REPLACE PROCEDURE sp_refresh_department_summary(p_term integer, INOUT p_rows integer DEFAULT NULL)
LANGUAGE plpgsql AS $$
BEGIN
    IF p_term IS NULL OR NOT EXISTS (SELECT 1 FROM terms WHERE term_id = p_term) THEN
        RAISE EXCEPTION 'Term % does not exist', p_term;
    END IF;

    INSERT INTO department_summary AS ds (department_id, term_id, sections_count, enrolled_count, average_grade)
    SELECT d.department_id, p_term, COUNT(DISTINCT s.section_id), COUNT(e.student_id), ROUND(AVG(e.grade), 2)
    FROM departments d
    LEFT JOIN courses c ON c.department_id = d.department_id
    LEFT JOIN sections s ON s.course_id = c.course_id AND s.term_id = p_term
    LEFT JOIN enrollments e ON e.section_id = s.section_id
    GROUP BY d.department_id
    ON CONFLICT (department_id, term_id) DO UPDATE
    SET sections_count = EXCLUDED.sections_count, enrolled_count = EXCLUDED.enrolled_count,
        average_grade = EXCLUDED.average_grade, updated_at = now();
    GET DIAGNOSTICS p_rows = ROW_COUNT;
EXCEPTION
    WHEN lock_not_available OR deadlock_detected THEN
        RAISE EXCEPTION 'The summary is used by another user, try again later';
END $$;

-- Call of procedure 2
CALL sp_refresh_department_summary(5);

SELECT d.name AS department, ds.sections_count, ds.enrolled_count, ds.average_grade
FROM department_summary ds JOIN departments d ON d.department_id = ds.department_id
WHERE ds.term_id = 5
ORDER BY d.name;

-- Procedure 1 is called in 09_triggers.sql, because it needs the triggers
