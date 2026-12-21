-- 09. Triggers
SET search_path = uni, public;

-- Trigger 1. Audit log (AFTER INSERT, UPDATE, DELETE)
CREATE OR REPLACE FUNCTION tf_audit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = uni, pg_temp AS $$
BEGIN
    INSERT INTO audit_log (table_name, operation_type, old_values, new_values, changed_by)
    VALUES (TG_TABLE_NAME, TG_OP,
            CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
            CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
            -- the role chosen with SET ROLE, or the user of the connection
            COALESCE(NULLIF(current_setting('role'), 'none'), session_user));
    RETURN NULL;
END $$;

CREATE OR REPLACE TRIGGER trg_audit_students AFTER INSERT OR UPDATE OR DELETE ON students
    FOR EACH ROW EXECUTE FUNCTION tf_audit();
CREATE OR REPLACE TRIGGER trg_audit_enrollments AFTER INSERT OR UPDATE OR DELETE ON enrollments
    FOR EACH ROW EXECUTE FUNCTION tf_audit();
CREATE OR REPLACE TRIGGER trg_audit_payments AFTER INSERT OR UPDATE OR DELETE ON payments
    FOR EACH ROW EXECUTE FUNCTION tf_audit();

-- Trigger 2. Check of the business rules before an enrollment (BEFORE INSERT)
CREATE OR REPLACE FUNCTION tf_enrollment_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = uni, pg_temp AS $$
DECLARE
    v_problem text;
BEGIN
    -- with REPEATABLE READ the number of taken seats could be out of date
    IF current_setting('transaction_isolation') = 'repeatable read' THEN
        RAISE EXCEPTION 'Use READ COMMITTED or SERIALIZABLE for enrollment';
    END IF;
    PERFORM 1 FROM sections WHERE section_id = NEW.section_id FOR UPDATE;
    IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM students WHERE student_id = NEW.student_id) THEN
        RETURN NEW;    -- the foreign key will reject this row
    END IF;
    v_problem := fn_enrollment_problem(NEW.student_id, NEW.section_id);
    IF v_problem IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM enrollments WHERE student_id = NEW.student_id AND section_id = NEW.section_id) THEN
        RAISE EXCEPTION '%', v_problem;
    END IF;            -- a duplicate is rejected by the primary key
    RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER trg_enrollment_check BEFORE INSERT ON enrollments
    FOR EACH ROW EXECUTE FUNCTION tf_enrollment_check();

-- Trigger 3. The tuition account is changed together with enrollments and payments (AFTER)
CREATE OR REPLACE FUNCTION tf_tuition_charge() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = uni, pg_temp AS $$
DECLARE
    v_row   enrollments := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    v_term  integer;
    v_price numeric;
BEGIN
    SELECT s.term_id, CASE WHEN st.funding = 'contract' THEN c.credits * p.price_per_credit ELSE 0 END
    INTO v_term, v_price
    FROM sections s JOIN courses c ON c.course_id = s.course_id
    CROSS JOIN students st
    JOIN student_groups g ON g.group_id = st.group_id JOIN programs p ON p.program_id = g.program_id
    WHERE s.section_id = v_row.section_id AND st.student_id = v_row.student_id;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO tuition_accounts AS a (student_id, term_id, charged) VALUES (v_row.student_id, v_term, v_price)
        ON CONFLICT (student_id, term_id) DO UPDATE SET charged = a.charged + EXCLUDED.charged;
    ELSE
        UPDATE tuition_accounts SET charged = GREATEST(charged - v_price, 0)
        WHERE student_id = v_row.student_id AND term_id = v_term;
    END IF;
    RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER trg_tuition_charge AFTER INSERT OR DELETE ON enrollments
    FOR EACH ROW EXECUTE FUNCTION tf_tuition_charge();

CREATE OR REPLACE FUNCTION tf_payment_total() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = uni, pg_temp AS $$
BEGIN
    IF TG_OP <> 'INSERT' THEN
        UPDATE tuition_accounts SET paid = paid - OLD.amount
        WHERE student_id = OLD.student_id AND term_id = OLD.term_id;
    END IF;
    IF TG_OP <> 'DELETE' THEN
        UPDATE tuition_accounts SET paid = paid + NEW.amount
        WHERE student_id = NEW.student_id AND term_id = NEW.term_id;
    END IF;
    RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER trg_payment_total AFTER INSERT OR UPDATE OR DELETE ON payments
    FOR EACH ROW EXECUTE FUNCTION tf_payment_total();

