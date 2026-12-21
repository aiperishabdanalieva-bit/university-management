-- 07. Functions
SET search_path = uni, public;

-- Function 1. Average grade of a student weighted by credits.
-- p_term = NULL means all terms. Every attempt is counted, courses without a grade are not.
CREATE OR REPLACE FUNCTION fn_student_average(p_student bigint, p_term integer DEFAULT NULL)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_result numeric;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM students WHERE student_id = p_student) THEN
        RAISE EXCEPTION 'Student % does not exist', p_student;
    END IF;
    IF p_term IS NOT NULL AND NOT EXISTS (SELECT 1 FROM terms WHERE term_id = p_term) THEN
        RAISE EXCEPTION 'Term % does not exist', p_term;
    END IF;

    SELECT ROUND(SUM(e.grade * c.credits) / SUM(c.credits), 2) INTO v_result
    FROM enrollments e
    JOIN sections s ON s.section_id = e.section_id
    JOIN courses c ON c.course_id = s.course_id
    WHERE e.student_id = p_student AND e.grade IS NOT NULL
      AND (p_term IS NULL OR s.term_id = p_term);
    RETURN v_result;   -- NULL if there are no grades
END $$;

-- Function 2. Statistics for a period
CREATE OR REPLACE FUNCTION fn_period_statistics(p_from date, p_to date)
RETURNS TABLE (new_enrollments bigint, payments_count bigint, received numeric,
               classes_marked bigint, absent_percent numeric)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF p_from IS NULL OR p_to IS NULL THEN
        RAISE EXCEPTION 'Both dates are required';
    ELSIF p_from > p_to THEN
        RAISE EXCEPTION 'The first date % is later than the last date %', p_from, p_to;
    END IF;

    RETURN QUERY
    SELECT (SELECT COUNT(*) FROM enrollments WHERE enrolled_at >= p_from AND enrolled_at < p_to + 1),
           (SELECT COUNT(*) FROM payments WHERE paid_on BETWEEN p_from AND p_to),
           (SELECT COALESCE(SUM(amount), 0) FROM payments WHERE paid_on BETWEEN p_from AND p_to),
           (SELECT COUNT(*) FROM attendance WHERE class_date BETWEEN p_from AND p_to),
           (SELECT ROUND(100.0 * COUNT(*) FILTER (WHERE mark = 'absent') / NULLIF(COUNT(*), 0), 1)
            FROM attendance WHERE class_date BETWEEN p_from AND p_to);
END $$;

-- Function 3. Business rules of enrollment.
-- Returns the reason why the student cannot enroll, or NULL if everything is correct.
CREATE OR REPLACE FUNCTION fn_enrollment_problem(p_student bigint, p_section bigint)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_status  text;
    v_section record;
    v_missing text;
    v_credits integer;
BEGIN
    SELECT status INTO v_status FROM students WHERE student_id = p_student;
    IF NOT FOUND THEN RAISE EXCEPTION 'Student % does not exist', p_student; END IF;
    SELECT s.*, c.credits INTO v_section
    FROM sections s JOIN courses c ON c.course_id = s.course_id WHERE s.section_id = p_section;
    IF NOT FOUND THEN RAISE EXCEPTION 'Section % does not exist', p_section; END IF;

    IF v_status <> 'active' THEN
        RETURN 'The student is not active: ' || v_status;
    ELSIF v_section.status <> 'open' THEN
        RETURN 'The section is closed';
    END IF;

    IF EXISTS (SELECT 1 FROM enrollments e JOIN sections s ON s.section_id = e.section_id
               WHERE e.student_id = p_student AND s.course_id = v_section.course_id
                 AND s.term_id = v_section.term_id AND s.section_id <> p_section) THEN
        RETURN 'The student already has this course in this term';
    END IF;

    SELECT string_agg(c.code, ', ' ORDER BY c.code) INTO v_missing
    FROM prerequisites p JOIN courses c ON c.course_id = p.required_course_id
    WHERE p.course_id = v_section.course_id
      AND NOT EXISTS (SELECT 1 FROM enrollments e JOIN sections s ON s.section_id = e.section_id
                      WHERE e.student_id = p_student AND s.course_id = p.required_course_id AND e.grade >= 50);
    IF v_missing IS NOT NULL THEN
        RETURN 'Prerequisites are not passed: ' || v_missing;
    END IF;

    SELECT COALESCE(SUM(c.credits), 0) INTO v_credits
    FROM enrollments e JOIN sections s ON s.section_id = e.section_id JOIN courses c ON c.course_id = s.course_id
    WHERE e.student_id = p_student AND s.term_id = v_section.term_id AND s.section_id <> p_section;
    IF v_credits + v_section.credits > 30 THEN
        RETURN 'More than 30 credits in one term';
    END IF;

    IF (SELECT COUNT(*) FROM enrollments WHERE section_id = p_section) >= v_section.capacity THEN
        RETURN 'The section is full';
    END IF;
    RETURN NULL;
END $$;

-- Three calls of function 1
SELECT fn_student_average(1) AS all_terms,
       fn_student_average(1, 1) AS fall_2024,
       fn_student_average(248) AS no_grades;

-- Three calls of function 2
SELECT 'September 2026' AS period, * FROM fn_period_statistics('2026-09-01', '2026-09-30')
UNION ALL
SELECT 'October 2026', * FROM fn_period_statistics('2026-10-01', '2026-10-31')
UNION ALL
SELECT 'July 2026', * FROM fn_period_statistics('2026-07-01', '2026-07-31');

-- Three calls of function 3
SELECT fn_enrollment_problem(7, 184) AS call_1,
       fn_enrollment_problem(248, 185) AS call_2,
       fn_enrollment_problem(1, 1) AS call_3;