-- Trigger 4. A grade cannot be changed after the section is closed (BEFORE UPDATE)
--            and an enrollment with a grade cannot be deleted (BEFORE DELETE)
CREATE OR REPLACE FUNCTION tf_grade_protect() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF OLD.grade IS NOT NULL THEN
            RAISE EXCEPTION 'An enrollment with a grade cannot be deleted';
        END IF;
        RETURN OLD;
    END IF;
    IF (NEW.student_id, NEW.section_id) IS DISTINCT FROM (OLD.student_id, OLD.section_id) THEN
        RAISE EXCEPTION 'The student and the section of an enrollment cannot be changed';
    ELSIF NEW.grade IS DISTINCT FROM OLD.grade
          AND (SELECT status FROM sections WHERE section_id = OLD.section_id) = 'closed' THEN
        RAISE EXCEPTION 'Section % is closed, the grade cannot be changed', OLD.section_id;
    END IF;
    RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER trg_grade_protect BEFORE UPDATE OR DELETE ON enrollments
    FOR EACH ROW EXECUTE FUNCTION tf_grade_protect();

-- Trigger 5. The capacity cannot become smaller than the number of students (BEFORE UPDATE)
CREATE OR REPLACE FUNCTION tf_capacity_check() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.capacity < (SELECT COUNT(*) FROM enrollments WHERE section_id = NEW.section_id) THEN
        RAISE EXCEPTION 'The section already has more students than %', NEW.capacity;
    END IF;
    RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER trg_capacity_check BEFORE UPDATE OF capacity ON sections
    FOR EACH ROW EXECUTE FUNCTION tf_capacity_check();

-- Trigger 6. Prerequisites must not form a cycle (BEFORE INSERT, UPDATE)
CREATE OR REPLACE FUNCTION tf_prerequisite_cycle() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (
        WITH RECURSIVE chain(course_id) AS (
            SELECT NEW.required_course_id
            UNION
            SELECT p.required_course_id FROM prerequisites p JOIN chain ch ON ch.course_id = p.course_id
        )
        SELECT 1 FROM chain WHERE course_id = NEW.course_id AND NEW.course_id <> NEW.required_course_id) THEN
        RAISE EXCEPTION 'Courses % and % would form a cycle', NEW.course_id, NEW.required_course_id;
    END IF;
    RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER trg_prerequisite_cycle BEFORE INSERT OR UPDATE ON prerequisites
    FOR EACH ROW EXECUTE FUNCTION tf_prerequisite_cycle();

-- List of the triggers
SELECT event_object_table AS table_name, trigger_name, action_timing AS timing,
       string_agg(event_manipulation, ', ' ORDER BY event_manipulation) AS events
FROM information_schema.triggers
WHERE trigger_schema = 'uni'
GROUP BY 1, 2, 3
ORDER BY 1, 2;

-- ------------------------------------------------------------------
-- Demonstration. The commands that give an error are run one by one
-- ------------------------------------------------------------------
-- Demo 1. BEFORE INSERT and AFTER INSERT: a correct enrollment with the first payment
CALL sp_enroll_student(213, 166, 3000);

-- Demo 2. The tuition account was filled by trigger 3
SELECT * FROM tuition_accounts WHERE student_id = 213 AND term_id = 6;

-- Demo 3. The audit log was filled by trigger 1
SELECT operation_id, table_name, operation_type, new_values, changed_by, changed_at
FROM audit_log ORDER BY operation_id DESC LIMIT 2;

-- Demo 4. BEFORE UPDATE: the grade of an open section can be entered
UPDATE enrollments SET grade = 88 WHERE student_id = 233 AND section_id = 164
RETURNING *;
SELECT operation_type, old_values ->> 'grade' AS old_grade, new_values ->> 'grade' AS new_grade, changed_by
FROM audit_log ORDER BY operation_id DESC LIMIT 1;

-- The next commands must give errors, so each of them is caught here and its text is shown.
-- To see the error itself, run the command inside EXECUTE separately.
CREATE TEMP TABLE IF NOT EXISTS demo_errors (demo integer, command text, message text);
TRUNCATE demo_errors;
DO $$
DECLARE q record;
BEGIN
    FOR q IN SELECT * FROM (VALUES
        -- BEFORE INSERT: the section is full
        (5, $q$INSERT INTO enrollments (student_id, section_id) VALUES (2, 178)$q$),
        -- BEFORE UPDATE: the section is closed
        (6, $q$UPDATE enrollments SET grade = 100 WHERE student_id = 1 AND section_id = 1$q$),
        -- BEFORE DELETE: the enrollment has a grade
        (7, $q$DELETE FROM enrollments WHERE student_id = 1 AND section_id = 1$q$),
        -- BEFORE INSERT: a cycle of prerequisites (CS101 needs CS301)
        (8, $q$INSERT INTO prerequisites (course_id, required_course_id) VALUES (1, 3)$q$),
        -- BEFORE UPDATE: the capacity is smaller than the number of students
        (9, $q$UPDATE sections SET capacity = 5 WHERE section_id = 178$q$)) AS v(demo, command) LOOP
        BEGIN
            EXECUTE q.command;
            INSERT INTO demo_errors VALUES (q.demo, q.command, 'NO ERROR');
        EXCEPTION WHEN OTHERS THEN
            INSERT INTO demo_errors VALUES (q.demo, q.command, SQLERRM);
        END;
    END LOOP;
END $$;
SELECT * FROM demo_errors ORDER BY demo;
