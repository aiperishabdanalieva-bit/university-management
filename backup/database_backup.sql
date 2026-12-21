--
-- PostgreSQL database dump
--

\restrict IpFTiw5CcHOcVR6NIGEyIjwJDjRD8R6yjdib2tYAEquVDhctCjcdwTB9bRI3G4h

-- Dumped from database version 18.6
-- Dumped by pg_dump version 18.6

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: perf; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA perf;


ALTER SCHEMA perf OWNER TO postgres;

--
-- Name: testing; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA testing;


ALTER SCHEMA testing OWNER TO postgres;

--
-- Name: uni; Type: SCHEMA; Schema: -; Owner: uni_admin
--

CREATE SCHEMA uni;


ALTER SCHEMA uni OWNER TO uni_admin;

--
-- Name: measure(text); Type: PROCEDURE; Schema: perf; Owner: postgres
--

CREATE PROCEDURE perf.measure(IN p_stage text)
    LANGUAGE plpgsql
    AS $_$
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
END $_$;


ALTER PROCEDURE perf.measure(IN p_stage text) OWNER TO postgres;

--
-- Name: run(integer, text, text, text, text, text); Type: PROCEDURE; Schema: testing; Owner: postgres
--

CREATE PROCEDURE testing.run(IN p_no integer, IN p_operation text, IN p_expected text, IN p_command text, IN p_code text, IN p_check text DEFAULT 'SELECT true'::text)
    LANGUAGE plpgsql
    AS $$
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


ALTER PROCEDURE testing.run(IN p_no integer, IN p_operation text, IN p_expected text, IN p_command text, IN p_code text, IN p_check text) OWNER TO postgres;

--
-- Name: fn_enrollment_problem(bigint, bigint); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.fn_enrollment_problem(p_student bigint, p_section bigint) RETURNS text
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION uni.fn_enrollment_problem(p_student bigint, p_section bigint) OWNER TO uni_admin;

--
-- Name: fn_period_statistics(date, date); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.fn_period_statistics(p_from date, p_to date) RETURNS TABLE(new_enrollments bigint, payments_count bigint, received numeric, classes_marked bigint, absent_percent numeric)
    LANGUAGE plpgsql STABLE
    AS $$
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


ALTER FUNCTION uni.fn_period_statistics(p_from date, p_to date) OWNER TO uni_admin;

--
-- Name: fn_student_average(bigint, integer); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.fn_student_average(p_student bigint, p_term integer DEFAULT NULL::integer) RETURNS numeric
    LANGUAGE plpgsql STABLE
    AS $$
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


ALTER FUNCTION uni.fn_student_average(p_student bigint, p_term integer) OWNER TO uni_admin;

--
-- Name: sp_enroll_student(bigint, bigint, numeric, text); Type: PROCEDURE; Schema: uni; Owner: uni_admin
--

CREATE PROCEDURE uni.sp_enroll_student(IN p_student bigint, IN p_section bigint, IN p_first_payment numeric DEFAULT 0, INOUT p_message text DEFAULT NULL::text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'uni', 'pg_temp'
    AS $$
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


ALTER PROCEDURE uni.sp_enroll_student(IN p_student bigint, IN p_section bigint, IN p_first_payment numeric, INOUT p_message text) OWNER TO uni_admin;

--
-- Name: sp_refresh_department_summary(integer, integer); Type: PROCEDURE; Schema: uni; Owner: uni_admin
--

CREATE PROCEDURE uni.sp_refresh_department_summary(IN p_term integer, INOUT p_rows integer DEFAULT NULL::integer)
    LANGUAGE plpgsql
    AS $$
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


ALTER PROCEDURE uni.sp_refresh_department_summary(IN p_term integer, INOUT p_rows integer) OWNER TO uni_admin;

--
-- Name: tf_audit(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_audit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'uni', 'pg_temp'
    AS $$
BEGIN
    INSERT INTO audit_log (table_name, operation_type, old_values, new_values, changed_by)
    VALUES (TG_TABLE_NAME, TG_OP,
            CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
            CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
            -- the role chosen with SET ROLE, or the user of the connection
            COALESCE(NULLIF(current_setting('role'), 'none'), session_user));
    RETURN NULL;
END $$;


ALTER FUNCTION uni.tf_audit() OWNER TO uni_admin;

--
-- Name: tf_capacity_check(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_capacity_check() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.capacity < (SELECT COUNT(*) FROM enrollments WHERE section_id = NEW.section_id) THEN
        RAISE EXCEPTION 'The section already has more students than %', NEW.capacity;
    END IF;
    RETURN NEW;
END $$;


ALTER FUNCTION uni.tf_capacity_check() OWNER TO uni_admin;

--
-- Name: tf_enrollment_check(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_enrollment_check() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'uni', 'pg_temp'
    AS $$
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


ALTER FUNCTION uni.tf_enrollment_check() OWNER TO uni_admin;

--
-- Name: tf_grade_protect(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_grade_protect() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION uni.tf_grade_protect() OWNER TO uni_admin;

--
-- Name: tf_payment_total(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_payment_total() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'uni', 'pg_temp'
    AS $$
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


ALTER FUNCTION uni.tf_payment_total() OWNER TO uni_admin;

--
-- Name: tf_prerequisite_cycle(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_prerequisite_cycle() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION uni.tf_prerequisite_cycle() OWNER TO uni_admin;

--
-- Name: tf_tuition_charge(); Type: FUNCTION; Schema: uni; Owner: uni_admin
--

CREATE FUNCTION uni.tf_tuition_charge() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'uni', 'pg_temp'
    AS $$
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


ALTER FUNCTION uni.tf_tuition_charge() OWNER TO uni_admin;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: enrollments_test; Type: TABLE; Schema: perf; Owner: postgres
--

CREATE TABLE perf.enrollments_test (
    record_id bigint NOT NULL,
    student_id bigint NOT NULL,
    section_id integer NOT NULL,
    ticket_code text NOT NULL,
    email text NOT NULL,
    enrolled_at timestamp without time zone NOT NULL,
    grade numeric(5,2),
    status text NOT NULL
);


ALTER TABLE perf.enrollments_test OWNER TO postgres;

--
-- Name: enrollments_test_record_id_seq; Type: SEQUENCE; Schema: perf; Owner: postgres
--

ALTER TABLE perf.enrollments_test ALTER COLUMN record_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME perf.enrollments_test_record_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: measurements; Type: TABLE; Schema: perf; Owner: postgres
--

CREATE TABLE perf.measurements (
    stage text NOT NULL,
    no integer NOT NULL,
    median_ms numeric(10,3),
    scan text
);


ALTER TABLE perf.measurements OWNER TO postgres;

--
-- Name: test_queries; Type: TABLE; Schema: perf; Owner: postgres
--

CREATE TABLE perf.test_queries (
    no integer NOT NULL,
    title text NOT NULL,
    query_text text NOT NULL
);


ALTER TABLE perf.test_queries OWNER TO postgres;

--
-- Name: results; Type: TABLE; Schema: testing; Owner: postgres
--

CREATE TABLE testing.results (
    no integer NOT NULL,
    operation text NOT NULL,
    expected text NOT NULL,
    actual text NOT NULL,
    status text NOT NULL
);


ALTER TABLE testing.results OWNER TO postgres;

--
-- Name: attendance; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.attendance (
    student_id bigint NOT NULL,
    section_id bigint NOT NULL,
    class_date date NOT NULL,
    mark text DEFAULT 'present'::text NOT NULL,
    CONSTRAINT attendance_mark_check CHECK ((mark = ANY (ARRAY['present'::text, 'absent'::text, 'late'::text])))
);


ALTER TABLE uni.attendance OWNER TO uni_admin;

--
-- Name: audit_log; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.audit_log (
    operation_id bigint NOT NULL,
    table_name text NOT NULL,
    operation_type text NOT NULL,
    old_values jsonb,
    new_values jsonb,
    changed_by text NOT NULL,
    changed_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT audit_log_operation_type_check CHECK ((operation_type = ANY (ARRAY['INSERT'::text, 'UPDATE'::text, 'DELETE'::text])))
);


ALTER TABLE uni.audit_log OWNER TO uni_admin;

--
-- Name: audit_log_operation_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.audit_log ALTER COLUMN operation_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.audit_log_operation_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: courses; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.courses (
    course_id integer NOT NULL,
    department_id integer NOT NULL,
    code text NOT NULL,
    title text NOT NULL,
    credits integer NOT NULL,
    description text,
    CONSTRAINT courses_credits_check CHECK (((credits >= 1) AND (credits <= 10)))
);


ALTER TABLE uni.courses OWNER TO uni_admin;

--
-- Name: courses_course_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.courses ALTER COLUMN course_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.courses_course_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: department_summary; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.department_summary (
    department_id integer NOT NULL,
    term_id integer NOT NULL,
    sections_count integer NOT NULL,
    enrolled_count integer NOT NULL,
    average_grade numeric(5,2),
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE uni.department_summary OWNER TO uni_admin;

--
-- Name: departments; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.departments (
    department_id integer NOT NULL,
    faculty_id integer NOT NULL,
    name text NOT NULL,
    phone character varying(20),
    head_id integer
);


ALTER TABLE uni.departments OWNER TO uni_admin;

--
-- Name: departments_department_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.departments ALTER COLUMN department_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.departments_department_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: enrollments; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.enrollments (
    student_id bigint NOT NULL,
    section_id bigint NOT NULL,
    enrolled_at timestamp with time zone DEFAULT now() NOT NULL,
    grade numeric(5,2),
    CONSTRAINT enrollments_grade_check CHECK (((grade >= (0)::numeric) AND (grade <= (100)::numeric)))
);


ALTER TABLE uni.enrollments OWNER TO uni_admin;

--
-- Name: faculties; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.faculties (
    faculty_id integer NOT NULL,
    name text NOT NULL,
    dean_name text NOT NULL
);


ALTER TABLE uni.faculties OWNER TO uni_admin;

--
-- Name: faculties_faculty_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.faculties ALTER COLUMN faculty_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.faculties_faculty_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: instructors; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.instructors (
    instructor_id integer NOT NULL,
    department_id integer NOT NULL,
    supervisor_id integer,
    full_name text NOT NULL,
    email text NOT NULL,
    "position" text DEFAULT 'Lecturer'::text NOT NULL,
    salary numeric(10,2) NOT NULL,
    hired_on date NOT NULL,
    CONSTRAINT instructors_check CHECK ((supervisor_id <> instructor_id)),
    CONSTRAINT instructors_position_check CHECK (("position" = ANY (ARRAY['Professor'::text, 'Associate Professor'::text, 'Senior Lecturer'::text, 'Lecturer'::text]))),
    CONSTRAINT instructors_salary_check CHECK ((salary > (0)::numeric))
);


ALTER TABLE uni.instructors OWNER TO uni_admin;

--
-- Name: instructors_instructor_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.instructors ALTER COLUMN instructor_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.instructors_instructor_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: payments; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.payments (
    payment_id bigint NOT NULL,
    student_id bigint NOT NULL,
    term_id integer NOT NULL,
    amount numeric(12,2) NOT NULL,
    paid_on date DEFAULT CURRENT_DATE NOT NULL,
    pay_method text DEFAULT 'card'::text NOT NULL,
    CONSTRAINT payments_amount_positive CHECK ((amount > (0)::numeric)),
    CONSTRAINT payments_method_check CHECK ((pay_method = ANY (ARRAY['card'::text, 'bank'::text, 'cash'::text])))
);


ALTER TABLE uni.payments OWNER TO uni_admin;

--
-- Name: payments_payment_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.payments ALTER COLUMN payment_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.payments_payment_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: prerequisites; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.prerequisites (
    course_id integer NOT NULL,
    required_course_id integer NOT NULL,
    CONSTRAINT prerequisites_check CHECK ((course_id <> required_course_id))
);


ALTER TABLE uni.prerequisites OWNER TO uni_admin;

--
-- Name: program_courses; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.program_courses (
    program_id integer NOT NULL,
    course_id integer NOT NULL,
    semester_no integer NOT NULL,
    is_required boolean DEFAULT true NOT NULL,
    CONSTRAINT program_courses_semester_no_check CHECK (((semester_no >= 1) AND (semester_no <= 8)))
);


ALTER TABLE uni.program_courses OWNER TO uni_admin;

--
-- Name: programs; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.programs (
    program_id integer NOT NULL,
    department_id integer NOT NULL,
    name text NOT NULL,
    degree text DEFAULT 'Bachelor'::text NOT NULL,
    price_per_credit numeric(10,2) NOT NULL,
    CONSTRAINT programs_degree_check CHECK ((degree = ANY (ARRAY['Bachelor'::text, 'Master'::text]))),
    CONSTRAINT programs_price_per_credit_check CHECK ((price_per_credit > (0)::numeric))
);


ALTER TABLE uni.programs OWNER TO uni_admin;

--
-- Name: programs_program_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.programs ALTER COLUMN program_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.programs_program_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: rooms; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.rooms (
    room_id integer NOT NULL,
    building text NOT NULL,
    room_no text NOT NULL,
    seat_count integer CONSTRAINT rooms_seats_not_null NOT NULL,
    room_type text DEFAULT 'lecture'::text NOT NULL,
    CONSTRAINT rooms_room_type_check CHECK ((room_type = ANY (ARRAY['lecture'::text, 'laboratory'::text, 'seminar'::text]))),
    CONSTRAINT rooms_seats_check CHECK ((seat_count > 0))
);


ALTER TABLE uni.rooms OWNER TO uni_admin;

--
-- Name: rooms_room_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.rooms ALTER COLUMN room_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.rooms_room_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: schedule; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.schedule (
    schedule_id bigint NOT NULL,
    section_id bigint NOT NULL,
    room_id integer NOT NULL,
    weekday integer NOT NULL,
    pair_no integer NOT NULL,
    CONSTRAINT schedule_pair_no_check CHECK (((pair_no >= 1) AND (pair_no <= 6))),
    CONSTRAINT schedule_weekday_check CHECK (((weekday >= 1) AND (weekday <= 6)))
);


ALTER TABLE uni.schedule OWNER TO uni_admin;

--
-- Name: schedule_schedule_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.schedule ALTER COLUMN schedule_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.schedule_schedule_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: sections; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.sections (
    section_id bigint NOT NULL,
    course_id integer NOT NULL,
    term_id integer NOT NULL,
    instructor_id integer NOT NULL,
    section_no integer NOT NULL,
    capacity integer NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    CONSTRAINT sections_capacity_check CHECK ((capacity > 0)),
    CONSTRAINT sections_section_no_check CHECK ((section_no > 0)),
    CONSTRAINT sections_status_check CHECK ((status = ANY (ARRAY['open'::text, 'closed'::text])))
);


ALTER TABLE uni.sections OWNER TO uni_admin;

--
-- Name: sections_section_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.sections ALTER COLUMN section_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.sections_section_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: student_groups; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.student_groups (
    group_id integer NOT NULL,
    program_id integer NOT NULL,
    curator_id integer,
    name text NOT NULL,
    start_year integer NOT NULL,
    CONSTRAINT student_groups_start_year_check CHECK (((start_year >= 2000) AND (start_year <= 2100)))
);


ALTER TABLE uni.student_groups OWNER TO uni_admin;

--
-- Name: student_groups_group_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.student_groups ALTER COLUMN group_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.student_groups_group_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: student_profiles; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.student_profiles (
    student_id bigint NOT NULL,
    birth_date date NOT NULL,
    phone text NOT NULL,
    city text NOT NULL,
    address text
);


ALTER TABLE uni.student_profiles OWNER TO uni_admin;

--
-- Name: students; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.students (
    student_id bigint NOT NULL,
    group_id integer NOT NULL,
    full_name text NOT NULL,
    email text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    funding text DEFAULT 'contract'::text NOT NULL,
    admitted_on date NOT NULL,
    CONSTRAINT students_funding_check CHECK ((funding = ANY (ARRAY['contract'::text, 'budget'::text]))),
    CONSTRAINT students_status_check CHECK ((status = ANY (ARRAY['active'::text, 'academic leave'::text, 'expelled'::text, 'graduated'::text])))
);


ALTER TABLE uni.students OWNER TO uni_admin;

--
-- Name: students_student_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.students ALTER COLUMN student_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.students_student_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: terms; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.terms (
    term_id integer NOT NULL,
    name text NOT NULL,
    starts_on date NOT NULL,
    ends_on date NOT NULL,
    CONSTRAINT terms_check CHECK ((ends_on > starts_on))
);


ALTER TABLE uni.terms OWNER TO uni_admin;

--
-- Name: terms_term_id_seq; Type: SEQUENCE; Schema: uni; Owner: uni_admin
--

ALTER TABLE uni.terms ALTER COLUMN term_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME uni.terms_term_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: tuition_accounts; Type: TABLE; Schema: uni; Owner: uni_admin
--

CREATE TABLE uni.tuition_accounts (
    student_id bigint NOT NULL,
    term_id integer NOT NULL,
    charged numeric(12,2) DEFAULT 0 NOT NULL,
    paid numeric(12,2) DEFAULT 0 NOT NULL,
    CONSTRAINT tuition_accounts_charged_check CHECK ((charged >= (0)::numeric)),
    CONSTRAINT tuition_accounts_paid_check CHECK ((paid >= (0)::numeric))
);


ALTER TABLE uni.tuition_accounts OWNER TO uni_admin;

--
-- Name: v_department_statistics; Type: VIEW; Schema: uni; Owner: uni_admin
--

CREATE VIEW uni.v_department_statistics AS
SELECT
    NULL::integer AS department_id,
    NULL::text AS department,
    NULL::text AS faculty,
    NULL::bigint AS instructors,
    NULL::bigint AS courses,
    NULL::bigint AS sections,
    NULL::bigint AS enrollments,
    NULL::numeric AS average_grade;


ALTER VIEW uni.v_department_statistics OWNER TO uni_admin;

--
-- Name: v_section_info; Type: VIEW; Schema: uni; Owner: uni_admin
--

CREATE VIEW uni.v_section_info AS
SELECT
    NULL::bigint AS section_id,
    NULL::text AS term,
    NULL::text AS code,
    NULL::text AS title,
    NULL::integer AS section_no,
    NULL::text AS department,
    NULL::text AS instructor,
    NULL::text AS status,
    NULL::integer AS capacity,
    NULL::bigint AS enrolled,
    NULL::bigint AS free_seats;


ALTER VIEW uni.v_section_info OWNER TO uni_admin;

--
-- Name: v_student_directory; Type: VIEW; Schema: uni; Owner: uni_admin
--

CREATE VIEW uni.v_student_directory WITH (security_barrier='true') AS
 SELECT st.student_id,
    st.full_name,
    g.name AS group_name,
    p.name AS program
   FROM ((uni.students st
     JOIN uni.student_groups g ON ((g.group_id = st.group_id)))
     JOIN uni.programs p ON ((p.program_id = g.program_id)))
  WHERE (st.status = 'active'::text);


ALTER VIEW uni.v_student_directory OWNER TO uni_admin;

--
-- Name: v_term_activity; Type: VIEW; Schema: uni; Owner: uni_admin
--

CREATE VIEW uni.v_term_activity AS
 SELECT t.term_id,
    t.name AS term,
    t.starts_on,
    t.ends_on,
    COALESCE(e.enrollments, (0)::bigint) AS enrollments,
    COALESCE(e.students, (0)::bigint) AS students,
    COALESCE(p.payments, (0)::bigint) AS payments,
    COALESCE(p.received, (0)::numeric) AS received
   FROM ((uni.terms t
     LEFT JOIN ( SELECT s.term_id,
            count(*) AS enrollments,
            count(DISTINCT e_1.student_id) AS students
           FROM (uni.enrollments e_1
             JOIN uni.sections s ON ((s.section_id = e_1.section_id)))
          GROUP BY s.term_id) e ON ((e.term_id = t.term_id)))
     LEFT JOIN ( SELECT payments.term_id,
            count(*) AS payments,
            sum(payments.amount) AS received
           FROM uni.payments
          GROUP BY payments.term_id) p ON ((p.term_id = t.term_id)));


ALTER VIEW uni.v_term_activity OWNER TO uni_admin;

--
-- Name: v_tuition_report; Type: VIEW; Schema: uni; Owner: uni_admin
--

CREATE VIEW uni.v_tuition_report AS
SELECT
    NULL::integer AS term_id,
    NULL::text AS term,
    NULL::text AS program,
    NULL::bigint AS students,
    NULL::numeric AS charged,
    NULL::numeric AS paid,
    NULL::numeric AS debt;


ALTER VIEW uni.v_tuition_report OWNER TO uni_admin;

--
-- Data for Name: results; Type: TABLE DATA; Schema: testing; Owner: postgres
--

COPY testing.results (no, operation, expected, actual, status) FROM stdin;
1	Valid record	Success	Success	PASS
2	Duplicate PRIMARY KEY	Error 23505	Error 23505: enrollments_pkey	PASS
3	FOREIGN KEY violation: no such student	Error 23503	Error 23503: enrollments_student_id_fkey	PASS
4	NOT NULL violation	Error 23502	Error 23502: null value in column "title" of relation "courses" violates not-null constraint	PASS
5	CHECK violation: grade = 101	Error 23514	Error 23514: enrollments_grade_check	PASS
6	UNIQUE violation: course code	Error 23505	Error 23505: courses_code_key	PASS
7	Deletion of a related record: course with sections	Error 23001 (RESTRICT)	Error 23001: prerequisites_required_course_id_fkey	PASS
8	Negative payment	Error 23514	Error 23514: payments_amount_positive	PASS
9	Trigger: the payment changes the account	paid + 100	Success	PASS
10	Function: average weighted by credits	Same as the manual sum	Success	PASS
11	Procedure: enroll with the first payment	Enrollment and payment are created	Success	PASS
12	COMMIT	Changes saved	The row is found	PASS
13	ROLLBACK	Changes undone	The row is not found	PASS
14	SAVEPOINT	Partial rollback	Only the first row is found	PASS
15	Viewer reads personal data	Error 42501	Error 42501: permission denied for table student_profiles	PASS
16	View: enrolled + free seats = capacity	Correct data	Success	PASS
17	Audit log: change of a student	UPDATE is recorded	Success	PASS
18	JOIN of seven tables	No rows are lost	Success	PASS
21	Enrollment in a full section	Error P0001	Error P0001: The section is full	PASS
22	Cycle of prerequisites	Error P0001	Error P0001: Courses 1 and 3 would form a cycle	PASS
23	Report on an empty section	enrolled = 0	Success	PASS
24	Deletion of an enrollment with a grade	Error P0001	Error P0001: An enrollment with a grade cannot be deleted	PASS
\.


--
-- Data for Name: attendance; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.attendance (student_id, section_id, class_date, mark) FROM stdin;
123	116	2026-09-07	present
125	116	2026-09-07	present
131	116	2026-09-07	absent
133	116	2026-09-07	present
134	116	2026-09-07	present
137	116	2026-09-07	present
139	116	2026-09-07	present
142	116	2026-09-07	present
145	116	2026-09-07	present
146	116	2026-09-07	present
153	116	2026-09-07	absent
155	116	2026-09-07	present
156	116	2026-09-07	absent
206	116	2026-09-07	present
207	116	2026-09-07	present
209	116	2026-09-07	present
210	116	2026-09-07	present
229	116	2026-09-07	absent
233	116	2026-09-07	present
235	116	2026-09-07	present
30	146	2026-09-09	present
35	146	2026-09-09	present
62	146	2026-09-09	present
64	146	2026-09-09	late
66	146	2026-09-09	present
91	146	2026-09-09	absent
92	146	2026-09-09	present
94	146	2026-09-09	absent
97	146	2026-09-09	present
98	146	2026-09-09	present
101	146	2026-09-09	present
102	146	2026-09-09	present
175	146	2026-09-09	absent
294	146	2026-09-09	absent
314	146	2026-09-09	present
316	146	2026-09-09	late
321	146	2026-09-09	present
1	162	2026-09-07	present
2	162	2026-09-07	present
4	162	2026-09-07	present
9	162	2026-09-07	present
13	162	2026-09-07	present
14	162	2026-09-07	present
15	162	2026-09-07	absent
19	162	2026-09-07	present
20	162	2026-09-07	present
22	162	2026-09-07	absent
24	162	2026-09-07	present
278	162	2026-09-07	absent
281	162	2026-09-07	absent
283	162	2026-09-07	present
284	162	2026-09-07	present
286	162	2026-09-07	present
287	162	2026-09-07	present
350	162	2026-09-07	present
352	162	2026-09-07	absent
353	162	2026-09-07	present
354	162	2026-09-07	late
355	162	2026-09-07	present
356	162	2026-09-07	present
359	162	2026-09-07	present
360	162	2026-09-07	late
3	132	2026-09-09	present
5	132	2026-09-09	present
6	132	2026-09-09	present
10	132	2026-09-09	present
11	132	2026-09-09	present
266	132	2026-09-09	present
267	132	2026-09-09	present
271	132	2026-09-09	present
275	132	2026-09-09	present
276	132	2026-09-09	present
277	132	2026-09-09	present
279	132	2026-09-09	present
280	132	2026-09-09	present
288	132	2026-09-09	present
349	132	2026-09-09	present
351	132	2026-09-09	absent
358	132	2026-09-09	present
47	115	2026-09-07	absent
59	115	2026-09-07	present
66	115	2026-09-07	present
120	115	2026-09-07	present
255	115	2026-09-07	absent
270	115	2026-09-07	present
271	115	2026-09-07	absent
332	115	2026-09-07	present
46	114	2026-09-09	present
48	114	2026-09-09	present
49	114	2026-09-09	present
52	114	2026-09-09	present
53	114	2026-09-09	present
54	114	2026-09-09	absent
62	114	2026-09-09	present
64	114	2026-09-09	late
78	114	2026-09-09	present
97	114	2026-09-09	present
98	114	2026-09-09	present
101	114	2026-09-09	present
102	114	2026-09-09	present
241	114	2026-09-09	present
243	114	2026-09-09	present
247	114	2026-09-09	absent
250	114	2026-09-09	present
254	114	2026-09-09	present
257	114	2026-09-09	present
266	114	2026-09-09	present
325	114	2026-09-09	present
326	114	2026-09-09	late
349	114	2026-09-09	present
351	114	2026-09-09	present
358	114	2026-09-09	present
33	112	2026-09-11	present
37	112	2026-09-11	present
39	112	2026-09-11	present
43	112	2026-09-11	present
44	112	2026-09-11	present
60	112	2026-09-11	present
67	112	2026-09-11	present
68	112	2026-09-11	present
70	112	2026-09-11	present
72	112	2026-09-11	present
74	112	2026-09-11	present
81	112	2026-09-11	present
82	112	2026-09-11	present
104	112	2026-09-11	present
245	112	2026-09-11	present
251	112	2026-09-11	present
252	112	2026-09-11	present
259	112	2026-09-11	present
263	112	2026-09-11	present
269	112	2026-09-11	present
333	112	2026-09-11	present
354	112	2026-09-11	absent
355	112	2026-09-11	present
356	112	2026-09-11	present
357	112	2026-09-11	present
19	156	2026-09-09	present
20	156	2026-09-09	present
26	156	2026-09-09	present
29	156	2026-09-09	absent
40	156	2026-09-09	present
43	156	2026-09-09	present
45	156	2026-09-09	present
56	156	2026-09-09	present
76	156	2026-09-09	present
79	156	2026-09-09	absent
82	156	2026-09-09	present
115	156	2026-09-09	present
116	156	2026-09-09	present
118	156	2026-09-09	present
207	156	2026-09-09	present
307	156	2026-09-09	present
309	156	2026-09-09	present
310	156	2026-09-09	present
336	156	2026-09-09	present
338	156	2026-09-09	present
2	135	2026-09-09	present
22	135	2026-09-09	present
24	135	2026-09-09	present
25	135	2026-09-09	present
26	135	2026-09-09	present
33	135	2026-09-09	present
37	135	2026-09-09	present
44	135	2026-09-09	present
86	135	2026-09-09	absent
87	135	2026-09-09	present
113	135	2026-09-09	present
115	135	2026-09-09	absent
117	135	2026-09-09	present
118	135	2026-09-09	present
290	135	2026-09-09	absent
299	135	2026-09-09	absent
300	135	2026-09-09	present
304	135	2026-09-09	present
305	135	2026-09-09	present
308	135	2026-09-09	absent
309	135	2026-09-09	present
315	135	2026-09-09	present
318	135	2026-09-09	present
319	135	2026-09-09	present
320	135	2026-09-09	absent
322	135	2026-09-09	present
323	135	2026-09-09	present
324	135	2026-09-09	present
341	135	2026-09-09	present
345	135	2026-09-09	present
62	127	2026-09-11	present
64	127	2026-09-11	present
66	127	2026-09-11	absent
92	127	2026-09-11	present
94	127	2026-09-11	present
97	127	2026-09-11	absent
101	127	2026-09-11	present
102	127	2026-09-11	present
241	127	2026-09-11	present
243	127	2026-09-11	present
247	127	2026-09-11	present
250	127	2026-09-11	present
254	127	2026-09-11	present
270	127	2026-09-11	present
271	127	2026-09-11	present
294	127	2026-09-11	present
314	127	2026-09-11	present
316	127	2026-09-11	present
321	127	2026-09-11	present
351	127	2026-09-11	present
67	124	2026-09-07	present
68	124	2026-09-07	present
70	124	2026-09-07	absent
72	124	2026-09-07	late
85	124	2026-09-07	present
86	124	2026-09-07	absent
87	124	2026-09-07	present
103	124	2026-09-07	present
104	124	2026-09-07	present
245	124	2026-09-07	present
251	124	2026-09-07	present
265	124	2026-09-07	present
269	124	2026-09-07	absent
290	124	2026-09-07	present
300	124	2026-09-07	present
319	124	2026-09-07	present
320	124	2026-09-07	present
323	124	2026-09-07	present
354	124	2026-09-07	present
356	124	2026-09-07	present
113	149	2026-09-09	late
115	149	2026-09-09	present
117	149	2026-09-09	present
118	149	2026-09-09	present
129	149	2026-09-09	absent
141	149	2026-09-09	present
152	149	2026-09-09	present
172	149	2026-09-09	present
178	149	2026-09-09	present
251	149	2026-09-09	present
252	149	2026-09-09	present
259	149	2026-09-09	present
263	149	2026-09-09	present
269	149	2026-09-09	absent
278	149	2026-09-09	late
283	149	2026-09-09	absent
286	149	2026-09-09	present
290	149	2026-09-09	present
300	149	2026-09-09	present
304	149	2026-09-09	present
307	149	2026-09-09	present
308	149	2026-09-09	present
309	149	2026-09-09	present
318	149	2026-09-09	present
322	149	2026-09-09	present
323	149	2026-09-09	present
324	149	2026-09-09	present
341	149	2026-09-09	absent
343	149	2026-09-09	present
345	149	2026-09-09	absent
61	161	2026-09-09	absent
64	161	2026-09-09	absent
96	161	2026-09-09	present
184	161	2026-09-09	present
185	161	2026-09-09	absent
187	161	2026-09-09	present
190	161	2026-09-09	present
191	161	2026-09-09	present
206	161	2026-09-09	present
209	161	2026-09-09	present
210	161	2026-09-09	present
214	161	2026-09-09	absent
215	161	2026-09-09	absent
216	161	2026-09-09	absent
219	161	2026-09-09	present
221	161	2026-09-09	late
222	161	2026-09-09	late
223	161	2026-09-09	absent
224	161	2026-09-09	late
225	161	2026-09-09	present
226	161	2026-09-09	present
227	161	2026-09-09	present
48	121	2026-09-07	late
49	121	2026-09-07	late
53	121	2026-09-07	present
59	121	2026-09-07	absent
66	121	2026-09-07	present
78	121	2026-09-07	present
92	121	2026-09-07	present
102	121	2026-09-07	present
120	121	2026-09-07	absent
247	121	2026-09-07	present
255	121	2026-09-07	present
126	117	2026-09-09	absent
130	117	2026-09-09	present
132	117	2026-09-09	present
140	117	2026-09-09	present
144	117	2026-09-09	present
211	117	2026-09-09	absent
213	117	2026-09-09	absent
215	117	2026-09-09	late
231	117	2026-09-09	present
237	117	2026-09-09	present
240	117	2026-09-09	present
61	125	2026-09-07	present
63	125	2026-09-07	present
65	125	2026-09-07	present
71	125	2026-09-07	present
93	125	2026-09-07	present
105	125	2026-09-07	present
252	125	2026-09-07	present
259	125	2026-09-07	late
263	125	2026-09-07	present
264	125	2026-09-07	present
278	125	2026-09-07	present
286	125	2026-09-07	present
287	125	2026-09-07	present
299	125	2026-09-07	late
315	125	2026-09-07	present
318	125	2026-09-07	present
322	125	2026-09-07	present
324	125	2026-09-07	absent
353	125	2026-09-07	present
357	125	2026-09-07	present
25	119	2026-09-09	late
28	119	2026-09-09	present
33	119	2026-09-09	absent
34	119	2026-09-09	present
37	119	2026-09-09	present
39	119	2026-09-09	present
44	119	2026-09-09	present
55	119	2026-09-09	present
60	119	2026-09-09	present
61	119	2026-09-09	present
63	119	2026-09-09	present
67	119	2026-09-09	present
68	119	2026-09-09	present
70	119	2026-09-09	present
71	119	2026-09-09	present
73	119	2026-09-09	absent
74	119	2026-09-09	absent
81	119	2026-09-09	present
87	119	2026-09-09	present
93	119	2026-09-09	absent
103	119	2026-09-09	present
104	119	2026-09-09	present
105	119	2026-09-09	present
113	119	2026-09-09	present
117	119	2026-09-09	absent
118	119	2026-09-09	present
251	119	2026-09-09	absent
252	119	2026-09-09	present
259	119	2026-09-09	present
264	119	2026-09-09	present
38	113	2026-09-07	present
50	113	2026-09-07	present
55	113	2026-09-07	present
63	113	2026-09-07	absent
65	113	2026-09-07	present
71	113	2026-09-07	present
73	113	2026-09-07	present
75	113	2026-09-07	present
80	113	2026-09-07	present
84	113	2026-09-07	absent
99	113	2026-09-07	present
105	113	2026-09-07	present
106	113	2026-09-07	late
244	113	2026-09-07	present
246	113	2026-09-07	present
253	113	2026-09-07	present
256	113	2026-09-07	present
264	113	2026-09-07	present
267	113	2026-09-07	present
274	113	2026-09-07	present
275	113	2026-09-07	present
276	113	2026-09-07	present
329	113	2026-09-07	present
335	113	2026-09-07	late
353	113	2026-09-07	present
126	153	2026-09-07	present
128	153	2026-09-07	present
130	153	2026-09-07	present
137	153	2026-09-07	present
139	153	2026-09-07	present
144	153	2026-09-07	present
147	153	2026-09-07	absent
153	153	2026-09-07	absent
162	153	2026-09-07	present
164	153	2026-09-07	present
171	153	2026-09-07	present
175	153	2026-09-07	present
182	153	2026-09-07	absent
183	153	2026-09-07	present
186	153	2026-09-07	present
196	153	2026-09-07	absent
197	153	2026-09-07	present
198	153	2026-09-07	present
202	153	2026-09-07	present
206	153	2026-09-07	present
208	153	2026-09-07	present
210	153	2026-09-07	present
211	153	2026-09-07	absent
224	153	2026-09-07	present
226	153	2026-09-07	present
170	147	2026-09-11	present
171	147	2026-09-11	present
176	147	2026-09-11	present
177	147	2026-09-11	absent
193	147	2026-09-11	present
195	147	2026-09-11	present
196	147	2026-09-11	present
199	147	2026-09-11	present
200	147	2026-09-11	present
201	147	2026-09-11	late
202	147	2026-09-11	present
203	147	2026-09-11	late
204	147	2026-09-11	late
30	120	2026-09-11	present
35	120	2026-09-11	present
38	120	2026-09-11	absent
46	120	2026-09-11	present
50	120	2026-09-11	present
52	120	2026-09-11	present
54	120	2026-09-11	present
64	120	2026-09-11	present
75	120	2026-09-11	present
80	120	2026-09-11	present
84	120	2026-09-11	present
89	120	2026-09-11	present
91	120	2026-09-11	present
94	120	2026-09-11	present
96	120	2026-09-11	present
97	120	2026-09-11	present
98	120	2026-09-11	present
99	120	2026-09-11	present
101	120	2026-09-11	present
106	120	2026-09-11	present
114	120	2026-09-11	present
130	120	2026-09-11	present
241	120	2026-09-11	absent
243	120	2026-09-11	present
244	120	2026-09-11	present
250	120	2026-09-11	present
253	120	2026-09-11	present
254	120	2026-09-11	late
256	120	2026-09-11	present
257	120	2026-09-11	present
6	160	2026-09-07	present
10	160	2026-09-07	present
11	160	2026-09-07	present
23	160	2026-09-07	present
47	160	2026-09-07	present
59	160	2026-09-07	present
120	160	2026-09-07	present
332	160	2026-09-07	present
340	160	2026-09-07	absent
1	131	2026-09-11	present
2	131	2026-09-11	present
4	131	2026-09-11	present
9	131	2026-09-11	present
12	131	2026-09-11	present
154	131	2026-09-11	present
236	131	2026-09-11	present
265	131	2026-09-11	present
269	131	2026-09-11	present
272	131	2026-09-11	present
273	131	2026-09-11	present
274	131	2026-09-11	present
278	131	2026-09-11	present
281	131	2026-09-11	present
283	131	2026-09-11	present
284	131	2026-09-11	absent
286	131	2026-09-11	absent
287	131	2026-09-11	present
352	131	2026-09-11	present
354	131	2026-09-11	absent
355	131	2026-09-11	present
356	131	2026-09-11	present
357	131	2026-09-11	present
359	131	2026-09-11	absent
360	131	2026-09-11	late
66	151	2026-09-07	present
114	151	2026-09-07	absent
120	151	2026-09-07	present
151	151	2026-09-07	late
241	151	2026-09-07	present
243	151	2026-09-07	present
247	151	2026-09-07	present
250	151	2026-09-07	late
254	151	2026-09-07	present
255	151	2026-09-07	late
266	151	2026-09-07	present
270	151	2026-09-07	present
271	151	2026-09-07	present
294	151	2026-09-07	present
303	151	2026-09-07	present
311	151	2026-09-07	present
314	151	2026-09-07	present
316	151	2026-09-07	present
321	151	2026-09-07	present
325	151	2026-09-07	absent
326	151	2026-09-07	present
332	151	2026-09-07	present
334	151	2026-09-07	present
340	151	2026-09-07	absent
344	151	2026-09-07	absent
52	138	2026-09-11	present
169	138	2026-09-11	present
170	138	2026-09-11	present
171	138	2026-09-11	present
172	138	2026-09-11	present
176	138	2026-09-11	absent
179	138	2026-09-11	absent
193	138	2026-09-11	present
198	138	2026-09-11	present
199	138	2026-09-11	present
201	138	2026-09-11	present
203	138	2026-09-11	present
204	138	2026-09-11	present
1	134	2026-09-07	present
12	134	2026-09-07	present
14	134	2026-09-07	present
15	134	2026-09-07	present
19	134	2026-09-07	absent
20	134	2026-09-07	present
27	134	2026-09-07	present
29	134	2026-09-07	present
32	134	2026-09-07	absent
40	134	2026-09-07	present
45	134	2026-09-07	present
85	134	2026-09-07	present
88	134	2026-09-07	absent
95	134	2026-09-07	present
111	134	2026-09-07	present
116	134	2026-09-07	present
185	134	2026-09-07	present
289	134	2026-09-07	absent
291	134	2026-09-07	present
292	134	2026-09-07	late
293	134	2026-09-07	present
295	134	2026-09-07	present
298	134	2026-09-07	present
307	134	2026-09-07	present
310	134	2026-09-07	present
313	134	2026-09-07	absent
337	134	2026-09-07	present
338	134	2026-09-07	present
346	134	2026-09-07	present
348	134	2026-09-07	present
25	144	2026-09-09	present
26	144	2026-09-09	present
27	144	2026-09-09	present
29	144	2026-09-09	present
32	144	2026-09-09	late
34	144	2026-09-09	present
70	144	2026-09-09	present
72	144	2026-09-09	present
83	144	2026-09-09	present
85	144	2026-09-09	present
86	144	2026-09-09	present
88	144	2026-09-09	present
95	144	2026-09-09	present
107	144	2026-09-09	present
178	144	2026-09-09	present
289	144	2026-09-09	absent
290	144	2026-09-09	present
291	144	2026-09-09	present
292	144	2026-09-09	present
293	144	2026-09-09	present
295	144	2026-09-09	present
298	144	2026-09-09	present
300	144	2026-09-09	present
313	144	2026-09-09	present
320	144	2026-09-09	present
3	163	2026-09-09	present
5	163	2026-09-09	present
6	163	2026-09-09	present
10	163	2026-09-09	absent
11	163	2026-09-09	present
16	163	2026-09-09	present
17	163	2026-09-09	absent
18	163	2026-09-09	absent
21	163	2026-09-09	present
23	163	2026-09-09	present
167	163	2026-09-09	absent
277	163	2026-09-09	present
279	163	2026-09-09	present
280	163	2026-09-09	present
282	163	2026-09-09	present
288	163	2026-09-09	absent
349	163	2026-09-09	present
351	163	2026-09-09	present
358	163	2026-09-09	present
4	158	2026-09-07	present
13	158	2026-09-07	present
17	158	2026-09-07	present
38	158	2026-09-07	present
46	158	2026-09-07	late
50	158	2026-09-07	present
52	158	2026-09-07	present
73	158	2026-09-07	present
75	158	2026-09-07	present
80	158	2026-09-07	present
84	158	2026-09-07	present
93	158	2026-09-07	present
110	158	2026-09-07	present
182	158	2026-09-07	present
208	158	2026-09-07	present
301	158	2026-09-07	present
302	158	2026-09-07	late
305	158	2026-09-07	present
329	158	2026-09-07	present
339	158	2026-09-07	present
1	155	2026-09-11	present
12	155	2026-09-11	absent
14	155	2026-09-11	present
15	155	2026-09-11	absent
27	155	2026-09-11	present
32	155	2026-09-11	present
41	155	2026-09-11	present
51	155	2026-09-11	present
57	155	2026-09-11	present
77	155	2026-09-11	absent
83	155	2026-09-11	absent
88	155	2026-09-11	present
111	155	2026-09-11	late
328	155	2026-09-11	present
330	155	2026-09-11	absent
331	155	2026-09-11	present
337	155	2026-09-11	present
346	155	2026-09-11	present
347	155	2026-09-11	present
348	155	2026-09-11	present
15	118	2026-09-09	present
26	118	2026-09-09	present
27	118	2026-09-09	present
29	118	2026-09-09	present
32	118	2026-09-09	present
40	118	2026-09-09	present
41	118	2026-09-09	present
43	118	2026-09-09	absent
45	118	2026-09-09	present
51	118	2026-09-09	present
56	118	2026-09-09	present
57	118	2026-09-09	absent
72	118	2026-09-09	absent
76	118	2026-09-09	present
77	118	2026-09-09	present
79	118	2026-09-09	present
82	118	2026-09-09	present
83	118	2026-09-09	present
85	118	2026-09-09	absent
88	118	2026-09-09	present
95	118	2026-09-09	present
107	118	2026-09-09	present
111	118	2026-09-09	absent
115	118	2026-09-09	present
116	118	2026-09-09	present
242	118	2026-09-09	absent
245	118	2026-09-09	present
258	118	2026-09-09	present
260	118	2026-09-09	present
261	118	2026-09-09	present
147	133	2026-09-11	present
150	133	2026-09-11	present
151	133	2026-09-11	present
155	133	2026-09-11	present
156	133	2026-09-11	present
157	133	2026-09-11	absent
158	133	2026-09-11	present
159	133	2026-09-11	present
160	133	2026-09-11	present
163	133	2026-09-11	present
164	133	2026-09-11	present
165	133	2026-09-11	present
168	133	2026-09-11	present
229	133	2026-09-11	present
231	133	2026-09-11	present
232	133	2026-09-11	present
234	133	2026-09-11	present
235	133	2026-09-11	absent
237	133	2026-09-11	present
240	133	2026-09-11	absent
40	111	2026-09-11	present
41	111	2026-09-11	present
45	111	2026-09-11	present
51	111	2026-09-11	present
56	111	2026-09-11	present
57	111	2026-09-11	present
76	111	2026-09-11	present
77	111	2026-09-11	present
79	111	2026-09-11	present
83	111	2026-09-11	present
107	111	2026-09-11	present
242	111	2026-09-11	absent
258	111	2026-09-11	late
261	111	2026-09-11	present
265	111	2026-09-11	present
272	111	2026-09-11	present
273	111	2026-09-11	present
328	111	2026-09-11	present
330	111	2026-09-11	present
331	111	2026-09-11	present
336	111	2026-09-11	present
350	111	2026-09-11	present
352	111	2026-09-11	late
359	111	2026-09-11	absent
360	111	2026-09-11	present
88	123	2026-09-09	present
95	123	2026-09-09	present
107	123	2026-09-09	present
258	123	2026-09-09	present
260	123	2026-09-09	present
261	123	2026-09-09	present
272	123	2026-09-09	present
273	123	2026-09-09	present
281	123	2026-09-09	present
284	123	2026-09-09	present
289	123	2026-09-09	present
291	123	2026-09-09	present
292	123	2026-09-09	present
293	123	2026-09-09	late
295	123	2026-09-09	present
298	123	2026-09-09	present
313	123	2026-09-09	absent
350	123	2026-09-09	present
352	123	2026-09-09	present
359	123	2026-09-09	present
230	128	2026-09-07	present
89	126	2026-09-09	present
96	126	2026-09-09	present
98	126	2026-09-09	present
99	126	2026-09-09	present
244	126	2026-09-09	present
246	126	2026-09-09	present
253	126	2026-09-09	present
256	126	2026-09-09	absent
257	126	2026-09-09	present
267	126	2026-09-09	present
274	126	2026-09-09	present
275	126	2026-09-09	late
276	126	2026-09-09	absent
277	126	2026-09-09	present
280	126	2026-09-09	present
282	126	2026-09-09	present
288	126	2026-09-09	present
296	126	2026-09-09	present
349	126	2026-09-09	present
358	126	2026-09-09	absent
16	142	2026-09-07	present
23	142	2026-09-07	present
59	142	2026-09-07	present
332	142	2026-09-07	present
340	142	2026-09-07	present
344	142	2026-09-07	present
123	152	2026-09-09	present
125	152	2026-09-09	absent
131	152	2026-09-09	absent
133	152	2026-09-09	absent
134	152	2026-09-09	present
135	152	2026-09-09	present
142	152	2026-09-09	present
145	152	2026-09-09	present
146	152	2026-09-09	absent
150	152	2026-09-09	present
154	152	2026-09-09	absent
156	152	2026-09-09	present
158	152	2026-09-09	present
159	152	2026-09-09	present
160	152	2026-09-09	present
181	152	2026-09-09	present
190	152	2026-09-09	present
200	152	2026-09-09	present
204	152	2026-09-09	present
209	152	2026-09-09	present
216	152	2026-09-09	present
219	152	2026-09-09	present
225	152	2026-09-09	present
227	152	2026-09-09	present
228	152	2026-09-09	present
2	157	2026-09-11	present
9	157	2026-09-11	present
22	157	2026-09-11	present
24	157	2026-09-11	present
28	157	2026-09-11	present
34	157	2026-09-11	late
37	157	2026-09-11	present
39	157	2026-09-11	present
44	157	2026-09-11	present
55	157	2026-09-11	present
60	157	2026-09-11	present
74	157	2026-09-11	absent
81	157	2026-09-11	absent
113	157	2026-09-11	present
304	157	2026-09-11	absent
308	157	2026-09-11	present
333	157	2026-09-11	present
335	157	2026-09-11	present
343	157	2026-09-11	present
345	157	2026-09-11	absent
3	136	2026-09-07	present
4	136	2026-09-07	present
5	136	2026-09-07	present
13	136	2026-09-07	present
17	136	2026-09-07	present
18	136	2026-09-07	present
21	136	2026-09-07	late
30	136	2026-09-07	present
35	136	2026-09-07	present
38	136	2026-09-07	present
46	136	2026-09-07	absent
48	136	2026-09-07	present
89	136	2026-09-07	present
91	136	2026-09-07	present
93	136	2026-09-07	present
94	136	2026-09-07	present
96	136	2026-09-07	present
110	136	2026-09-07	present
114	136	2026-09-07	present
189	136	2026-09-07	absent
197	136	2026-09-07	present
294	136	2026-09-07	absent
296	136	2026-09-07	present
301	136	2026-09-07	present
302	136	2026-09-07	present
303	136	2026-09-07	present
311	136	2026-09-07	present
316	136	2026-09-07	present
339	136	2026-09-07	present
342	136	2026-09-07	late
110	150	2026-09-11	present
122	150	2026-09-11	present
179	150	2026-09-11	present
189	150	2026-09-11	absent
214	150	2026-09-11	absent
244	150	2026-09-11	present
246	150	2026-09-11	absent
253	150	2026-09-11	present
256	150	2026-09-11	present
257	150	2026-09-11	present
264	150	2026-09-11	present
267	150	2026-09-11	present
276	150	2026-09-11	present
277	150	2026-09-11	present
279	150	2026-09-11	present
280	150	2026-09-11	present
282	150	2026-09-11	present
287	150	2026-09-11	present
288	150	2026-09-11	present
296	150	2026-09-11	late
299	150	2026-09-11	present
301	150	2026-09-11	late
302	150	2026-09-11	absent
305	150	2026-09-11	present
315	150	2026-09-11	present
329	150	2026-09-11	present
333	150	2026-09-11	present
335	150	2026-09-11	absent
339	150	2026-09-11	present
342	150	2026-09-11	present
22	140	2026-09-09	present
24	140	2026-09-09	present
55	140	2026-09-09	present
60	140	2026-09-09	present
73	140	2026-09-09	present
74	140	2026-09-09	present
81	140	2026-09-09	present
82	140	2026-09-09	present
216	140	2026-09-09	present
304	140	2026-09-09	present
305	140	2026-09-09	present
307	140	2026-09-09	present
308	140	2026-09-09	present
309	140	2026-09-09	present
329	140	2026-09-09	present
333	140	2026-09-09	present
338	140	2026-09-09	present
339	140	2026-09-09	present
341	140	2026-09-09	present
343	140	2026-09-09	present
14	139	2026-09-11	present
15	139	2026-09-11	present
19	139	2026-09-11	present
20	139	2026-09-11	present
51	139	2026-09-11	present
56	139	2026-09-11	absent
57	139	2026-09-11	present
76	139	2026-09-11	present
77	139	2026-09-11	absent
79	139	2026-09-11	absent
83	139	2026-09-11	present
225	139	2026-09-11	present
310	139	2026-09-11	present
328	139	2026-09-11	present
331	139	2026-09-11	present
336	139	2026-09-11	present
337	139	2026-09-11	present
346	139	2026-09-11	absent
347	139	2026-09-11	present
348	139	2026-09-11	present
40	164	2026-09-11	present
43	164	2026-09-11	late
157	164	2026-09-11	present
158	164	2026-09-11	absent
159	164	2026-09-11	present
160	164	2026-09-11	present
163	164	2026-09-11	present
164	164	2026-09-11	present
166	164	2026-09-11	present
168	164	2026-09-11	present
230	164	2026-09-11	absent
232	164	2026-09-11	absent
233	164	2026-09-11	present
234	164	2026-09-11	present
236	164	2026-09-11	present
237	164	2026-09-11	present
239	164	2026-09-11	present
240	164	2026-09-11	present
10	137	2026-09-09	present
16	137	2026-09-09	present
47	137	2026-09-09	present
92	137	2026-09-09	present
120	137	2026-09-09	present
314	137	2026-09-09	present
321	137	2026-09-09	present
340	137	2026-09-09	absent
344	137	2026-09-09	present
3	159	2026-09-09	present
5	159	2026-09-09	present
16	159	2026-09-09	present
18	159	2026-09-09	present
21	159	2026-09-09	present
30	159	2026-09-09	late
35	159	2026-09-09	present
48	159	2026-09-09	present
49	159	2026-09-09	present
53	159	2026-09-09	late
54	159	2026-09-09	present
78	159	2026-09-09	present
114	159	2026-09-09	present
189	159	2026-09-09	absent
311	159	2026-09-09	present
325	159	2026-09-09	present
326	159	2026-09-09	present
334	159	2026-09-09	present
342	159	2026-09-09	present
344	159	2026-09-09	present
13	141	2026-09-07	present
17	141	2026-09-07	absent
18	141	2026-09-07	present
21	141	2026-09-07	present
49	141	2026-09-07	absent
50	141	2026-09-07	present
52	141	2026-09-07	present
53	141	2026-09-07	present
54	141	2026-09-07	absent
75	141	2026-09-07	present
78	141	2026-09-07	present
80	141	2026-09-07	present
84	141	2026-09-07	present
301	141	2026-09-07	present
302	141	2026-09-07	present
303	141	2026-09-07	present
311	141	2026-09-07	present
325	141	2026-09-07	present
326	141	2026-09-07	present
334	141	2026-09-07	present
121	122	2026-09-11	present
123	122	2026-09-11	present
126	122	2026-09-11	present
128	122	2026-09-11	present
129	122	2026-09-11	present
132	122	2026-09-11	late
134	122	2026-09-11	present
135	122	2026-09-11	absent
136	122	2026-09-11	late
137	122	2026-09-11	present
140	122	2026-09-11	present
141	122	2026-09-11	present
142	122	2026-09-11	present
136	154	2026-09-11	present
149	154	2026-09-11	present
163	154	2026-09-11	present
165	154	2026-09-11	present
167	154	2026-09-11	present
184	154	2026-09-11	late
191	154	2026-09-11	present
192	154	2026-09-11	present
193	154	2026-09-11	present
195	154	2026-09-11	present
199	154	2026-09-11	present
218	154	2026-09-11	present
223	154	2026-09-11	present
28	145	2026-09-11	present
33	145	2026-09-11	present
61	145	2026-09-11	present
63	145	2026-09-11	absent
65	145	2026-09-11	present
67	145	2026-09-11	present
68	145	2026-09-11	present
71	145	2026-09-11	present
87	145	2026-09-11	present
89	145	2026-09-11	present
93	145	2026-09-11	late
96	145	2026-09-11	present
99	145	2026-09-11	absent
103	145	2026-09-11	present
104	145	2026-09-11	present
105	145	2026-09-11	absent
106	145	2026-09-11	present
296	145	2026-09-11	late
299	145	2026-09-11	present
315	145	2026-09-11	present
318	145	2026-09-11	present
319	145	2026-09-11	present
322	145	2026-09-11	present
323	145	2026-09-11	absent
324	145	2026-09-11	present
88	148	2026-09-07	present
111	148	2026-09-07	present
116	148	2026-09-07	present
242	148	2026-09-07	late
245	148	2026-09-07	present
258	148	2026-09-07	present
260	148	2026-09-07	present
261	148	2026-09-07	present
265	148	2026-09-07	present
272	148	2026-09-07	present
273	148	2026-09-07	present
281	148	2026-09-07	present
284	148	2026-09-07	absent
289	148	2026-09-07	present
291	148	2026-09-07	present
292	148	2026-09-07	present
293	148	2026-09-07	present
295	148	2026-09-07	present
298	148	2026-09-07	present
310	148	2026-09-07	present
313	148	2026-09-07	present
328	148	2026-09-07	present
330	148	2026-09-07	present
331	148	2026-09-07	present
336	148	2026-09-07	present
337	148	2026-09-07	present
338	148	2026-09-07	present
346	148	2026-09-07	present
347	148	2026-09-07	present
348	148	2026-09-07	absent
126	130	2026-09-09	present
128	130	2026-09-09	present
136	130	2026-09-09	present
140	130	2026-09-09	present
144	130	2026-09-09	present
149	130	2026-09-09	present
163	130	2026-09-09	present
165	130	2026-09-09	present
171	130	2026-09-09	present
193	130	2026-09-09	present
196	130	2026-09-09	absent
197	130	2026-09-09	present
198	130	2026-09-09	present
199	130	2026-09-09	present
202	130	2026-09-09	present
231	130	2026-09-09	present
237	130	2026-09-09	present
239	130	2026-09-09	present
240	130	2026-09-09	present
121	129	2026-09-11	present
124	129	2026-09-11	present
125	129	2026-09-11	present
129	129	2026-09-11	present
133	129	2026-09-11	absent
134	129	2026-09-11	absent
135	129	2026-09-11	present
137	129	2026-09-11	present
139	129	2026-09-11	present
146	129	2026-09-11	present
150	129	2026-09-11	present
153	129	2026-09-11	present
156	129	2026-09-11	present
157	129	2026-09-11	present
158	129	2026-09-11	present
160	129	2026-09-11	present
162	129	2026-09-11	present
166	129	2026-09-11	present
168	129	2026-09-11	absent
170	129	2026-09-11	present
172	129	2026-09-11	present
176	129	2026-09-11	present
200	129	2026-09-11	present
201	129	2026-09-11	present
203	129	2026-09-11	present
204	129	2026-09-11	present
229	129	2026-09-11	absent
232	129	2026-09-11	present
233	129	2026-09-11	present
236	129	2026-09-11	present
182	143	2026-09-11	absent
184	143	2026-09-11	present
186	143	2026-09-11	present
189	143	2026-09-11	present
191	143	2026-09-11	present
192	143	2026-09-11	present
205	143	2026-09-11	present
206	143	2026-09-11	present
207	143	2026-09-11	present
208	143	2026-09-11	late
209	143	2026-09-11	present
211	143	2026-09-11	present
213	143	2026-09-11	absent
214	143	2026-09-11	present
215	143	2026-09-11	present
218	143	2026-09-11	late
219	143	2026-09-11	present
220	143	2026-09-11	present
221	143	2026-09-11	present
222	143	2026-09-11	late
223	143	2026-09-11	present
224	143	2026-09-11	present
227	143	2026-09-11	present
228	143	2026-09-11	present
123	116	2026-09-14	absent
125	116	2026-09-14	present
131	116	2026-09-14	present
133	116	2026-09-14	present
134	116	2026-09-14	absent
137	116	2026-09-14	present
139	116	2026-09-14	present
142	116	2026-09-14	present
145	116	2026-09-14	present
146	116	2026-09-14	late
153	116	2026-09-14	present
155	116	2026-09-14	present
156	116	2026-09-14	absent
206	116	2026-09-14	absent
207	116	2026-09-14	present
209	116	2026-09-14	present
210	116	2026-09-14	late
229	116	2026-09-14	present
233	116	2026-09-14	present
235	116	2026-09-14	absent
30	146	2026-09-16	present
35	146	2026-09-16	present
62	146	2026-09-16	present
64	146	2026-09-16	absent
66	146	2026-09-16	present
91	146	2026-09-16	present
92	146	2026-09-16	present
94	146	2026-09-16	present
97	146	2026-09-16	present
98	146	2026-09-16	present
101	146	2026-09-16	present
102	146	2026-09-16	present
175	146	2026-09-16	present
294	146	2026-09-16	present
314	146	2026-09-16	present
316	146	2026-09-16	late
321	146	2026-09-16	present
1	162	2026-09-14	present
2	162	2026-09-14	present
4	162	2026-09-14	present
9	162	2026-09-14	present
13	162	2026-09-14	present
14	162	2026-09-14	present
15	162	2026-09-14	present
19	162	2026-09-14	late
20	162	2026-09-14	present
22	162	2026-09-14	present
24	162	2026-09-14	present
278	162	2026-09-14	present
281	162	2026-09-14	present
283	162	2026-09-14	absent
284	162	2026-09-14	present
286	162	2026-09-14	present
287	162	2026-09-14	present
350	162	2026-09-14	present
352	162	2026-09-14	present
353	162	2026-09-14	present
354	162	2026-09-14	present
355	162	2026-09-14	present
356	162	2026-09-14	absent
359	162	2026-09-14	present
360	162	2026-09-14	absent
3	132	2026-09-16	late
5	132	2026-09-16	present
6	132	2026-09-16	present
10	132	2026-09-16	present
11	132	2026-09-16	present
266	132	2026-09-16	present
267	132	2026-09-16	absent
271	132	2026-09-16	present
275	132	2026-09-16	present
276	132	2026-09-16	present
277	132	2026-09-16	present
279	132	2026-09-16	present
280	132	2026-09-16	present
288	132	2026-09-16	present
349	132	2026-09-16	late
351	132	2026-09-16	present
358	132	2026-09-16	present
47	115	2026-09-14	present
59	115	2026-09-14	present
66	115	2026-09-14	absent
120	115	2026-09-14	present
255	115	2026-09-14	present
270	115	2026-09-14	present
271	115	2026-09-14	present
332	115	2026-09-14	present
46	114	2026-09-16	absent
48	114	2026-09-16	present
49	114	2026-09-16	present
52	114	2026-09-16	present
53	114	2026-09-16	present
54	114	2026-09-16	present
62	114	2026-09-16	present
64	114	2026-09-16	present
78	114	2026-09-16	present
97	114	2026-09-16	present
98	114	2026-09-16	present
101	114	2026-09-16	present
102	114	2026-09-16	present
241	114	2026-09-16	present
243	114	2026-09-16	present
247	114	2026-09-16	present
250	114	2026-09-16	late
254	114	2026-09-16	present
257	114	2026-09-16	present
266	114	2026-09-16	present
325	114	2026-09-16	present
326	114	2026-09-16	absent
349	114	2026-09-16	present
351	114	2026-09-16	present
358	114	2026-09-16	present
33	112	2026-09-18	present
37	112	2026-09-18	present
39	112	2026-09-18	late
43	112	2026-09-18	present
44	112	2026-09-18	present
60	112	2026-09-18	present
67	112	2026-09-18	present
68	112	2026-09-18	late
70	112	2026-09-18	present
72	112	2026-09-18	present
74	112	2026-09-18	present
81	112	2026-09-18	present
82	112	2026-09-18	present
104	112	2026-09-18	present
245	112	2026-09-18	present
251	112	2026-09-18	present
252	112	2026-09-18	present
259	112	2026-09-18	absent
263	112	2026-09-18	present
269	112	2026-09-18	present
333	112	2026-09-18	present
354	112	2026-09-18	present
355	112	2026-09-18	present
356	112	2026-09-18	present
357	112	2026-09-18	present
19	156	2026-09-16	present
20	156	2026-09-16	present
26	156	2026-09-16	present
29	156	2026-09-16	present
40	156	2026-09-16	absent
43	156	2026-09-16	absent
45	156	2026-09-16	present
56	156	2026-09-16	present
76	156	2026-09-16	absent
79	156	2026-09-16	present
82	156	2026-09-16	present
115	156	2026-09-16	present
116	156	2026-09-16	absent
118	156	2026-09-16	absent
207	156	2026-09-16	present
307	156	2026-09-16	present
309	156	2026-09-16	absent
310	156	2026-09-16	present
336	156	2026-09-16	present
338	156	2026-09-16	present
2	135	2026-09-16	present
22	135	2026-09-16	present
24	135	2026-09-16	present
25	135	2026-09-16	present
26	135	2026-09-16	present
33	135	2026-09-16	present
37	135	2026-09-16	present
44	135	2026-09-16	present
86	135	2026-09-16	present
87	135	2026-09-16	absent
113	135	2026-09-16	late
115	135	2026-09-16	present
117	135	2026-09-16	present
118	135	2026-09-16	present
290	135	2026-09-16	present
299	135	2026-09-16	absent
300	135	2026-09-16	present
304	135	2026-09-16	present
305	135	2026-09-16	present
308	135	2026-09-16	absent
309	135	2026-09-16	absent
315	135	2026-09-16	absent
318	135	2026-09-16	absent
319	135	2026-09-16	late
320	135	2026-09-16	present
322	135	2026-09-16	present
323	135	2026-09-16	present
324	135	2026-09-16	present
341	135	2026-09-16	present
345	135	2026-09-16	present
62	127	2026-09-18	present
64	127	2026-09-18	late
66	127	2026-09-18	present
92	127	2026-09-18	present
94	127	2026-09-18	present
97	127	2026-09-18	absent
101	127	2026-09-18	present
102	127	2026-09-18	present
241	127	2026-09-18	present
243	127	2026-09-18	present
247	127	2026-09-18	present
250	127	2026-09-18	present
254	127	2026-09-18	present
270	127	2026-09-18	present
271	127	2026-09-18	absent
294	127	2026-09-18	present
314	127	2026-09-18	present
316	127	2026-09-18	present
321	127	2026-09-18	present
351	127	2026-09-18	present
67	124	2026-09-14	present
68	124	2026-09-14	present
70	124	2026-09-14	present
72	124	2026-09-14	present
85	124	2026-09-14	present
86	124	2026-09-14	present
87	124	2026-09-14	present
103	124	2026-09-14	present
104	124	2026-09-14	absent
245	124	2026-09-14	present
251	124	2026-09-14	present
265	124	2026-09-14	present
269	124	2026-09-14	present
290	124	2026-09-14	present
300	124	2026-09-14	late
319	124	2026-09-14	present
320	124	2026-09-14	present
323	124	2026-09-14	absent
354	124	2026-09-14	present
356	124	2026-09-14	present
113	149	2026-09-16	present
115	149	2026-09-16	present
117	149	2026-09-16	present
118	149	2026-09-16	present
129	149	2026-09-16	present
141	149	2026-09-16	present
152	149	2026-09-16	present
172	149	2026-09-16	present
178	149	2026-09-16	present
251	149	2026-09-16	present
252	149	2026-09-16	present
259	149	2026-09-16	present
263	149	2026-09-16	present
269	149	2026-09-16	present
278	149	2026-09-16	present
283	149	2026-09-16	present
286	149	2026-09-16	present
290	149	2026-09-16	absent
300	149	2026-09-16	present
304	149	2026-09-16	present
307	149	2026-09-16	present
308	149	2026-09-16	present
309	149	2026-09-16	absent
318	149	2026-09-16	present
322	149	2026-09-16	present
323	149	2026-09-16	present
324	149	2026-09-16	present
341	149	2026-09-16	present
343	149	2026-09-16	present
345	149	2026-09-16	present
61	161	2026-09-16	present
64	161	2026-09-16	present
96	161	2026-09-16	absent
184	161	2026-09-16	absent
185	161	2026-09-16	present
187	161	2026-09-16	present
190	161	2026-09-16	present
191	161	2026-09-16	present
206	161	2026-09-16	present
209	161	2026-09-16	present
210	161	2026-09-16	present
214	161	2026-09-16	absent
215	161	2026-09-16	absent
216	161	2026-09-16	present
219	161	2026-09-16	late
221	161	2026-09-16	present
222	161	2026-09-16	present
223	161	2026-09-16	absent
224	161	2026-09-16	present
225	161	2026-09-16	present
226	161	2026-09-16	present
227	161	2026-09-16	present
48	121	2026-09-14	late
49	121	2026-09-14	absent
53	121	2026-09-14	present
59	121	2026-09-14	present
66	121	2026-09-14	present
78	121	2026-09-14	present
92	121	2026-09-14	present
102	121	2026-09-14	present
120	121	2026-09-14	present
247	121	2026-09-14	present
255	121	2026-09-14	present
126	117	2026-09-16	absent
130	117	2026-09-16	present
132	117	2026-09-16	present
140	117	2026-09-16	present
144	117	2026-09-16	present
211	117	2026-09-16	present
213	117	2026-09-16	present
215	117	2026-09-16	present
231	117	2026-09-16	present
237	117	2026-09-16	present
240	117	2026-09-16	present
61	125	2026-09-14	present
63	125	2026-09-14	absent
65	125	2026-09-14	present
71	125	2026-09-14	present
93	125	2026-09-14	present
105	125	2026-09-14	absent
252	125	2026-09-14	late
259	125	2026-09-14	present
263	125	2026-09-14	present
264	125	2026-09-14	present
278	125	2026-09-14	present
286	125	2026-09-14	present
287	125	2026-09-14	absent
299	125	2026-09-14	present
315	125	2026-09-14	present
318	125	2026-09-14	absent
322	125	2026-09-14	present
324	125	2026-09-14	present
353	125	2026-09-14	absent
357	125	2026-09-14	present
25	119	2026-09-16	present
28	119	2026-09-16	present
33	119	2026-09-16	present
34	119	2026-09-16	present
37	119	2026-09-16	late
39	119	2026-09-16	present
44	119	2026-09-16	present
55	119	2026-09-16	present
60	119	2026-09-16	present
61	119	2026-09-16	present
63	119	2026-09-16	present
67	119	2026-09-16	present
68	119	2026-09-16	present
70	119	2026-09-16	present
71	119	2026-09-16	present
73	119	2026-09-16	present
74	119	2026-09-16	present
81	119	2026-09-16	present
87	119	2026-09-16	present
93	119	2026-09-16	present
103	119	2026-09-16	present
104	119	2026-09-16	present
105	119	2026-09-16	present
113	119	2026-09-16	present
117	119	2026-09-16	absent
118	119	2026-09-16	present
251	119	2026-09-16	late
252	119	2026-09-16	present
259	119	2026-09-16	present
264	119	2026-09-16	present
38	113	2026-09-14	present
50	113	2026-09-14	present
55	113	2026-09-14	present
63	113	2026-09-14	absent
65	113	2026-09-14	absent
71	113	2026-09-14	present
73	113	2026-09-14	present
75	113	2026-09-14	present
80	113	2026-09-14	present
84	113	2026-09-14	absent
99	113	2026-09-14	present
105	113	2026-09-14	present
106	113	2026-09-14	present
244	113	2026-09-14	present
246	113	2026-09-14	present
253	113	2026-09-14	present
256	113	2026-09-14	present
264	113	2026-09-14	present
267	113	2026-09-14	present
274	113	2026-09-14	present
275	113	2026-09-14	present
276	113	2026-09-14	present
329	113	2026-09-14	present
335	113	2026-09-14	present
353	113	2026-09-14	present
126	153	2026-09-14	present
128	153	2026-09-14	present
130	153	2026-09-14	absent
137	153	2026-09-14	present
139	153	2026-09-14	present
144	153	2026-09-14	present
147	153	2026-09-14	present
153	153	2026-09-14	present
162	153	2026-09-14	present
164	153	2026-09-14	present
171	153	2026-09-14	late
175	153	2026-09-14	present
182	153	2026-09-14	present
183	153	2026-09-14	present
186	153	2026-09-14	present
196	153	2026-09-14	present
197	153	2026-09-14	present
198	153	2026-09-14	absent
202	153	2026-09-14	absent
206	153	2026-09-14	present
208	153	2026-09-14	absent
210	153	2026-09-14	present
211	153	2026-09-14	late
224	153	2026-09-14	present
226	153	2026-09-14	present
170	147	2026-09-18	present
171	147	2026-09-18	present
176	147	2026-09-18	present
177	147	2026-09-18	late
193	147	2026-09-18	present
195	147	2026-09-18	present
196	147	2026-09-18	present
199	147	2026-09-18	absent
200	147	2026-09-18	present
201	147	2026-09-18	present
202	147	2026-09-18	present
203	147	2026-09-18	present
204	147	2026-09-18	present
30	120	2026-09-18	absent
35	120	2026-09-18	present
38	120	2026-09-18	absent
46	120	2026-09-18	absent
50	120	2026-09-18	present
52	120	2026-09-18	absent
54	120	2026-09-18	present
64	120	2026-09-18	absent
75	120	2026-09-18	present
80	120	2026-09-18	present
84	120	2026-09-18	present
89	120	2026-09-18	present
91	120	2026-09-18	late
94	120	2026-09-18	present
96	120	2026-09-18	present
97	120	2026-09-18	present
98	120	2026-09-18	present
99	120	2026-09-18	present
101	120	2026-09-18	present
106	120	2026-09-18	present
114	120	2026-09-18	present
130	120	2026-09-18	present
241	120	2026-09-18	absent
243	120	2026-09-18	present
244	120	2026-09-18	present
250	120	2026-09-18	present
253	120	2026-09-18	present
254	120	2026-09-18	present
256	120	2026-09-18	present
257	120	2026-09-18	present
6	160	2026-09-14	present
10	160	2026-09-14	present
11	160	2026-09-14	present
23	160	2026-09-14	present
47	160	2026-09-14	present
59	160	2026-09-14	present
120	160	2026-09-14	late
332	160	2026-09-14	present
340	160	2026-09-14	present
1	131	2026-09-18	present
2	131	2026-09-18	present
4	131	2026-09-18	present
9	131	2026-09-18	absent
12	131	2026-09-18	present
154	131	2026-09-18	present
236	131	2026-09-18	present
265	131	2026-09-18	present
269	131	2026-09-18	present
272	131	2026-09-18	present
273	131	2026-09-18	present
274	131	2026-09-18	present
278	131	2026-09-18	absent
281	131	2026-09-18	present
283	131	2026-09-18	present
284	131	2026-09-18	present
286	131	2026-09-18	present
287	131	2026-09-18	present
352	131	2026-09-18	late
354	131	2026-09-18	present
355	131	2026-09-18	present
356	131	2026-09-18	present
357	131	2026-09-18	late
359	131	2026-09-18	late
360	131	2026-09-18	present
66	151	2026-09-14	absent
114	151	2026-09-14	present
120	151	2026-09-14	present
151	151	2026-09-14	present
241	151	2026-09-14	present
243	151	2026-09-14	present
247	151	2026-09-14	present
250	151	2026-09-14	present
254	151	2026-09-14	present
255	151	2026-09-14	present
266	151	2026-09-14	present
270	151	2026-09-14	present
271	151	2026-09-14	present
294	151	2026-09-14	present
303	151	2026-09-14	present
311	151	2026-09-14	present
314	151	2026-09-14	absent
316	151	2026-09-14	present
321	151	2026-09-14	present
325	151	2026-09-14	present
326	151	2026-09-14	present
332	151	2026-09-14	present
334	151	2026-09-14	present
340	151	2026-09-14	absent
344	151	2026-09-14	present
52	138	2026-09-18	present
169	138	2026-09-18	absent
170	138	2026-09-18	present
171	138	2026-09-18	present
172	138	2026-09-18	present
176	138	2026-09-18	absent
179	138	2026-09-18	present
193	138	2026-09-18	present
198	138	2026-09-18	late
199	138	2026-09-18	present
201	138	2026-09-18	present
203	138	2026-09-18	absent
204	138	2026-09-18	present
1	134	2026-09-14	absent
12	134	2026-09-14	present
14	134	2026-09-14	present
15	134	2026-09-14	present
19	134	2026-09-14	present
20	134	2026-09-14	present
27	134	2026-09-14	present
29	134	2026-09-14	present
32	134	2026-09-14	present
40	134	2026-09-14	present
45	134	2026-09-14	present
85	134	2026-09-14	present
88	134	2026-09-14	present
95	134	2026-09-14	present
111	134	2026-09-14	present
116	134	2026-09-14	present
185	134	2026-09-14	present
289	134	2026-09-14	absent
291	134	2026-09-14	absent
292	134	2026-09-14	absent
293	134	2026-09-14	present
295	134	2026-09-14	present
298	134	2026-09-14	present
307	134	2026-09-14	present
310	134	2026-09-14	late
313	134	2026-09-14	present
337	134	2026-09-14	present
338	134	2026-09-14	present
346	134	2026-09-14	present
348	134	2026-09-14	present
25	144	2026-09-16	present
26	144	2026-09-16	present
27	144	2026-09-16	present
29	144	2026-09-16	present
32	144	2026-09-16	absent
34	144	2026-09-16	absent
70	144	2026-09-16	present
72	144	2026-09-16	present
83	144	2026-09-16	present
85	144	2026-09-16	present
86	144	2026-09-16	late
88	144	2026-09-16	present
95	144	2026-09-16	present
107	144	2026-09-16	present
178	144	2026-09-16	present
289	144	2026-09-16	late
290	144	2026-09-16	present
291	144	2026-09-16	present
292	144	2026-09-16	absent
293	144	2026-09-16	present
295	144	2026-09-16	present
298	144	2026-09-16	present
300	144	2026-09-16	present
313	144	2026-09-16	present
320	144	2026-09-16	present
3	163	2026-09-16	present
5	163	2026-09-16	present
6	163	2026-09-16	absent
10	163	2026-09-16	present
11	163	2026-09-16	present
16	163	2026-09-16	present
17	163	2026-09-16	present
18	163	2026-09-16	absent
21	163	2026-09-16	present
23	163	2026-09-16	present
167	163	2026-09-16	absent
277	163	2026-09-16	absent
279	163	2026-09-16	present
280	163	2026-09-16	present
282	163	2026-09-16	present
288	163	2026-09-16	present
349	163	2026-09-16	absent
351	163	2026-09-16	present
358	163	2026-09-16	present
4	158	2026-09-14	present
13	158	2026-09-14	present
17	158	2026-09-14	absent
38	158	2026-09-14	present
46	158	2026-09-14	present
50	158	2026-09-14	present
52	158	2026-09-14	present
73	158	2026-09-14	present
75	158	2026-09-14	present
80	158	2026-09-14	absent
84	158	2026-09-14	present
93	158	2026-09-14	present
110	158	2026-09-14	present
182	158	2026-09-14	present
208	158	2026-09-14	present
301	158	2026-09-14	present
302	158	2026-09-14	absent
305	158	2026-09-14	absent
329	158	2026-09-14	present
339	158	2026-09-14	present
1	155	2026-09-18	late
12	155	2026-09-18	present
14	155	2026-09-18	present
15	155	2026-09-18	present
27	155	2026-09-18	absent
32	155	2026-09-18	present
41	155	2026-09-18	present
51	155	2026-09-18	present
57	155	2026-09-18	present
77	155	2026-09-18	present
83	155	2026-09-18	present
88	155	2026-09-18	present
111	155	2026-09-18	present
328	155	2026-09-18	present
330	155	2026-09-18	present
331	155	2026-09-18	present
337	155	2026-09-18	present
346	155	2026-09-18	absent
347	155	2026-09-18	present
348	155	2026-09-18	absent
15	118	2026-09-16	late
26	118	2026-09-16	absent
27	118	2026-09-16	present
29	118	2026-09-16	present
32	118	2026-09-16	present
40	118	2026-09-16	late
41	118	2026-09-16	present
43	118	2026-09-16	present
45	118	2026-09-16	late
51	118	2026-09-16	present
56	118	2026-09-16	present
57	118	2026-09-16	absent
72	118	2026-09-16	present
76	118	2026-09-16	present
77	118	2026-09-16	absent
79	118	2026-09-16	present
82	118	2026-09-16	absent
83	118	2026-09-16	present
85	118	2026-09-16	present
88	118	2026-09-16	present
95	118	2026-09-16	present
107	118	2026-09-16	absent
111	118	2026-09-16	present
115	118	2026-09-16	present
116	118	2026-09-16	absent
242	118	2026-09-16	absent
245	118	2026-09-16	present
258	118	2026-09-16	present
260	118	2026-09-16	present
261	118	2026-09-16	present
147	133	2026-09-18	present
150	133	2026-09-18	present
151	133	2026-09-18	present
155	133	2026-09-18	present
156	133	2026-09-18	present
157	133	2026-09-18	present
158	133	2026-09-18	present
159	133	2026-09-18	present
160	133	2026-09-18	present
163	133	2026-09-18	present
164	133	2026-09-18	present
165	133	2026-09-18	present
168	133	2026-09-18	present
229	133	2026-09-18	present
231	133	2026-09-18	present
232	133	2026-09-18	absent
234	133	2026-09-18	present
235	133	2026-09-18	present
237	133	2026-09-18	present
240	133	2026-09-18	absent
40	111	2026-09-18	present
41	111	2026-09-18	present
45	111	2026-09-18	present
51	111	2026-09-18	late
56	111	2026-09-18	present
57	111	2026-09-18	absent
76	111	2026-09-18	present
77	111	2026-09-18	present
79	111	2026-09-18	present
83	111	2026-09-18	absent
107	111	2026-09-18	present
242	111	2026-09-18	present
258	111	2026-09-18	present
261	111	2026-09-18	present
265	111	2026-09-18	present
272	111	2026-09-18	present
273	111	2026-09-18	present
328	111	2026-09-18	late
330	111	2026-09-18	present
331	111	2026-09-18	present
336	111	2026-09-18	present
350	111	2026-09-18	absent
352	111	2026-09-18	present
359	111	2026-09-18	present
360	111	2026-09-18	present
88	123	2026-09-16	present
95	123	2026-09-16	present
107	123	2026-09-16	present
258	123	2026-09-16	present
260	123	2026-09-16	late
261	123	2026-09-16	present
272	123	2026-09-16	present
273	123	2026-09-16	present
281	123	2026-09-16	present
284	123	2026-09-16	present
289	123	2026-09-16	present
291	123	2026-09-16	present
292	123	2026-09-16	present
293	123	2026-09-16	present
295	123	2026-09-16	present
298	123	2026-09-16	present
313	123	2026-09-16	present
350	123	2026-09-16	present
352	123	2026-09-16	present
359	123	2026-09-16	present
230	128	2026-09-14	present
89	126	2026-09-16	absent
96	126	2026-09-16	present
98	126	2026-09-16	present
99	126	2026-09-16	present
244	126	2026-09-16	absent
246	126	2026-09-16	present
253	126	2026-09-16	present
256	126	2026-09-16	present
257	126	2026-09-16	present
267	126	2026-09-16	present
274	126	2026-09-16	absent
275	126	2026-09-16	present
276	126	2026-09-16	present
277	126	2026-09-16	absent
280	126	2026-09-16	present
282	126	2026-09-16	present
288	126	2026-09-16	present
296	126	2026-09-16	present
349	126	2026-09-16	present
358	126	2026-09-16	present
16	142	2026-09-14	present
23	142	2026-09-14	present
59	142	2026-09-14	absent
332	142	2026-09-14	present
340	142	2026-09-14	present
344	142	2026-09-14	present
123	152	2026-09-16	present
125	152	2026-09-16	absent
131	152	2026-09-16	present
133	152	2026-09-16	present
134	152	2026-09-16	late
135	152	2026-09-16	present
142	152	2026-09-16	absent
145	152	2026-09-16	present
146	152	2026-09-16	present
150	152	2026-09-16	present
154	152	2026-09-16	present
156	152	2026-09-16	present
158	152	2026-09-16	present
159	152	2026-09-16	present
160	152	2026-09-16	late
181	152	2026-09-16	present
190	152	2026-09-16	present
200	152	2026-09-16	present
204	152	2026-09-16	present
209	152	2026-09-16	present
216	152	2026-09-16	present
219	152	2026-09-16	present
225	152	2026-09-16	present
227	152	2026-09-16	present
228	152	2026-09-16	absent
2	157	2026-09-18	present
9	157	2026-09-18	present
22	157	2026-09-18	absent
24	157	2026-09-18	present
28	157	2026-09-18	present
34	157	2026-09-18	present
37	157	2026-09-18	present
39	157	2026-09-18	present
44	157	2026-09-18	absent
55	157	2026-09-18	present
60	157	2026-09-18	present
74	157	2026-09-18	late
81	157	2026-09-18	present
113	157	2026-09-18	present
304	157	2026-09-18	present
308	157	2026-09-18	present
333	157	2026-09-18	present
335	157	2026-09-18	present
343	157	2026-09-18	absent
345	157	2026-09-18	late
3	136	2026-09-14	present
4	136	2026-09-14	present
5	136	2026-09-14	present
13	136	2026-09-14	present
17	136	2026-09-14	present
18	136	2026-09-14	present
21	136	2026-09-14	absent
30	136	2026-09-14	absent
35	136	2026-09-14	present
38	136	2026-09-14	present
46	136	2026-09-14	present
48	136	2026-09-14	present
89	136	2026-09-14	present
91	136	2026-09-14	present
93	136	2026-09-14	present
94	136	2026-09-14	present
96	136	2026-09-14	present
110	136	2026-09-14	present
114	136	2026-09-14	present
189	136	2026-09-14	late
197	136	2026-09-14	present
294	136	2026-09-14	absent
296	136	2026-09-14	present
301	136	2026-09-14	absent
302	136	2026-09-14	absent
303	136	2026-09-14	present
311	136	2026-09-14	present
316	136	2026-09-14	present
339	136	2026-09-14	present
342	136	2026-09-14	present
110	150	2026-09-18	present
122	150	2026-09-18	present
179	150	2026-09-18	absent
189	150	2026-09-18	absent
214	150	2026-09-18	present
244	150	2026-09-18	present
246	150	2026-09-18	present
253	150	2026-09-18	present
256	150	2026-09-18	present
257	150	2026-09-18	present
264	150	2026-09-18	absent
267	150	2026-09-18	present
276	150	2026-09-18	absent
277	150	2026-09-18	present
279	150	2026-09-18	present
280	150	2026-09-18	present
282	150	2026-09-18	present
287	150	2026-09-18	present
288	150	2026-09-18	present
296	150	2026-09-18	present
299	150	2026-09-18	present
301	150	2026-09-18	present
302	150	2026-09-18	present
305	150	2026-09-18	absent
315	150	2026-09-18	present
329	150	2026-09-18	present
333	150	2026-09-18	present
335	150	2026-09-18	present
339	150	2026-09-18	present
342	150	2026-09-18	present
22	140	2026-09-16	late
24	140	2026-09-16	present
55	140	2026-09-16	present
60	140	2026-09-16	absent
73	140	2026-09-16	present
74	140	2026-09-16	absent
81	140	2026-09-16	present
82	140	2026-09-16	present
216	140	2026-09-16	absent
304	140	2026-09-16	absent
305	140	2026-09-16	absent
307	140	2026-09-16	present
308	140	2026-09-16	present
309	140	2026-09-16	present
329	140	2026-09-16	present
333	140	2026-09-16	present
338	140	2026-09-16	present
339	140	2026-09-16	absent
341	140	2026-09-16	present
343	140	2026-09-16	present
14	139	2026-09-18	present
15	139	2026-09-18	present
19	139	2026-09-18	present
20	139	2026-09-18	present
51	139	2026-09-18	absent
56	139	2026-09-18	present
57	139	2026-09-18	present
76	139	2026-09-18	present
77	139	2026-09-18	present
79	139	2026-09-18	present
83	139	2026-09-18	present
225	139	2026-09-18	present
310	139	2026-09-18	present
328	139	2026-09-18	present
331	139	2026-09-18	present
336	139	2026-09-18	absent
337	139	2026-09-18	absent
346	139	2026-09-18	absent
347	139	2026-09-18	present
348	139	2026-09-18	present
40	164	2026-09-18	absent
43	164	2026-09-18	present
157	164	2026-09-18	present
158	164	2026-09-18	present
159	164	2026-09-18	absent
160	164	2026-09-18	present
163	164	2026-09-18	present
164	164	2026-09-18	present
166	164	2026-09-18	present
168	164	2026-09-18	present
230	164	2026-09-18	present
232	164	2026-09-18	present
233	164	2026-09-18	absent
234	164	2026-09-18	present
236	164	2026-09-18	present
237	164	2026-09-18	late
239	164	2026-09-18	present
240	164	2026-09-18	present
10	137	2026-09-16	present
16	137	2026-09-16	present
47	137	2026-09-16	present
92	137	2026-09-16	present
120	137	2026-09-16	present
314	137	2026-09-16	present
321	137	2026-09-16	late
340	137	2026-09-16	present
344	137	2026-09-16	late
3	159	2026-09-16	present
5	159	2026-09-16	present
16	159	2026-09-16	present
18	159	2026-09-16	absent
21	159	2026-09-16	present
30	159	2026-09-16	present
35	159	2026-09-16	present
48	159	2026-09-16	present
49	159	2026-09-16	present
53	159	2026-09-16	absent
54	159	2026-09-16	present
78	159	2026-09-16	present
114	159	2026-09-16	present
189	159	2026-09-16	present
311	159	2026-09-16	present
325	159	2026-09-16	present
326	159	2026-09-16	present
334	159	2026-09-16	present
342	159	2026-09-16	present
344	159	2026-09-16	present
13	141	2026-09-14	present
17	141	2026-09-14	present
18	141	2026-09-14	absent
21	141	2026-09-14	present
49	141	2026-09-14	present
50	141	2026-09-14	present
52	141	2026-09-14	present
53	141	2026-09-14	present
54	141	2026-09-14	absent
75	141	2026-09-14	present
78	141	2026-09-14	present
80	141	2026-09-14	present
84	141	2026-09-14	absent
301	141	2026-09-14	present
302	141	2026-09-14	present
303	141	2026-09-14	present
311	141	2026-09-14	present
325	141	2026-09-14	absent
326	141	2026-09-14	present
334	141	2026-09-14	present
121	122	2026-09-18	present
123	122	2026-09-18	absent
126	122	2026-09-18	absent
128	122	2026-09-18	present
129	122	2026-09-18	late
132	122	2026-09-18	absent
134	122	2026-09-18	absent
135	122	2026-09-18	present
136	122	2026-09-18	present
137	122	2026-09-18	present
140	122	2026-09-18	present
141	122	2026-09-18	present
142	122	2026-09-18	present
136	154	2026-09-18	present
149	154	2026-09-18	present
163	154	2026-09-18	present
165	154	2026-09-18	present
167	154	2026-09-18	present
184	154	2026-09-18	absent
191	154	2026-09-18	present
192	154	2026-09-18	present
193	154	2026-09-18	present
195	154	2026-09-18	present
199	154	2026-09-18	present
218	154	2026-09-18	present
223	154	2026-09-18	present
28	145	2026-09-18	present
33	145	2026-09-18	present
61	145	2026-09-18	present
63	145	2026-09-18	late
65	145	2026-09-18	present
67	145	2026-09-18	present
68	145	2026-09-18	late
71	145	2026-09-18	present
87	145	2026-09-18	present
89	145	2026-09-18	present
93	145	2026-09-18	present
96	145	2026-09-18	present
99	145	2026-09-18	present
103	145	2026-09-18	present
104	145	2026-09-18	present
105	145	2026-09-18	present
106	145	2026-09-18	present
296	145	2026-09-18	late
299	145	2026-09-18	present
315	145	2026-09-18	present
318	145	2026-09-18	present
319	145	2026-09-18	present
322	145	2026-09-18	present
323	145	2026-09-18	present
324	145	2026-09-18	late
88	148	2026-09-14	present
111	148	2026-09-14	present
116	148	2026-09-14	present
242	148	2026-09-14	present
245	148	2026-09-14	present
258	148	2026-09-14	absent
260	148	2026-09-14	absent
261	148	2026-09-14	present
265	148	2026-09-14	present
272	148	2026-09-14	present
273	148	2026-09-14	late
281	148	2026-09-14	present
284	148	2026-09-14	present
289	148	2026-09-14	present
291	148	2026-09-14	late
292	148	2026-09-14	present
293	148	2026-09-14	absent
295	148	2026-09-14	present
298	148	2026-09-14	present
310	148	2026-09-14	present
313	148	2026-09-14	present
328	148	2026-09-14	absent
330	148	2026-09-14	present
331	148	2026-09-14	absent
336	148	2026-09-14	present
337	148	2026-09-14	present
338	148	2026-09-14	present
346	148	2026-09-14	present
347	148	2026-09-14	present
348	148	2026-09-14	present
126	130	2026-09-16	present
128	130	2026-09-16	present
136	130	2026-09-16	present
140	130	2026-09-16	present
144	130	2026-09-16	present
149	130	2026-09-16	absent
163	130	2026-09-16	late
165	130	2026-09-16	present
171	130	2026-09-16	absent
193	130	2026-09-16	present
196	130	2026-09-16	present
197	130	2026-09-16	absent
198	130	2026-09-16	present
199	130	2026-09-16	late
202	130	2026-09-16	present
231	130	2026-09-16	present
237	130	2026-09-16	late
239	130	2026-09-16	present
240	130	2026-09-16	present
121	129	2026-09-18	absent
124	129	2026-09-18	absent
125	129	2026-09-18	late
129	129	2026-09-18	absent
133	129	2026-09-18	present
134	129	2026-09-18	absent
135	129	2026-09-18	late
137	129	2026-09-18	present
139	129	2026-09-18	present
146	129	2026-09-18	present
150	129	2026-09-18	present
153	129	2026-09-18	present
156	129	2026-09-18	present
157	129	2026-09-18	present
158	129	2026-09-18	absent
160	129	2026-09-18	present
162	129	2026-09-18	present
166	129	2026-09-18	present
168	129	2026-09-18	absent
170	129	2026-09-18	present
172	129	2026-09-18	present
176	129	2026-09-18	present
200	129	2026-09-18	present
201	129	2026-09-18	absent
203	129	2026-09-18	present
204	129	2026-09-18	absent
229	129	2026-09-18	present
232	129	2026-09-18	present
233	129	2026-09-18	present
236	129	2026-09-18	present
182	143	2026-09-18	present
184	143	2026-09-18	present
186	143	2026-09-18	present
189	143	2026-09-18	present
191	143	2026-09-18	present
192	143	2026-09-18	present
205	143	2026-09-18	present
206	143	2026-09-18	present
207	143	2026-09-18	present
208	143	2026-09-18	present
209	143	2026-09-18	present
211	143	2026-09-18	present
213	143	2026-09-18	absent
214	143	2026-09-18	present
215	143	2026-09-18	present
218	143	2026-09-18	late
219	143	2026-09-18	present
220	143	2026-09-18	present
221	143	2026-09-18	present
222	143	2026-09-18	absent
223	143	2026-09-18	late
224	143	2026-09-18	present
227	143	2026-09-18	present
228	143	2026-09-18	present
123	116	2026-09-21	present
125	116	2026-09-21	present
131	116	2026-09-21	present
133	116	2026-09-21	present
134	116	2026-09-21	absent
137	116	2026-09-21	late
139	116	2026-09-21	present
142	116	2026-09-21	present
145	116	2026-09-21	present
146	116	2026-09-21	present
153	116	2026-09-21	present
155	116	2026-09-21	late
156	116	2026-09-21	present
206	116	2026-09-21	present
207	116	2026-09-21	present
209	116	2026-09-21	absent
210	116	2026-09-21	present
229	116	2026-09-21	present
233	116	2026-09-21	present
235	116	2026-09-21	absent
30	146	2026-09-23	present
35	146	2026-09-23	present
62	146	2026-09-23	present
64	146	2026-09-23	present
66	146	2026-09-23	present
91	146	2026-09-23	present
92	146	2026-09-23	absent
94	146	2026-09-23	present
97	146	2026-09-23	absent
98	146	2026-09-23	present
101	146	2026-09-23	present
102	146	2026-09-23	present
175	146	2026-09-23	present
294	146	2026-09-23	absent
314	146	2026-09-23	present
316	146	2026-09-23	present
321	146	2026-09-23	absent
1	162	2026-09-21	present
2	162	2026-09-21	present
4	162	2026-09-21	present
9	162	2026-09-21	present
13	162	2026-09-21	present
14	162	2026-09-21	present
15	162	2026-09-21	present
19	162	2026-09-21	present
20	162	2026-09-21	absent
22	162	2026-09-21	present
24	162	2026-09-21	present
278	162	2026-09-21	present
281	162	2026-09-21	present
283	162	2026-09-21	present
284	162	2026-09-21	absent
286	162	2026-09-21	present
287	162	2026-09-21	present
350	162	2026-09-21	present
352	162	2026-09-21	absent
353	162	2026-09-21	present
354	162	2026-09-21	present
355	162	2026-09-21	present
356	162	2026-09-21	late
359	162	2026-09-21	present
360	162	2026-09-21	present
3	132	2026-09-23	present
5	132	2026-09-23	present
6	132	2026-09-23	late
10	132	2026-09-23	present
11	132	2026-09-23	absent
266	132	2026-09-23	late
267	132	2026-09-23	present
271	132	2026-09-23	present
275	132	2026-09-23	present
276	132	2026-09-23	absent
277	132	2026-09-23	present
279	132	2026-09-23	present
280	132	2026-09-23	absent
288	132	2026-09-23	present
349	132	2026-09-23	present
351	132	2026-09-23	absent
358	132	2026-09-23	present
47	115	2026-09-21	present
59	115	2026-09-21	absent
66	115	2026-09-21	absent
120	115	2026-09-21	present
255	115	2026-09-21	late
270	115	2026-09-21	present
271	115	2026-09-21	present
332	115	2026-09-21	present
46	114	2026-09-23	present
48	114	2026-09-23	present
49	114	2026-09-23	present
52	114	2026-09-23	present
53	114	2026-09-23	present
54	114	2026-09-23	present
62	114	2026-09-23	present
64	114	2026-09-23	late
78	114	2026-09-23	present
97	114	2026-09-23	present
98	114	2026-09-23	present
101	114	2026-09-23	present
102	114	2026-09-23	absent
241	114	2026-09-23	late
243	114	2026-09-23	present
247	114	2026-09-23	late
250	114	2026-09-23	present
254	114	2026-09-23	present
257	114	2026-09-23	present
266	114	2026-09-23	present
325	114	2026-09-23	absent
326	114	2026-09-23	absent
349	114	2026-09-23	absent
351	114	2026-09-23	late
358	114	2026-09-23	present
33	112	2026-09-25	absent
37	112	2026-09-25	present
39	112	2026-09-25	present
43	112	2026-09-25	present
44	112	2026-09-25	present
60	112	2026-09-25	present
67	112	2026-09-25	late
68	112	2026-09-25	present
70	112	2026-09-25	absent
72	112	2026-09-25	present
74	112	2026-09-25	present
81	112	2026-09-25	absent
82	112	2026-09-25	absent
104	112	2026-09-25	absent
245	112	2026-09-25	present
251	112	2026-09-25	present
252	112	2026-09-25	present
259	112	2026-09-25	present
263	112	2026-09-25	late
269	112	2026-09-25	present
333	112	2026-09-25	present
354	112	2026-09-25	present
355	112	2026-09-25	present
356	112	2026-09-25	late
357	112	2026-09-25	present
19	156	2026-09-23	present
20	156	2026-09-23	present
26	156	2026-09-23	present
29	156	2026-09-23	late
40	156	2026-09-23	present
43	156	2026-09-23	absent
45	156	2026-09-23	present
56	156	2026-09-23	present
76	156	2026-09-23	late
79	156	2026-09-23	present
82	156	2026-09-23	present
115	156	2026-09-23	present
116	156	2026-09-23	present
118	156	2026-09-23	present
207	156	2026-09-23	present
307	156	2026-09-23	present
309	156	2026-09-23	present
310	156	2026-09-23	present
336	156	2026-09-23	absent
338	156	2026-09-23	present
2	135	2026-09-23	absent
22	135	2026-09-23	present
24	135	2026-09-23	present
25	135	2026-09-23	present
26	135	2026-09-23	present
33	135	2026-09-23	present
37	135	2026-09-23	present
44	135	2026-09-23	present
86	135	2026-09-23	present
87	135	2026-09-23	present
113	135	2026-09-23	present
115	135	2026-09-23	present
117	135	2026-09-23	present
118	135	2026-09-23	present
290	135	2026-09-23	present
299	135	2026-09-23	present
300	135	2026-09-23	present
304	135	2026-09-23	present
305	135	2026-09-23	present
308	135	2026-09-23	present
309	135	2026-09-23	present
315	135	2026-09-23	absent
318	135	2026-09-23	present
319	135	2026-09-23	present
320	135	2026-09-23	late
322	135	2026-09-23	present
323	135	2026-09-23	present
324	135	2026-09-23	present
341	135	2026-09-23	present
345	135	2026-09-23	present
62	127	2026-09-25	absent
64	127	2026-09-25	present
66	127	2026-09-25	present
92	127	2026-09-25	present
94	127	2026-09-25	present
97	127	2026-09-25	present
101	127	2026-09-25	present
102	127	2026-09-25	present
241	127	2026-09-25	present
243	127	2026-09-25	present
247	127	2026-09-25	absent
250	127	2026-09-25	present
254	127	2026-09-25	present
270	127	2026-09-25	present
271	127	2026-09-25	absent
294	127	2026-09-25	absent
314	127	2026-09-25	present
316	127	2026-09-25	present
321	127	2026-09-25	present
351	127	2026-09-25	present
67	124	2026-09-21	present
68	124	2026-09-21	present
70	124	2026-09-21	present
72	124	2026-09-21	present
85	124	2026-09-21	present
86	124	2026-09-21	present
87	124	2026-09-21	present
103	124	2026-09-21	late
104	124	2026-09-21	present
245	124	2026-09-21	present
251	124	2026-09-21	present
265	124	2026-09-21	present
269	124	2026-09-21	present
290	124	2026-09-21	present
300	124	2026-09-21	present
319	124	2026-09-21	present
320	124	2026-09-21	present
323	124	2026-09-21	present
354	124	2026-09-21	present
356	124	2026-09-21	present
113	149	2026-09-23	present
115	149	2026-09-23	absent
117	149	2026-09-23	present
118	149	2026-09-23	absent
129	149	2026-09-23	present
141	149	2026-09-23	present
152	149	2026-09-23	present
172	149	2026-09-23	present
178	149	2026-09-23	absent
251	149	2026-09-23	present
252	149	2026-09-23	present
259	149	2026-09-23	present
263	149	2026-09-23	present
269	149	2026-09-23	present
278	149	2026-09-23	present
283	149	2026-09-23	absent
286	149	2026-09-23	present
290	149	2026-09-23	present
300	149	2026-09-23	present
304	149	2026-09-23	present
307	149	2026-09-23	absent
308	149	2026-09-23	present
309	149	2026-09-23	present
318	149	2026-09-23	present
322	149	2026-09-23	late
323	149	2026-09-23	late
324	149	2026-09-23	present
341	149	2026-09-23	absent
343	149	2026-09-23	present
345	149	2026-09-23	present
61	161	2026-09-23	present
64	161	2026-09-23	present
96	161	2026-09-23	present
184	161	2026-09-23	present
185	161	2026-09-23	present
187	161	2026-09-23	present
190	161	2026-09-23	late
191	161	2026-09-23	present
206	161	2026-09-23	present
209	161	2026-09-23	present
210	161	2026-09-23	present
214	161	2026-09-23	late
215	161	2026-09-23	present
216	161	2026-09-23	present
219	161	2026-09-23	present
221	161	2026-09-23	present
222	161	2026-09-23	late
223	161	2026-09-23	present
224	161	2026-09-23	present
225	161	2026-09-23	present
226	161	2026-09-23	present
227	161	2026-09-23	present
48	121	2026-09-21	present
49	121	2026-09-21	present
53	121	2026-09-21	present
59	121	2026-09-21	present
66	121	2026-09-21	late
78	121	2026-09-21	present
92	121	2026-09-21	present
102	121	2026-09-21	present
120	121	2026-09-21	present
247	121	2026-09-21	present
255	121	2026-09-21	present
126	117	2026-09-23	present
130	117	2026-09-23	present
132	117	2026-09-23	absent
140	117	2026-09-23	absent
144	117	2026-09-23	present
211	117	2026-09-23	present
213	117	2026-09-23	present
215	117	2026-09-23	present
231	117	2026-09-23	present
237	117	2026-09-23	present
240	117	2026-09-23	present
61	125	2026-09-21	absent
63	125	2026-09-21	present
65	125	2026-09-21	present
71	125	2026-09-21	present
93	125	2026-09-21	absent
105	125	2026-09-21	present
252	125	2026-09-21	present
259	125	2026-09-21	present
263	125	2026-09-21	present
264	125	2026-09-21	present
278	125	2026-09-21	present
286	125	2026-09-21	present
287	125	2026-09-21	present
299	125	2026-09-21	absent
315	125	2026-09-21	present
318	125	2026-09-21	present
322	125	2026-09-21	present
324	125	2026-09-21	present
353	125	2026-09-21	present
357	125	2026-09-21	late
25	119	2026-09-23	present
28	119	2026-09-23	present
33	119	2026-09-23	late
34	119	2026-09-23	present
37	119	2026-09-23	present
39	119	2026-09-23	present
44	119	2026-09-23	late
55	119	2026-09-23	present
60	119	2026-09-23	present
61	119	2026-09-23	present
63	119	2026-09-23	present
67	119	2026-09-23	absent
68	119	2026-09-23	present
70	119	2026-09-23	absent
71	119	2026-09-23	present
73	119	2026-09-23	late
74	119	2026-09-23	present
81	119	2026-09-23	absent
87	119	2026-09-23	absent
93	119	2026-09-23	late
103	119	2026-09-23	present
104	119	2026-09-23	absent
105	119	2026-09-23	present
113	119	2026-09-23	present
117	119	2026-09-23	present
118	119	2026-09-23	present
251	119	2026-09-23	present
252	119	2026-09-23	absent
259	119	2026-09-23	present
264	119	2026-09-23	present
38	113	2026-09-21	present
50	113	2026-09-21	present
55	113	2026-09-21	present
63	113	2026-09-21	absent
65	113	2026-09-21	present
71	113	2026-09-21	present
73	113	2026-09-21	present
75	113	2026-09-21	absent
80	113	2026-09-21	present
84	113	2026-09-21	present
99	113	2026-09-21	present
105	113	2026-09-21	present
106	113	2026-09-21	present
244	113	2026-09-21	present
246	113	2026-09-21	late
253	113	2026-09-21	present
256	113	2026-09-21	present
264	113	2026-09-21	present
267	113	2026-09-21	present
274	113	2026-09-21	present
275	113	2026-09-21	present
276	113	2026-09-21	absent
329	113	2026-09-21	present
335	113	2026-09-21	present
353	113	2026-09-21	present
126	153	2026-09-21	present
128	153	2026-09-21	present
130	153	2026-09-21	present
137	153	2026-09-21	late
139	153	2026-09-21	present
144	153	2026-09-21	present
147	153	2026-09-21	present
153	153	2026-09-21	present
162	153	2026-09-21	absent
164	153	2026-09-21	present
171	153	2026-09-21	present
175	153	2026-09-21	present
182	153	2026-09-21	present
183	153	2026-09-21	present
186	153	2026-09-21	late
196	153	2026-09-21	present
197	153	2026-09-21	present
198	153	2026-09-21	present
202	153	2026-09-21	present
206	153	2026-09-21	present
208	153	2026-09-21	present
210	153	2026-09-21	present
211	153	2026-09-21	present
224	153	2026-09-21	present
226	153	2026-09-21	late
170	147	2026-09-25	present
171	147	2026-09-25	present
176	147	2026-09-25	present
177	147	2026-09-25	present
193	147	2026-09-25	present
195	147	2026-09-25	present
196	147	2026-09-25	present
199	147	2026-09-25	present
200	147	2026-09-25	present
201	147	2026-09-25	absent
202	147	2026-09-25	present
203	147	2026-09-25	present
204	147	2026-09-25	present
30	120	2026-09-25	present
35	120	2026-09-25	absent
38	120	2026-09-25	present
46	120	2026-09-25	present
50	120	2026-09-25	present
52	120	2026-09-25	present
54	120	2026-09-25	present
64	120	2026-09-25	present
75	120	2026-09-25	present
80	120	2026-09-25	present
84	120	2026-09-25	present
89	120	2026-09-25	present
91	120	2026-09-25	late
94	120	2026-09-25	present
96	120	2026-09-25	present
97	120	2026-09-25	absent
98	120	2026-09-25	present
99	120	2026-09-25	present
101	120	2026-09-25	late
106	120	2026-09-25	present
114	120	2026-09-25	present
130	120	2026-09-25	present
241	120	2026-09-25	present
243	120	2026-09-25	present
244	120	2026-09-25	present
250	120	2026-09-25	present
253	120	2026-09-25	present
254	120	2026-09-25	present
256	120	2026-09-25	present
257	120	2026-09-25	present
6	160	2026-09-21	present
10	160	2026-09-21	present
11	160	2026-09-21	present
23	160	2026-09-21	present
47	160	2026-09-21	present
59	160	2026-09-21	present
120	160	2026-09-21	present
332	160	2026-09-21	present
340	160	2026-09-21	present
1	131	2026-09-25	present
2	131	2026-09-25	present
4	131	2026-09-25	present
9	131	2026-09-25	present
12	131	2026-09-25	present
154	131	2026-09-25	absent
236	131	2026-09-25	present
265	131	2026-09-25	present
269	131	2026-09-25	present
272	131	2026-09-25	late
273	131	2026-09-25	present
274	131	2026-09-25	present
278	131	2026-09-25	late
281	131	2026-09-25	present
283	131	2026-09-25	present
284	131	2026-09-25	present
286	131	2026-09-25	present
287	131	2026-09-25	present
352	131	2026-09-25	present
354	131	2026-09-25	present
355	131	2026-09-25	present
356	131	2026-09-25	present
357	131	2026-09-25	present
359	131	2026-09-25	present
360	131	2026-09-25	present
66	151	2026-09-21	absent
114	151	2026-09-21	present
120	151	2026-09-21	present
151	151	2026-09-21	absent
241	151	2026-09-21	present
243	151	2026-09-21	absent
247	151	2026-09-21	present
250	151	2026-09-21	present
254	151	2026-09-21	present
255	151	2026-09-21	present
266	151	2026-09-21	present
270	151	2026-09-21	present
271	151	2026-09-21	absent
294	151	2026-09-21	present
303	151	2026-09-21	present
311	151	2026-09-21	present
314	151	2026-09-21	present
316	151	2026-09-21	present
321	151	2026-09-21	present
325	151	2026-09-21	absent
326	151	2026-09-21	absent
332	151	2026-09-21	present
334	151	2026-09-21	late
340	151	2026-09-21	absent
344	151	2026-09-21	present
52	138	2026-09-25	present
169	138	2026-09-25	present
170	138	2026-09-25	absent
171	138	2026-09-25	late
172	138	2026-09-25	present
176	138	2026-09-25	present
179	138	2026-09-25	present
193	138	2026-09-25	present
198	138	2026-09-25	absent
199	138	2026-09-25	present
201	138	2026-09-25	present
203	138	2026-09-25	present
204	138	2026-09-25	late
1	134	2026-09-21	present
12	134	2026-09-21	present
14	134	2026-09-21	present
15	134	2026-09-21	present
19	134	2026-09-21	present
20	134	2026-09-21	present
27	134	2026-09-21	absent
29	134	2026-09-21	present
32	134	2026-09-21	present
40	134	2026-09-21	present
45	134	2026-09-21	present
85	134	2026-09-21	present
88	134	2026-09-21	present
95	134	2026-09-21	present
111	134	2026-09-21	present
116	134	2026-09-21	present
185	134	2026-09-21	absent
289	134	2026-09-21	present
291	134	2026-09-21	late
292	134	2026-09-21	present
293	134	2026-09-21	present
295	134	2026-09-21	present
298	134	2026-09-21	present
307	134	2026-09-21	present
310	134	2026-09-21	present
313	134	2026-09-21	present
337	134	2026-09-21	present
338	134	2026-09-21	present
346	134	2026-09-21	absent
348	134	2026-09-21	present
25	144	2026-09-23	present
26	144	2026-09-23	present
27	144	2026-09-23	present
29	144	2026-09-23	late
32	144	2026-09-23	present
34	144	2026-09-23	late
70	144	2026-09-23	present
72	144	2026-09-23	absent
83	144	2026-09-23	present
85	144	2026-09-23	absent
86	144	2026-09-23	present
88	144	2026-09-23	absent
95	144	2026-09-23	present
107	144	2026-09-23	present
178	144	2026-09-23	present
289	144	2026-09-23	present
290	144	2026-09-23	present
291	144	2026-09-23	present
292	144	2026-09-23	present
293	144	2026-09-23	present
295	144	2026-09-23	absent
298	144	2026-09-23	present
300	144	2026-09-23	present
313	144	2026-09-23	late
320	144	2026-09-23	present
3	163	2026-09-23	present
5	163	2026-09-23	present
6	163	2026-09-23	present
10	163	2026-09-23	late
11	163	2026-09-23	present
16	163	2026-09-23	present
17	163	2026-09-23	present
18	163	2026-09-23	present
21	163	2026-09-23	present
23	163	2026-09-23	present
167	163	2026-09-23	present
277	163	2026-09-23	present
279	163	2026-09-23	present
280	163	2026-09-23	present
282	163	2026-09-23	present
288	163	2026-09-23	present
349	163	2026-09-23	present
351	163	2026-09-23	present
358	163	2026-09-23	present
4	158	2026-09-21	present
13	158	2026-09-21	present
17	158	2026-09-21	present
38	158	2026-09-21	present
46	158	2026-09-21	present
50	158	2026-09-21	present
52	158	2026-09-21	absent
73	158	2026-09-21	present
75	158	2026-09-21	present
80	158	2026-09-21	present
84	158	2026-09-21	absent
93	158	2026-09-21	present
110	158	2026-09-21	present
182	158	2026-09-21	present
208	158	2026-09-21	present
301	158	2026-09-21	late
302	158	2026-09-21	present
305	158	2026-09-21	late
329	158	2026-09-21	present
339	158	2026-09-21	present
1	155	2026-09-25	present
12	155	2026-09-25	present
14	155	2026-09-25	present
15	155	2026-09-25	absent
27	155	2026-09-25	present
32	155	2026-09-25	late
41	155	2026-09-25	present
51	155	2026-09-25	present
57	155	2026-09-25	present
77	155	2026-09-25	present
83	155	2026-09-25	present
88	155	2026-09-25	present
111	155	2026-09-25	present
328	155	2026-09-25	present
330	155	2026-09-25	present
331	155	2026-09-25	absent
337	155	2026-09-25	present
346	155	2026-09-25	absent
347	155	2026-09-25	present
348	155	2026-09-25	present
15	118	2026-09-23	present
26	118	2026-09-23	present
27	118	2026-09-23	absent
29	118	2026-09-23	present
32	118	2026-09-23	present
40	118	2026-09-23	present
41	118	2026-09-23	present
43	118	2026-09-23	present
45	118	2026-09-23	present
51	118	2026-09-23	present
56	118	2026-09-23	present
57	118	2026-09-23	present
72	118	2026-09-23	late
76	118	2026-09-23	present
77	118	2026-09-23	present
79	118	2026-09-23	absent
82	118	2026-09-23	present
83	118	2026-09-23	present
85	118	2026-09-23	present
88	118	2026-09-23	present
95	118	2026-09-23	present
107	118	2026-09-23	present
111	118	2026-09-23	present
115	118	2026-09-23	present
116	118	2026-09-23	present
242	118	2026-09-23	present
245	118	2026-09-23	present
258	118	2026-09-23	present
260	118	2026-09-23	present
261	118	2026-09-23	absent
147	133	2026-09-25	present
150	133	2026-09-25	present
151	133	2026-09-25	present
155	133	2026-09-25	present
156	133	2026-09-25	present
157	133	2026-09-25	present
158	133	2026-09-25	present
159	133	2026-09-25	present
160	133	2026-09-25	present
163	133	2026-09-25	present
164	133	2026-09-25	absent
165	133	2026-09-25	present
168	133	2026-09-25	present
229	133	2026-09-25	absent
231	133	2026-09-25	present
232	133	2026-09-25	present
234	133	2026-09-25	present
235	133	2026-09-25	present
237	133	2026-09-25	present
240	133	2026-09-25	present
40	111	2026-09-25	present
41	111	2026-09-25	absent
45	111	2026-09-25	late
51	111	2026-09-25	present
56	111	2026-09-25	present
57	111	2026-09-25	absent
76	111	2026-09-25	present
77	111	2026-09-25	absent
79	111	2026-09-25	present
83	111	2026-09-25	present
107	111	2026-09-25	present
242	111	2026-09-25	present
258	111	2026-09-25	present
261	111	2026-09-25	present
265	111	2026-09-25	present
272	111	2026-09-25	present
273	111	2026-09-25	present
328	111	2026-09-25	present
330	111	2026-09-25	present
331	111	2026-09-25	present
336	111	2026-09-25	present
350	111	2026-09-25	present
352	111	2026-09-25	present
359	111	2026-09-25	present
360	111	2026-09-25	present
88	123	2026-09-23	present
95	123	2026-09-23	present
107	123	2026-09-23	present
258	123	2026-09-23	present
260	123	2026-09-23	present
261	123	2026-09-23	present
272	123	2026-09-23	present
273	123	2026-09-23	present
281	123	2026-09-23	present
284	123	2026-09-23	present
289	123	2026-09-23	late
291	123	2026-09-23	present
292	123	2026-09-23	present
293	123	2026-09-23	present
295	123	2026-09-23	present
298	123	2026-09-23	present
313	123	2026-09-23	present
350	123	2026-09-23	late
352	123	2026-09-23	present
359	123	2026-09-23	present
230	128	2026-09-21	present
89	126	2026-09-23	absent
96	126	2026-09-23	present
98	126	2026-09-23	present
99	126	2026-09-23	absent
244	126	2026-09-23	present
246	126	2026-09-23	present
253	126	2026-09-23	present
256	126	2026-09-23	late
257	126	2026-09-23	absent
267	126	2026-09-23	present
274	126	2026-09-23	present
275	126	2026-09-23	present
276	126	2026-09-23	present
277	126	2026-09-23	present
280	126	2026-09-23	present
282	126	2026-09-23	present
288	126	2026-09-23	present
296	126	2026-09-23	present
349	126	2026-09-23	present
358	126	2026-09-23	present
16	142	2026-09-21	present
23	142	2026-09-21	present
59	142	2026-09-21	present
332	142	2026-09-21	present
340	142	2026-09-21	present
344	142	2026-09-21	present
123	152	2026-09-23	present
125	152	2026-09-23	absent
131	152	2026-09-23	present
133	152	2026-09-23	present
134	152	2026-09-23	present
135	152	2026-09-23	present
142	152	2026-09-23	present
145	152	2026-09-23	present
146	152	2026-09-23	present
150	152	2026-09-23	present
154	152	2026-09-23	present
156	152	2026-09-23	absent
158	152	2026-09-23	present
159	152	2026-09-23	absent
160	152	2026-09-23	present
181	152	2026-09-23	present
190	152	2026-09-23	absent
200	152	2026-09-23	present
204	152	2026-09-23	absent
209	152	2026-09-23	present
216	152	2026-09-23	present
219	152	2026-09-23	present
225	152	2026-09-23	present
227	152	2026-09-23	present
228	152	2026-09-23	present
2	157	2026-09-25	present
9	157	2026-09-25	late
22	157	2026-09-25	late
24	157	2026-09-25	present
28	157	2026-09-25	present
34	157	2026-09-25	present
37	157	2026-09-25	absent
39	157	2026-09-25	present
44	157	2026-09-25	present
55	157	2026-09-25	present
60	157	2026-09-25	present
74	157	2026-09-25	present
81	157	2026-09-25	present
113	157	2026-09-25	present
304	157	2026-09-25	present
308	157	2026-09-25	present
333	157	2026-09-25	present
335	157	2026-09-25	present
343	157	2026-09-25	present
345	157	2026-09-25	present
3	136	2026-09-21	present
4	136	2026-09-21	present
5	136	2026-09-21	present
13	136	2026-09-21	absent
17	136	2026-09-21	absent
18	136	2026-09-21	present
21	136	2026-09-21	present
30	136	2026-09-21	present
35	136	2026-09-21	present
38	136	2026-09-21	present
46	136	2026-09-21	late
48	136	2026-09-21	absent
89	136	2026-09-21	late
91	136	2026-09-21	absent
93	136	2026-09-21	absent
94	136	2026-09-21	present
96	136	2026-09-21	absent
110	136	2026-09-21	present
114	136	2026-09-21	present
189	136	2026-09-21	present
197	136	2026-09-21	present
294	136	2026-09-21	present
296	136	2026-09-21	present
301	136	2026-09-21	present
302	136	2026-09-21	late
303	136	2026-09-21	present
311	136	2026-09-21	present
316	136	2026-09-21	present
339	136	2026-09-21	present
342	136	2026-09-21	present
110	150	2026-09-25	absent
122	150	2026-09-25	present
179	150	2026-09-25	present
189	150	2026-09-25	present
214	150	2026-09-25	present
244	150	2026-09-25	present
246	150	2026-09-25	present
253	150	2026-09-25	present
256	150	2026-09-25	present
257	150	2026-09-25	present
264	150	2026-09-25	present
267	150	2026-09-25	present
276	150	2026-09-25	absent
277	150	2026-09-25	present
279	150	2026-09-25	present
280	150	2026-09-25	present
282	150	2026-09-25	present
287	150	2026-09-25	late
288	150	2026-09-25	absent
296	150	2026-09-25	present
299	150	2026-09-25	absent
301	150	2026-09-25	present
302	150	2026-09-25	present
305	150	2026-09-25	present
315	150	2026-09-25	present
329	150	2026-09-25	absent
333	150	2026-09-25	present
335	150	2026-09-25	absent
339	150	2026-09-25	present
342	150	2026-09-25	present
22	140	2026-09-23	present
24	140	2026-09-23	present
55	140	2026-09-23	present
60	140	2026-09-23	present
73	140	2026-09-23	absent
74	140	2026-09-23	present
81	140	2026-09-23	present
82	140	2026-09-23	present
216	140	2026-09-23	present
304	140	2026-09-23	present
305	140	2026-09-23	present
307	140	2026-09-23	absent
308	140	2026-09-23	absent
309	140	2026-09-23	present
329	140	2026-09-23	absent
333	140	2026-09-23	present
338	140	2026-09-23	present
339	140	2026-09-23	present
341	140	2026-09-23	absent
343	140	2026-09-23	present
14	139	2026-09-25	present
15	139	2026-09-25	present
19	139	2026-09-25	absent
20	139	2026-09-25	present
51	139	2026-09-25	present
56	139	2026-09-25	absent
57	139	2026-09-25	present
76	139	2026-09-25	present
77	139	2026-09-25	present
79	139	2026-09-25	present
83	139	2026-09-25	absent
225	139	2026-09-25	late
310	139	2026-09-25	present
328	139	2026-09-25	present
331	139	2026-09-25	present
336	139	2026-09-25	present
337	139	2026-09-25	present
346	139	2026-09-25	present
347	139	2026-09-25	present
348	139	2026-09-25	present
40	164	2026-09-25	present
43	164	2026-09-25	present
157	164	2026-09-25	present
158	164	2026-09-25	present
159	164	2026-09-25	present
160	164	2026-09-25	present
163	164	2026-09-25	late
164	164	2026-09-25	late
166	164	2026-09-25	present
168	164	2026-09-25	present
230	164	2026-09-25	present
232	164	2026-09-25	present
233	164	2026-09-25	late
234	164	2026-09-25	late
236	164	2026-09-25	present
237	164	2026-09-25	absent
239	164	2026-09-25	present
240	164	2026-09-25	present
10	137	2026-09-23	present
16	137	2026-09-23	present
47	137	2026-09-23	present
92	137	2026-09-23	present
120	137	2026-09-23	late
314	137	2026-09-23	present
321	137	2026-09-23	present
340	137	2026-09-23	absent
344	137	2026-09-23	absent
3	159	2026-09-23	late
5	159	2026-09-23	present
16	159	2026-09-23	present
18	159	2026-09-23	present
21	159	2026-09-23	present
30	159	2026-09-23	present
35	159	2026-09-23	present
48	159	2026-09-23	present
49	159	2026-09-23	present
53	159	2026-09-23	present
54	159	2026-09-23	present
78	159	2026-09-23	present
114	159	2026-09-23	present
189	159	2026-09-23	present
311	159	2026-09-23	present
325	159	2026-09-23	present
326	159	2026-09-23	present
334	159	2026-09-23	present
342	159	2026-09-23	present
344	159	2026-09-23	late
13	141	2026-09-21	present
17	141	2026-09-21	late
18	141	2026-09-21	absent
21	141	2026-09-21	present
49	141	2026-09-21	present
50	141	2026-09-21	present
52	141	2026-09-21	present
53	141	2026-09-21	present
54	141	2026-09-21	absent
75	141	2026-09-21	present
78	141	2026-09-21	present
80	141	2026-09-21	present
84	141	2026-09-21	present
301	141	2026-09-21	present
302	141	2026-09-21	present
303	141	2026-09-21	present
311	141	2026-09-21	present
325	141	2026-09-21	present
326	141	2026-09-21	present
334	141	2026-09-21	present
121	122	2026-09-25	present
123	122	2026-09-25	present
126	122	2026-09-25	present
128	122	2026-09-25	present
129	122	2026-09-25	absent
132	122	2026-09-25	present
134	122	2026-09-25	absent
135	122	2026-09-25	present
136	122	2026-09-25	present
137	122	2026-09-25	absent
140	122	2026-09-25	late
141	122	2026-09-25	present
142	122	2026-09-25	absent
136	154	2026-09-25	present
149	154	2026-09-25	absent
163	154	2026-09-25	present
165	154	2026-09-25	present
167	154	2026-09-25	late
184	154	2026-09-25	present
191	154	2026-09-25	present
192	154	2026-09-25	present
193	154	2026-09-25	present
195	154	2026-09-25	present
199	154	2026-09-25	present
218	154	2026-09-25	present
223	154	2026-09-25	present
28	145	2026-09-25	present
33	145	2026-09-25	present
61	145	2026-09-25	present
63	145	2026-09-25	present
65	145	2026-09-25	late
67	145	2026-09-25	present
68	145	2026-09-25	present
71	145	2026-09-25	absent
87	145	2026-09-25	present
89	145	2026-09-25	present
93	145	2026-09-25	present
96	145	2026-09-25	present
99	145	2026-09-25	present
103	145	2026-09-25	absent
104	145	2026-09-25	present
105	145	2026-09-25	present
106	145	2026-09-25	absent
296	145	2026-09-25	present
299	145	2026-09-25	present
315	145	2026-09-25	present
318	145	2026-09-25	late
319	145	2026-09-25	present
322	145	2026-09-25	present
323	145	2026-09-25	present
324	145	2026-09-25	present
88	148	2026-09-21	present
111	148	2026-09-21	present
116	148	2026-09-21	present
242	148	2026-09-21	present
245	148	2026-09-21	present
258	148	2026-09-21	present
260	148	2026-09-21	absent
261	148	2026-09-21	present
265	148	2026-09-21	present
272	148	2026-09-21	present
273	148	2026-09-21	present
281	148	2026-09-21	present
284	148	2026-09-21	present
289	148	2026-09-21	present
291	148	2026-09-21	present
292	148	2026-09-21	present
293	148	2026-09-21	absent
295	148	2026-09-21	absent
298	148	2026-09-21	present
310	148	2026-09-21	present
313	148	2026-09-21	present
328	148	2026-09-21	absent
330	148	2026-09-21	present
331	148	2026-09-21	absent
336	148	2026-09-21	present
337	148	2026-09-21	present
338	148	2026-09-21	present
346	148	2026-09-21	present
347	148	2026-09-21	present
348	148	2026-09-21	present
126	130	2026-09-23	present
128	130	2026-09-23	present
136	130	2026-09-23	present
140	130	2026-09-23	absent
144	130	2026-09-23	present
149	130	2026-09-23	present
163	130	2026-09-23	present
165	130	2026-09-23	present
171	130	2026-09-23	late
193	130	2026-09-23	present
196	130	2026-09-23	present
197	130	2026-09-23	present
198	130	2026-09-23	present
199	130	2026-09-23	absent
202	130	2026-09-23	present
231	130	2026-09-23	present
237	130	2026-09-23	present
239	130	2026-09-23	present
240	130	2026-09-23	present
121	129	2026-09-25	present
124	129	2026-09-25	absent
125	129	2026-09-25	present
129	129	2026-09-25	present
133	129	2026-09-25	late
134	129	2026-09-25	present
135	129	2026-09-25	present
137	129	2026-09-25	present
139	129	2026-09-25	present
146	129	2026-09-25	present
150	129	2026-09-25	present
153	129	2026-09-25	absent
156	129	2026-09-25	present
157	129	2026-09-25	absent
158	129	2026-09-25	absent
160	129	2026-09-25	absent
162	129	2026-09-25	present
166	129	2026-09-25	present
168	129	2026-09-25	present
170	129	2026-09-25	present
172	129	2026-09-25	absent
176	129	2026-09-25	present
200	129	2026-09-25	present
201	129	2026-09-25	present
203	129	2026-09-25	absent
204	129	2026-09-25	present
229	129	2026-09-25	present
232	129	2026-09-25	present
233	129	2026-09-25	present
236	129	2026-09-25	absent
182	143	2026-09-25	present
184	143	2026-09-25	present
186	143	2026-09-25	absent
189	143	2026-09-25	present
191	143	2026-09-25	present
192	143	2026-09-25	absent
205	143	2026-09-25	late
206	143	2026-09-25	present
207	143	2026-09-25	present
208	143	2026-09-25	present
209	143	2026-09-25	present
211	143	2026-09-25	present
213	143	2026-09-25	present
214	143	2026-09-25	present
215	143	2026-09-25	present
218	143	2026-09-25	present
219	143	2026-09-25	present
220	143	2026-09-25	present
221	143	2026-09-25	absent
222	143	2026-09-25	present
223	143	2026-09-25	absent
224	143	2026-09-25	present
227	143	2026-09-25	present
228	143	2026-09-25	present
123	116	2026-09-28	late
125	116	2026-09-28	present
131	116	2026-09-28	present
133	116	2026-09-28	present
134	116	2026-09-28	present
137	116	2026-09-28	late
139	116	2026-09-28	present
142	116	2026-09-28	present
145	116	2026-09-28	present
146	116	2026-09-28	present
153	116	2026-09-28	absent
155	116	2026-09-28	present
156	116	2026-09-28	absent
206	116	2026-09-28	present
207	116	2026-09-28	present
209	116	2026-09-28	present
210	116	2026-09-28	absent
229	116	2026-09-28	present
233	116	2026-09-28	present
235	116	2026-09-28	present
30	146	2026-09-30	present
35	146	2026-09-30	present
62	146	2026-09-30	present
64	146	2026-09-30	present
66	146	2026-09-30	present
91	146	2026-09-30	present
92	146	2026-09-30	present
94	146	2026-09-30	present
97	146	2026-09-30	absent
98	146	2026-09-30	present
101	146	2026-09-30	present
102	146	2026-09-30	absent
175	146	2026-09-30	present
294	146	2026-09-30	present
314	146	2026-09-30	present
316	146	2026-09-30	present
321	146	2026-09-30	absent
1	162	2026-09-28	present
2	162	2026-09-28	present
4	162	2026-09-28	present
9	162	2026-09-28	present
13	162	2026-09-28	present
14	162	2026-09-28	present
15	162	2026-09-28	present
19	162	2026-09-28	present
20	162	2026-09-28	present
22	162	2026-09-28	present
24	162	2026-09-28	absent
278	162	2026-09-28	absent
281	162	2026-09-28	absent
283	162	2026-09-28	present
284	162	2026-09-28	present
286	162	2026-09-28	present
287	162	2026-09-28	present
350	162	2026-09-28	absent
352	162	2026-09-28	absent
353	162	2026-09-28	late
354	162	2026-09-28	absent
355	162	2026-09-28	absent
356	162	2026-09-28	late
359	162	2026-09-28	absent
360	162	2026-09-28	present
3	132	2026-09-30	present
5	132	2026-09-30	present
6	132	2026-09-30	present
10	132	2026-09-30	present
11	132	2026-09-30	present
266	132	2026-09-30	present
267	132	2026-09-30	present
271	132	2026-09-30	present
275	132	2026-09-30	present
276	132	2026-09-30	present
277	132	2026-09-30	absent
279	132	2026-09-30	present
280	132	2026-09-30	present
288	132	2026-09-30	late
349	132	2026-09-30	present
351	132	2026-09-30	present
358	132	2026-09-30	present
47	115	2026-09-28	absent
59	115	2026-09-28	present
66	115	2026-09-28	present
120	115	2026-09-28	present
255	115	2026-09-28	absent
270	115	2026-09-28	absent
271	115	2026-09-28	late
332	115	2026-09-28	present
46	114	2026-09-30	absent
48	114	2026-09-30	late
49	114	2026-09-30	present
52	114	2026-09-30	absent
53	114	2026-09-30	present
54	114	2026-09-30	present
62	114	2026-09-30	late
64	114	2026-09-30	present
78	114	2026-09-30	present
97	114	2026-09-30	present
98	114	2026-09-30	present
101	114	2026-09-30	present
102	114	2026-09-30	present
241	114	2026-09-30	present
243	114	2026-09-30	present
247	114	2026-09-30	present
250	114	2026-09-30	present
254	114	2026-09-30	present
257	114	2026-09-30	late
266	114	2026-09-30	present
325	114	2026-09-30	absent
326	114	2026-09-30	present
349	114	2026-09-30	present
351	114	2026-09-30	present
358	114	2026-09-30	present
33	112	2026-10-02	present
37	112	2026-10-02	present
39	112	2026-10-02	present
43	112	2026-10-02	present
44	112	2026-10-02	late
60	112	2026-10-02	absent
67	112	2026-10-02	absent
68	112	2026-10-02	present
70	112	2026-10-02	absent
72	112	2026-10-02	present
74	112	2026-10-02	present
81	112	2026-10-02	present
82	112	2026-10-02	present
104	112	2026-10-02	absent
245	112	2026-10-02	present
251	112	2026-10-02	present
252	112	2026-10-02	present
259	112	2026-10-02	present
263	112	2026-10-02	present
269	112	2026-10-02	present
333	112	2026-10-02	present
354	112	2026-10-02	absent
355	112	2026-10-02	present
356	112	2026-10-02	present
357	112	2026-10-02	present
19	156	2026-09-30	absent
20	156	2026-09-30	present
26	156	2026-09-30	present
29	156	2026-09-30	present
40	156	2026-09-30	late
43	156	2026-09-30	present
45	156	2026-09-30	present
56	156	2026-09-30	present
76	156	2026-09-30	present
79	156	2026-09-30	present
82	156	2026-09-30	present
115	156	2026-09-30	present
116	156	2026-09-30	present
118	156	2026-09-30	present
207	156	2026-09-30	present
307	156	2026-09-30	late
309	156	2026-09-30	present
310	156	2026-09-30	absent
336	156	2026-09-30	present
338	156	2026-09-30	present
2	135	2026-09-30	present
22	135	2026-09-30	late
24	135	2026-09-30	present
25	135	2026-09-30	present
26	135	2026-09-30	present
33	135	2026-09-30	present
37	135	2026-09-30	absent
44	135	2026-09-30	present
86	135	2026-09-30	present
87	135	2026-09-30	present
113	135	2026-09-30	present
115	135	2026-09-30	present
117	135	2026-09-30	present
118	135	2026-09-30	present
290	135	2026-09-30	present
299	135	2026-09-30	present
300	135	2026-09-30	present
304	135	2026-09-30	present
305	135	2026-09-30	present
308	135	2026-09-30	present
309	135	2026-09-30	present
315	135	2026-09-30	present
318	135	2026-09-30	present
319	135	2026-09-30	present
320	135	2026-09-30	present
322	135	2026-09-30	present
323	135	2026-09-30	present
324	135	2026-09-30	absent
341	135	2026-09-30	absent
345	135	2026-09-30	late
62	127	2026-10-02	absent
64	127	2026-10-02	late
66	127	2026-10-02	present
92	127	2026-10-02	present
94	127	2026-10-02	present
97	127	2026-10-02	present
101	127	2026-10-02	present
102	127	2026-10-02	present
241	127	2026-10-02	present
243	127	2026-10-02	absent
247	127	2026-10-02	present
250	127	2026-10-02	present
254	127	2026-10-02	present
270	127	2026-10-02	present
271	127	2026-10-02	absent
294	127	2026-10-02	present
314	127	2026-10-02	present
316	127	2026-10-02	present
321	127	2026-10-02	present
351	127	2026-10-02	present
67	124	2026-09-28	present
68	124	2026-09-28	present
70	124	2026-09-28	present
72	124	2026-09-28	present
85	124	2026-09-28	present
86	124	2026-09-28	present
87	124	2026-09-28	present
103	124	2026-09-28	late
104	124	2026-09-28	late
245	124	2026-09-28	present
251	124	2026-09-28	present
265	124	2026-09-28	late
269	124	2026-09-28	present
290	124	2026-09-28	present
300	124	2026-09-28	present
319	124	2026-09-28	present
320	124	2026-09-28	present
323	124	2026-09-28	late
354	124	2026-09-28	present
356	124	2026-09-28	present
113	149	2026-09-30	present
115	149	2026-09-30	present
117	149	2026-09-30	absent
118	149	2026-09-30	present
129	149	2026-09-30	present
141	149	2026-09-30	present
152	149	2026-09-30	absent
172	149	2026-09-30	present
178	149	2026-09-30	present
251	149	2026-09-30	present
252	149	2026-09-30	present
259	149	2026-09-30	present
263	149	2026-09-30	present
269	149	2026-09-30	absent
278	149	2026-09-30	absent
283	149	2026-09-30	present
286	149	2026-09-30	absent
290	149	2026-09-30	late
300	149	2026-09-30	present
304	149	2026-09-30	present
307	149	2026-09-30	present
308	149	2026-09-30	present
309	149	2026-09-30	absent
318	149	2026-09-30	present
322	149	2026-09-30	present
323	149	2026-09-30	absent
324	149	2026-09-30	absent
341	149	2026-09-30	absent
343	149	2026-09-30	present
345	149	2026-09-30	present
61	161	2026-09-30	present
64	161	2026-09-30	present
96	161	2026-09-30	present
184	161	2026-09-30	present
185	161	2026-09-30	present
187	161	2026-09-30	absent
190	161	2026-09-30	late
191	161	2026-09-30	present
206	161	2026-09-30	present
209	161	2026-09-30	present
210	161	2026-09-30	present
214	161	2026-09-30	present
215	161	2026-09-30	present
216	161	2026-09-30	present
219	161	2026-09-30	present
221	161	2026-09-30	late
222	161	2026-09-30	present
223	161	2026-09-30	present
224	161	2026-09-30	present
225	161	2026-09-30	absent
226	161	2026-09-30	present
227	161	2026-09-30	present
48	121	2026-09-28	present
49	121	2026-09-28	present
53	121	2026-09-28	present
59	121	2026-09-28	present
66	121	2026-09-28	absent
78	121	2026-09-28	present
92	121	2026-09-28	present
102	121	2026-09-28	present
120	121	2026-09-28	present
247	121	2026-09-28	present
255	121	2026-09-28	present
126	117	2026-09-30	present
130	117	2026-09-30	present
132	117	2026-09-30	present
140	117	2026-09-30	present
144	117	2026-09-30	absent
211	117	2026-09-30	present
213	117	2026-09-30	present
215	117	2026-09-30	absent
231	117	2026-09-30	present
237	117	2026-09-30	present
240	117	2026-09-30	late
61	125	2026-09-28	present
63	125	2026-09-28	absent
65	125	2026-09-28	absent
71	125	2026-09-28	late
93	125	2026-09-28	present
105	125	2026-09-28	present
252	125	2026-09-28	present
259	125	2026-09-28	present
263	125	2026-09-28	present
264	125	2026-09-28	present
278	125	2026-09-28	present
286	125	2026-09-28	present
287	125	2026-09-28	present
299	125	2026-09-28	present
315	125	2026-09-28	present
318	125	2026-09-28	absent
322	125	2026-09-28	present
324	125	2026-09-28	present
353	125	2026-09-28	present
357	125	2026-09-28	present
25	119	2026-09-30	present
28	119	2026-09-30	present
33	119	2026-09-30	absent
34	119	2026-09-30	present
37	119	2026-09-30	present
39	119	2026-09-30	late
44	119	2026-09-30	present
55	119	2026-09-30	present
60	119	2026-09-30	absent
61	119	2026-09-30	present
63	119	2026-09-30	present
67	119	2026-09-30	absent
68	119	2026-09-30	present
70	119	2026-09-30	present
71	119	2026-09-30	present
73	119	2026-09-30	absent
74	119	2026-09-30	present
81	119	2026-09-30	present
87	119	2026-09-30	present
93	119	2026-09-30	present
103	119	2026-09-30	present
104	119	2026-09-30	present
105	119	2026-09-30	late
113	119	2026-09-30	present
117	119	2026-09-30	absent
118	119	2026-09-30	present
251	119	2026-09-30	present
252	119	2026-09-30	absent
259	119	2026-09-30	present
264	119	2026-09-30	present
38	113	2026-09-28	late
50	113	2026-09-28	present
55	113	2026-09-28	present
63	113	2026-09-28	present
65	113	2026-09-28	present
71	113	2026-09-28	present
73	113	2026-09-28	absent
75	113	2026-09-28	present
80	113	2026-09-28	present
84	113	2026-09-28	present
99	113	2026-09-28	present
105	113	2026-09-28	absent
106	113	2026-09-28	present
244	113	2026-09-28	absent
246	113	2026-09-28	present
253	113	2026-09-28	present
256	113	2026-09-28	present
264	113	2026-09-28	present
267	113	2026-09-28	present
274	113	2026-09-28	late
275	113	2026-09-28	present
276	113	2026-09-28	present
329	113	2026-09-28	present
335	113	2026-09-28	present
353	113	2026-09-28	present
126	153	2026-09-28	present
128	153	2026-09-28	present
130	153	2026-09-28	present
137	153	2026-09-28	present
139	153	2026-09-28	present
144	153	2026-09-28	absent
147	153	2026-09-28	present
153	153	2026-09-28	present
162	153	2026-09-28	present
164	153	2026-09-28	present
171	153	2026-09-28	present
175	153	2026-09-28	absent
182	153	2026-09-28	present
183	153	2026-09-28	present
186	153	2026-09-28	present
196	153	2026-09-28	absent
197	153	2026-09-28	present
198	153	2026-09-28	late
202	153	2026-09-28	present
206	153	2026-09-28	present
208	153	2026-09-28	present
210	153	2026-09-28	present
211	153	2026-09-28	absent
224	153	2026-09-28	absent
226	153	2026-09-28	absent
170	147	2026-10-02	present
171	147	2026-10-02	present
176	147	2026-10-02	present
177	147	2026-10-02	absent
193	147	2026-10-02	present
195	147	2026-10-02	present
196	147	2026-10-02	late
199	147	2026-10-02	present
200	147	2026-10-02	present
201	147	2026-10-02	present
202	147	2026-10-02	present
203	147	2026-10-02	absent
204	147	2026-10-02	present
30	120	2026-10-02	absent
35	120	2026-10-02	present
38	120	2026-10-02	present
46	120	2026-10-02	present
50	120	2026-10-02	present
52	120	2026-10-02	present
54	120	2026-10-02	absent
64	120	2026-10-02	present
75	120	2026-10-02	present
80	120	2026-10-02	absent
84	120	2026-10-02	late
89	120	2026-10-02	present
91	120	2026-10-02	present
94	120	2026-10-02	present
96	120	2026-10-02	present
97	120	2026-10-02	absent
98	120	2026-10-02	present
99	120	2026-10-02	present
101	120	2026-10-02	present
106	120	2026-10-02	present
114	120	2026-10-02	absent
130	120	2026-10-02	present
241	120	2026-10-02	present
243	120	2026-10-02	present
244	120	2026-10-02	present
250	120	2026-10-02	present
253	120	2026-10-02	late
254	120	2026-10-02	present
256	120	2026-10-02	present
257	120	2026-10-02	present
6	160	2026-09-28	present
10	160	2026-09-28	present
11	160	2026-09-28	present
23	160	2026-09-28	present
47	160	2026-09-28	present
59	160	2026-09-28	present
120	160	2026-09-28	late
332	160	2026-09-28	present
340	160	2026-09-28	present
1	131	2026-10-02	present
2	131	2026-10-02	present
4	131	2026-10-02	present
9	131	2026-10-02	present
12	131	2026-10-02	present
154	131	2026-10-02	present
236	131	2026-10-02	present
265	131	2026-10-02	present
269	131	2026-10-02	absent
272	131	2026-10-02	present
273	131	2026-10-02	present
274	131	2026-10-02	present
278	131	2026-10-02	present
281	131	2026-10-02	present
283	131	2026-10-02	present
284	131	2026-10-02	present
286	131	2026-10-02	absent
287	131	2026-10-02	present
352	131	2026-10-02	present
354	131	2026-10-02	present
355	131	2026-10-02	present
356	131	2026-10-02	present
357	131	2026-10-02	present
359	131	2026-10-02	present
360	131	2026-10-02	present
66	151	2026-09-28	absent
114	151	2026-09-28	present
120	151	2026-09-28	absent
151	151	2026-09-28	present
241	151	2026-09-28	present
243	151	2026-09-28	present
247	151	2026-09-28	present
250	151	2026-09-28	present
254	151	2026-09-28	present
255	151	2026-09-28	present
266	151	2026-09-28	present
270	151	2026-09-28	late
271	151	2026-09-28	absent
294	151	2026-09-28	present
303	151	2026-09-28	late
311	151	2026-09-28	absent
314	151	2026-09-28	present
316	151	2026-09-28	absent
321	151	2026-09-28	present
325	151	2026-09-28	present
326	151	2026-09-28	absent
332	151	2026-09-28	late
334	151	2026-09-28	present
340	151	2026-09-28	present
344	151	2026-09-28	present
52	138	2026-10-02	present
169	138	2026-10-02	present
170	138	2026-10-02	present
171	138	2026-10-02	present
172	138	2026-10-02	late
176	138	2026-10-02	present
179	138	2026-10-02	present
193	138	2026-10-02	present
198	138	2026-10-02	present
199	138	2026-10-02	present
201	138	2026-10-02	present
203	138	2026-10-02	present
204	138	2026-10-02	present
1	134	2026-09-28	absent
12	134	2026-09-28	present
14	134	2026-09-28	present
15	134	2026-09-28	absent
19	134	2026-09-28	absent
20	134	2026-09-28	present
27	134	2026-09-28	present
29	134	2026-09-28	absent
32	134	2026-09-28	present
40	134	2026-09-28	present
45	134	2026-09-28	present
85	134	2026-09-28	absent
88	134	2026-09-28	present
95	134	2026-09-28	present
111	134	2026-09-28	present
116	134	2026-09-28	present
185	134	2026-09-28	present
289	134	2026-09-28	absent
291	134	2026-09-28	present
292	134	2026-09-28	late
293	134	2026-09-28	present
295	134	2026-09-28	present
298	134	2026-09-28	present
307	134	2026-09-28	present
310	134	2026-09-28	present
313	134	2026-09-28	present
337	134	2026-09-28	present
338	134	2026-09-28	present
346	134	2026-09-28	present
348	134	2026-09-28	present
25	144	2026-09-30	late
26	144	2026-09-30	present
27	144	2026-09-30	present
29	144	2026-09-30	present
32	144	2026-09-30	present
34	144	2026-09-30	present
70	144	2026-09-30	present
72	144	2026-09-30	present
83	144	2026-09-30	present
85	144	2026-09-30	present
86	144	2026-09-30	present
88	144	2026-09-30	present
95	144	2026-09-30	late
107	144	2026-09-30	present
178	144	2026-09-30	absent
289	144	2026-09-30	present
290	144	2026-09-30	absent
291	144	2026-09-30	present
292	144	2026-09-30	present
293	144	2026-09-30	present
295	144	2026-09-30	present
298	144	2026-09-30	present
300	144	2026-09-30	present
313	144	2026-09-30	present
320	144	2026-09-30	present
3	163	2026-09-30	present
5	163	2026-09-30	present
6	163	2026-09-30	present
10	163	2026-09-30	present
11	163	2026-09-30	late
16	163	2026-09-30	present
17	163	2026-09-30	present
18	163	2026-09-30	present
21	163	2026-09-30	absent
23	163	2026-09-30	present
167	163	2026-09-30	present
277	163	2026-09-30	present
279	163	2026-09-30	present
280	163	2026-09-30	present
282	163	2026-09-30	present
288	163	2026-09-30	present
349	163	2026-09-30	present
351	163	2026-09-30	present
358	163	2026-09-30	late
4	158	2026-09-28	present
13	158	2026-09-28	present
17	158	2026-09-28	present
38	158	2026-09-28	absent
46	158	2026-09-28	present
50	158	2026-09-28	present
52	158	2026-09-28	present
73	158	2026-09-28	present
75	158	2026-09-28	present
80	158	2026-09-28	present
84	158	2026-09-28	present
93	158	2026-09-28	present
110	158	2026-09-28	present
182	158	2026-09-28	present
208	158	2026-09-28	present
301	158	2026-09-28	late
302	158	2026-09-28	present
305	158	2026-09-28	present
329	158	2026-09-28	present
339	158	2026-09-28	present
1	155	2026-10-02	late
12	155	2026-10-02	present
14	155	2026-10-02	present
15	155	2026-10-02	present
27	155	2026-10-02	present
32	155	2026-10-02	present
41	155	2026-10-02	present
51	155	2026-10-02	present
57	155	2026-10-02	absent
77	155	2026-10-02	absent
83	155	2026-10-02	absent
88	155	2026-10-02	present
111	155	2026-10-02	present
328	155	2026-10-02	present
330	155	2026-10-02	present
331	155	2026-10-02	absent
337	155	2026-10-02	absent
346	155	2026-10-02	present
347	155	2026-10-02	present
348	155	2026-10-02	late
15	118	2026-09-30	late
26	118	2026-09-30	present
27	118	2026-09-30	present
29	118	2026-09-30	present
32	118	2026-09-30	present
40	118	2026-09-30	absent
41	118	2026-09-30	present
43	118	2026-09-30	present
45	118	2026-09-30	absent
51	118	2026-09-30	present
56	118	2026-09-30	present
57	118	2026-09-30	present
72	118	2026-09-30	present
76	118	2026-09-30	present
77	118	2026-09-30	absent
79	118	2026-09-30	present
82	118	2026-09-30	present
83	118	2026-09-30	present
85	118	2026-09-30	present
88	118	2026-09-30	present
95	118	2026-09-30	present
107	118	2026-09-30	present
111	118	2026-09-30	present
115	118	2026-09-30	absent
116	118	2026-09-30	absent
242	118	2026-09-30	late
245	118	2026-09-30	present
258	118	2026-09-30	present
260	118	2026-09-30	present
261	118	2026-09-30	present
147	133	2026-10-02	present
150	133	2026-10-02	present
151	133	2026-10-02	absent
155	133	2026-10-02	present
156	133	2026-10-02	present
157	133	2026-10-02	present
158	133	2026-10-02	present
159	133	2026-10-02	present
160	133	2026-10-02	absent
163	133	2026-10-02	present
164	133	2026-10-02	present
165	133	2026-10-02	absent
168	133	2026-10-02	present
229	133	2026-10-02	present
231	133	2026-10-02	present
232	133	2026-10-02	present
234	133	2026-10-02	present
235	133	2026-10-02	present
237	133	2026-10-02	absent
240	133	2026-10-02	present
40	111	2026-10-02	present
41	111	2026-10-02	present
45	111	2026-10-02	present
51	111	2026-10-02	present
56	111	2026-10-02	present
57	111	2026-10-02	present
76	111	2026-10-02	present
77	111	2026-10-02	absent
79	111	2026-10-02	present
83	111	2026-10-02	present
107	111	2026-10-02	present
242	111	2026-10-02	present
258	111	2026-10-02	present
261	111	2026-10-02	absent
265	111	2026-10-02	absent
272	111	2026-10-02	late
273	111	2026-10-02	present
328	111	2026-10-02	present
330	111	2026-10-02	present
331	111	2026-10-02	absent
336	111	2026-10-02	late
350	111	2026-10-02	present
352	111	2026-10-02	present
359	111	2026-10-02	present
360	111	2026-10-02	present
88	123	2026-09-30	absent
95	123	2026-09-30	present
107	123	2026-09-30	present
258	123	2026-09-30	present
260	123	2026-09-30	present
261	123	2026-09-30	present
272	123	2026-09-30	present
273	123	2026-09-30	present
281	123	2026-09-30	present
284	123	2026-09-30	present
289	123	2026-09-30	present
291	123	2026-09-30	present
292	123	2026-09-30	present
293	123	2026-09-30	present
295	123	2026-09-30	present
298	123	2026-09-30	present
313	123	2026-09-30	present
350	123	2026-09-30	present
352	123	2026-09-30	present
359	123	2026-09-30	present
230	128	2026-09-28	present
89	126	2026-09-30	present
96	126	2026-09-30	present
98	126	2026-09-30	late
99	126	2026-09-30	absent
244	126	2026-09-30	present
246	126	2026-09-30	late
253	126	2026-09-30	present
256	126	2026-09-30	absent
257	126	2026-09-30	absent
267	126	2026-09-30	present
274	126	2026-09-30	present
275	126	2026-09-30	present
276	126	2026-09-30	present
277	126	2026-09-30	present
280	126	2026-09-30	present
282	126	2026-09-30	present
288	126	2026-09-30	present
296	126	2026-09-30	present
349	126	2026-09-30	present
358	126	2026-09-30	absent
16	142	2026-09-28	present
23	142	2026-09-28	present
59	142	2026-09-28	present
332	142	2026-09-28	present
340	142	2026-09-28	present
344	142	2026-09-28	present
123	152	2026-09-30	present
125	152	2026-09-30	present
131	152	2026-09-30	present
133	152	2026-09-30	present
134	152	2026-09-30	absent
135	152	2026-09-30	present
142	152	2026-09-30	present
145	152	2026-09-30	absent
146	152	2026-09-30	present
150	152	2026-09-30	present
154	152	2026-09-30	absent
156	152	2026-09-30	present
158	152	2026-09-30	absent
159	152	2026-09-30	present
160	152	2026-09-30	present
181	152	2026-09-30	present
190	152	2026-09-30	absent
200	152	2026-09-30	present
204	152	2026-09-30	present
209	152	2026-09-30	present
216	152	2026-09-30	absent
219	152	2026-09-30	present
225	152	2026-09-30	present
227	152	2026-09-30	present
228	152	2026-09-30	absent
2	157	2026-10-02	absent
9	157	2026-10-02	present
22	157	2026-10-02	late
24	157	2026-10-02	present
28	157	2026-10-02	absent
34	157	2026-10-02	present
37	157	2026-10-02	present
39	157	2026-10-02	absent
44	157	2026-10-02	absent
55	157	2026-10-02	present
60	157	2026-10-02	absent
74	157	2026-10-02	present
81	157	2026-10-02	present
113	157	2026-10-02	present
304	157	2026-10-02	present
308	157	2026-10-02	present
333	157	2026-10-02	present
335	157	2026-10-02	present
343	157	2026-10-02	present
345	157	2026-10-02	present
3	136	2026-09-28	present
4	136	2026-09-28	present
5	136	2026-09-28	present
13	136	2026-09-28	present
17	136	2026-09-28	present
18	136	2026-09-28	absent
21	136	2026-09-28	present
30	136	2026-09-28	present
35	136	2026-09-28	present
38	136	2026-09-28	absent
46	136	2026-09-28	present
48	136	2026-09-28	present
89	136	2026-09-28	present
91	136	2026-09-28	present
93	136	2026-09-28	present
94	136	2026-09-28	present
96	136	2026-09-28	present
110	136	2026-09-28	present
114	136	2026-09-28	present
189	136	2026-09-28	present
197	136	2026-09-28	present
294	136	2026-09-28	present
296	136	2026-09-28	absent
301	136	2026-09-28	present
302	136	2026-09-28	present
303	136	2026-09-28	present
311	136	2026-09-28	absent
316	136	2026-09-28	present
339	136	2026-09-28	absent
342	136	2026-09-28	present
110	150	2026-10-02	present
122	150	2026-10-02	present
179	150	2026-10-02	present
189	150	2026-10-02	absent
214	150	2026-10-02	present
244	150	2026-10-02	present
246	150	2026-10-02	present
253	150	2026-10-02	present
256	150	2026-10-02	present
257	150	2026-10-02	late
264	150	2026-10-02	present
267	150	2026-10-02	present
276	150	2026-10-02	present
277	150	2026-10-02	present
279	150	2026-10-02	present
280	150	2026-10-02	present
282	150	2026-10-02	absent
287	150	2026-10-02	present
288	150	2026-10-02	present
296	150	2026-10-02	present
299	150	2026-10-02	late
301	150	2026-10-02	present
302	150	2026-10-02	absent
305	150	2026-10-02	present
315	150	2026-10-02	present
329	150	2026-10-02	absent
333	150	2026-10-02	present
335	150	2026-10-02	present
339	150	2026-10-02	present
342	150	2026-10-02	present
22	140	2026-09-30	present
24	140	2026-09-30	late
55	140	2026-09-30	present
60	140	2026-09-30	present
73	140	2026-09-30	present
74	140	2026-09-30	absent
81	140	2026-09-30	present
82	140	2026-09-30	present
216	140	2026-09-30	absent
304	140	2026-09-30	present
305	140	2026-09-30	absent
307	140	2026-09-30	present
308	140	2026-09-30	absent
309	140	2026-09-30	present
329	140	2026-09-30	present
333	140	2026-09-30	absent
338	140	2026-09-30	present
339	140	2026-09-30	present
341	140	2026-09-30	present
343	140	2026-09-30	absent
14	139	2026-10-02	present
15	139	2026-10-02	present
19	139	2026-10-02	present
20	139	2026-10-02	present
51	139	2026-10-02	absent
56	139	2026-10-02	present
57	139	2026-10-02	present
76	139	2026-10-02	present
77	139	2026-10-02	present
79	139	2026-10-02	present
83	139	2026-10-02	present
225	139	2026-10-02	present
310	139	2026-10-02	present
328	139	2026-10-02	present
331	139	2026-10-02	present
336	139	2026-10-02	present
337	139	2026-10-02	present
346	139	2026-10-02	present
347	139	2026-10-02	absent
348	139	2026-10-02	present
40	164	2026-10-02	present
43	164	2026-10-02	present
157	164	2026-10-02	absent
158	164	2026-10-02	present
159	164	2026-10-02	present
160	164	2026-10-02	present
163	164	2026-10-02	present
164	164	2026-10-02	absent
166	164	2026-10-02	present
168	164	2026-10-02	present
230	164	2026-10-02	present
232	164	2026-10-02	present
233	164	2026-10-02	present
234	164	2026-10-02	present
236	164	2026-10-02	present
237	164	2026-10-02	present
239	164	2026-10-02	present
240	164	2026-10-02	present
10	137	2026-09-30	present
16	137	2026-09-30	present
47	137	2026-09-30	present
92	137	2026-09-30	present
120	137	2026-09-30	present
314	137	2026-09-30	present
321	137	2026-09-30	present
340	137	2026-09-30	present
344	137	2026-09-30	present
3	159	2026-09-30	present
5	159	2026-09-30	present
16	159	2026-09-30	absent
18	159	2026-09-30	present
21	159	2026-09-30	present
30	159	2026-09-30	present
35	159	2026-09-30	present
48	159	2026-09-30	present
49	159	2026-09-30	present
53	159	2026-09-30	present
54	159	2026-09-30	present
78	159	2026-09-30	absent
114	159	2026-09-30	absent
189	159	2026-09-30	present
311	159	2026-09-30	present
325	159	2026-09-30	present
326	159	2026-09-30	present
334	159	2026-09-30	present
342	159	2026-09-30	present
344	159	2026-09-30	present
13	141	2026-09-28	present
17	141	2026-09-28	absent
18	141	2026-09-28	present
21	141	2026-09-28	present
49	141	2026-09-28	absent
50	141	2026-09-28	present
52	141	2026-09-28	present
53	141	2026-09-28	present
54	141	2026-09-28	present
75	141	2026-09-28	present
78	141	2026-09-28	present
80	141	2026-09-28	present
84	141	2026-09-28	late
301	141	2026-09-28	present
302	141	2026-09-28	present
303	141	2026-09-28	absent
311	141	2026-09-28	absent
325	141	2026-09-28	present
326	141	2026-09-28	present
334	141	2026-09-28	present
121	122	2026-10-02	present
123	122	2026-10-02	present
126	122	2026-10-02	present
128	122	2026-10-02	present
129	122	2026-10-02	absent
132	122	2026-10-02	present
134	122	2026-10-02	present
135	122	2026-10-02	present
136	122	2026-10-02	present
137	122	2026-10-02	absent
140	122	2026-10-02	present
141	122	2026-10-02	present
142	122	2026-10-02	present
136	154	2026-10-02	absent
149	154	2026-10-02	present
163	154	2026-10-02	present
165	154	2026-10-02	present
167	154	2026-10-02	present
184	154	2026-10-02	absent
191	154	2026-10-02	present
192	154	2026-10-02	present
193	154	2026-10-02	present
195	154	2026-10-02	present
199	154	2026-10-02	present
218	154	2026-10-02	present
223	154	2026-10-02	present
28	145	2026-10-02	present
33	145	2026-10-02	present
61	145	2026-10-02	late
63	145	2026-10-02	present
65	145	2026-10-02	absent
67	145	2026-10-02	present
68	145	2026-10-02	present
71	145	2026-10-02	present
87	145	2026-10-02	present
89	145	2026-10-02	present
93	145	2026-10-02	present
96	145	2026-10-02	present
99	145	2026-10-02	present
103	145	2026-10-02	present
104	145	2026-10-02	present
105	145	2026-10-02	present
106	145	2026-10-02	late
296	145	2026-10-02	present
299	145	2026-10-02	present
315	145	2026-10-02	present
318	145	2026-10-02	present
319	145	2026-10-02	present
322	145	2026-10-02	present
323	145	2026-10-02	present
324	145	2026-10-02	present
88	148	2026-09-28	present
111	148	2026-09-28	late
116	148	2026-09-28	present
242	148	2026-09-28	late
245	148	2026-09-28	present
258	148	2026-09-28	present
260	148	2026-09-28	present
261	148	2026-09-28	present
265	148	2026-09-28	late
272	148	2026-09-28	present
273	148	2026-09-28	present
281	148	2026-09-28	present
284	148	2026-09-28	absent
289	148	2026-09-28	absent
291	148	2026-09-28	absent
292	148	2026-09-28	present
293	148	2026-09-28	present
295	148	2026-09-28	present
298	148	2026-09-28	present
310	148	2026-09-28	present
313	148	2026-09-28	present
328	148	2026-09-28	present
330	148	2026-09-28	present
331	148	2026-09-28	late
336	148	2026-09-28	present
337	148	2026-09-28	present
338	148	2026-09-28	present
346	148	2026-09-28	present
347	148	2026-09-28	present
348	148	2026-09-28	present
126	130	2026-09-30	present
128	130	2026-09-30	late
136	130	2026-09-30	present
140	130	2026-09-30	absent
144	130	2026-09-30	present
149	130	2026-09-30	present
163	130	2026-09-30	present
165	130	2026-09-30	present
171	130	2026-09-30	present
193	130	2026-09-30	present
196	130	2026-09-30	present
197	130	2026-09-30	present
198	130	2026-09-30	present
199	130	2026-09-30	present
202	130	2026-09-30	late
231	130	2026-09-30	present
237	130	2026-09-30	present
239	130	2026-09-30	present
240	130	2026-09-30	present
121	129	2026-10-02	late
124	129	2026-10-02	late
125	129	2026-10-02	present
129	129	2026-10-02	absent
133	129	2026-10-02	present
134	129	2026-10-02	absent
135	129	2026-10-02	present
137	129	2026-10-02	present
139	129	2026-10-02	present
146	129	2026-10-02	present
150	129	2026-10-02	present
153	129	2026-10-02	present
156	129	2026-10-02	present
157	129	2026-10-02	late
158	129	2026-10-02	present
160	129	2026-10-02	present
162	129	2026-10-02	present
166	129	2026-10-02	present
168	129	2026-10-02	present
170	129	2026-10-02	absent
172	129	2026-10-02	absent
176	129	2026-10-02	late
200	129	2026-10-02	present
201	129	2026-10-02	present
203	129	2026-10-02	late
204	129	2026-10-02	present
229	129	2026-10-02	present
232	129	2026-10-02	present
233	129	2026-10-02	present
236	129	2026-10-02	present
182	143	2026-10-02	present
184	143	2026-10-02	present
186	143	2026-10-02	absent
189	143	2026-10-02	absent
191	143	2026-10-02	present
192	143	2026-10-02	present
205	143	2026-10-02	present
206	143	2026-10-02	present
207	143	2026-10-02	present
208	143	2026-10-02	absent
209	143	2026-10-02	present
211	143	2026-10-02	present
213	143	2026-10-02	present
214	143	2026-10-02	present
215	143	2026-10-02	late
218	143	2026-10-02	present
219	143	2026-10-02	late
220	143	2026-10-02	present
221	143	2026-10-02	present
222	143	2026-10-02	present
223	143	2026-10-02	present
224	143	2026-10-02	present
227	143	2026-10-02	present
228	143	2026-10-02	present
123	116	2026-10-05	present
125	116	2026-10-05	present
131	116	2026-10-05	present
133	116	2026-10-05	present
134	116	2026-10-05	present
137	116	2026-10-05	present
139	116	2026-10-05	present
142	116	2026-10-05	present
145	116	2026-10-05	absent
146	116	2026-10-05	present
153	116	2026-10-05	present
155	116	2026-10-05	present
156	116	2026-10-05	present
206	116	2026-10-05	present
207	116	2026-10-05	absent
209	116	2026-10-05	late
210	116	2026-10-05	present
229	116	2026-10-05	absent
233	116	2026-10-05	present
235	116	2026-10-05	present
30	146	2026-10-07	present
35	146	2026-10-07	present
62	146	2026-10-07	present
64	146	2026-10-07	absent
66	146	2026-10-07	present
91	146	2026-10-07	present
92	146	2026-10-07	present
94	146	2026-10-07	present
97	146	2026-10-07	present
98	146	2026-10-07	present
101	146	2026-10-07	present
102	146	2026-10-07	present
175	146	2026-10-07	present
294	146	2026-10-07	present
314	146	2026-10-07	present
316	146	2026-10-07	present
321	146	2026-10-07	present
1	162	2026-10-05	absent
2	162	2026-10-05	present
4	162	2026-10-05	present
9	162	2026-10-05	present
13	162	2026-10-05	present
14	162	2026-10-05	present
15	162	2026-10-05	absent
19	162	2026-10-05	present
20	162	2026-10-05	present
22	162	2026-10-05	absent
24	162	2026-10-05	present
278	162	2026-10-05	present
281	162	2026-10-05	present
283	162	2026-10-05	present
284	162	2026-10-05	present
286	162	2026-10-05	present
287	162	2026-10-05	present
350	162	2026-10-05	present
352	162	2026-10-05	present
353	162	2026-10-05	present
354	162	2026-10-05	present
355	162	2026-10-05	absent
356	162	2026-10-05	late
359	162	2026-10-05	present
360	162	2026-10-05	present
3	132	2026-10-07	present
5	132	2026-10-07	absent
6	132	2026-10-07	present
10	132	2026-10-07	present
11	132	2026-10-07	present
266	132	2026-10-07	present
267	132	2026-10-07	present
271	132	2026-10-07	absent
275	132	2026-10-07	present
276	132	2026-10-07	present
277	132	2026-10-07	absent
279	132	2026-10-07	present
280	132	2026-10-07	present
288	132	2026-10-07	present
349	132	2026-10-07	present
351	132	2026-10-07	present
358	132	2026-10-07	present
47	115	2026-10-05	present
59	115	2026-10-05	absent
66	115	2026-10-05	present
120	115	2026-10-05	present
255	115	2026-10-05	present
270	115	2026-10-05	present
271	115	2026-10-05	present
332	115	2026-10-05	absent
46	114	2026-10-07	present
48	114	2026-10-07	present
49	114	2026-10-07	present
52	114	2026-10-07	present
53	114	2026-10-07	present
54	114	2026-10-07	present
62	114	2026-10-07	present
64	114	2026-10-07	absent
78	114	2026-10-07	present
97	114	2026-10-07	present
98	114	2026-10-07	present
101	114	2026-10-07	present
102	114	2026-10-07	present
241	114	2026-10-07	absent
243	114	2026-10-07	present
247	114	2026-10-07	present
250	114	2026-10-07	present
254	114	2026-10-07	present
257	114	2026-10-07	present
266	114	2026-10-07	present
325	114	2026-10-07	present
326	114	2026-10-07	absent
349	114	2026-10-07	present
351	114	2026-10-07	present
358	114	2026-10-07	absent
33	112	2026-10-09	present
37	112	2026-10-09	present
39	112	2026-10-09	present
43	112	2026-10-09	present
44	112	2026-10-09	absent
60	112	2026-10-09	present
67	112	2026-10-09	late
68	112	2026-10-09	present
70	112	2026-10-09	present
72	112	2026-10-09	present
74	112	2026-10-09	present
81	112	2026-10-09	present
82	112	2026-10-09	present
104	112	2026-10-09	absent
245	112	2026-10-09	present
251	112	2026-10-09	present
252	112	2026-10-09	present
259	112	2026-10-09	present
263	112	2026-10-09	absent
269	112	2026-10-09	present
333	112	2026-10-09	present
354	112	2026-10-09	present
355	112	2026-10-09	present
356	112	2026-10-09	absent
357	112	2026-10-09	present
19	156	2026-10-07	present
20	156	2026-10-07	present
26	156	2026-10-07	present
29	156	2026-10-07	present
40	156	2026-10-07	absent
43	156	2026-10-07	present
45	156	2026-10-07	present
56	156	2026-10-07	present
76	156	2026-10-07	present
79	156	2026-10-07	absent
82	156	2026-10-07	absent
115	156	2026-10-07	present
116	156	2026-10-07	present
118	156	2026-10-07	present
207	156	2026-10-07	present
307	156	2026-10-07	present
309	156	2026-10-07	absent
310	156	2026-10-07	present
336	156	2026-10-07	late
338	156	2026-10-07	present
2	135	2026-10-07	late
22	135	2026-10-07	present
24	135	2026-10-07	present
25	135	2026-10-07	present
26	135	2026-10-07	present
33	135	2026-10-07	present
37	135	2026-10-07	present
44	135	2026-10-07	present
86	135	2026-10-07	present
87	135	2026-10-07	present
113	135	2026-10-07	present
115	135	2026-10-07	present
117	135	2026-10-07	absent
118	135	2026-10-07	present
290	135	2026-10-07	present
299	135	2026-10-07	absent
300	135	2026-10-07	late
304	135	2026-10-07	absent
305	135	2026-10-07	present
308	135	2026-10-07	present
309	135	2026-10-07	absent
315	135	2026-10-07	present
318	135	2026-10-07	present
319	135	2026-10-07	late
320	135	2026-10-07	present
322	135	2026-10-07	present
323	135	2026-10-07	present
324	135	2026-10-07	present
341	135	2026-10-07	absent
345	135	2026-10-07	present
62	127	2026-10-09	late
64	127	2026-10-09	present
66	127	2026-10-09	absent
92	127	2026-10-09	present
94	127	2026-10-09	present
97	127	2026-10-09	absent
101	127	2026-10-09	present
102	127	2026-10-09	present
241	127	2026-10-09	present
243	127	2026-10-09	present
247	127	2026-10-09	present
250	127	2026-10-09	present
254	127	2026-10-09	present
270	127	2026-10-09	absent
271	127	2026-10-09	late
294	127	2026-10-09	present
314	127	2026-10-09	present
316	127	2026-10-09	present
321	127	2026-10-09	present
351	127	2026-10-09	present
67	124	2026-10-05	present
68	124	2026-10-05	present
70	124	2026-10-05	absent
72	124	2026-10-05	present
85	124	2026-10-05	present
86	124	2026-10-05	present
87	124	2026-10-05	present
103	124	2026-10-05	present
104	124	2026-10-05	present
245	124	2026-10-05	present
251	124	2026-10-05	present
265	124	2026-10-05	present
269	124	2026-10-05	present
290	124	2026-10-05	present
300	124	2026-10-05	present
319	124	2026-10-05	present
320	124	2026-10-05	present
323	124	2026-10-05	present
354	124	2026-10-05	present
356	124	2026-10-05	present
113	149	2026-10-07	present
115	149	2026-10-07	present
117	149	2026-10-07	present
118	149	2026-10-07	present
129	149	2026-10-07	present
141	149	2026-10-07	present
152	149	2026-10-07	present
172	149	2026-10-07	present
178	149	2026-10-07	present
251	149	2026-10-07	absent
252	149	2026-10-07	absent
259	149	2026-10-07	present
263	149	2026-10-07	present
269	149	2026-10-07	present
278	149	2026-10-07	present
283	149	2026-10-07	absent
286	149	2026-10-07	absent
290	149	2026-10-07	present
300	149	2026-10-07	present
304	149	2026-10-07	present
307	149	2026-10-07	present
308	149	2026-10-07	present
309	149	2026-10-07	present
318	149	2026-10-07	present
322	149	2026-10-07	present
323	149	2026-10-07	present
324	149	2026-10-07	present
341	149	2026-10-07	present
343	149	2026-10-07	present
345	149	2026-10-07	present
61	161	2026-10-07	present
64	161	2026-10-07	present
96	161	2026-10-07	present
184	161	2026-10-07	present
185	161	2026-10-07	present
187	161	2026-10-07	absent
190	161	2026-10-07	present
191	161	2026-10-07	present
206	161	2026-10-07	present
209	161	2026-10-07	present
210	161	2026-10-07	present
214	161	2026-10-07	present
215	161	2026-10-07	present
216	161	2026-10-07	present
219	161	2026-10-07	present
221	161	2026-10-07	absent
222	161	2026-10-07	present
223	161	2026-10-07	present
224	161	2026-10-07	present
225	161	2026-10-07	present
226	161	2026-10-07	present
227	161	2026-10-07	present
48	121	2026-10-05	present
49	121	2026-10-05	present
53	121	2026-10-05	present
59	121	2026-10-05	present
66	121	2026-10-05	present
78	121	2026-10-05	present
92	121	2026-10-05	present
102	121	2026-10-05	present
120	121	2026-10-05	present
247	121	2026-10-05	present
255	121	2026-10-05	present
126	117	2026-10-07	present
130	117	2026-10-07	present
132	117	2026-10-07	present
140	117	2026-10-07	absent
144	117	2026-10-07	present
211	117	2026-10-07	present
213	117	2026-10-07	present
215	117	2026-10-07	present
231	117	2026-10-07	present
237	117	2026-10-07	present
240	117	2026-10-07	absent
61	125	2026-10-05	absent
63	125	2026-10-05	present
65	125	2026-10-05	present
71	125	2026-10-05	present
93	125	2026-10-05	present
105	125	2026-10-05	present
252	125	2026-10-05	late
259	125	2026-10-05	present
263	125	2026-10-05	present
264	125	2026-10-05	late
278	125	2026-10-05	present
286	125	2026-10-05	present
287	125	2026-10-05	late
299	125	2026-10-05	present
315	125	2026-10-05	present
318	125	2026-10-05	present
322	125	2026-10-05	present
324	125	2026-10-05	absent
353	125	2026-10-05	present
357	125	2026-10-05	present
25	119	2026-10-07	present
28	119	2026-10-07	late
33	119	2026-10-07	present
34	119	2026-10-07	present
37	119	2026-10-07	present
39	119	2026-10-07	present
44	119	2026-10-07	absent
55	119	2026-10-07	present
60	119	2026-10-07	present
61	119	2026-10-07	present
63	119	2026-10-07	absent
67	119	2026-10-07	present
68	119	2026-10-07	present
70	119	2026-10-07	absent
71	119	2026-10-07	present
73	119	2026-10-07	present
74	119	2026-10-07	present
81	119	2026-10-07	present
87	119	2026-10-07	present
93	119	2026-10-07	late
103	119	2026-10-07	present
104	119	2026-10-07	absent
105	119	2026-10-07	late
113	119	2026-10-07	present
117	119	2026-10-07	present
118	119	2026-10-07	absent
251	119	2026-10-07	present
252	119	2026-10-07	present
259	119	2026-10-07	present
264	119	2026-10-07	present
38	113	2026-10-05	present
50	113	2026-10-05	present
55	113	2026-10-05	present
63	113	2026-10-05	present
65	113	2026-10-05	present
71	113	2026-10-05	absent
73	113	2026-10-05	absent
75	113	2026-10-05	present
80	113	2026-10-05	present
84	113	2026-10-05	present
99	113	2026-10-05	present
105	113	2026-10-05	present
106	113	2026-10-05	present
244	113	2026-10-05	present
246	113	2026-10-05	present
253	113	2026-10-05	present
256	113	2026-10-05	present
264	113	2026-10-05	late
267	113	2026-10-05	absent
274	113	2026-10-05	present
275	113	2026-10-05	absent
276	113	2026-10-05	present
329	113	2026-10-05	present
335	113	2026-10-05	present
353	113	2026-10-05	present
126	153	2026-10-05	present
128	153	2026-10-05	present
130	153	2026-10-05	present
137	153	2026-10-05	present
139	153	2026-10-05	present
144	153	2026-10-05	present
147	153	2026-10-05	present
153	153	2026-10-05	present
162	153	2026-10-05	present
164	153	2026-10-05	absent
171	153	2026-10-05	present
175	153	2026-10-05	present
182	153	2026-10-05	present
183	153	2026-10-05	present
186	153	2026-10-05	present
196	153	2026-10-05	present
197	153	2026-10-05	present
198	153	2026-10-05	present
202	153	2026-10-05	present
206	153	2026-10-05	present
208	153	2026-10-05	present
210	153	2026-10-05	present
211	153	2026-10-05	present
224	153	2026-10-05	present
226	153	2026-10-05	present
170	147	2026-10-09	present
171	147	2026-10-09	present
176	147	2026-10-09	present
177	147	2026-10-09	present
193	147	2026-10-09	present
195	147	2026-10-09	absent
196	147	2026-10-09	present
199	147	2026-10-09	present
200	147	2026-10-09	present
201	147	2026-10-09	absent
202	147	2026-10-09	present
203	147	2026-10-09	present
204	147	2026-10-09	absent
30	120	2026-10-09	present
35	120	2026-10-09	absent
38	120	2026-10-09	present
46	120	2026-10-09	present
50	120	2026-10-09	present
52	120	2026-10-09	present
54	120	2026-10-09	absent
64	120	2026-10-09	present
75	120	2026-10-09	present
80	120	2026-10-09	present
84	120	2026-10-09	absent
89	120	2026-10-09	present
91	120	2026-10-09	present
94	120	2026-10-09	absent
96	120	2026-10-09	present
97	120	2026-10-09	present
98	120	2026-10-09	late
99	120	2026-10-09	present
101	120	2026-10-09	late
106	120	2026-10-09	present
114	120	2026-10-09	present
130	120	2026-10-09	present
241	120	2026-10-09	present
243	120	2026-10-09	present
244	120	2026-10-09	present
250	120	2026-10-09	absent
253	120	2026-10-09	present
254	120	2026-10-09	present
256	120	2026-10-09	absent
257	120	2026-10-09	present
6	160	2026-10-05	present
10	160	2026-10-05	present
11	160	2026-10-05	present
23	160	2026-10-05	present
47	160	2026-10-05	present
59	160	2026-10-05	present
120	160	2026-10-05	late
332	160	2026-10-05	present
340	160	2026-10-05	present
1	131	2026-10-09	present
2	131	2026-10-09	present
4	131	2026-10-09	late
9	131	2026-10-09	present
12	131	2026-10-09	present
154	131	2026-10-09	present
236	131	2026-10-09	present
265	131	2026-10-09	present
269	131	2026-10-09	absent
272	131	2026-10-09	present
273	131	2026-10-09	present
274	131	2026-10-09	late
278	131	2026-10-09	absent
281	131	2026-10-09	present
283	131	2026-10-09	absent
284	131	2026-10-09	present
286	131	2026-10-09	absent
287	131	2026-10-09	present
352	131	2026-10-09	present
354	131	2026-10-09	present
355	131	2026-10-09	present
356	131	2026-10-09	present
357	131	2026-10-09	late
359	131	2026-10-09	present
360	131	2026-10-09	present
66	151	2026-10-05	present
114	151	2026-10-05	present
120	151	2026-10-05	present
151	151	2026-10-05	absent
241	151	2026-10-05	absent
243	151	2026-10-05	present
247	151	2026-10-05	present
250	151	2026-10-05	present
254	151	2026-10-05	present
255	151	2026-10-05	absent
266	151	2026-10-05	present
270	151	2026-10-05	present
271	151	2026-10-05	late
294	151	2026-10-05	present
303	151	2026-10-05	present
311	151	2026-10-05	absent
314	151	2026-10-05	present
316	151	2026-10-05	present
321	151	2026-10-05	present
325	151	2026-10-05	absent
326	151	2026-10-05	absent
332	151	2026-10-05	present
334	151	2026-10-05	present
340	151	2026-10-05	present
344	151	2026-10-05	present
52	138	2026-10-09	present
169	138	2026-10-09	absent
170	138	2026-10-09	absent
171	138	2026-10-09	present
172	138	2026-10-09	absent
176	138	2026-10-09	absent
179	138	2026-10-09	absent
193	138	2026-10-09	present
198	138	2026-10-09	present
199	138	2026-10-09	present
201	138	2026-10-09	present
203	138	2026-10-09	present
204	138	2026-10-09	absent
1	134	2026-10-05	present
12	134	2026-10-05	present
14	134	2026-10-05	present
15	134	2026-10-05	absent
19	134	2026-10-05	present
20	134	2026-10-05	late
27	134	2026-10-05	absent
29	134	2026-10-05	present
32	134	2026-10-05	present
40	134	2026-10-05	absent
45	134	2026-10-05	present
85	134	2026-10-05	absent
88	134	2026-10-05	present
95	134	2026-10-05	present
111	134	2026-10-05	late
116	134	2026-10-05	absent
185	134	2026-10-05	present
289	134	2026-10-05	present
291	134	2026-10-05	present
292	134	2026-10-05	present
293	134	2026-10-05	present
295	134	2026-10-05	present
298	134	2026-10-05	present
307	134	2026-10-05	present
310	134	2026-10-05	present
313	134	2026-10-05	present
337	134	2026-10-05	late
338	134	2026-10-05	present
346	134	2026-10-05	late
348	134	2026-10-05	present
25	144	2026-10-07	present
26	144	2026-10-07	present
27	144	2026-10-07	absent
29	144	2026-10-07	present
32	144	2026-10-07	present
34	144	2026-10-07	present
70	144	2026-10-07	present
72	144	2026-10-07	absent
83	144	2026-10-07	present
85	144	2026-10-07	late
86	144	2026-10-07	present
88	144	2026-10-07	absent
95	144	2026-10-07	absent
107	144	2026-10-07	present
178	144	2026-10-07	present
289	144	2026-10-07	absent
290	144	2026-10-07	present
291	144	2026-10-07	present
292	144	2026-10-07	present
293	144	2026-10-07	present
295	144	2026-10-07	present
298	144	2026-10-07	present
300	144	2026-10-07	present
313	144	2026-10-07	present
320	144	2026-10-07	present
3	163	2026-10-07	late
5	163	2026-10-07	present
6	163	2026-10-07	late
10	163	2026-10-07	late
11	163	2026-10-07	present
16	163	2026-10-07	present
17	163	2026-10-07	absent
18	163	2026-10-07	present
21	163	2026-10-07	present
23	163	2026-10-07	present
167	163	2026-10-07	present
277	163	2026-10-07	present
279	163	2026-10-07	present
280	163	2026-10-07	present
282	163	2026-10-07	absent
288	163	2026-10-07	present
349	163	2026-10-07	absent
351	163	2026-10-07	absent
358	163	2026-10-07	present
4	158	2026-10-05	present
13	158	2026-10-05	late
17	158	2026-10-05	present
38	158	2026-10-05	late
46	158	2026-10-05	present
50	158	2026-10-05	present
52	158	2026-10-05	present
73	158	2026-10-05	present
75	158	2026-10-05	present
80	158	2026-10-05	present
84	158	2026-10-05	present
93	158	2026-10-05	present
110	158	2026-10-05	present
182	158	2026-10-05	present
208	158	2026-10-05	absent
301	158	2026-10-05	present
302	158	2026-10-05	present
305	158	2026-10-05	present
329	158	2026-10-05	present
339	158	2026-10-05	absent
1	155	2026-10-09	present
12	155	2026-10-09	present
14	155	2026-10-09	present
15	155	2026-10-09	present
27	155	2026-10-09	present
32	155	2026-10-09	present
41	155	2026-10-09	present
51	155	2026-10-09	present
57	155	2026-10-09	present
77	155	2026-10-09	present
83	155	2026-10-09	present
88	155	2026-10-09	present
111	155	2026-10-09	present
328	155	2026-10-09	absent
330	155	2026-10-09	absent
331	155	2026-10-09	present
337	155	2026-10-09	present
346	155	2026-10-09	present
347	155	2026-10-09	present
348	155	2026-10-09	present
15	118	2026-10-07	present
26	118	2026-10-07	present
27	118	2026-10-07	present
29	118	2026-10-07	absent
32	118	2026-10-07	present
40	118	2026-10-07	present
41	118	2026-10-07	present
43	118	2026-10-07	absent
45	118	2026-10-07	late
51	118	2026-10-07	late
56	118	2026-10-07	absent
57	118	2026-10-07	present
72	118	2026-10-07	absent
76	118	2026-10-07	absent
77	118	2026-10-07	present
79	118	2026-10-07	present
82	118	2026-10-07	present
83	118	2026-10-07	absent
85	118	2026-10-07	present
88	118	2026-10-07	present
95	118	2026-10-07	present
107	118	2026-10-07	present
111	118	2026-10-07	present
115	118	2026-10-07	present
116	118	2026-10-07	present
242	118	2026-10-07	present
245	118	2026-10-07	present
258	118	2026-10-07	present
260	118	2026-10-07	present
261	118	2026-10-07	present
147	133	2026-10-09	present
150	133	2026-10-09	present
151	133	2026-10-09	present
155	133	2026-10-09	absent
156	133	2026-10-09	absent
157	133	2026-10-09	present
158	133	2026-10-09	present
159	133	2026-10-09	present
160	133	2026-10-09	present
163	133	2026-10-09	present
164	133	2026-10-09	absent
165	133	2026-10-09	present
168	133	2026-10-09	present
229	133	2026-10-09	present
231	133	2026-10-09	absent
232	133	2026-10-09	present
234	133	2026-10-09	present
235	133	2026-10-09	present
237	133	2026-10-09	present
240	133	2026-10-09	present
40	111	2026-10-09	present
41	111	2026-10-09	present
45	111	2026-10-09	absent
51	111	2026-10-09	absent
56	111	2026-10-09	present
57	111	2026-10-09	present
76	111	2026-10-09	present
77	111	2026-10-09	present
79	111	2026-10-09	present
83	111	2026-10-09	present
107	111	2026-10-09	late
242	111	2026-10-09	present
258	111	2026-10-09	present
261	111	2026-10-09	present
265	111	2026-10-09	present
272	111	2026-10-09	late
273	111	2026-10-09	present
328	111	2026-10-09	present
330	111	2026-10-09	absent
331	111	2026-10-09	present
336	111	2026-10-09	present
350	111	2026-10-09	present
352	111	2026-10-09	present
359	111	2026-10-09	late
360	111	2026-10-09	present
88	123	2026-10-07	present
95	123	2026-10-07	late
107	123	2026-10-07	present
258	123	2026-10-07	late
260	123	2026-10-07	present
261	123	2026-10-07	absent
272	123	2026-10-07	present
273	123	2026-10-07	absent
281	123	2026-10-07	late
284	123	2026-10-07	present
289	123	2026-10-07	present
291	123	2026-10-07	present
292	123	2026-10-07	present
293	123	2026-10-07	present
295	123	2026-10-07	present
298	123	2026-10-07	present
313	123	2026-10-07	present
350	123	2026-10-07	absent
352	123	2026-10-07	present
359	123	2026-10-07	present
230	128	2026-10-05	late
89	126	2026-10-07	present
96	126	2026-10-07	present
98	126	2026-10-07	present
99	126	2026-10-07	present
244	126	2026-10-07	late
246	126	2026-10-07	absent
253	126	2026-10-07	present
256	126	2026-10-07	late
257	126	2026-10-07	present
267	126	2026-10-07	present
274	126	2026-10-07	absent
275	126	2026-10-07	present
276	126	2026-10-07	absent
277	126	2026-10-07	present
280	126	2026-10-07	present
282	126	2026-10-07	present
288	126	2026-10-07	present
296	126	2026-10-07	present
349	126	2026-10-07	present
358	126	2026-10-07	present
16	142	2026-10-05	present
23	142	2026-10-05	present
59	142	2026-10-05	absent
332	142	2026-10-05	present
340	142	2026-10-05	present
344	142	2026-10-05	present
123	152	2026-10-07	late
125	152	2026-10-07	absent
131	152	2026-10-07	present
133	152	2026-10-07	present
134	152	2026-10-07	present
135	152	2026-10-07	present
142	152	2026-10-07	absent
145	152	2026-10-07	present
146	152	2026-10-07	present
150	152	2026-10-07	present
154	152	2026-10-07	absent
156	152	2026-10-07	present
158	152	2026-10-07	absent
159	152	2026-10-07	present
160	152	2026-10-07	present
181	152	2026-10-07	present
190	152	2026-10-07	present
200	152	2026-10-07	late
204	152	2026-10-07	present
209	152	2026-10-07	present
216	152	2026-10-07	present
219	152	2026-10-07	present
225	152	2026-10-07	present
227	152	2026-10-07	present
228	152	2026-10-07	present
2	157	2026-10-09	absent
9	157	2026-10-09	present
22	157	2026-10-09	present
24	157	2026-10-09	present
28	157	2026-10-09	present
34	157	2026-10-09	present
37	157	2026-10-09	present
39	157	2026-10-09	absent
44	157	2026-10-09	present
55	157	2026-10-09	present
60	157	2026-10-09	present
74	157	2026-10-09	present
81	157	2026-10-09	present
113	157	2026-10-09	present
304	157	2026-10-09	present
308	157	2026-10-09	present
333	157	2026-10-09	present
335	157	2026-10-09	absent
343	157	2026-10-09	present
345	157	2026-10-09	present
3	136	2026-10-05	present
4	136	2026-10-05	present
5	136	2026-10-05	absent
13	136	2026-10-05	present
17	136	2026-10-05	present
18	136	2026-10-05	absent
21	136	2026-10-05	present
30	136	2026-10-05	present
35	136	2026-10-05	present
38	136	2026-10-05	present
46	136	2026-10-05	present
48	136	2026-10-05	present
89	136	2026-10-05	absent
91	136	2026-10-05	present
93	136	2026-10-05	absent
94	136	2026-10-05	late
96	136	2026-10-05	present
110	136	2026-10-05	present
114	136	2026-10-05	present
189	136	2026-10-05	present
197	136	2026-10-05	present
294	136	2026-10-05	present
296	136	2026-10-05	present
301	136	2026-10-05	present
302	136	2026-10-05	present
303	136	2026-10-05	present
311	136	2026-10-05	present
316	136	2026-10-05	present
339	136	2026-10-05	absent
342	136	2026-10-05	present
110	150	2026-10-09	present
122	150	2026-10-09	present
179	150	2026-10-09	present
189	150	2026-10-09	present
214	150	2026-10-09	present
244	150	2026-10-09	late
246	150	2026-10-09	present
253	150	2026-10-09	present
256	150	2026-10-09	late
257	150	2026-10-09	absent
264	150	2026-10-09	present
267	150	2026-10-09	present
276	150	2026-10-09	present
277	150	2026-10-09	present
279	150	2026-10-09	late
280	150	2026-10-09	present
282	150	2026-10-09	absent
287	150	2026-10-09	late
288	150	2026-10-09	absent
296	150	2026-10-09	absent
299	150	2026-10-09	present
301	150	2026-10-09	absent
302	150	2026-10-09	absent
305	150	2026-10-09	present
315	150	2026-10-09	absent
329	150	2026-10-09	present
333	150	2026-10-09	absent
335	150	2026-10-09	present
339	150	2026-10-09	present
342	150	2026-10-09	present
22	140	2026-10-07	absent
24	140	2026-10-07	present
55	140	2026-10-07	present
60	140	2026-10-07	present
73	140	2026-10-07	present
74	140	2026-10-07	present
81	140	2026-10-07	present
82	140	2026-10-07	present
216	140	2026-10-07	present
304	140	2026-10-07	present
305	140	2026-10-07	absent
307	140	2026-10-07	present
308	140	2026-10-07	present
309	140	2026-10-07	present
329	140	2026-10-07	present
333	140	2026-10-07	late
338	140	2026-10-07	present
339	140	2026-10-07	present
341	140	2026-10-07	present
343	140	2026-10-07	present
14	139	2026-10-09	present
15	139	2026-10-09	present
19	139	2026-10-09	present
20	139	2026-10-09	absent
51	139	2026-10-09	present
56	139	2026-10-09	present
57	139	2026-10-09	present
76	139	2026-10-09	present
77	139	2026-10-09	present
79	139	2026-10-09	late
83	139	2026-10-09	present
225	139	2026-10-09	present
310	139	2026-10-09	present
328	139	2026-10-09	present
331	139	2026-10-09	absent
336	139	2026-10-09	present
337	139	2026-10-09	present
346	139	2026-10-09	present
347	139	2026-10-09	present
348	139	2026-10-09	late
40	164	2026-10-09	present
43	164	2026-10-09	late
157	164	2026-10-09	present
158	164	2026-10-09	present
159	164	2026-10-09	present
160	164	2026-10-09	present
163	164	2026-10-09	present
164	164	2026-10-09	present
166	164	2026-10-09	present
168	164	2026-10-09	absent
230	164	2026-10-09	present
232	164	2026-10-09	present
233	164	2026-10-09	present
234	164	2026-10-09	absent
236	164	2026-10-09	present
237	164	2026-10-09	present
239	164	2026-10-09	late
240	164	2026-10-09	present
10	137	2026-10-07	present
16	137	2026-10-07	present
47	137	2026-10-07	absent
92	137	2026-10-07	present
120	137	2026-10-07	present
314	137	2026-10-07	present
321	137	2026-10-07	present
340	137	2026-10-07	present
344	137	2026-10-07	absent
3	159	2026-10-07	present
5	159	2026-10-07	present
16	159	2026-10-07	absent
18	159	2026-10-07	present
21	159	2026-10-07	present
30	159	2026-10-07	present
35	159	2026-10-07	absent
48	159	2026-10-07	present
49	159	2026-10-07	present
53	159	2026-10-07	present
54	159	2026-10-07	present
78	159	2026-10-07	present
114	159	2026-10-07	present
189	159	2026-10-07	late
311	159	2026-10-07	present
325	159	2026-10-07	present
326	159	2026-10-07	absent
334	159	2026-10-07	present
342	159	2026-10-07	present
344	159	2026-10-07	absent
13	141	2026-10-05	present
17	141	2026-10-05	present
18	141	2026-10-05	present
21	141	2026-10-05	present
49	141	2026-10-05	present
50	141	2026-10-05	present
52	141	2026-10-05	present
53	141	2026-10-05	present
54	141	2026-10-05	absent
75	141	2026-10-05	present
78	141	2026-10-05	absent
80	141	2026-10-05	present
84	141	2026-10-05	present
301	141	2026-10-05	present
302	141	2026-10-05	present
303	141	2026-10-05	present
311	141	2026-10-05	present
325	141	2026-10-05	present
326	141	2026-10-05	present
334	141	2026-10-05	present
121	122	2026-10-09	present
123	122	2026-10-09	present
126	122	2026-10-09	present
128	122	2026-10-09	present
129	122	2026-10-09	present
132	122	2026-10-09	absent
134	122	2026-10-09	present
135	122	2026-10-09	present
136	122	2026-10-09	present
137	122	2026-10-09	present
140	122	2026-10-09	absent
141	122	2026-10-09	present
142	122	2026-10-09	absent
136	154	2026-10-09	present
149	154	2026-10-09	present
163	154	2026-10-09	present
165	154	2026-10-09	present
167	154	2026-10-09	absent
184	154	2026-10-09	present
191	154	2026-10-09	present
192	154	2026-10-09	present
193	154	2026-10-09	absent
195	154	2026-10-09	absent
199	154	2026-10-09	absent
218	154	2026-10-09	present
223	154	2026-10-09	absent
28	145	2026-10-09	present
33	145	2026-10-09	absent
61	145	2026-10-09	present
63	145	2026-10-09	late
65	145	2026-10-09	present
67	145	2026-10-09	present
68	145	2026-10-09	absent
71	145	2026-10-09	present
87	145	2026-10-09	present
89	145	2026-10-09	present
93	145	2026-10-09	present
96	145	2026-10-09	present
99	145	2026-10-09	present
103	145	2026-10-09	present
104	145	2026-10-09	late
105	145	2026-10-09	late
106	145	2026-10-09	present
296	145	2026-10-09	present
299	145	2026-10-09	absent
315	145	2026-10-09	absent
318	145	2026-10-09	present
319	145	2026-10-09	present
322	145	2026-10-09	present
323	145	2026-10-09	present
324	145	2026-10-09	absent
88	148	2026-10-05	absent
111	148	2026-10-05	absent
116	148	2026-10-05	present
242	148	2026-10-05	present
245	148	2026-10-05	present
258	148	2026-10-05	present
260	148	2026-10-05	present
261	148	2026-10-05	late
265	148	2026-10-05	present
272	148	2026-10-05	present
273	148	2026-10-05	present
281	148	2026-10-05	present
284	148	2026-10-05	present
289	148	2026-10-05	present
291	148	2026-10-05	present
292	148	2026-10-05	present
293	148	2026-10-05	present
295	148	2026-10-05	present
298	148	2026-10-05	absent
310	148	2026-10-05	present
313	148	2026-10-05	present
328	148	2026-10-05	present
330	148	2026-10-05	present
331	148	2026-10-05	present
336	148	2026-10-05	late
337	148	2026-10-05	present
338	148	2026-10-05	present
346	148	2026-10-05	present
347	148	2026-10-05	present
348	148	2026-10-05	present
126	130	2026-10-07	absent
128	130	2026-10-07	present
136	130	2026-10-07	present
140	130	2026-10-07	present
144	130	2026-10-07	present
149	130	2026-10-07	present
163	130	2026-10-07	present
165	130	2026-10-07	present
171	130	2026-10-07	present
193	130	2026-10-07	present
196	130	2026-10-07	late
197	130	2026-10-07	present
198	130	2026-10-07	present
199	130	2026-10-07	present
202	130	2026-10-07	present
231	130	2026-10-07	late
237	130	2026-10-07	present
239	130	2026-10-07	present
240	130	2026-10-07	absent
121	129	2026-10-09	present
124	129	2026-10-09	absent
125	129	2026-10-09	present
129	129	2026-10-09	present
133	129	2026-10-09	present
134	129	2026-10-09	present
135	129	2026-10-09	late
137	129	2026-10-09	present
139	129	2026-10-09	absent
146	129	2026-10-09	present
150	129	2026-10-09	present
153	129	2026-10-09	present
156	129	2026-10-09	present
157	129	2026-10-09	present
158	129	2026-10-09	present
160	129	2026-10-09	present
162	129	2026-10-09	present
166	129	2026-10-09	present
168	129	2026-10-09	absent
170	129	2026-10-09	absent
172	129	2026-10-09	present
176	129	2026-10-09	present
200	129	2026-10-09	present
201	129	2026-10-09	late
203	129	2026-10-09	present
204	129	2026-10-09	late
229	129	2026-10-09	present
232	129	2026-10-09	present
233	129	2026-10-09	absent
236	129	2026-10-09	present
182	143	2026-10-09	present
184	143	2026-10-09	present
186	143	2026-10-09	absent
189	143	2026-10-09	present
191	143	2026-10-09	present
192	143	2026-10-09	absent
205	143	2026-10-09	absent
206	143	2026-10-09	present
207	143	2026-10-09	present
208	143	2026-10-09	present
209	143	2026-10-09	present
211	143	2026-10-09	absent
213	143	2026-10-09	present
214	143	2026-10-09	present
215	143	2026-10-09	absent
218	143	2026-10-09	present
219	143	2026-10-09	present
220	143	2026-10-09	present
221	143	2026-10-09	present
222	143	2026-10-09	present
223	143	2026-10-09	absent
224	143	2026-10-09	absent
227	143	2026-10-09	present
228	143	2026-10-09	present
123	116	2026-10-12	absent
125	116	2026-10-12	present
131	116	2026-10-12	present
133	116	2026-10-12	absent
134	116	2026-10-12	present
137	116	2026-10-12	absent
139	116	2026-10-12	late
142	116	2026-10-12	present
145	116	2026-10-12	present
146	116	2026-10-12	present
153	116	2026-10-12	present
155	116	2026-10-12	present
156	116	2026-10-12	present
206	116	2026-10-12	present
207	116	2026-10-12	present
209	116	2026-10-12	absent
210	116	2026-10-12	present
229	116	2026-10-12	absent
233	116	2026-10-12	present
235	116	2026-10-12	late
30	146	2026-10-14	present
35	146	2026-10-14	present
62	146	2026-10-14	late
64	146	2026-10-14	present
66	146	2026-10-14	present
91	146	2026-10-14	absent
92	146	2026-10-14	present
94	146	2026-10-14	present
97	146	2026-10-14	present
98	146	2026-10-14	present
101	146	2026-10-14	present
102	146	2026-10-14	present
175	146	2026-10-14	present
294	146	2026-10-14	present
314	146	2026-10-14	present
316	146	2026-10-14	present
321	146	2026-10-14	present
1	162	2026-10-12	absent
2	162	2026-10-12	late
4	162	2026-10-12	present
9	162	2026-10-12	present
13	162	2026-10-12	present
14	162	2026-10-12	present
15	162	2026-10-12	absent
19	162	2026-10-12	absent
20	162	2026-10-12	present
22	162	2026-10-12	absent
24	162	2026-10-12	present
278	162	2026-10-12	present
281	162	2026-10-12	present
283	162	2026-10-12	present
284	162	2026-10-12	absent
286	162	2026-10-12	present
287	162	2026-10-12	late
350	162	2026-10-12	present
352	162	2026-10-12	present
353	162	2026-10-12	present
354	162	2026-10-12	present
355	162	2026-10-12	present
356	162	2026-10-12	present
359	162	2026-10-12	present
360	162	2026-10-12	present
3	132	2026-10-14	present
5	132	2026-10-14	present
6	132	2026-10-14	present
10	132	2026-10-14	present
11	132	2026-10-14	present
266	132	2026-10-14	absent
267	132	2026-10-14	present
271	132	2026-10-14	absent
275	132	2026-10-14	present
276	132	2026-10-14	present
277	132	2026-10-14	present
279	132	2026-10-14	present
280	132	2026-10-14	present
288	132	2026-10-14	present
349	132	2026-10-14	present
351	132	2026-10-14	present
358	132	2026-10-14	present
47	115	2026-10-12	absent
59	115	2026-10-12	present
66	115	2026-10-12	late
120	115	2026-10-12	present
255	115	2026-10-12	present
270	115	2026-10-12	present
271	115	2026-10-12	present
332	115	2026-10-12	present
46	114	2026-10-14	present
48	114	2026-10-14	present
49	114	2026-10-14	present
52	114	2026-10-14	present
53	114	2026-10-14	present
54	114	2026-10-14	present
62	114	2026-10-14	present
64	114	2026-10-14	absent
78	114	2026-10-14	present
97	114	2026-10-14	present
98	114	2026-10-14	present
101	114	2026-10-14	present
102	114	2026-10-14	late
241	114	2026-10-14	present
243	114	2026-10-14	present
247	114	2026-10-14	present
250	114	2026-10-14	present
254	114	2026-10-14	present
257	114	2026-10-14	present
266	114	2026-10-14	present
325	114	2026-10-14	present
326	114	2026-10-14	late
349	114	2026-10-14	present
351	114	2026-10-14	present
358	114	2026-10-14	present
33	112	2026-10-16	present
37	112	2026-10-16	present
39	112	2026-10-16	absent
43	112	2026-10-16	present
44	112	2026-10-16	late
60	112	2026-10-16	absent
67	112	2026-10-16	absent
68	112	2026-10-16	present
70	112	2026-10-16	present
72	112	2026-10-16	present
74	112	2026-10-16	late
81	112	2026-10-16	present
82	112	2026-10-16	present
104	112	2026-10-16	present
245	112	2026-10-16	present
251	112	2026-10-16	present
252	112	2026-10-16	present
259	112	2026-10-16	present
263	112	2026-10-16	present
269	112	2026-10-16	present
333	112	2026-10-16	present
354	112	2026-10-16	absent
355	112	2026-10-16	present
356	112	2026-10-16	present
357	112	2026-10-16	present
19	156	2026-10-14	present
20	156	2026-10-14	present
26	156	2026-10-14	absent
29	156	2026-10-14	present
40	156	2026-10-14	absent
43	156	2026-10-14	present
45	156	2026-10-14	present
56	156	2026-10-14	present
76	156	2026-10-14	present
79	156	2026-10-14	present
82	156	2026-10-14	present
115	156	2026-10-14	present
116	156	2026-10-14	present
118	156	2026-10-14	present
207	156	2026-10-14	present
307	156	2026-10-14	absent
309	156	2026-10-14	present
310	156	2026-10-14	present
336	156	2026-10-14	present
338	156	2026-10-14	present
2	135	2026-10-14	present
22	135	2026-10-14	late
24	135	2026-10-14	present
25	135	2026-10-14	present
26	135	2026-10-14	late
33	135	2026-10-14	present
37	135	2026-10-14	present
44	135	2026-10-14	present
86	135	2026-10-14	absent
87	135	2026-10-14	present
113	135	2026-10-14	present
115	135	2026-10-14	present
117	135	2026-10-14	absent
118	135	2026-10-14	absent
290	135	2026-10-14	absent
299	135	2026-10-14	present
300	135	2026-10-14	present
304	135	2026-10-14	present
305	135	2026-10-14	absent
308	135	2026-10-14	absent
309	135	2026-10-14	present
315	135	2026-10-14	present
318	135	2026-10-14	present
319	135	2026-10-14	present
320	135	2026-10-14	present
322	135	2026-10-14	late
323	135	2026-10-14	present
324	135	2026-10-14	present
341	135	2026-10-14	present
345	135	2026-10-14	present
62	127	2026-10-16	absent
64	127	2026-10-16	present
66	127	2026-10-16	present
92	127	2026-10-16	present
94	127	2026-10-16	present
97	127	2026-10-16	late
101	127	2026-10-16	present
102	127	2026-10-16	absent
241	127	2026-10-16	present
243	127	2026-10-16	present
247	127	2026-10-16	present
250	127	2026-10-16	present
254	127	2026-10-16	present
270	127	2026-10-16	present
271	127	2026-10-16	present
294	127	2026-10-16	present
314	127	2026-10-16	present
316	127	2026-10-16	present
321	127	2026-10-16	present
351	127	2026-10-16	absent
67	124	2026-10-12	present
68	124	2026-10-12	present
70	124	2026-10-12	present
72	124	2026-10-12	present
85	124	2026-10-12	present
86	124	2026-10-12	absent
87	124	2026-10-12	present
103	124	2026-10-12	present
104	124	2026-10-12	absent
245	124	2026-10-12	present
251	124	2026-10-12	present
265	124	2026-10-12	present
269	124	2026-10-12	present
290	124	2026-10-12	present
300	124	2026-10-12	present
319	124	2026-10-12	present
320	124	2026-10-12	present
323	124	2026-10-12	present
354	124	2026-10-12	present
356	124	2026-10-12	late
113	149	2026-10-14	present
115	149	2026-10-14	present
117	149	2026-10-14	absent
118	149	2026-10-14	absent
129	149	2026-10-14	absent
141	149	2026-10-14	present
152	149	2026-10-14	present
172	149	2026-10-14	present
178	149	2026-10-14	present
251	149	2026-10-14	present
252	149	2026-10-14	present
259	149	2026-10-14	late
263	149	2026-10-14	present
269	149	2026-10-14	present
278	149	2026-10-14	present
283	149	2026-10-14	present
286	149	2026-10-14	present
290	149	2026-10-14	absent
300	149	2026-10-14	present
304	149	2026-10-14	absent
307	149	2026-10-14	present
308	149	2026-10-14	present
309	149	2026-10-14	present
318	149	2026-10-14	present
322	149	2026-10-14	present
323	149	2026-10-14	late
324	149	2026-10-14	present
341	149	2026-10-14	present
343	149	2026-10-14	late
345	149	2026-10-14	present
61	161	2026-10-14	absent
64	161	2026-10-14	present
96	161	2026-10-14	present
184	161	2026-10-14	present
185	161	2026-10-14	present
187	161	2026-10-14	present
190	161	2026-10-14	present
191	161	2026-10-14	absent
206	161	2026-10-14	present
209	161	2026-10-14	present
210	161	2026-10-14	present
214	161	2026-10-14	present
215	161	2026-10-14	present
216	161	2026-10-14	present
219	161	2026-10-14	present
221	161	2026-10-14	absent
222	161	2026-10-14	present
223	161	2026-10-14	present
224	161	2026-10-14	present
225	161	2026-10-14	present
226	161	2026-10-14	present
227	161	2026-10-14	present
48	121	2026-10-12	present
49	121	2026-10-12	present
53	121	2026-10-12	present
59	121	2026-10-12	present
66	121	2026-10-12	present
78	121	2026-10-12	present
92	121	2026-10-12	present
102	121	2026-10-12	present
120	121	2026-10-12	present
247	121	2026-10-12	present
255	121	2026-10-12	present
126	117	2026-10-14	present
130	117	2026-10-14	present
132	117	2026-10-14	present
140	117	2026-10-14	present
144	117	2026-10-14	present
211	117	2026-10-14	present
213	117	2026-10-14	present
215	117	2026-10-14	late
231	117	2026-10-14	present
237	117	2026-10-14	present
240	117	2026-10-14	present
61	125	2026-10-12	present
63	125	2026-10-12	present
65	125	2026-10-12	present
71	125	2026-10-12	absent
93	125	2026-10-12	present
105	125	2026-10-12	absent
252	125	2026-10-12	late
259	125	2026-10-12	late
263	125	2026-10-12	absent
264	125	2026-10-12	absent
278	125	2026-10-12	present
286	125	2026-10-12	present
287	125	2026-10-12	late
299	125	2026-10-12	present
315	125	2026-10-12	present
318	125	2026-10-12	present
322	125	2026-10-12	present
324	125	2026-10-12	present
353	125	2026-10-12	present
357	125	2026-10-12	present
25	119	2026-10-14	late
28	119	2026-10-14	present
33	119	2026-10-14	present
34	119	2026-10-14	present
37	119	2026-10-14	present
39	119	2026-10-14	present
44	119	2026-10-14	present
55	119	2026-10-14	present
60	119	2026-10-14	present
61	119	2026-10-14	present
63	119	2026-10-14	present
67	119	2026-10-14	present
68	119	2026-10-14	late
70	119	2026-10-14	present
71	119	2026-10-14	present
73	119	2026-10-14	absent
74	119	2026-10-14	absent
81	119	2026-10-14	present
87	119	2026-10-14	present
93	119	2026-10-14	present
103	119	2026-10-14	present
104	119	2026-10-14	present
105	119	2026-10-14	present
113	119	2026-10-14	present
117	119	2026-10-14	present
118	119	2026-10-14	present
251	119	2026-10-14	present
252	119	2026-10-14	absent
259	119	2026-10-14	present
264	119	2026-10-14	present
38	113	2026-10-12	present
50	113	2026-10-12	present
55	113	2026-10-12	present
63	113	2026-10-12	present
65	113	2026-10-12	late
71	113	2026-10-12	present
73	113	2026-10-12	absent
75	113	2026-10-12	absent
80	113	2026-10-12	present
84	113	2026-10-12	present
99	113	2026-10-12	present
105	113	2026-10-12	absent
106	113	2026-10-12	present
244	113	2026-10-12	absent
246	113	2026-10-12	present
253	113	2026-10-12	present
256	113	2026-10-12	present
264	113	2026-10-12	present
267	113	2026-10-12	present
274	113	2026-10-12	present
275	113	2026-10-12	present
276	113	2026-10-12	absent
329	113	2026-10-12	present
335	113	2026-10-12	present
353	113	2026-10-12	present
126	153	2026-10-12	absent
128	153	2026-10-12	present
130	153	2026-10-12	present
137	153	2026-10-12	present
139	153	2026-10-12	present
144	153	2026-10-12	absent
147	153	2026-10-12	present
153	153	2026-10-12	absent
162	153	2026-10-12	absent
164	153	2026-10-12	present
171	153	2026-10-12	present
175	153	2026-10-12	present
182	153	2026-10-12	present
183	153	2026-10-12	present
186	153	2026-10-12	present
196	153	2026-10-12	absent
197	153	2026-10-12	present
198	153	2026-10-12	present
202	153	2026-10-12	late
206	153	2026-10-12	present
208	153	2026-10-12	absent
210	153	2026-10-12	present
211	153	2026-10-12	present
224	153	2026-10-12	present
226	153	2026-10-12	present
170	147	2026-10-16	late
171	147	2026-10-16	present
176	147	2026-10-16	present
177	147	2026-10-16	present
193	147	2026-10-16	present
195	147	2026-10-16	present
196	147	2026-10-16	absent
199	147	2026-10-16	late
200	147	2026-10-16	late
201	147	2026-10-16	present
202	147	2026-10-16	present
203	147	2026-10-16	present
204	147	2026-10-16	present
30	120	2026-10-16	present
35	120	2026-10-16	present
38	120	2026-10-16	present
46	120	2026-10-16	present
50	120	2026-10-16	present
52	120	2026-10-16	present
54	120	2026-10-16	absent
64	120	2026-10-16	late
75	120	2026-10-16	present
80	120	2026-10-16	present
84	120	2026-10-16	present
89	120	2026-10-16	present
91	120	2026-10-16	late
94	120	2026-10-16	present
96	120	2026-10-16	absent
97	120	2026-10-16	absent
98	120	2026-10-16	late
99	120	2026-10-16	present
101	120	2026-10-16	absent
106	120	2026-10-16	present
114	120	2026-10-16	present
130	120	2026-10-16	present
241	120	2026-10-16	present
243	120	2026-10-16	present
244	120	2026-10-16	absent
250	120	2026-10-16	present
253	120	2026-10-16	present
254	120	2026-10-16	present
256	120	2026-10-16	present
257	120	2026-10-16	absent
6	160	2026-10-12	present
10	160	2026-10-12	present
11	160	2026-10-12	present
23	160	2026-10-12	present
47	160	2026-10-12	present
59	160	2026-10-12	present
120	160	2026-10-12	present
332	160	2026-10-12	late
340	160	2026-10-12	absent
1	131	2026-10-16	present
2	131	2026-10-16	present
4	131	2026-10-16	present
9	131	2026-10-16	present
12	131	2026-10-16	present
154	131	2026-10-16	present
236	131	2026-10-16	present
265	131	2026-10-16	present
269	131	2026-10-16	present
272	131	2026-10-16	present
273	131	2026-10-16	present
274	131	2026-10-16	present
278	131	2026-10-16	present
281	131	2026-10-16	present
283	131	2026-10-16	present
284	131	2026-10-16	present
286	131	2026-10-16	present
287	131	2026-10-16	present
352	131	2026-10-16	present
354	131	2026-10-16	present
355	131	2026-10-16	present
356	131	2026-10-16	present
357	131	2026-10-16	present
359	131	2026-10-16	present
360	131	2026-10-16	present
66	151	2026-10-12	present
114	151	2026-10-12	present
120	151	2026-10-12	absent
151	151	2026-10-12	present
241	151	2026-10-12	late
243	151	2026-10-12	present
247	151	2026-10-12	present
250	151	2026-10-12	present
254	151	2026-10-12	present
255	151	2026-10-12	present
266	151	2026-10-12	present
270	151	2026-10-12	late
271	151	2026-10-12	absent
294	151	2026-10-12	absent
303	151	2026-10-12	present
311	151	2026-10-12	present
314	151	2026-10-12	present
316	151	2026-10-12	present
321	151	2026-10-12	late
325	151	2026-10-12	present
326	151	2026-10-12	present
332	151	2026-10-12	present
334	151	2026-10-12	present
340	151	2026-10-12	absent
344	151	2026-10-12	present
52	138	2026-10-16	present
169	138	2026-10-16	present
170	138	2026-10-16	present
171	138	2026-10-16	present
172	138	2026-10-16	present
176	138	2026-10-16	present
179	138	2026-10-16	present
193	138	2026-10-16	present
198	138	2026-10-16	absent
199	138	2026-10-16	absent
201	138	2026-10-16	present
203	138	2026-10-16	present
204	138	2026-10-16	present
1	134	2026-10-12	present
12	134	2026-10-12	present
14	134	2026-10-12	absent
15	134	2026-10-12	present
19	134	2026-10-12	present
20	134	2026-10-12	present
27	134	2026-10-12	present
29	134	2026-10-12	present
32	134	2026-10-12	present
40	134	2026-10-12	present
45	134	2026-10-12	present
85	134	2026-10-12	absent
88	134	2026-10-12	present
95	134	2026-10-12	present
111	134	2026-10-12	present
116	134	2026-10-12	absent
185	134	2026-10-12	present
289	134	2026-10-12	present
291	134	2026-10-12	present
292	134	2026-10-12	present
293	134	2026-10-12	present
295	134	2026-10-12	present
298	134	2026-10-12	present
307	134	2026-10-12	present
310	134	2026-10-12	present
313	134	2026-10-12	present
337	134	2026-10-12	present
338	134	2026-10-12	present
346	134	2026-10-12	present
348	134	2026-10-12	present
25	144	2026-10-14	late
26	144	2026-10-14	absent
27	144	2026-10-14	absent
29	144	2026-10-14	present
32	144	2026-10-14	present
34	144	2026-10-14	present
70	144	2026-10-14	present
72	144	2026-10-14	present
83	144	2026-10-14	present
85	144	2026-10-14	present
86	144	2026-10-14	present
88	144	2026-10-14	present
95	144	2026-10-14	present
107	144	2026-10-14	present
178	144	2026-10-14	present
289	144	2026-10-14	present
290	144	2026-10-14	absent
291	144	2026-10-14	absent
292	144	2026-10-14	present
293	144	2026-10-14	absent
295	144	2026-10-14	present
298	144	2026-10-14	present
300	144	2026-10-14	present
313	144	2026-10-14	absent
320	144	2026-10-14	present
3	163	2026-10-14	present
5	163	2026-10-14	present
6	163	2026-10-14	present
10	163	2026-10-14	present
11	163	2026-10-14	absent
16	163	2026-10-14	absent
17	163	2026-10-14	present
18	163	2026-10-14	absent
21	163	2026-10-14	absent
23	163	2026-10-14	present
167	163	2026-10-14	present
277	163	2026-10-14	present
279	163	2026-10-14	absent
280	163	2026-10-14	present
282	163	2026-10-14	present
288	163	2026-10-14	present
349	163	2026-10-14	present
351	163	2026-10-14	present
358	163	2026-10-14	present
4	158	2026-10-12	present
13	158	2026-10-12	present
17	158	2026-10-12	present
38	158	2026-10-12	present
46	158	2026-10-12	present
50	158	2026-10-12	present
52	158	2026-10-12	present
73	158	2026-10-12	present
75	158	2026-10-12	absent
80	158	2026-10-12	present
84	158	2026-10-12	present
93	158	2026-10-12	present
110	158	2026-10-12	present
182	158	2026-10-12	absent
208	158	2026-10-12	present
301	158	2026-10-12	present
302	158	2026-10-12	present
305	158	2026-10-12	absent
329	158	2026-10-12	present
339	158	2026-10-12	present
1	155	2026-10-16	present
12	155	2026-10-16	absent
14	155	2026-10-16	present
15	155	2026-10-16	present
27	155	2026-10-16	absent
32	155	2026-10-16	present
41	155	2026-10-16	absent
51	155	2026-10-16	present
57	155	2026-10-16	present
77	155	2026-10-16	present
83	155	2026-10-16	present
88	155	2026-10-16	present
111	155	2026-10-16	present
328	155	2026-10-16	present
330	155	2026-10-16	present
331	155	2026-10-16	present
337	155	2026-10-16	present
346	155	2026-10-16	present
347	155	2026-10-16	present
348	155	2026-10-16	absent
15	118	2026-10-14	present
26	118	2026-10-14	present
27	118	2026-10-14	late
29	118	2026-10-14	present
32	118	2026-10-14	present
40	118	2026-10-14	absent
41	118	2026-10-14	present
43	118	2026-10-14	present
45	118	2026-10-14	present
51	118	2026-10-14	absent
56	118	2026-10-14	present
57	118	2026-10-14	late
72	118	2026-10-14	present
76	118	2026-10-14	absent
77	118	2026-10-14	present
79	118	2026-10-14	present
82	118	2026-10-14	present
83	118	2026-10-14	absent
85	118	2026-10-14	present
88	118	2026-10-14	present
95	118	2026-10-14	present
107	118	2026-10-14	present
111	118	2026-10-14	present
115	118	2026-10-14	absent
116	118	2026-10-14	present
242	118	2026-10-14	present
245	118	2026-10-14	present
258	118	2026-10-14	present
260	118	2026-10-14	present
261	118	2026-10-14	present
147	133	2026-10-16	present
150	133	2026-10-16	present
151	133	2026-10-16	present
155	133	2026-10-16	present
156	133	2026-10-16	absent
157	133	2026-10-16	present
158	133	2026-10-16	present
159	133	2026-10-16	present
160	133	2026-10-16	present
163	133	2026-10-16	present
164	133	2026-10-16	present
165	133	2026-10-16	present
168	133	2026-10-16	present
229	133	2026-10-16	present
231	133	2026-10-16	present
232	133	2026-10-16	present
234	133	2026-10-16	present
235	133	2026-10-16	present
237	133	2026-10-16	present
240	133	2026-10-16	absent
40	111	2026-10-16	absent
41	111	2026-10-16	present
45	111	2026-10-16	absent
51	111	2026-10-16	present
56	111	2026-10-16	absent
57	111	2026-10-16	present
76	111	2026-10-16	present
77	111	2026-10-16	present
79	111	2026-10-16	present
83	111	2026-10-16	present
107	111	2026-10-16	present
242	111	2026-10-16	present
258	111	2026-10-16	present
261	111	2026-10-16	present
265	111	2026-10-16	present
272	111	2026-10-16	present
273	111	2026-10-16	present
328	111	2026-10-16	absent
330	111	2026-10-16	present
331	111	2026-10-16	present
336	111	2026-10-16	present
350	111	2026-10-16	late
352	111	2026-10-16	late
359	111	2026-10-16	present
360	111	2026-10-16	present
88	123	2026-10-14	present
95	123	2026-10-14	present
107	123	2026-10-14	present
258	123	2026-10-14	present
260	123	2026-10-14	present
261	123	2026-10-14	present
272	123	2026-10-14	present
273	123	2026-10-14	present
281	123	2026-10-14	late
284	123	2026-10-14	present
289	123	2026-10-14	late
291	123	2026-10-14	present
292	123	2026-10-14	present
293	123	2026-10-14	absent
295	123	2026-10-14	present
298	123	2026-10-14	present
313	123	2026-10-14	present
350	123	2026-10-14	absent
352	123	2026-10-14	present
359	123	2026-10-14	present
230	128	2026-10-12	present
89	126	2026-10-14	present
96	126	2026-10-14	present
98	126	2026-10-14	present
99	126	2026-10-14	absent
244	126	2026-10-14	present
246	126	2026-10-14	absent
253	126	2026-10-14	present
256	126	2026-10-14	present
257	126	2026-10-14	present
267	126	2026-10-14	present
274	126	2026-10-14	absent
275	126	2026-10-14	present
276	126	2026-10-14	present
277	126	2026-10-14	present
280	126	2026-10-14	present
282	126	2026-10-14	present
288	126	2026-10-14	present
296	126	2026-10-14	present
349	126	2026-10-14	present
358	126	2026-10-14	present
16	142	2026-10-12	present
23	142	2026-10-12	present
59	142	2026-10-12	present
332	142	2026-10-12	absent
340	142	2026-10-12	present
344	142	2026-10-12	present
123	152	2026-10-14	present
125	152	2026-10-14	present
131	152	2026-10-14	present
133	152	2026-10-14	present
134	152	2026-10-14	present
135	152	2026-10-14	present
142	152	2026-10-14	present
145	152	2026-10-14	absent
146	152	2026-10-14	present
150	152	2026-10-14	present
154	152	2026-10-14	present
156	152	2026-10-14	present
158	152	2026-10-14	present
159	152	2026-10-14	present
160	152	2026-10-14	present
181	152	2026-10-14	present
190	152	2026-10-14	present
200	152	2026-10-14	present
204	152	2026-10-14	present
209	152	2026-10-14	present
216	152	2026-10-14	present
219	152	2026-10-14	present
225	152	2026-10-14	present
227	152	2026-10-14	present
228	152	2026-10-14	present
2	157	2026-10-16	present
9	157	2026-10-16	present
22	157	2026-10-16	absent
24	157	2026-10-16	present
28	157	2026-10-16	absent
34	157	2026-10-16	present
37	157	2026-10-16	absent
39	157	2026-10-16	present
44	157	2026-10-16	present
55	157	2026-10-16	present
60	157	2026-10-16	present
74	157	2026-10-16	present
81	157	2026-10-16	present
113	157	2026-10-16	present
304	157	2026-10-16	late
308	157	2026-10-16	absent
333	157	2026-10-16	present
335	157	2026-10-16	absent
343	157	2026-10-16	present
345	157	2026-10-16	present
3	136	2026-10-12	present
4	136	2026-10-12	present
5	136	2026-10-12	present
13	136	2026-10-12	present
17	136	2026-10-12	present
18	136	2026-10-12	absent
21	136	2026-10-12	late
30	136	2026-10-12	present
35	136	2026-10-12	present
38	136	2026-10-12	late
46	136	2026-10-12	present
48	136	2026-10-12	late
89	136	2026-10-12	present
91	136	2026-10-12	present
93	136	2026-10-12	present
94	136	2026-10-12	present
96	136	2026-10-12	late
110	136	2026-10-12	present
114	136	2026-10-12	present
189	136	2026-10-12	present
197	136	2026-10-12	present
294	136	2026-10-12	present
296	136	2026-10-12	present
301	136	2026-10-12	absent
302	136	2026-10-12	present
303	136	2026-10-12	absent
311	136	2026-10-12	present
316	136	2026-10-12	present
339	136	2026-10-12	present
342	136	2026-10-12	absent
110	150	2026-10-16	present
122	150	2026-10-16	present
179	150	2026-10-16	present
189	150	2026-10-16	present
214	150	2026-10-16	absent
244	150	2026-10-16	late
246	150	2026-10-16	late
253	150	2026-10-16	present
256	150	2026-10-16	absent
257	150	2026-10-16	present
264	150	2026-10-16	present
267	150	2026-10-16	late
276	150	2026-10-16	present
277	150	2026-10-16	late
279	150	2026-10-16	present
280	150	2026-10-16	present
282	150	2026-10-16	present
287	150	2026-10-16	absent
288	150	2026-10-16	present
296	150	2026-10-16	present
299	150	2026-10-16	present
301	150	2026-10-16	present
302	150	2026-10-16	present
305	150	2026-10-16	absent
315	150	2026-10-16	present
329	150	2026-10-16	absent
333	150	2026-10-16	late
335	150	2026-10-16	present
339	150	2026-10-16	present
342	150	2026-10-16	present
22	140	2026-10-14	present
24	140	2026-10-14	late
55	140	2026-10-14	present
60	140	2026-10-14	present
73	140	2026-10-14	absent
74	140	2026-10-14	present
81	140	2026-10-14	present
82	140	2026-10-14	present
216	140	2026-10-14	present
304	140	2026-10-14	present
305	140	2026-10-14	late
307	140	2026-10-14	present
308	140	2026-10-14	present
309	140	2026-10-14	present
329	140	2026-10-14	present
333	140	2026-10-14	present
338	140	2026-10-14	present
339	140	2026-10-14	present
341	140	2026-10-14	late
343	140	2026-10-14	present
14	139	2026-10-16	present
15	139	2026-10-16	present
19	139	2026-10-16	present
20	139	2026-10-16	absent
51	139	2026-10-16	late
56	139	2026-10-16	present
57	139	2026-10-16	present
76	139	2026-10-16	present
77	139	2026-10-16	absent
79	139	2026-10-16	present
83	139	2026-10-16	present
225	139	2026-10-16	present
310	139	2026-10-16	present
328	139	2026-10-16	present
331	139	2026-10-16	late
336	139	2026-10-16	present
337	139	2026-10-16	present
346	139	2026-10-16	present
347	139	2026-10-16	present
348	139	2026-10-16	present
40	164	2026-10-16	absent
43	164	2026-10-16	present
157	164	2026-10-16	present
158	164	2026-10-16	present
159	164	2026-10-16	present
160	164	2026-10-16	present
163	164	2026-10-16	absent
164	164	2026-10-16	late
166	164	2026-10-16	present
168	164	2026-10-16	present
230	164	2026-10-16	present
232	164	2026-10-16	present
233	164	2026-10-16	present
234	164	2026-10-16	present
236	164	2026-10-16	present
237	164	2026-10-16	present
239	164	2026-10-16	present
240	164	2026-10-16	present
10	137	2026-10-14	present
16	137	2026-10-14	present
47	137	2026-10-14	present
92	137	2026-10-14	present
120	137	2026-10-14	present
314	137	2026-10-14	present
321	137	2026-10-14	present
340	137	2026-10-14	absent
344	137	2026-10-14	present
3	159	2026-10-14	present
5	159	2026-10-14	present
16	159	2026-10-14	present
18	159	2026-10-14	present
21	159	2026-10-14	present
30	159	2026-10-14	late
35	159	2026-10-14	present
48	159	2026-10-14	present
49	159	2026-10-14	present
53	159	2026-10-14	present
54	159	2026-10-14	absent
78	159	2026-10-14	present
114	159	2026-10-14	present
189	159	2026-10-14	present
311	159	2026-10-14	present
325	159	2026-10-14	present
326	159	2026-10-14	present
334	159	2026-10-14	present
342	159	2026-10-14	present
344	159	2026-10-14	present
13	141	2026-10-12	present
17	141	2026-10-12	present
18	141	2026-10-12	present
21	141	2026-10-12	present
49	141	2026-10-12	present
50	141	2026-10-12	present
52	141	2026-10-12	present
53	141	2026-10-12	present
54	141	2026-10-12	absent
75	141	2026-10-12	present
78	141	2026-10-12	present
80	141	2026-10-12	present
84	141	2026-10-12	present
301	141	2026-10-12	present
302	141	2026-10-12	present
303	141	2026-10-12	absent
311	141	2026-10-12	present
325	141	2026-10-12	present
326	141	2026-10-12	late
334	141	2026-10-12	present
121	122	2026-10-16	present
123	122	2026-10-16	present
126	122	2026-10-16	present
128	122	2026-10-16	present
129	122	2026-10-16	late
132	122	2026-10-16	present
134	122	2026-10-16	present
135	122	2026-10-16	late
136	122	2026-10-16	absent
137	122	2026-10-16	absent
140	122	2026-10-16	present
141	122	2026-10-16	present
142	122	2026-10-16	present
136	154	2026-10-16	present
149	154	2026-10-16	present
163	154	2026-10-16	present
165	154	2026-10-16	present
167	154	2026-10-16	absent
184	154	2026-10-16	present
191	154	2026-10-16	present
192	154	2026-10-16	present
193	154	2026-10-16	absent
195	154	2026-10-16	present
199	154	2026-10-16	present
218	154	2026-10-16	present
223	154	2026-10-16	late
28	145	2026-10-16	present
33	145	2026-10-16	present
61	145	2026-10-16	present
63	145	2026-10-16	present
65	145	2026-10-16	present
67	145	2026-10-16	present
68	145	2026-10-16	present
71	145	2026-10-16	present
87	145	2026-10-16	present
89	145	2026-10-16	present
93	145	2026-10-16	present
96	145	2026-10-16	present
99	145	2026-10-16	absent
103	145	2026-10-16	present
104	145	2026-10-16	late
105	145	2026-10-16	absent
106	145	2026-10-16	present
296	145	2026-10-16	present
299	145	2026-10-16	present
315	145	2026-10-16	present
318	145	2026-10-16	present
319	145	2026-10-16	absent
322	145	2026-10-16	present
323	145	2026-10-16	present
324	145	2026-10-16	absent
88	148	2026-10-12	present
111	148	2026-10-12	present
116	148	2026-10-12	present
242	148	2026-10-12	present
245	148	2026-10-12	present
258	148	2026-10-12	late
260	148	2026-10-12	present
261	148	2026-10-12	present
265	148	2026-10-12	absent
272	148	2026-10-12	present
273	148	2026-10-12	present
281	148	2026-10-12	absent
284	148	2026-10-12	present
289	148	2026-10-12	absent
291	148	2026-10-12	present
292	148	2026-10-12	present
293	148	2026-10-12	absent
295	148	2026-10-12	present
298	148	2026-10-12	present
310	148	2026-10-12	present
313	148	2026-10-12	present
328	148	2026-10-12	present
330	148	2026-10-12	present
331	148	2026-10-12	present
336	148	2026-10-12	present
337	148	2026-10-12	present
338	148	2026-10-12	present
346	148	2026-10-12	present
347	148	2026-10-12	present
348	148	2026-10-12	present
126	130	2026-10-14	present
128	130	2026-10-14	present
136	130	2026-10-14	present
140	130	2026-10-14	present
144	130	2026-10-14	absent
149	130	2026-10-14	absent
163	130	2026-10-14	present
165	130	2026-10-14	present
171	130	2026-10-14	late
193	130	2026-10-14	present
196	130	2026-10-14	absent
197	130	2026-10-14	present
198	130	2026-10-14	present
199	130	2026-10-14	present
202	130	2026-10-14	late
231	130	2026-10-14	present
237	130	2026-10-14	absent
239	130	2026-10-14	present
240	130	2026-10-14	present
121	129	2026-10-16	present
124	129	2026-10-16	absent
125	129	2026-10-16	present
129	129	2026-10-16	present
133	129	2026-10-16	present
134	129	2026-10-16	absent
135	129	2026-10-16	absent
137	129	2026-10-16	present
139	129	2026-10-16	present
146	129	2026-10-16	present
150	129	2026-10-16	present
153	129	2026-10-16	absent
156	129	2026-10-16	present
157	129	2026-10-16	present
158	129	2026-10-16	present
160	129	2026-10-16	present
162	129	2026-10-16	present
166	129	2026-10-16	present
168	129	2026-10-16	present
170	129	2026-10-16	present
172	129	2026-10-16	absent
176	129	2026-10-16	present
200	129	2026-10-16	present
201	129	2026-10-16	present
203	129	2026-10-16	present
204	129	2026-10-16	late
229	129	2026-10-16	present
232	129	2026-10-16	present
233	129	2026-10-16	present
236	129	2026-10-16	present
182	143	2026-10-16	present
184	143	2026-10-16	late
186	143	2026-10-16	present
189	143	2026-10-16	late
191	143	2026-10-16	present
192	143	2026-10-16	present
205	143	2026-10-16	present
206	143	2026-10-16	absent
207	143	2026-10-16	present
208	143	2026-10-16	present
209	143	2026-10-16	present
211	143	2026-10-16	present
213	143	2026-10-16	present
214	143	2026-10-16	late
215	143	2026-10-16	present
218	143	2026-10-16	present
219	143	2026-10-16	absent
220	143	2026-10-16	absent
221	143	2026-10-16	late
222	143	2026-10-16	present
223	143	2026-10-16	absent
224	143	2026-10-16	absent
227	143	2026-10-16	present
228	143	2026-10-16	present
123	116	2026-10-19	present
125	116	2026-10-19	present
131	116	2026-10-19	present
133	116	2026-10-19	present
134	116	2026-10-19	present
137	116	2026-10-19	present
139	116	2026-10-19	present
142	116	2026-10-19	late
145	116	2026-10-19	present
146	116	2026-10-19	present
153	116	2026-10-19	present
155	116	2026-10-19	absent
156	116	2026-10-19	absent
206	116	2026-10-19	present
207	116	2026-10-19	present
209	116	2026-10-19	present
210	116	2026-10-19	present
229	116	2026-10-19	present
233	116	2026-10-19	present
235	116	2026-10-19	present
30	146	2026-10-21	present
35	146	2026-10-21	present
62	146	2026-10-21	present
64	146	2026-10-21	absent
66	146	2026-10-21	present
91	146	2026-10-21	present
92	146	2026-10-21	present
94	146	2026-10-21	late
97	146	2026-10-21	present
98	146	2026-10-21	present
101	146	2026-10-21	present
102	146	2026-10-21	late
175	146	2026-10-21	present
294	146	2026-10-21	absent
314	146	2026-10-21	present
316	146	2026-10-21	present
321	146	2026-10-21	present
1	162	2026-10-19	absent
2	162	2026-10-19	present
4	162	2026-10-19	present
9	162	2026-10-19	present
13	162	2026-10-19	present
14	162	2026-10-19	present
15	162	2026-10-19	present
19	162	2026-10-19	present
20	162	2026-10-19	present
22	162	2026-10-19	absent
24	162	2026-10-19	present
278	162	2026-10-19	present
281	162	2026-10-19	present
283	162	2026-10-19	present
284	162	2026-10-19	present
286	162	2026-10-19	present
287	162	2026-10-19	present
350	162	2026-10-19	present
352	162	2026-10-19	absent
353	162	2026-10-19	present
354	162	2026-10-19	present
355	162	2026-10-19	present
356	162	2026-10-19	present
359	162	2026-10-19	present
360	162	2026-10-19	present
3	132	2026-10-21	present
5	132	2026-10-21	present
6	132	2026-10-21	present
10	132	2026-10-21	present
11	132	2026-10-21	present
266	132	2026-10-21	present
267	132	2026-10-21	present
271	132	2026-10-21	late
275	132	2026-10-21	absent
276	132	2026-10-21	present
277	132	2026-10-21	absent
279	132	2026-10-21	present
280	132	2026-10-21	present
288	132	2026-10-21	present
349	132	2026-10-21	present
351	132	2026-10-21	present
358	132	2026-10-21	present
47	115	2026-10-19	absent
59	115	2026-10-19	present
66	115	2026-10-19	absent
120	115	2026-10-19	present
255	115	2026-10-19	present
270	115	2026-10-19	present
271	115	2026-10-19	present
332	115	2026-10-19	present
46	114	2026-10-21	present
48	114	2026-10-21	present
49	114	2026-10-21	absent
52	114	2026-10-21	present
53	114	2026-10-21	present
54	114	2026-10-21	present
62	114	2026-10-21	present
64	114	2026-10-21	present
78	114	2026-10-21	present
97	114	2026-10-21	present
98	114	2026-10-21	present
101	114	2026-10-21	absent
102	114	2026-10-21	present
241	114	2026-10-21	present
243	114	2026-10-21	present
247	114	2026-10-21	absent
250	114	2026-10-21	present
254	114	2026-10-21	present
257	114	2026-10-21	present
266	114	2026-10-21	present
325	114	2026-10-21	present
326	114	2026-10-21	present
349	114	2026-10-21	present
351	114	2026-10-21	absent
358	114	2026-10-21	present
33	112	2026-10-23	present
37	112	2026-10-23	present
39	112	2026-10-23	present
43	112	2026-10-23	late
44	112	2026-10-23	present
60	112	2026-10-23	present
67	112	2026-10-23	present
68	112	2026-10-23	present
70	112	2026-10-23	present
72	112	2026-10-23	present
74	112	2026-10-23	present
81	112	2026-10-23	present
82	112	2026-10-23	present
104	112	2026-10-23	absent
245	112	2026-10-23	present
251	112	2026-10-23	present
252	112	2026-10-23	present
259	112	2026-10-23	present
263	112	2026-10-23	present
269	112	2026-10-23	present
333	112	2026-10-23	present
354	112	2026-10-23	present
355	112	2026-10-23	present
356	112	2026-10-23	present
357	112	2026-10-23	present
19	156	2026-10-21	present
20	156	2026-10-21	present
26	156	2026-10-21	present
29	156	2026-10-21	absent
40	156	2026-10-21	present
43	156	2026-10-21	present
45	156	2026-10-21	absent
56	156	2026-10-21	present
76	156	2026-10-21	present
79	156	2026-10-21	present
82	156	2026-10-21	present
115	156	2026-10-21	present
116	156	2026-10-21	present
118	156	2026-10-21	present
207	156	2026-10-21	present
307	156	2026-10-21	present
309	156	2026-10-21	present
310	156	2026-10-21	present
336	156	2026-10-21	present
338	156	2026-10-21	present
2	135	2026-10-21	present
22	135	2026-10-21	present
24	135	2026-10-21	present
25	135	2026-10-21	present
26	135	2026-10-21	present
33	135	2026-10-21	present
37	135	2026-10-21	late
44	135	2026-10-21	present
86	135	2026-10-21	present
87	135	2026-10-21	present
113	135	2026-10-21	present
115	135	2026-10-21	present
117	135	2026-10-21	present
118	135	2026-10-21	late
290	135	2026-10-21	present
299	135	2026-10-21	present
300	135	2026-10-21	present
304	135	2026-10-21	present
305	135	2026-10-21	absent
308	135	2026-10-21	present
309	135	2026-10-21	absent
315	135	2026-10-21	late
318	135	2026-10-21	present
319	135	2026-10-21	present
320	135	2026-10-21	late
322	135	2026-10-21	present
323	135	2026-10-21	late
324	135	2026-10-21	present
341	135	2026-10-21	present
345	135	2026-10-21	present
62	127	2026-10-23	present
64	127	2026-10-23	present
66	127	2026-10-23	absent
92	127	2026-10-23	absent
94	127	2026-10-23	present
97	127	2026-10-23	present
101	127	2026-10-23	present
102	127	2026-10-23	present
241	127	2026-10-23	present
243	127	2026-10-23	present
247	127	2026-10-23	present
250	127	2026-10-23	present
254	127	2026-10-23	present
270	127	2026-10-23	present
271	127	2026-10-23	present
294	127	2026-10-23	present
314	127	2026-10-23	present
316	127	2026-10-23	present
321	127	2026-10-23	present
351	127	2026-10-23	present
67	124	2026-10-19	present
68	124	2026-10-19	present
70	124	2026-10-19	present
72	124	2026-10-19	present
85	124	2026-10-19	present
86	124	2026-10-19	present
87	124	2026-10-19	absent
103	124	2026-10-19	present
104	124	2026-10-19	absent
245	124	2026-10-19	present
251	124	2026-10-19	present
265	124	2026-10-19	present
269	124	2026-10-19	present
290	124	2026-10-19	absent
300	124	2026-10-19	absent
319	124	2026-10-19	present
320	124	2026-10-19	present
323	124	2026-10-19	absent
354	124	2026-10-19	present
356	124	2026-10-19	absent
113	149	2026-10-21	present
115	149	2026-10-21	present
117	149	2026-10-21	present
118	149	2026-10-21	present
129	149	2026-10-21	present
141	149	2026-10-21	present
152	149	2026-10-21	present
172	149	2026-10-21	absent
178	149	2026-10-21	late
251	149	2026-10-21	present
252	149	2026-10-21	present
259	149	2026-10-21	present
263	149	2026-10-21	absent
269	149	2026-10-21	present
278	149	2026-10-21	present
283	149	2026-10-21	present
286	149	2026-10-21	present
290	149	2026-10-21	present
300	149	2026-10-21	present
304	149	2026-10-21	late
307	149	2026-10-21	late
308	149	2026-10-21	absent
309	149	2026-10-21	absent
318	149	2026-10-21	late
322	149	2026-10-21	present
323	149	2026-10-21	present
324	149	2026-10-21	present
341	149	2026-10-21	present
343	149	2026-10-21	present
345	149	2026-10-21	present
61	161	2026-10-21	present
64	161	2026-10-21	present
96	161	2026-10-21	present
184	161	2026-10-21	present
185	161	2026-10-21	present
187	161	2026-10-21	present
190	161	2026-10-21	present
191	161	2026-10-21	present
206	161	2026-10-21	present
209	161	2026-10-21	present
210	161	2026-10-21	present
214	161	2026-10-21	present
215	161	2026-10-21	late
216	161	2026-10-21	present
219	161	2026-10-21	late
221	161	2026-10-21	present
222	161	2026-10-21	present
223	161	2026-10-21	present
224	161	2026-10-21	present
225	161	2026-10-21	present
226	161	2026-10-21	present
227	161	2026-10-21	present
48	121	2026-10-19	present
49	121	2026-10-19	present
53	121	2026-10-19	present
59	121	2026-10-19	present
66	121	2026-10-19	present
78	121	2026-10-19	present
92	121	2026-10-19	present
102	121	2026-10-19	present
120	121	2026-10-19	late
247	121	2026-10-19	present
255	121	2026-10-19	present
126	117	2026-10-21	present
130	117	2026-10-21	present
132	117	2026-10-21	present
140	117	2026-10-21	present
144	117	2026-10-21	present
211	117	2026-10-21	present
213	117	2026-10-21	present
215	117	2026-10-21	absent
231	117	2026-10-21	present
237	117	2026-10-21	present
240	117	2026-10-21	late
61	125	2026-10-19	present
63	125	2026-10-19	present
65	125	2026-10-19	present
71	125	2026-10-19	present
93	125	2026-10-19	absent
105	125	2026-10-19	present
252	125	2026-10-19	present
259	125	2026-10-19	present
263	125	2026-10-19	present
264	125	2026-10-19	present
278	125	2026-10-19	present
286	125	2026-10-19	present
287	125	2026-10-19	present
299	125	2026-10-19	present
315	125	2026-10-19	present
318	125	2026-10-19	present
322	125	2026-10-19	late
324	125	2026-10-19	present
353	125	2026-10-19	present
357	125	2026-10-19	present
25	119	2026-10-21	present
28	119	2026-10-21	present
33	119	2026-10-21	late
34	119	2026-10-21	present
37	119	2026-10-21	late
39	119	2026-10-21	present
44	119	2026-10-21	present
55	119	2026-10-21	present
60	119	2026-10-21	present
61	119	2026-10-21	present
63	119	2026-10-21	present
67	119	2026-10-21	present
68	119	2026-10-21	present
70	119	2026-10-21	absent
71	119	2026-10-21	present
73	119	2026-10-21	present
74	119	2026-10-21	present
81	119	2026-10-21	present
87	119	2026-10-21	present
93	119	2026-10-21	present
103	119	2026-10-21	present
104	119	2026-10-21	present
105	119	2026-10-21	present
113	119	2026-10-21	present
117	119	2026-10-21	present
118	119	2026-10-21	present
251	119	2026-10-21	present
252	119	2026-10-21	present
259	119	2026-10-21	present
264	119	2026-10-21	absent
38	113	2026-10-19	present
50	113	2026-10-19	present
55	113	2026-10-19	present
63	113	2026-10-19	present
65	113	2026-10-19	late
71	113	2026-10-19	present
73	113	2026-10-19	present
75	113	2026-10-19	present
80	113	2026-10-19	present
84	113	2026-10-19	present
99	113	2026-10-19	absent
105	113	2026-10-19	present
106	113	2026-10-19	present
244	113	2026-10-19	absent
246	113	2026-10-19	present
253	113	2026-10-19	present
256	113	2026-10-19	present
264	113	2026-10-19	present
267	113	2026-10-19	present
274	113	2026-10-19	absent
275	113	2026-10-19	absent
276	113	2026-10-19	present
329	113	2026-10-19	present
335	113	2026-10-19	present
353	113	2026-10-19	present
126	153	2026-10-19	present
128	153	2026-10-19	present
130	153	2026-10-19	present
137	153	2026-10-19	present
139	153	2026-10-19	present
144	153	2026-10-19	present
147	153	2026-10-19	present
153	153	2026-10-19	present
162	153	2026-10-19	present
164	153	2026-10-19	present
171	153	2026-10-19	present
175	153	2026-10-19	present
182	153	2026-10-19	present
183	153	2026-10-19	absent
186	153	2026-10-19	present
196	153	2026-10-19	present
197	153	2026-10-19	present
198	153	2026-10-19	present
202	153	2026-10-19	present
206	153	2026-10-19	present
208	153	2026-10-19	present
210	153	2026-10-19	present
211	153	2026-10-19	present
224	153	2026-10-19	present
226	153	2026-10-19	present
170	147	2026-10-23	present
171	147	2026-10-23	present
176	147	2026-10-23	present
177	147	2026-10-23	absent
193	147	2026-10-23	late
195	147	2026-10-23	present
196	147	2026-10-23	present
199	147	2026-10-23	present
200	147	2026-10-23	present
201	147	2026-10-23	present
202	147	2026-10-23	present
203	147	2026-10-23	absent
204	147	2026-10-23	absent
30	120	2026-10-23	present
35	120	2026-10-23	present
38	120	2026-10-23	present
46	120	2026-10-23	present
50	120	2026-10-23	present
52	120	2026-10-23	present
54	120	2026-10-23	present
64	120	2026-10-23	late
75	120	2026-10-23	absent
80	120	2026-10-23	present
84	120	2026-10-23	present
89	120	2026-10-23	present
91	120	2026-10-23	present
94	120	2026-10-23	present
96	120	2026-10-23	present
97	120	2026-10-23	present
98	120	2026-10-23	present
99	120	2026-10-23	present
101	120	2026-10-23	late
106	120	2026-10-23	present
114	120	2026-10-23	present
130	120	2026-10-23	present
241	120	2026-10-23	present
243	120	2026-10-23	present
244	120	2026-10-23	absent
250	120	2026-10-23	absent
253	120	2026-10-23	present
254	120	2026-10-23	present
256	120	2026-10-23	present
257	120	2026-10-23	present
6	160	2026-10-19	present
10	160	2026-10-19	absent
11	160	2026-10-19	absent
23	160	2026-10-19	absent
47	160	2026-10-19	present
59	160	2026-10-19	present
120	160	2026-10-19	absent
332	160	2026-10-19	present
340	160	2026-10-19	present
1	131	2026-10-23	present
2	131	2026-10-23	late
4	131	2026-10-23	present
9	131	2026-10-23	present
12	131	2026-10-23	present
154	131	2026-10-23	present
236	131	2026-10-23	present
265	131	2026-10-23	absent
269	131	2026-10-23	present
272	131	2026-10-23	present
273	131	2026-10-23	present
274	131	2026-10-23	present
278	131	2026-10-23	present
281	131	2026-10-23	present
283	131	2026-10-23	present
284	131	2026-10-23	present
286	131	2026-10-23	present
287	131	2026-10-23	present
352	131	2026-10-23	present
354	131	2026-10-23	present
355	131	2026-10-23	absent
356	131	2026-10-23	absent
357	131	2026-10-23	present
359	131	2026-10-23	present
360	131	2026-10-23	present
66	151	2026-10-19	present
114	151	2026-10-19	late
120	151	2026-10-19	present
151	151	2026-10-19	present
241	151	2026-10-19	late
243	151	2026-10-19	present
247	151	2026-10-19	late
250	151	2026-10-19	late
254	151	2026-10-19	present
255	151	2026-10-19	present
266	151	2026-10-19	late
270	151	2026-10-19	present
271	151	2026-10-19	present
294	151	2026-10-19	present
303	151	2026-10-19	present
311	151	2026-10-19	present
314	151	2026-10-19	present
316	151	2026-10-19	present
321	151	2026-10-19	present
325	151	2026-10-19	present
326	151	2026-10-19	present
332	151	2026-10-19	present
334	151	2026-10-19	present
340	151	2026-10-19	present
344	151	2026-10-19	late
52	138	2026-10-23	absent
169	138	2026-10-23	absent
170	138	2026-10-23	present
171	138	2026-10-23	absent
172	138	2026-10-23	present
176	138	2026-10-23	present
179	138	2026-10-23	present
193	138	2026-10-23	present
198	138	2026-10-23	present
199	138	2026-10-23	present
201	138	2026-10-23	present
203	138	2026-10-23	present
204	138	2026-10-23	present
1	134	2026-10-19	present
12	134	2026-10-19	present
14	134	2026-10-19	present
15	134	2026-10-19	present
19	134	2026-10-19	present
20	134	2026-10-19	present
27	134	2026-10-19	present
29	134	2026-10-19	present
32	134	2026-10-19	present
40	134	2026-10-19	present
45	134	2026-10-19	present
85	134	2026-10-19	present
88	134	2026-10-19	present
95	134	2026-10-19	late
111	134	2026-10-19	present
116	134	2026-10-19	present
185	134	2026-10-19	present
289	134	2026-10-19	present
291	134	2026-10-19	absent
292	134	2026-10-19	present
293	134	2026-10-19	present
295	134	2026-10-19	present
298	134	2026-10-19	late
307	134	2026-10-19	present
310	134	2026-10-19	present
313	134	2026-10-19	present
337	134	2026-10-19	absent
338	134	2026-10-19	present
346	134	2026-10-19	present
348	134	2026-10-19	present
25	144	2026-10-21	present
26	144	2026-10-21	absent
27	144	2026-10-21	absent
29	144	2026-10-21	present
32	144	2026-10-21	absent
34	144	2026-10-21	present
70	144	2026-10-21	present
72	144	2026-10-21	present
83	144	2026-10-21	present
85	144	2026-10-21	present
86	144	2026-10-21	present
88	144	2026-10-21	present
95	144	2026-10-21	present
107	144	2026-10-21	present
178	144	2026-10-21	present
289	144	2026-10-21	present
290	144	2026-10-21	present
291	144	2026-10-21	present
292	144	2026-10-21	present
293	144	2026-10-21	absent
295	144	2026-10-21	present
298	144	2026-10-21	absent
300	144	2026-10-21	present
313	144	2026-10-21	present
320	144	2026-10-21	present
3	163	2026-10-21	present
5	163	2026-10-21	present
6	163	2026-10-21	present
10	163	2026-10-21	present
11	163	2026-10-21	present
16	163	2026-10-21	present
17	163	2026-10-21	present
18	163	2026-10-21	present
21	163	2026-10-21	absent
23	163	2026-10-21	present
167	163	2026-10-21	present
277	163	2026-10-21	present
279	163	2026-10-21	present
280	163	2026-10-21	present
282	163	2026-10-21	absent
288	163	2026-10-21	present
349	163	2026-10-21	present
351	163	2026-10-21	absent
358	163	2026-10-21	absent
4	158	2026-10-19	present
13	158	2026-10-19	present
17	158	2026-10-19	present
38	158	2026-10-19	present
46	158	2026-10-19	absent
50	158	2026-10-19	present
52	158	2026-10-19	present
73	158	2026-10-19	present
75	158	2026-10-19	absent
80	158	2026-10-19	present
84	158	2026-10-19	present
93	158	2026-10-19	present
110	158	2026-10-19	present
182	158	2026-10-19	present
208	158	2026-10-19	absent
301	158	2026-10-19	present
302	158	2026-10-19	present
305	158	2026-10-19	absent
329	158	2026-10-19	present
339	158	2026-10-19	present
1	155	2026-10-23	present
12	155	2026-10-23	present
14	155	2026-10-23	present
15	155	2026-10-23	present
27	155	2026-10-23	absent
32	155	2026-10-23	present
41	155	2026-10-23	absent
51	155	2026-10-23	present
57	155	2026-10-23	present
77	155	2026-10-23	present
83	155	2026-10-23	present
88	155	2026-10-23	present
111	155	2026-10-23	present
328	155	2026-10-23	present
330	155	2026-10-23	present
331	155	2026-10-23	present
337	155	2026-10-23	present
346	155	2026-10-23	late
347	155	2026-10-23	present
348	155	2026-10-23	present
15	118	2026-10-21	present
26	118	2026-10-21	present
27	118	2026-10-21	present
29	118	2026-10-21	present
32	118	2026-10-21	present
40	118	2026-10-21	absent
41	118	2026-10-21	present
43	118	2026-10-21	absent
45	118	2026-10-21	present
51	118	2026-10-21	absent
56	118	2026-10-21	present
57	118	2026-10-21	absent
72	118	2026-10-21	present
76	118	2026-10-21	absent
77	118	2026-10-21	absent
79	118	2026-10-21	present
82	118	2026-10-21	present
83	118	2026-10-21	present
85	118	2026-10-21	present
88	118	2026-10-21	present
95	118	2026-10-21	absent
107	118	2026-10-21	absent
111	118	2026-10-21	present
115	118	2026-10-21	present
116	118	2026-10-21	present
242	118	2026-10-21	present
245	118	2026-10-21	present
258	118	2026-10-21	present
260	118	2026-10-21	present
261	118	2026-10-21	present
147	133	2026-10-23	present
150	133	2026-10-23	present
151	133	2026-10-23	present
155	133	2026-10-23	present
156	133	2026-10-23	present
157	133	2026-10-23	present
158	133	2026-10-23	present
159	133	2026-10-23	absent
160	133	2026-10-23	present
163	133	2026-10-23	present
164	133	2026-10-23	absent
165	133	2026-10-23	present
168	133	2026-10-23	present
229	133	2026-10-23	present
231	133	2026-10-23	present
232	133	2026-10-23	present
234	133	2026-10-23	absent
235	133	2026-10-23	present
237	133	2026-10-23	present
240	133	2026-10-23	absent
40	111	2026-10-23	present
41	111	2026-10-23	present
45	111	2026-10-23	present
51	111	2026-10-23	present
56	111	2026-10-23	present
57	111	2026-10-23	present
76	111	2026-10-23	present
77	111	2026-10-23	present
79	111	2026-10-23	present
83	111	2026-10-23	absent
107	111	2026-10-23	present
242	111	2026-10-23	present
258	111	2026-10-23	absent
261	111	2026-10-23	present
265	111	2026-10-23	present
272	111	2026-10-23	present
273	111	2026-10-23	present
328	111	2026-10-23	present
330	111	2026-10-23	present
331	111	2026-10-23	present
336	111	2026-10-23	present
350	111	2026-10-23	present
352	111	2026-10-23	present
359	111	2026-10-23	present
360	111	2026-10-23	present
88	123	2026-10-21	absent
95	123	2026-10-21	present
107	123	2026-10-21	present
258	123	2026-10-21	present
260	123	2026-10-21	absent
261	123	2026-10-21	present
272	123	2026-10-21	present
273	123	2026-10-21	present
281	123	2026-10-21	present
284	123	2026-10-21	present
289	123	2026-10-21	present
291	123	2026-10-21	present
292	123	2026-10-21	present
293	123	2026-10-21	present
295	123	2026-10-21	present
298	123	2026-10-21	absent
313	123	2026-10-21	present
350	123	2026-10-21	present
352	123	2026-10-21	present
359	123	2026-10-21	present
230	128	2026-10-19	present
89	126	2026-10-21	present
96	126	2026-10-21	present
98	126	2026-10-21	present
99	126	2026-10-21	absent
244	126	2026-10-21	present
246	126	2026-10-21	present
253	126	2026-10-21	present
256	126	2026-10-21	present
257	126	2026-10-21	present
267	126	2026-10-21	present
274	126	2026-10-21	present
275	126	2026-10-21	present
276	126	2026-10-21	absent
277	126	2026-10-21	present
280	126	2026-10-21	present
282	126	2026-10-21	present
288	126	2026-10-21	present
296	126	2026-10-21	present
349	126	2026-10-21	present
358	126	2026-10-21	absent
16	142	2026-10-19	present
23	142	2026-10-19	present
59	142	2026-10-19	present
332	142	2026-10-19	present
340	142	2026-10-19	present
344	142	2026-10-19	present
123	152	2026-10-21	present
125	152	2026-10-21	present
131	152	2026-10-21	present
133	152	2026-10-21	present
134	152	2026-10-21	present
135	152	2026-10-21	present
142	152	2026-10-21	present
145	152	2026-10-21	present
146	152	2026-10-21	present
150	152	2026-10-21	present
154	152	2026-10-21	present
156	152	2026-10-21	present
158	152	2026-10-21	present
159	152	2026-10-21	present
160	152	2026-10-21	present
181	152	2026-10-21	present
190	152	2026-10-21	present
200	152	2026-10-21	present
204	152	2026-10-21	present
209	152	2026-10-21	present
216	152	2026-10-21	present
219	152	2026-10-21	present
225	152	2026-10-21	present
227	152	2026-10-21	late
228	152	2026-10-21	present
2	157	2026-10-23	present
9	157	2026-10-23	present
22	157	2026-10-23	present
24	157	2026-10-23	absent
28	157	2026-10-23	present
34	157	2026-10-23	present
37	157	2026-10-23	absent
39	157	2026-10-23	present
44	157	2026-10-23	present
55	157	2026-10-23	present
60	157	2026-10-23	present
74	157	2026-10-23	present
81	157	2026-10-23	present
113	157	2026-10-23	present
304	157	2026-10-23	present
308	157	2026-10-23	present
333	157	2026-10-23	present
335	157	2026-10-23	present
343	157	2026-10-23	present
345	157	2026-10-23	present
3	136	2026-10-19	present
4	136	2026-10-19	present
5	136	2026-10-19	present
13	136	2026-10-19	present
17	136	2026-10-19	present
18	136	2026-10-19	present
21	136	2026-10-19	present
30	136	2026-10-19	absent
35	136	2026-10-19	present
38	136	2026-10-19	present
46	136	2026-10-19	late
48	136	2026-10-19	present
89	136	2026-10-19	present
91	136	2026-10-19	present
93	136	2026-10-19	present
94	136	2026-10-19	late
96	136	2026-10-19	present
110	136	2026-10-19	present
114	136	2026-10-19	present
189	136	2026-10-19	present
197	136	2026-10-19	present
294	136	2026-10-19	present
296	136	2026-10-19	present
301	136	2026-10-19	present
302	136	2026-10-19	late
303	136	2026-10-19	present
311	136	2026-10-19	present
316	136	2026-10-19	absent
339	136	2026-10-19	present
342	136	2026-10-19	present
110	150	2026-10-23	present
122	150	2026-10-23	present
179	150	2026-10-23	absent
189	150	2026-10-23	present
214	150	2026-10-23	absent
244	150	2026-10-23	present
246	150	2026-10-23	present
253	150	2026-10-23	present
256	150	2026-10-23	present
257	150	2026-10-23	present
264	150	2026-10-23	present
267	150	2026-10-23	present
276	150	2026-10-23	present
277	150	2026-10-23	present
279	150	2026-10-23	present
280	150	2026-10-23	present
282	150	2026-10-23	present
287	150	2026-10-23	present
288	150	2026-10-23	present
296	150	2026-10-23	present
299	150	2026-10-23	absent
301	150	2026-10-23	present
302	150	2026-10-23	absent
305	150	2026-10-23	present
315	150	2026-10-23	absent
329	150	2026-10-23	absent
333	150	2026-10-23	present
335	150	2026-10-23	present
339	150	2026-10-23	present
342	150	2026-10-23	absent
22	140	2026-10-21	absent
24	140	2026-10-21	present
55	140	2026-10-21	present
60	140	2026-10-21	present
73	140	2026-10-21	present
74	140	2026-10-21	absent
81	140	2026-10-21	present
82	140	2026-10-21	present
216	140	2026-10-21	absent
304	140	2026-10-21	present
305	140	2026-10-21	present
307	140	2026-10-21	present
308	140	2026-10-21	absent
309	140	2026-10-21	absent
329	140	2026-10-21	present
333	140	2026-10-21	present
338	140	2026-10-21	present
339	140	2026-10-21	absent
341	140	2026-10-21	late
343	140	2026-10-21	present
14	139	2026-10-23	present
15	139	2026-10-23	present
19	139	2026-10-23	present
20	139	2026-10-23	present
51	139	2026-10-23	present
56	139	2026-10-23	absent
57	139	2026-10-23	absent
76	139	2026-10-23	absent
77	139	2026-10-23	present
79	139	2026-10-23	present
83	139	2026-10-23	present
225	139	2026-10-23	present
310	139	2026-10-23	absent
328	139	2026-10-23	present
331	139	2026-10-23	present
336	139	2026-10-23	present
337	139	2026-10-23	present
346	139	2026-10-23	present
347	139	2026-10-23	present
348	139	2026-10-23	present
40	164	2026-10-23	late
43	164	2026-10-23	present
157	164	2026-10-23	absent
158	164	2026-10-23	absent
159	164	2026-10-23	present
160	164	2026-10-23	present
163	164	2026-10-23	late
164	164	2026-10-23	present
166	164	2026-10-23	present
168	164	2026-10-23	present
230	164	2026-10-23	present
232	164	2026-10-23	present
233	164	2026-10-23	present
234	164	2026-10-23	present
236	164	2026-10-23	present
237	164	2026-10-23	absent
239	164	2026-10-23	present
240	164	2026-10-23	present
10	137	2026-10-21	present
16	137	2026-10-21	present
47	137	2026-10-21	present
92	137	2026-10-21	present
120	137	2026-10-21	present
314	137	2026-10-21	present
321	137	2026-10-21	present
340	137	2026-10-21	present
344	137	2026-10-21	present
3	159	2026-10-21	present
5	159	2026-10-21	absent
16	159	2026-10-21	present
18	159	2026-10-21	present
21	159	2026-10-21	absent
30	159	2026-10-21	present
35	159	2026-10-21	present
48	159	2026-10-21	absent
49	159	2026-10-21	present
53	159	2026-10-21	absent
54	159	2026-10-21	present
78	159	2026-10-21	present
114	159	2026-10-21	present
189	159	2026-10-21	absent
311	159	2026-10-21	present
325	159	2026-10-21	present
326	159	2026-10-21	present
334	159	2026-10-21	present
342	159	2026-10-21	present
344	159	2026-10-21	present
13	141	2026-10-19	present
17	141	2026-10-19	present
18	141	2026-10-19	present
21	141	2026-10-19	present
49	141	2026-10-19	present
50	141	2026-10-19	present
52	141	2026-10-19	present
53	141	2026-10-19	present
54	141	2026-10-19	present
75	141	2026-10-19	present
78	141	2026-10-19	present
80	141	2026-10-19	present
84	141	2026-10-19	present
301	141	2026-10-19	absent
302	141	2026-10-19	present
303	141	2026-10-19	absent
311	141	2026-10-19	present
325	141	2026-10-19	present
326	141	2026-10-19	present
334	141	2026-10-19	absent
121	122	2026-10-23	present
123	122	2026-10-23	late
126	122	2026-10-23	present
128	122	2026-10-23	present
129	122	2026-10-23	present
132	122	2026-10-23	present
134	122	2026-10-23	absent
135	122	2026-10-23	late
136	122	2026-10-23	present
137	122	2026-10-23	present
140	122	2026-10-23	present
141	122	2026-10-23	present
142	122	2026-10-23	present
136	154	2026-10-23	present
149	154	2026-10-23	present
163	154	2026-10-23	late
165	154	2026-10-23	present
167	154	2026-10-23	late
184	154	2026-10-23	present
191	154	2026-10-23	present
192	154	2026-10-23	present
193	154	2026-10-23	present
195	154	2026-10-23	absent
199	154	2026-10-23	present
218	154	2026-10-23	present
223	154	2026-10-23	absent
28	145	2026-10-23	present
33	145	2026-10-23	present
61	145	2026-10-23	present
63	145	2026-10-23	present
65	145	2026-10-23	present
67	145	2026-10-23	absent
68	145	2026-10-23	present
71	145	2026-10-23	present
87	145	2026-10-23	present
89	145	2026-10-23	absent
93	145	2026-10-23	present
96	145	2026-10-23	present
99	145	2026-10-23	present
103	145	2026-10-23	present
104	145	2026-10-23	absent
105	145	2026-10-23	present
106	145	2026-10-23	present
296	145	2026-10-23	present
299	145	2026-10-23	present
315	145	2026-10-23	present
318	145	2026-10-23	absent
319	145	2026-10-23	present
322	145	2026-10-23	present
323	145	2026-10-23	present
324	145	2026-10-23	present
88	148	2026-10-19	present
111	148	2026-10-19	present
116	148	2026-10-19	present
242	148	2026-10-19	absent
245	148	2026-10-19	present
258	148	2026-10-19	present
260	148	2026-10-19	present
261	148	2026-10-19	present
265	148	2026-10-19	absent
272	148	2026-10-19	present
273	148	2026-10-19	absent
281	148	2026-10-19	present
284	148	2026-10-19	absent
289	148	2026-10-19	present
291	148	2026-10-19	present
292	148	2026-10-19	late
293	148	2026-10-19	present
295	148	2026-10-19	present
298	148	2026-10-19	present
310	148	2026-10-19	present
313	148	2026-10-19	present
328	148	2026-10-19	present
330	148	2026-10-19	absent
331	148	2026-10-19	present
336	148	2026-10-19	present
337	148	2026-10-19	present
338	148	2026-10-19	present
346	148	2026-10-19	absent
347	148	2026-10-19	present
348	148	2026-10-19	present
126	130	2026-10-21	present
128	130	2026-10-21	present
136	130	2026-10-21	late
140	130	2026-10-21	present
144	130	2026-10-21	present
149	130	2026-10-21	present
163	130	2026-10-21	present
165	130	2026-10-21	present
171	130	2026-10-21	present
193	130	2026-10-21	present
196	130	2026-10-21	absent
197	130	2026-10-21	absent
198	130	2026-10-21	present
199	130	2026-10-21	present
202	130	2026-10-21	present
231	130	2026-10-21	present
237	130	2026-10-21	present
239	130	2026-10-21	present
240	130	2026-10-21	present
121	129	2026-10-23	present
124	129	2026-10-23	present
125	129	2026-10-23	present
129	129	2026-10-23	present
133	129	2026-10-23	present
134	129	2026-10-23	present
135	129	2026-10-23	present
137	129	2026-10-23	present
139	129	2026-10-23	present
146	129	2026-10-23	present
150	129	2026-10-23	present
153	129	2026-10-23	present
156	129	2026-10-23	late
157	129	2026-10-23	present
158	129	2026-10-23	present
160	129	2026-10-23	present
162	129	2026-10-23	late
166	129	2026-10-23	present
168	129	2026-10-23	absent
170	129	2026-10-23	present
172	129	2026-10-23	present
176	129	2026-10-23	present
200	129	2026-10-23	present
201	129	2026-10-23	present
203	129	2026-10-23	present
204	129	2026-10-23	present
229	129	2026-10-23	present
232	129	2026-10-23	present
233	129	2026-10-23	absent
236	129	2026-10-23	present
182	143	2026-10-23	present
184	143	2026-10-23	present
186	143	2026-10-23	late
189	143	2026-10-23	present
191	143	2026-10-23	present
192	143	2026-10-23	present
205	143	2026-10-23	present
206	143	2026-10-23	present
207	143	2026-10-23	present
208	143	2026-10-23	present
209	143	2026-10-23	absent
211	143	2026-10-23	present
213	143	2026-10-23	present
214	143	2026-10-23	present
215	143	2026-10-23	late
218	143	2026-10-23	present
219	143	2026-10-23	present
220	143	2026-10-23	present
221	143	2026-10-23	present
222	143	2026-10-23	present
223	143	2026-10-23	absent
224	143	2026-10-23	present
227	143	2026-10-23	present
228	143	2026-10-23	present
123	116	2026-10-26	absent
125	116	2026-10-26	present
131	116	2026-10-26	present
133	116	2026-10-26	absent
134	116	2026-10-26	present
137	116	2026-10-26	present
139	116	2026-10-26	present
142	116	2026-10-26	absent
145	116	2026-10-26	present
146	116	2026-10-26	present
153	116	2026-10-26	present
155	116	2026-10-26	present
156	116	2026-10-26	absent
206	116	2026-10-26	present
207	116	2026-10-26	late
209	116	2026-10-26	present
210	116	2026-10-26	present
229	116	2026-10-26	present
233	116	2026-10-26	present
235	116	2026-10-26	present
30	146	2026-10-28	present
35	146	2026-10-28	present
62	146	2026-10-28	present
64	146	2026-10-28	present
66	146	2026-10-28	present
91	146	2026-10-28	absent
92	146	2026-10-28	absent
94	146	2026-10-28	absent
97	146	2026-10-28	present
98	146	2026-10-28	present
101	146	2026-10-28	present
102	146	2026-10-28	present
175	146	2026-10-28	present
294	146	2026-10-28	present
314	146	2026-10-28	present
316	146	2026-10-28	present
321	146	2026-10-28	late
1	162	2026-10-26	present
2	162	2026-10-26	absent
4	162	2026-10-26	present
9	162	2026-10-26	present
13	162	2026-10-26	absent
14	162	2026-10-26	present
15	162	2026-10-26	present
19	162	2026-10-26	present
20	162	2026-10-26	present
22	162	2026-10-26	late
24	162	2026-10-26	present
278	162	2026-10-26	present
281	162	2026-10-26	present
283	162	2026-10-26	absent
284	162	2026-10-26	absent
286	162	2026-10-26	present
287	162	2026-10-26	present
350	162	2026-10-26	present
352	162	2026-10-26	present
353	162	2026-10-26	present
354	162	2026-10-26	present
355	162	2026-10-26	present
356	162	2026-10-26	present
359	162	2026-10-26	present
360	162	2026-10-26	present
3	132	2026-10-28	absent
5	132	2026-10-28	late
6	132	2026-10-28	present
10	132	2026-10-28	present
11	132	2026-10-28	present
266	132	2026-10-28	present
267	132	2026-10-28	present
271	132	2026-10-28	present
275	132	2026-10-28	present
276	132	2026-10-28	present
277	132	2026-10-28	present
279	132	2026-10-28	present
280	132	2026-10-28	present
288	132	2026-10-28	present
349	132	2026-10-28	absent
351	132	2026-10-28	present
358	132	2026-10-28	absent
47	115	2026-10-26	present
59	115	2026-10-26	present
66	115	2026-10-26	present
120	115	2026-10-26	present
255	115	2026-10-26	present
270	115	2026-10-26	present
271	115	2026-10-26	present
332	115	2026-10-26	present
46	114	2026-10-28	present
48	114	2026-10-28	late
49	114	2026-10-28	present
52	114	2026-10-28	absent
53	114	2026-10-28	present
54	114	2026-10-28	present
62	114	2026-10-28	absent
64	114	2026-10-28	present
78	114	2026-10-28	present
97	114	2026-10-28	present
98	114	2026-10-28	absent
101	114	2026-10-28	present
102	114	2026-10-28	present
241	114	2026-10-28	present
243	114	2026-10-28	present
247	114	2026-10-28	late
250	114	2026-10-28	present
254	114	2026-10-28	late
257	114	2026-10-28	present
266	114	2026-10-28	present
325	114	2026-10-28	absent
326	114	2026-10-28	present
349	114	2026-10-28	present
351	114	2026-10-28	present
358	114	2026-10-28	present
33	112	2026-10-30	absent
37	112	2026-10-30	absent
39	112	2026-10-30	present
43	112	2026-10-30	present
44	112	2026-10-30	present
60	112	2026-10-30	present
67	112	2026-10-30	present
68	112	2026-10-30	present
70	112	2026-10-30	present
72	112	2026-10-30	present
74	112	2026-10-30	present
81	112	2026-10-30	absent
82	112	2026-10-30	present
104	112	2026-10-30	present
245	112	2026-10-30	present
251	112	2026-10-30	present
252	112	2026-10-30	present
259	112	2026-10-30	present
263	112	2026-10-30	present
269	112	2026-10-30	absent
333	112	2026-10-30	present
354	112	2026-10-30	present
355	112	2026-10-30	present
356	112	2026-10-30	absent
357	112	2026-10-30	present
19	156	2026-10-28	present
20	156	2026-10-28	present
26	156	2026-10-28	absent
29	156	2026-10-28	present
40	156	2026-10-28	absent
43	156	2026-10-28	present
45	156	2026-10-28	present
56	156	2026-10-28	present
76	156	2026-10-28	present
79	156	2026-10-28	present
82	156	2026-10-28	present
115	156	2026-10-28	absent
116	156	2026-10-28	late
118	156	2026-10-28	absent
207	156	2026-10-28	present
307	156	2026-10-28	present
309	156	2026-10-28	present
310	156	2026-10-28	present
336	156	2026-10-28	absent
338	156	2026-10-28	present
2	135	2026-10-28	present
22	135	2026-10-28	absent
24	135	2026-10-28	present
25	135	2026-10-28	present
26	135	2026-10-28	absent
33	135	2026-10-28	absent
37	135	2026-10-28	present
44	135	2026-10-28	present
86	135	2026-10-28	late
87	135	2026-10-28	present
113	135	2026-10-28	present
115	135	2026-10-28	present
117	135	2026-10-28	present
118	135	2026-10-28	present
290	135	2026-10-28	present
299	135	2026-10-28	present
300	135	2026-10-28	present
304	135	2026-10-28	present
305	135	2026-10-28	late
308	135	2026-10-28	present
309	135	2026-10-28	present
315	135	2026-10-28	present
318	135	2026-10-28	present
319	135	2026-10-28	present
320	135	2026-10-28	present
322	135	2026-10-28	present
323	135	2026-10-28	present
324	135	2026-10-28	present
341	135	2026-10-28	present
345	135	2026-10-28	present
62	127	2026-10-30	present
64	127	2026-10-30	present
66	127	2026-10-30	present
92	127	2026-10-30	present
94	127	2026-10-30	present
97	127	2026-10-30	absent
101	127	2026-10-30	present
102	127	2026-10-30	present
241	127	2026-10-30	present
243	127	2026-10-30	present
247	127	2026-10-30	present
250	127	2026-10-30	absent
254	127	2026-10-30	present
270	127	2026-10-30	present
271	127	2026-10-30	late
294	127	2026-10-30	present
314	127	2026-10-30	present
316	127	2026-10-30	present
321	127	2026-10-30	present
351	127	2026-10-30	present
67	124	2026-10-26	present
68	124	2026-10-26	present
70	124	2026-10-26	present
72	124	2026-10-26	present
85	124	2026-10-26	present
86	124	2026-10-26	present
87	124	2026-10-26	absent
103	124	2026-10-26	present
104	124	2026-10-26	late
245	124	2026-10-26	present
251	124	2026-10-26	present
265	124	2026-10-26	present
269	124	2026-10-26	absent
290	124	2026-10-26	present
300	124	2026-10-26	present
319	124	2026-10-26	present
320	124	2026-10-26	present
323	124	2026-10-26	present
354	124	2026-10-26	late
356	124	2026-10-26	absent
113	149	2026-10-28	present
115	149	2026-10-28	present
117	149	2026-10-28	present
118	149	2026-10-28	present
129	149	2026-10-28	late
141	149	2026-10-28	present
152	149	2026-10-28	present
172	149	2026-10-28	present
178	149	2026-10-28	present
251	149	2026-10-28	absent
252	149	2026-10-28	present
259	149	2026-10-28	present
263	149	2026-10-28	present
269	149	2026-10-28	present
278	149	2026-10-28	absent
283	149	2026-10-28	absent
286	149	2026-10-28	absent
290	149	2026-10-28	late
300	149	2026-10-28	present
304	149	2026-10-28	absent
307	149	2026-10-28	present
308	149	2026-10-28	present
309	149	2026-10-28	present
318	149	2026-10-28	present
322	149	2026-10-28	present
323	149	2026-10-28	present
324	149	2026-10-28	present
341	149	2026-10-28	present
343	149	2026-10-28	present
345	149	2026-10-28	present
61	161	2026-10-28	present
64	161	2026-10-28	present
96	161	2026-10-28	present
184	161	2026-10-28	present
185	161	2026-10-28	present
187	161	2026-10-28	absent
190	161	2026-10-28	present
191	161	2026-10-28	present
206	161	2026-10-28	present
209	161	2026-10-28	absent
210	161	2026-10-28	absent
214	161	2026-10-28	present
215	161	2026-10-28	present
216	161	2026-10-28	present
219	161	2026-10-28	absent
221	161	2026-10-28	present
222	161	2026-10-28	present
223	161	2026-10-28	present
224	161	2026-10-28	present
225	161	2026-10-28	present
226	161	2026-10-28	present
227	161	2026-10-28	present
48	121	2026-10-26	absent
49	121	2026-10-26	absent
53	121	2026-10-26	present
59	121	2026-10-26	present
66	121	2026-10-26	late
78	121	2026-10-26	absent
92	121	2026-10-26	present
102	121	2026-10-26	present
120	121	2026-10-26	late
247	121	2026-10-26	present
255	121	2026-10-26	present
126	117	2026-10-28	present
130	117	2026-10-28	present
132	117	2026-10-28	present
140	117	2026-10-28	present
144	117	2026-10-28	present
211	117	2026-10-28	present
213	117	2026-10-28	absent
215	117	2026-10-28	absent
231	117	2026-10-28	present
237	117	2026-10-28	present
240	117	2026-10-28	present
61	125	2026-10-26	late
63	125	2026-10-26	present
65	125	2026-10-26	absent
71	125	2026-10-26	present
93	125	2026-10-26	present
105	125	2026-10-26	absent
252	125	2026-10-26	present
259	125	2026-10-26	present
263	125	2026-10-26	present
264	125	2026-10-26	present
278	125	2026-10-26	present
286	125	2026-10-26	present
287	125	2026-10-26	absent
299	125	2026-10-26	absent
315	125	2026-10-26	present
318	125	2026-10-26	present
322	125	2026-10-26	present
324	125	2026-10-26	present
353	125	2026-10-26	late
357	125	2026-10-26	absent
25	119	2026-10-28	present
28	119	2026-10-28	absent
33	119	2026-10-28	present
34	119	2026-10-28	present
37	119	2026-10-28	present
39	119	2026-10-28	present
44	119	2026-10-28	present
55	119	2026-10-28	present
60	119	2026-10-28	present
61	119	2026-10-28	present
63	119	2026-10-28	absent
67	119	2026-10-28	absent
68	119	2026-10-28	present
70	119	2026-10-28	present
71	119	2026-10-28	present
73	119	2026-10-28	present
74	119	2026-10-28	present
81	119	2026-10-28	present
87	119	2026-10-28	present
93	119	2026-10-28	present
103	119	2026-10-28	present
104	119	2026-10-28	present
105	119	2026-10-28	present
113	119	2026-10-28	absent
117	119	2026-10-28	present
118	119	2026-10-28	present
251	119	2026-10-28	present
252	119	2026-10-28	present
259	119	2026-10-28	present
264	119	2026-10-28	present
38	113	2026-10-26	present
50	113	2026-10-26	present
55	113	2026-10-26	present
63	113	2026-10-26	present
65	113	2026-10-26	present
71	113	2026-10-26	present
73	113	2026-10-26	absent
75	113	2026-10-26	present
80	113	2026-10-26	present
84	113	2026-10-26	present
99	113	2026-10-26	present
105	113	2026-10-26	absent
106	113	2026-10-26	present
244	113	2026-10-26	present
246	113	2026-10-26	present
253	113	2026-10-26	present
256	113	2026-10-26	late
264	113	2026-10-26	late
267	113	2026-10-26	absent
274	113	2026-10-26	late
275	113	2026-10-26	absent
276	113	2026-10-26	absent
329	113	2026-10-26	present
335	113	2026-10-26	present
353	113	2026-10-26	present
126	153	2026-10-26	present
128	153	2026-10-26	late
130	153	2026-10-26	present
137	153	2026-10-26	present
139	153	2026-10-26	present
144	153	2026-10-26	present
147	153	2026-10-26	present
153	153	2026-10-26	present
162	153	2026-10-26	absent
164	153	2026-10-26	present
171	153	2026-10-26	late
175	153	2026-10-26	present
182	153	2026-10-26	present
183	153	2026-10-26	present
186	153	2026-10-26	present
196	153	2026-10-26	present
197	153	2026-10-26	present
198	153	2026-10-26	present
202	153	2026-10-26	present
206	153	2026-10-26	present
208	153	2026-10-26	present
210	153	2026-10-26	present
211	153	2026-10-26	present
224	153	2026-10-26	present
226	153	2026-10-26	present
170	147	2026-10-30	present
171	147	2026-10-30	present
176	147	2026-10-30	present
177	147	2026-10-30	present
193	147	2026-10-30	late
195	147	2026-10-30	present
196	147	2026-10-30	present
199	147	2026-10-30	present
200	147	2026-10-30	present
201	147	2026-10-30	present
202	147	2026-10-30	present
203	147	2026-10-30	present
204	147	2026-10-30	present
30	120	2026-10-30	present
35	120	2026-10-30	present
38	120	2026-10-30	present
46	120	2026-10-30	present
50	120	2026-10-30	absent
52	120	2026-10-30	present
54	120	2026-10-30	present
64	120	2026-10-30	present
75	120	2026-10-30	present
80	120	2026-10-30	absent
84	120	2026-10-30	present
89	120	2026-10-30	present
91	120	2026-10-30	present
94	120	2026-10-30	present
96	120	2026-10-30	present
97	120	2026-10-30	present
98	120	2026-10-30	present
99	120	2026-10-30	absent
101	120	2026-10-30	present
106	120	2026-10-30	present
114	120	2026-10-30	late
130	120	2026-10-30	absent
241	120	2026-10-30	present
243	120	2026-10-30	present
244	120	2026-10-30	present
250	120	2026-10-30	present
253	120	2026-10-30	present
254	120	2026-10-30	present
256	120	2026-10-30	present
257	120	2026-10-30	present
6	160	2026-10-26	present
10	160	2026-10-26	present
11	160	2026-10-26	absent
23	160	2026-10-26	absent
47	160	2026-10-26	present
59	160	2026-10-26	present
120	160	2026-10-26	present
332	160	2026-10-26	present
340	160	2026-10-26	late
1	131	2026-10-30	present
2	131	2026-10-30	late
4	131	2026-10-30	absent
9	131	2026-10-30	present
12	131	2026-10-30	present
154	131	2026-10-30	present
236	131	2026-10-30	present
265	131	2026-10-30	present
269	131	2026-10-30	present
272	131	2026-10-30	present
273	131	2026-10-30	present
274	131	2026-10-30	present
278	131	2026-10-30	absent
281	131	2026-10-30	present
283	131	2026-10-30	present
284	131	2026-10-30	present
286	131	2026-10-30	absent
287	131	2026-10-30	present
352	131	2026-10-30	present
354	131	2026-10-30	late
355	131	2026-10-30	present
356	131	2026-10-30	present
357	131	2026-10-30	present
359	131	2026-10-30	present
360	131	2026-10-30	present
66	151	2026-10-26	present
114	151	2026-10-26	present
120	151	2026-10-26	present
151	151	2026-10-26	present
241	151	2026-10-26	absent
243	151	2026-10-26	present
247	151	2026-10-26	present
250	151	2026-10-26	absent
254	151	2026-10-26	present
255	151	2026-10-26	present
266	151	2026-10-26	present
270	151	2026-10-26	present
271	151	2026-10-26	absent
294	151	2026-10-26	present
303	151	2026-10-26	present
311	151	2026-10-26	present
314	151	2026-10-26	absent
316	151	2026-10-26	present
321	151	2026-10-26	late
325	151	2026-10-26	present
326	151	2026-10-26	present
332	151	2026-10-26	absent
334	151	2026-10-26	present
340	151	2026-10-26	present
344	151	2026-10-26	present
52	138	2026-10-30	present
169	138	2026-10-30	absent
170	138	2026-10-30	present
171	138	2026-10-30	present
172	138	2026-10-30	present
176	138	2026-10-30	present
179	138	2026-10-30	present
193	138	2026-10-30	present
198	138	2026-10-30	present
199	138	2026-10-30	present
201	138	2026-10-30	present
203	138	2026-10-30	present
204	138	2026-10-30	present
1	134	2026-10-26	present
12	134	2026-10-26	present
14	134	2026-10-26	present
15	134	2026-10-26	late
19	134	2026-10-26	absent
20	134	2026-10-26	late
27	134	2026-10-26	present
29	134	2026-10-26	present
32	134	2026-10-26	absent
40	134	2026-10-26	present
45	134	2026-10-26	present
85	134	2026-10-26	present
88	134	2026-10-26	present
95	134	2026-10-26	present
111	134	2026-10-26	present
116	134	2026-10-26	present
185	134	2026-10-26	absent
289	134	2026-10-26	absent
291	134	2026-10-26	present
292	134	2026-10-26	absent
293	134	2026-10-26	present
295	134	2026-10-26	present
298	134	2026-10-26	present
307	134	2026-10-26	present
310	134	2026-10-26	present
313	134	2026-10-26	late
337	134	2026-10-26	present
338	134	2026-10-26	present
346	134	2026-10-26	present
348	134	2026-10-26	present
25	144	2026-10-28	present
26	144	2026-10-28	present
27	144	2026-10-28	absent
29	144	2026-10-28	present
32	144	2026-10-28	present
34	144	2026-10-28	present
70	144	2026-10-28	present
72	144	2026-10-28	present
83	144	2026-10-28	present
85	144	2026-10-28	present
86	144	2026-10-28	present
88	144	2026-10-28	present
95	144	2026-10-28	present
107	144	2026-10-28	present
178	144	2026-10-28	present
289	144	2026-10-28	present
290	144	2026-10-28	present
291	144	2026-10-28	present
292	144	2026-10-28	present
293	144	2026-10-28	present
295	144	2026-10-28	present
298	144	2026-10-28	present
300	144	2026-10-28	late
313	144	2026-10-28	present
320	144	2026-10-28	present
3	163	2026-10-28	absent
5	163	2026-10-28	present
6	163	2026-10-28	absent
10	163	2026-10-28	present
11	163	2026-10-28	absent
16	163	2026-10-28	present
17	163	2026-10-28	present
18	163	2026-10-28	present
21	163	2026-10-28	present
23	163	2026-10-28	present
167	163	2026-10-28	present
277	163	2026-10-28	present
279	163	2026-10-28	present
280	163	2026-10-28	present
282	163	2026-10-28	present
288	163	2026-10-28	late
349	163	2026-10-28	absent
351	163	2026-10-28	late
358	163	2026-10-28	present
4	158	2026-10-26	present
13	158	2026-10-26	present
17	158	2026-10-26	present
38	158	2026-10-26	present
46	158	2026-10-26	present
50	158	2026-10-26	present
52	158	2026-10-26	present
73	158	2026-10-26	present
75	158	2026-10-26	present
80	158	2026-10-26	present
84	158	2026-10-26	absent
93	158	2026-10-26	present
110	158	2026-10-26	present
182	158	2026-10-26	late
208	158	2026-10-26	present
301	158	2026-10-26	present
302	158	2026-10-26	present
305	158	2026-10-26	absent
329	158	2026-10-26	absent
339	158	2026-10-26	present
1	155	2026-10-30	present
12	155	2026-10-30	present
14	155	2026-10-30	late
15	155	2026-10-30	absent
27	155	2026-10-30	late
32	155	2026-10-30	absent
41	155	2026-10-30	present
51	155	2026-10-30	present
57	155	2026-10-30	absent
77	155	2026-10-30	present
83	155	2026-10-30	present
88	155	2026-10-30	absent
111	155	2026-10-30	present
328	155	2026-10-30	present
330	155	2026-10-30	present
331	155	2026-10-30	present
337	155	2026-10-30	present
346	155	2026-10-30	present
347	155	2026-10-30	present
348	155	2026-10-30	present
15	118	2026-10-28	present
26	118	2026-10-28	present
27	118	2026-10-28	present
29	118	2026-10-28	late
32	118	2026-10-28	absent
40	118	2026-10-28	present
41	118	2026-10-28	present
43	118	2026-10-28	present
45	118	2026-10-28	absent
51	118	2026-10-28	late
56	118	2026-10-28	present
57	118	2026-10-28	present
72	118	2026-10-28	present
76	118	2026-10-28	present
77	118	2026-10-28	present
79	118	2026-10-28	present
82	118	2026-10-28	present
83	118	2026-10-28	present
85	118	2026-10-28	present
88	118	2026-10-28	present
95	118	2026-10-28	present
107	118	2026-10-28	absent
111	118	2026-10-28	present
115	118	2026-10-28	present
116	118	2026-10-28	present
242	118	2026-10-28	present
245	118	2026-10-28	absent
258	118	2026-10-28	present
260	118	2026-10-28	present
261	118	2026-10-28	present
147	133	2026-10-30	present
150	133	2026-10-30	present
151	133	2026-10-30	present
155	133	2026-10-30	present
156	133	2026-10-30	present
157	133	2026-10-30	present
158	133	2026-10-30	absent
159	133	2026-10-30	present
160	133	2026-10-30	present
163	133	2026-10-30	present
164	133	2026-10-30	present
165	133	2026-10-30	present
168	133	2026-10-30	present
229	133	2026-10-30	late
231	133	2026-10-30	present
232	133	2026-10-30	present
234	133	2026-10-30	present
235	133	2026-10-30	late
237	133	2026-10-30	present
240	133	2026-10-30	present
40	111	2026-10-30	present
41	111	2026-10-30	absent
45	111	2026-10-30	present
51	111	2026-10-30	absent
56	111	2026-10-30	present
57	111	2026-10-30	present
76	111	2026-10-30	absent
77	111	2026-10-30	present
79	111	2026-10-30	present
83	111	2026-10-30	present
107	111	2026-10-30	absent
242	111	2026-10-30	absent
258	111	2026-10-30	late
261	111	2026-10-30	present
265	111	2026-10-30	present
272	111	2026-10-30	present
273	111	2026-10-30	present
328	111	2026-10-30	present
330	111	2026-10-30	present
331	111	2026-10-30	present
336	111	2026-10-30	present
350	111	2026-10-30	present
352	111	2026-10-30	present
359	111	2026-10-30	present
360	111	2026-10-30	present
88	123	2026-10-28	present
95	123	2026-10-28	present
107	123	2026-10-28	present
258	123	2026-10-28	present
260	123	2026-10-28	present
261	123	2026-10-28	absent
272	123	2026-10-28	present
273	123	2026-10-28	present
281	123	2026-10-28	present
284	123	2026-10-28	present
289	123	2026-10-28	present
291	123	2026-10-28	present
292	123	2026-10-28	present
293	123	2026-10-28	late
295	123	2026-10-28	absent
298	123	2026-10-28	late
313	123	2026-10-28	present
350	123	2026-10-28	present
352	123	2026-10-28	present
359	123	2026-10-28	present
230	128	2026-10-26	late
89	126	2026-10-28	present
96	126	2026-10-28	present
98	126	2026-10-28	present
99	126	2026-10-28	absent
244	126	2026-10-28	present
246	126	2026-10-28	present
253	126	2026-10-28	present
256	126	2026-10-28	absent
257	126	2026-10-28	present
267	126	2026-10-28	present
274	126	2026-10-28	present
275	126	2026-10-28	present
276	126	2026-10-28	absent
277	126	2026-10-28	present
280	126	2026-10-28	absent
282	126	2026-10-28	present
288	126	2026-10-28	present
296	126	2026-10-28	present
349	126	2026-10-28	absent
358	126	2026-10-28	present
16	142	2026-10-26	present
23	142	2026-10-26	present
59	142	2026-10-26	present
332	142	2026-10-26	present
340	142	2026-10-26	absent
344	142	2026-10-26	present
123	152	2026-10-28	present
125	152	2026-10-28	absent
131	152	2026-10-28	present
133	152	2026-10-28	present
134	152	2026-10-28	present
135	152	2026-10-28	present
142	152	2026-10-28	present
145	152	2026-10-28	present
146	152	2026-10-28	present
150	152	2026-10-28	absent
154	152	2026-10-28	absent
156	152	2026-10-28	present
158	152	2026-10-28	present
159	152	2026-10-28	present
160	152	2026-10-28	present
181	152	2026-10-28	present
190	152	2026-10-28	present
200	152	2026-10-28	present
204	152	2026-10-28	present
209	152	2026-10-28	present
216	152	2026-10-28	present
219	152	2026-10-28	present
225	152	2026-10-28	present
227	152	2026-10-28	present
228	152	2026-10-28	absent
2	157	2026-10-30	present
9	157	2026-10-30	present
22	157	2026-10-30	present
24	157	2026-10-30	present
28	157	2026-10-30	present
34	157	2026-10-30	present
37	157	2026-10-30	present
39	157	2026-10-30	absent
44	157	2026-10-30	present
55	157	2026-10-30	present
60	157	2026-10-30	absent
74	157	2026-10-30	present
81	157	2026-10-30	present
113	157	2026-10-30	present
304	157	2026-10-30	present
308	157	2026-10-30	absent
333	157	2026-10-30	present
335	157	2026-10-30	present
343	157	2026-10-30	present
345	157	2026-10-30	present
3	136	2026-10-26	present
4	136	2026-10-26	present
5	136	2026-10-26	present
13	136	2026-10-26	present
17	136	2026-10-26	present
18	136	2026-10-26	present
21	136	2026-10-26	present
30	136	2026-10-26	present
35	136	2026-10-26	present
38	136	2026-10-26	present
46	136	2026-10-26	present
48	136	2026-10-26	present
89	136	2026-10-26	present
91	136	2026-10-26	present
93	136	2026-10-26	present
94	136	2026-10-26	present
96	136	2026-10-26	present
110	136	2026-10-26	present
114	136	2026-10-26	present
189	136	2026-10-26	present
197	136	2026-10-26	present
294	136	2026-10-26	present
296	136	2026-10-26	late
301	136	2026-10-26	present
302	136	2026-10-26	present
303	136	2026-10-26	present
311	136	2026-10-26	absent
316	136	2026-10-26	present
339	136	2026-10-26	present
342	136	2026-10-26	present
110	150	2026-10-30	present
122	150	2026-10-30	present
179	150	2026-10-30	absent
189	150	2026-10-30	absent
214	150	2026-10-30	present
244	150	2026-10-30	present
246	150	2026-10-30	late
253	150	2026-10-30	absent
256	150	2026-10-30	absent
257	150	2026-10-30	present
264	150	2026-10-30	absent
267	150	2026-10-30	absent
276	150	2026-10-30	present
277	150	2026-10-30	absent
279	150	2026-10-30	present
280	150	2026-10-30	present
282	150	2026-10-30	late
287	150	2026-10-30	present
288	150	2026-10-30	present
296	150	2026-10-30	present
299	150	2026-10-30	present
301	150	2026-10-30	present
302	150	2026-10-30	present
305	150	2026-10-30	present
315	150	2026-10-30	absent
329	150	2026-10-30	present
333	150	2026-10-30	present
335	150	2026-10-30	present
339	150	2026-10-30	present
342	150	2026-10-30	present
22	140	2026-10-28	present
24	140	2026-10-28	present
55	140	2026-10-28	present
60	140	2026-10-28	absent
73	140	2026-10-28	present
74	140	2026-10-28	present
81	140	2026-10-28	present
82	140	2026-10-28	present
216	140	2026-10-28	present
304	140	2026-10-28	present
305	140	2026-10-28	late
307	140	2026-10-28	absent
308	140	2026-10-28	present
309	140	2026-10-28	present
329	140	2026-10-28	present
333	140	2026-10-28	present
338	140	2026-10-28	present
339	140	2026-10-28	absent
341	140	2026-10-28	present
343	140	2026-10-28	present
14	139	2026-10-30	present
15	139	2026-10-30	present
19	139	2026-10-30	present
20	139	2026-10-30	present
51	139	2026-10-30	absent
56	139	2026-10-30	present
57	139	2026-10-30	present
76	139	2026-10-30	present
77	139	2026-10-30	absent
79	139	2026-10-30	absent
83	139	2026-10-30	absent
225	139	2026-10-30	present
310	139	2026-10-30	present
328	139	2026-10-30	present
331	139	2026-10-30	absent
336	139	2026-10-30	present
337	139	2026-10-30	present
346	139	2026-10-30	present
347	139	2026-10-30	present
348	139	2026-10-30	present
40	164	2026-10-30	absent
43	164	2026-10-30	present
157	164	2026-10-30	present
158	164	2026-10-30	present
159	164	2026-10-30	absent
160	164	2026-10-30	present
163	164	2026-10-30	present
164	164	2026-10-30	present
166	164	2026-10-30	present
168	164	2026-10-30	present
230	164	2026-10-30	present
232	164	2026-10-30	present
233	164	2026-10-30	present
234	164	2026-10-30	present
236	164	2026-10-30	present
237	164	2026-10-30	present
239	164	2026-10-30	absent
240	164	2026-10-30	absent
10	137	2026-10-28	present
16	137	2026-10-28	present
47	137	2026-10-28	present
92	137	2026-10-28	present
120	137	2026-10-28	present
314	137	2026-10-28	present
321	137	2026-10-28	present
340	137	2026-10-28	present
344	137	2026-10-28	absent
3	159	2026-10-28	present
5	159	2026-10-28	present
16	159	2026-10-28	present
18	159	2026-10-28	present
21	159	2026-10-28	present
30	159	2026-10-28	present
35	159	2026-10-28	present
48	159	2026-10-28	late
49	159	2026-10-28	present
53	159	2026-10-28	present
54	159	2026-10-28	absent
78	159	2026-10-28	present
114	159	2026-10-28	present
189	159	2026-10-28	absent
311	159	2026-10-28	present
325	159	2026-10-28	present
326	159	2026-10-28	present
334	159	2026-10-28	present
342	159	2026-10-28	present
344	159	2026-10-28	present
13	141	2026-10-26	present
17	141	2026-10-26	present
18	141	2026-10-26	absent
21	141	2026-10-26	late
49	141	2026-10-26	present
50	141	2026-10-26	present
52	141	2026-10-26	present
53	141	2026-10-26	present
54	141	2026-10-26	present
75	141	2026-10-26	present
78	141	2026-10-26	present
80	141	2026-10-26	present
84	141	2026-10-26	present
301	141	2026-10-26	present
302	141	2026-10-26	present
303	141	2026-10-26	present
311	141	2026-10-26	late
325	141	2026-10-26	present
326	141	2026-10-26	present
334	141	2026-10-26	present
121	122	2026-10-30	present
123	122	2026-10-30	present
126	122	2026-10-30	present
128	122	2026-10-30	present
129	122	2026-10-30	present
132	122	2026-10-30	present
134	122	2026-10-30	present
135	122	2026-10-30	present
136	122	2026-10-30	present
137	122	2026-10-30	present
140	122	2026-10-30	present
141	122	2026-10-30	absent
142	122	2026-10-30	present
136	154	2026-10-30	present
149	154	2026-10-30	late
163	154	2026-10-30	absent
165	154	2026-10-30	absent
167	154	2026-10-30	present
184	154	2026-10-30	present
191	154	2026-10-30	present
192	154	2026-10-30	present
193	154	2026-10-30	present
195	154	2026-10-30	present
199	154	2026-10-30	present
218	154	2026-10-30	present
223	154	2026-10-30	absent
28	145	2026-10-30	present
33	145	2026-10-30	present
61	145	2026-10-30	present
63	145	2026-10-30	present
65	145	2026-10-30	present
67	145	2026-10-30	present
68	145	2026-10-30	present
71	145	2026-10-30	present
87	145	2026-10-30	present
89	145	2026-10-30	present
93	145	2026-10-30	present
96	145	2026-10-30	present
99	145	2026-10-30	present
103	145	2026-10-30	present
104	145	2026-10-30	present
105	145	2026-10-30	absent
106	145	2026-10-30	present
296	145	2026-10-30	present
299	145	2026-10-30	absent
315	145	2026-10-30	present
318	145	2026-10-30	present
319	145	2026-10-30	present
322	145	2026-10-30	present
323	145	2026-10-30	absent
324	145	2026-10-30	present
88	148	2026-10-26	present
111	148	2026-10-26	present
116	148	2026-10-26	present
242	148	2026-10-26	absent
245	148	2026-10-26	present
258	148	2026-10-26	present
260	148	2026-10-26	present
261	148	2026-10-26	present
265	148	2026-10-26	present
272	148	2026-10-26	late
273	148	2026-10-26	present
281	148	2026-10-26	present
284	148	2026-10-26	present
289	148	2026-10-26	present
291	148	2026-10-26	present
292	148	2026-10-26	present
293	148	2026-10-26	late
295	148	2026-10-26	present
298	148	2026-10-26	present
310	148	2026-10-26	present
313	148	2026-10-26	present
328	148	2026-10-26	present
330	148	2026-10-26	late
331	148	2026-10-26	absent
336	148	2026-10-26	present
337	148	2026-10-26	present
338	148	2026-10-26	present
346	148	2026-10-26	present
347	148	2026-10-26	present
348	148	2026-10-26	present
126	130	2026-10-28	present
128	130	2026-10-28	present
136	130	2026-10-28	present
140	130	2026-10-28	present
144	130	2026-10-28	late
149	130	2026-10-28	present
163	130	2026-10-28	present
165	130	2026-10-28	present
171	130	2026-10-28	late
193	130	2026-10-28	present
196	130	2026-10-28	absent
197	130	2026-10-28	present
198	130	2026-10-28	present
199	130	2026-10-28	late
202	130	2026-10-28	present
231	130	2026-10-28	present
237	130	2026-10-28	present
239	130	2026-10-28	present
240	130	2026-10-28	present
121	129	2026-10-30	present
124	129	2026-10-30	present
125	129	2026-10-30	present
129	129	2026-10-30	present
133	129	2026-10-30	absent
134	129	2026-10-30	present
135	129	2026-10-30	present
137	129	2026-10-30	present
139	129	2026-10-30	present
146	129	2026-10-30	present
150	129	2026-10-30	present
153	129	2026-10-30	present
156	129	2026-10-30	present
157	129	2026-10-30	absent
158	129	2026-10-30	absent
160	129	2026-10-30	present
162	129	2026-10-30	present
166	129	2026-10-30	present
168	129	2026-10-30	present
170	129	2026-10-30	present
172	129	2026-10-30	present
176	129	2026-10-30	present
200	129	2026-10-30	present
201	129	2026-10-30	present
203	129	2026-10-30	absent
204	129	2026-10-30	present
229	129	2026-10-30	absent
232	129	2026-10-30	present
233	129	2026-10-30	present
236	129	2026-10-30	present
182	143	2026-10-30	present
184	143	2026-10-30	present
186	143	2026-10-30	present
189	143	2026-10-30	present
191	143	2026-10-30	present
192	143	2026-10-30	present
205	143	2026-10-30	present
206	143	2026-10-30	present
207	143	2026-10-30	present
208	143	2026-10-30	present
209	143	2026-10-30	absent
211	143	2026-10-30	present
213	143	2026-10-30	present
214	143	2026-10-30	present
215	143	2026-10-30	absent
218	143	2026-10-30	present
219	143	2026-10-30	present
220	143	2026-10-30	present
221	143	2026-10-30	present
222	143	2026-10-30	present
223	143	2026-10-30	absent
224	143	2026-10-30	present
227	143	2026-10-30	present
228	143	2026-10-30	present
\.


--
-- Data for Name: audit_log; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.audit_log (operation_id, table_name, operation_type, old_values, new_values, changed_by, changed_at) FROM stdin;
1	enrollments	INSERT	\N	{"grade": null, "section_id": 166, "student_id": 213, "enrolled_at": "2026-12-22T00:49:42.267034+06:00"}	postgres	2026-12-22 00:49:42.278615+06
2	payments	INSERT	\N	{"amount": 3000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1454, "student_id": 213}	postgres	2026-12-22 00:49:42.282749+06
3	enrollments	UPDATE	{"grade": null, "section_id": 164, "student_id": 233, "enrolled_at": "2026-09-07T09:41:00+06:00"}	{"grade": 88.00, "section_id": 164, "student_id": 233, "enrolled_at": "2026-09-07T09:41:00+06:00"}	postgres	2026-12-22 00:49:48.559098+06
4	students	INSERT	\N	{"email": "ermek.asanov@student.example.edu", "status": "active", "funding": "contract", "group_id": 21, "full_name": "Ermek Asanov", "student_id": 362, "admitted_on": "2026-08-25"}	postgres	2026-12-22 00:50:33.91398+06
5	payments	INSERT	\N	{"amount": 5000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "bank", "payment_id": 1455, "student_id": 362}	postgres	2026-12-22 00:50:33.915988+06
7	enrollments	INSERT	\N	{"grade": null, "section_id": 181, "student_id": 6, "enrolled_at": "2026-12-22T00:50:46.162691+06:00"}	postgres	2026-12-22 00:50:46.166662+06
8	payments	INSERT	\N	{"amount": 1000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1458, "student_id": 5}	postgres	2026-12-22 00:51:00.990656+06
9	payments	INSERT	\N	{"amount": 1000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1459, "student_id": 5}	postgres	2026-12-22 00:51:09.116072+06
10	payments	DELETE	{"amount": 1000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1458, "student_id": 5}	\N	postgres	2026-12-22 00:51:38.94946+06
11	payments	DELETE	{"amount": 1000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1459, "student_id": 5}	\N	postgres	2026-12-22 00:51:38.951403+06
12	payments	INSERT	\N	{"amount": 1000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1460, "student_id": 5}	postgres	2026-12-22 00:51:43.638367+06
13	payments	INSERT	\N	{"amount": 1000.00, "paid_on": "2026-12-22", "term_id": 6, "pay_method": "card", "payment_id": 1461, "student_id": 5}	postgres	2026-12-22 00:51:55.327598+06
\.


--
-- Data for Name: courses; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.courses (course_id, department_id, code, title, credits, description) FROM stdin;
1	1	CS101	Introduction to Programming	3	\N
2	1	CS201	Data Structures and Algorithms	3	Level 2 course
3	1	CS301	Database Systems	4	Level 3 course
4	1	CS401	Operating Systems	3	Level 4 course
5	2	SE101	Fundamentals of Software Engineering	3	Level 1 course
6	2	SE201	Web Development	3	Level 2 course
7	2	SE301	Software Testing	3	\N
8	2	SE401	Software Architecture	3	Level 4 course
9	3	MATH101	Calculus I	5	Level 1 course
10	3	MATH201	Linear Algebra	4	Level 2 course
11	3	MATH301	Probability and Statistics	4	Level 3 course
12	3	MATH401	Numerical Methods	5	\N
13	4	PHYS101	General Physics	5	\N
14	4	PHYS201	Mechanics	5	Level 2 course
15	4	PHYS301	Electromagnetism	4	Level 3 course
16	4	PHYS401	Quantum Physics	3	Level 4 course
17	5	ECON101	Microeconomics	4	Level 1 course
18	5	ECON201	Macroeconomics	4	\N
19	5	ECON301	Econometrics	4	Level 3 course
20	5	ECON401	International Economics	3	Level 4 course
21	6	MGMT101	Principles of Management	3	Level 1 course
22	6	MGMT201	Organizational Behavior	3	Level 2 course
23	6	MGMT301	Project Management	4	Level 3 course
24	6	MGMT401	Strategic Management	4	Level 4 course
25	7	FIN101	Financial Accounting	5	Level 1 course
26	7	FIN201	Corporate Finance	5	Level 2 course
27	7	FIN301	Investment Analysis	5	Level 3 course
28	7	FIN401	Audit	4	Level 4 course
29	8	LANG101	English I	5	\N
30	8	LANG201	English II	5	Level 2 course
31	8	LANG301	Academic Writing	5	Level 3 course
32	8	LANG401	Professional Communication	3	Level 4 course
33	9	HIST101	History of Kyrgyzstan	5	Level 1 course
34	9	HIST201	Philosophy	5	\N
35	9	HIST301	World History	5	Level 3 course
36	9	HIST401	Ethics	3	Level 4 course
37	10	EE101	Electric Circuits	4	\N
38	10	EE201	Digital Electronics	5	\N
39	10	EE301	Signals and Systems	4	Level 3 course
40	10	EE401	Power Systems	5	Level 4 course
\.


--
-- Data for Name: department_summary; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.department_summary (department_id, term_id, sections_count, enrolled_count, average_grade, updated_at) FROM stdin;
1	5	7	139	71.06	2026-12-22 00:49:35.752028+06
2	5	5	114	74.56	2026-12-22 00:49:35.752028+06
3	5	8	150	72.19	2026-12-22 00:49:35.752028+06
4	5	4	62	76.66	2026-12-22 00:49:35.752028+06
5	5	5	112	73.41	2026-12-22 00:49:35.752028+06
6	5	5	90	71.03	2026-12-22 00:49:35.752028+06
7	5	5	80	61.65	2026-12-22 00:49:35.752028+06
8	5	7	178	73.27	2026-12-22 00:49:35.752028+06
9	5	7	131	71.14	2026-12-22 00:49:35.752028+06
10	5	3	62	78.28	2026-12-22 00:49:35.752028+06
\.


--
-- Data for Name: departments; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.departments (department_id, faculty_id, name, phone, head_id) FROM stdin;
1	1	Computer Science	0312-10-01	1
2	1	Software Engineering	0312-10-02	5
3	2	Mathematics	0312-10-03	9
4	2	Physics	0312-10-04	13
5	3	Economics	0312-10-05	17
6	3	Management	0312-10-06	21
7	3	Finance	0312-10-07	25
8	4	Foreign Languages	0312-10-08	29
9	4	History and Philosophy	\N	33
10	5	Electrical Engineering	0312-10-10	37
\.


--
-- Data for Name: enrollments; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.enrollments (student_id, section_id, enrolled_at, grade) FROM stdin;
109	1	2024-09-08 10:55:00+06	100.00
29	1	2024-08-28 09:57:00+06	38.00
114	1	2024-08-28 10:12:00+06	74.50
32	1	2024-09-06 13:31:00+06	60.00
16	1	2024-09-08 16:30:00+06	39.00
117	1	2024-08-25 12:33:00+06	63.00
119	1	2024-08-31 14:34:00+06	73.00
111	1	2024-08-29 16:13:00+06	76.50
21	1	2024-08-30 14:08:00+06	64.50
120	1	2024-09-03 14:49:00+06	32.50
110	1	2024-08-29 15:35:00+06	63.50
3	1	2024-09-01 13:44:00+06	53.00
91	1	2024-08-25 17:46:00+06	31.00
9	1	2024-09-01 12:15:00+06	59.00
26	1	2024-09-01 11:09:00+06	76.00
112	1	2024-08-25 15:05:00+06	100.00
15	1	2024-09-01 15:38:00+06	49.50
35	1	2024-09-02 14:24:00+06	61.50
23	1	2024-08-28 09:45:00+06	50.00
113	1	2024-09-01 12:33:00+06	71.00
1	1	2024-09-05 11:27:00+06	76.00
27	1	2024-08-31 09:16:00+06	100.00
95	1	2024-08-26 13:03:00+06	100.00
30	1	2024-08-27 11:18:00+06	95.50
19	1	2024-09-01 13:56:00+06	92.50
4	2	2024-08-24 11:24:00+06	66.00
86	2	2024-08-29 09:17:00+06	66.50
93	2	2024-09-04 17:43:00+06	30.50
14	2	2024-08-23 10:21:00+06	73.50
12	2	2024-08-28 15:17:00+06	76.50
115	2	2024-08-25 14:18:00+06	57.00
6	2	2024-09-08 15:36:00+06	51.00
33	2	2024-09-02 14:16:00+06	45.00
90	2	2024-08-28 11:55:00+06	49.00
31	2	2024-08-27 08:06:00+06	76.50
5	2	2024-09-06 16:05:00+06	76.50
22	2	2024-09-05 14:30:00+06	83.00
20	2	2024-09-04 16:46:00+06	72.00
28	2	2024-09-05 12:21:00+06	65.00
94	2	2024-09-08 16:18:00+06	35.00
85	2	2024-09-02 14:15:00+06	63.00
8	2	2024-09-01 15:33:00+06	66.00
7	2	2024-08-28 16:29:00+06	63.00
11	2	2024-09-04 17:44:00+06	65.00
92	2	2024-09-02 13:23:00+06	38.50
116	2	2024-09-04 08:07:00+06	32.50
2	2	2024-08-31 11:25:00+06	47.00
13	2	2024-09-04 17:43:00+06	71.50
10	2	2024-08-28 17:46:00+06	59.00
118	2	2024-09-01 15:43:00+06	84.00
18	3	2024-08-26 13:57:00+06	70.50
88	3	2024-09-04 17:53:00+06	55.00
17	3	2024-08-24 12:10:00+06	92.50
24	3	2024-08-28 10:18:00+06	69.00
34	3	2024-09-02 08:25:00+06	59.50
96	3	2024-09-07 12:20:00+06	86.50
89	3	2024-08-24 13:35:00+06	73.00
36	3	2024-09-02 15:04:00+06	65.00
25	3	2024-09-07 09:45:00+06	40.00
16	4	2024-09-08 16:40:00+06	62.00
21	4	2024-08-30 16:27:00+06	90.50
9	4	2024-09-01 09:11:00+06	100.00
15	4	2024-09-01 17:49:00+06	47.50
23	4	2024-08-28 08:09:00+06	52.50
1	4	2024-09-05 10:54:00+06	89.50
19	4	2024-09-01 10:42:00+06	60.50
4	4	2024-08-24 14:17:00+06	76.00
14	4	2024-08-23 16:05:00+06	76.00
12	4	2024-08-28 09:16:00+06	75.50
6	4	2024-09-08 17:48:00+06	65.00
5	4	2024-09-06 10:24:00+06	38.50
22	4	2024-09-05 10:02:00+06	94.50
20	4	2024-09-04 12:24:00+06	64.50
7	4	2024-08-28 09:15:00+06	84.00
11	4	2024-09-04 16:30:00+06	89.00
2	4	2024-08-31 08:57:00+06	75.50
13	4	2024-09-04 14:30:00+06	77.50
10	4	2024-08-28 09:20:00+06	72.00
18	4	2024-08-26 16:46:00+06	71.00
17	4	2024-08-24 09:09:00+06	77.50
24	4	2024-08-28 12:22:00+06	92.00
109	5	2024-09-08 10:39:00+06	100.00
29	5	2024-08-28 14:17:00+06	79.00
114	5	2024-08-28 10:37:00+06	76.50
32	5	2024-09-06 13:19:00+06	95.50
16	5	2024-09-08 12:48:00+06	72.00
117	5	2024-08-25 15:31:00+06	81.50
119	5	2024-08-31 14:58:00+06	92.50
111	5	2024-08-29 12:22:00+06	75.50
21	5	2024-08-30 17:25:00+06	70.00
120	5	2024-09-03 09:51:00+06	44.00
110	5	2024-08-29 12:39:00+06	74.00
3	5	2024-09-01 12:18:00+06	79.00
73	5	2024-09-07 09:58:00+06	100.00
9	5	2024-09-01 08:27:00+06	85.00
56	5	2024-08-29 13:20:00+06	75.00
55	5	2024-09-06 17:14:00+06	80.00
26	5	2024-09-01 09:45:00+06	89.50
112	5	2024-08-25 09:04:00+06	79.00
15	5	2024-09-01 08:53:00+06	67.50
35	5	2024-09-02 09:42:00+06	90.50
23	6	2024-08-28 16:26:00+06	78.00
113	6	2024-09-01 09:19:00+06	81.00
1	6	2024-09-05 14:45:00+06	89.00
58	6	2024-08-26 13:12:00+06	96.50
74	6	2024-08-26 16:14:00+06	82.00
27	6	2024-08-31 11:23:00+06	100.00
37	6	2024-08-25 15:20:00+06	83.00
30	6	2024-08-27 16:01:00+06	72.00
76	6	2024-09-04 15:32:00+06	91.00
19	6	2024-09-01 17:25:00+06	62.50
50	6	2024-08-31 16:14:00+06	100.00
4	6	2024-08-24 08:22:00+06	78.00
41	6	2024-08-30 08:05:00+06	93.00
59	6	2024-09-01 09:55:00+06	90.50
14	6	2024-08-23 17:05:00+06	78.00
54	6	2024-08-30 09:44:00+06	67.50
12	6	2024-08-28 13:31:00+06	83.00
79	6	2024-09-04 15:30:00+06	65.00
115	6	2024-08-25 11:59:00+06	61.00
48	6	2024-09-06 13:51:00+06	85.50
53	7	2024-08-23 13:26:00+06	88.50
6	7	2024-09-08 15:35:00+06	66.50
45	7	2024-09-04 08:01:00+06	63.50
40	7	2024-08-27 08:26:00+06	53.50
33	7	2024-09-02 14:47:00+06	65.00
31	7	2024-08-27 08:06:00+06	74.00
78	7	2024-08-24 13:27:00+06	69.50
49	7	2024-08-23 16:54:00+06	87.50
52	7	2024-09-05 08:23:00+06	85.00
5	7	2024-09-06 12:41:00+06	55.50
22	7	2024-09-05 17:24:00+06	73.50
43	7	2024-08-23 13:48:00+06	68.50
80	7	2024-08-31 13:37:00+06	79.50
82	7	2024-08-28 11:12:00+06	100.00
20	7	2024-09-04 12:39:00+06	76.00
28	7	2024-09-05 15:28:00+06	82.00
47	7	2024-08-29 16:24:00+06	72.00
44	7	2024-09-04 12:13:00+06	87.00
84	7	2024-09-05 10:07:00+06	72.00
8	7	2024-09-01 08:44:00+06	59.00
7	8	2024-08-28 17:53:00+06	48.00
60	8	2024-09-08 10:22:00+06	71.50
11	8	2024-09-04 14:41:00+06	82.50
81	8	2024-08-23 08:22:00+06	91.00
38	8	2024-08-30 14:10:00+06	85.50
116	8	2024-09-04 17:27:00+06	71.00
75	8	2024-09-03 16:58:00+06	94.50
2	8	2024-08-31 10:37:00+06	86.00
57	8	2024-09-01 17:59:00+06	63.50
13	8	2024-09-04 10:45:00+06	84.50
51	8	2024-09-08 16:14:00+06	65.50
118	8	2024-09-01 11:21:00+06	100.00
18	8	2024-08-26 10:19:00+06	61.50
46	8	2024-09-02 14:52:00+06	85.50
17	8	2024-08-24 12:55:00+06	90.00
42	8	2024-08-30 14:41:00+06	65.50
24	8	2024-08-28 13:53:00+06	88.00
34	8	2024-09-02 16:10:00+06	81.00
36	8	2024-09-02 14:49:00+06	85.00
83	8	2024-09-08 08:31:00+06	71.00
25	9	2024-09-07 10:25:00+06	71.50
109	10	2024-09-08 10:50:00+06	82.00
29	10	2024-08-28 09:58:00+06	71.50
114	10	2024-08-28 11:52:00+06	77.50
32	10	2024-09-06 10:22:00+06	74.00
117	10	2024-08-25 16:07:00+06	85.50
119	10	2024-08-31 16:52:00+06	100.00
111	10	2024-08-29 13:36:00+06	100.00
120	10	2024-09-03 10:46:00+06	69.50
110	10	2024-08-29 09:55:00+06	76.00
26	10	2024-09-01 13:52:00+06	100.00
112	10	2024-08-25 15:18:00+06	93.00
35	10	2024-09-02 17:39:00+06	85.00
113	10	2024-09-01 16:31:00+06	56.00
27	10	2024-08-31 16:51:00+06	100.00
30	10	2024-08-27 09:37:00+06	59.50
41	10	2024-08-30 08:21:00+06	100.00
39	10	2024-08-25 09:08:00+06	72.50
115	10	2024-08-25 12:13:00+06	57.50
48	10	2024-09-06 16:21:00+06	81.50
45	10	2024-09-04 15:14:00+06	91.00
40	10	2024-08-27 16:42:00+06	58.00
33	10	2024-09-02 08:36:00+06	64.00
31	10	2024-08-27 14:21:00+06	73.00
43	10	2024-08-23 17:16:00+06	48.50
47	10	2024-08-29 17:02:00+06	55.50
44	11	2024-09-04 14:56:00+06	99.00
38	11	2024-08-30 16:48:00+06	99.50
116	11	2024-09-04 08:44:00+06	88.50
118	11	2024-09-01 15:59:00+06	100.00
46	11	2024-09-02 15:35:00+06	89.00
42	11	2024-08-30 11:11:00+06	44.50
34	11	2024-09-02 12:45:00+06	100.00
36	11	2024-09-02 12:28:00+06	54.00
25	11	2024-09-07 14:53:00+06	61.50
108	12	2024-09-07 09:58:00+06	89.00
62	12	2024-09-05 11:16:00+06	51.00
73	12	2024-09-07 10:19:00+06	83.00
56	12	2024-08-29 10:08:00+06	100.00
55	12	2024-09-06 09:00:00+06	56.00
102	12	2024-09-05 17:54:00+06	94.50
58	12	2024-08-26 14:35:00+06	98.00
63	12	2024-09-04 16:08:00+06	89.50
74	12	2024-08-26 13:39:00+06	88.50
71	12	2024-09-07 08:00:00+06	76.00
107	12	2024-08-26 15:07:00+06	41.00
99	12	2024-08-24 17:32:00+06	78.00
61	12	2024-08-29 15:58:00+06	56.00
76	12	2024-09-04 13:43:00+06	99.50
64	12	2024-09-05 17:33:00+06	77.50
50	12	2024-08-31 16:08:00+06	60.50
97	12	2024-09-04 11:23:00+06	56.00
59	12	2024-09-01 15:36:00+06	74.50
100	12	2024-09-01 12:22:00+06	74.00
69	12	2024-08-26 17:40:00+06	72.50
77	12	2024-08-24 09:40:00+06	92.00
54	12	2024-08-30 17:12:00+06	79.00
79	12	2024-09-04 10:37:00+06	60.50
53	12	2024-08-23 13:47:00+06	100.00
66	12	2024-09-04 14:23:00+06	55.00
78	12	2024-08-24 13:01:00+06	39.00
49	12	2024-08-23 10:38:00+06	59.50
52	12	2024-09-05 08:34:00+06	84.00
80	12	2024-08-31 12:54:00+06	74.50
82	12	2024-08-28 11:38:00+06	68.00
105	13	2024-09-05 10:31:00+06	87.50
104	13	2024-09-01 08:25:00+06	90.50
84	13	2024-09-05 16:42:00+06	80.00
60	13	2024-09-08 12:42:00+06	77.00
103	13	2024-08-24 17:11:00+06	67.00
106	13	2024-09-01 17:57:00+06	61.50
81	13	2024-08-23 08:05:00+06	67.50
75	13	2024-09-03 14:39:00+06	76.00
57	13	2024-09-01 08:04:00+06	72.00
101	13	2024-08-27 08:47:00+06	75.00
70	13	2024-08-24 09:24:00+06	78.50
51	13	2024-09-08 14:40:00+06	63.00
65	13	2024-09-06 09:25:00+06	73.50
67	13	2024-09-01 09:05:00+06	48.50
83	13	2024-09-08 11:19:00+06	63.50
108	14	2024-09-07 15:50:00+06	68.50
62	14	2024-09-05 12:30:00+06	76.50
91	14	2024-08-25 13:18:00+06	84.00
102	14	2024-09-05 14:21:00+06	87.50
63	14	2024-09-04 16:30:00+06	90.00
71	14	2024-09-07 13:11:00+06	43.50
107	14	2024-08-26 11:04:00+06	78.00
99	14	2024-08-24 09:39:00+06	86.50
95	14	2024-08-26 15:34:00+06	65.00
61	14	2024-08-29 11:47:00+06	56.50
64	14	2024-09-05 11:38:00+06	62.50
86	14	2024-08-29 12:45:00+06	86.00
93	14	2024-09-04 14:29:00+06	85.00
100	14	2024-09-01 14:32:00+06	53.50
69	14	2024-08-26 08:20:00+06	89.50
68	14	2024-08-25 10:22:00+06	63.00
66	14	2024-09-04 13:48:00+06	67.50
90	14	2024-08-28 09:28:00+06	83.50
98	14	2024-08-30 11:15:00+06	66.50
105	14	2024-09-05 12:02:00+06	67.50
104	15	2024-09-01 11:31:00+06	77.00
94	15	2024-09-08 08:15:00+06	68.50
85	15	2024-09-02 09:21:00+06	100.00
103	15	2024-08-24 08:57:00+06	67.50
106	15	2024-09-01 12:50:00+06	32.00
92	15	2024-09-02 14:10:00+06	79.00
87	15	2024-08-25 16:29:00+06	100.00
101	15	2024-08-27 16:33:00+06	99.00
70	15	2024-08-24 14:37:00+06	89.00
65	15	2024-09-06 12:33:00+06	56.00
88	15	2024-09-04 09:34:00+06	61.50
96	15	2024-09-07 12:50:00+06	88.50
67	15	2024-09-01 17:25:00+06	50.00
89	15	2024-08-24 13:40:00+06	76.50
73	16	2024-09-07 17:35:00+06	66.00
56	16	2024-08-29 14:29:00+06	70.00
55	16	2024-09-06 15:02:00+06	85.00
58	16	2024-08-26 12:44:00+06	86.50
74	16	2024-08-26 15:15:00+06	100.00
76	16	2024-09-04 11:57:00+06	79.50
50	16	2024-08-31 16:24:00+06	85.50
59	16	2024-09-01 13:35:00+06	66.50
77	16	2024-08-24 13:05:00+06	45.00
54	16	2024-08-30 13:35:00+06	52.00
79	16	2024-09-04 16:25:00+06	63.00
53	16	2024-08-23 09:56:00+06	93.00
78	16	2024-08-24 13:17:00+06	59.50
49	16	2024-08-23 11:46:00+06	62.50
80	16	2024-08-31 08:43:00+06	84.50
82	16	2024-08-28 08:26:00+06	63.00
84	16	2024-09-05 13:49:00+06	84.00
60	16	2024-09-08 13:05:00+06	70.00
81	16	2024-08-23 17:37:00+06	82.00
57	16	2024-09-01 08:23:00+06	65.00
51	16	2024-09-08 16:58:00+06	47.00
83	16	2024-09-08 17:55:00+06	48.50
29	17	2024-08-28 10:14:00+06	90.50
32	17	2024-09-06 10:59:00+06	58.50
16	17	2024-09-08 12:46:00+06	54.00
108	17	2024-09-07 08:06:00+06	68.00
21	17	2024-08-30 15:12:00+06	100.00
3	17	2024-09-01 14:43:00+06	59.50
62	17	2024-09-05 16:11:00+06	77.50
73	17	2024-09-07 11:06:00+06	85.00
91	17	2024-08-25 12:18:00+06	45.50
9	17	2024-09-01 15:46:00+06	72.50
56	17	2024-08-29 17:40:00+06	70.00
55	17	2024-09-06 15:09:00+06	61.50
26	17	2024-09-01 08:07:00+06	86.00
15	17	2024-09-01 17:19:00+06	54.00
35	17	2024-09-02 08:32:00+06	81.00
23	17	2024-08-28 14:42:00+06	32.50
1	17	2024-09-05 15:13:00+06	43.00
102	17	2024-09-05 10:38:00+06	79.50
58	17	2024-08-26 14:02:00+06	84.50
74	17	2024-08-26 08:46:00+06	100.00
27	17	2024-08-31 08:26:00+06	79.00
71	17	2024-09-07 16:38:00+06	71.50
107	17	2024-08-26 13:25:00+06	44.50
99	17	2024-08-24 15:23:00+06	87.00
95	17	2024-08-26 16:25:00+06	85.50
37	17	2024-08-25 09:23:00+06	74.00
30	17	2024-08-27 09:48:00+06	46.50
61	17	2024-08-29 10:34:00+06	75.50
76	17	2024-09-04 09:06:00+06	70.50
64	17	2024-09-05 15:29:00+06	83.50
19	18	2024-09-01 16:07:00+06	89.00
50	18	2024-08-31 13:55:00+06	63.00
4	18	2024-08-24 13:39:00+06	89.00
97	18	2024-09-04 17:49:00+06	47.50
59	18	2024-09-01 10:18:00+06	68.50
86	18	2024-08-29 09:11:00+06	58.00
39	18	2024-08-25 11:27:00+06	58.50
93	18	2024-09-04 17:02:00+06	36.50
100	18	2024-09-01 17:11:00+06	49.00
69	18	2024-08-26 12:38:00+06	43.50
77	18	2024-08-24 17:57:00+06	69.50
68	18	2024-08-25 13:00:00+06	66.00
14	18	2024-08-23 17:49:00+06	64.50
54	18	2024-08-30 12:41:00+06	50.50
12	18	2024-08-28 16:03:00+06	82.00
79	18	2024-09-04 12:46:00+06	91.00
48	18	2024-09-06 17:36:00+06	42.00
53	18	2024-08-23 17:34:00+06	84.00
6	18	2024-09-08 17:24:00+06	66.00
45	18	2024-09-04 09:01:00+06	87.00
40	18	2024-08-27 12:53:00+06	25.00
33	18	2024-09-02 12:43:00+06	56.00
66	18	2024-09-04 10:37:00+06	48.00
90	18	2024-08-28 16:22:00+06	60.50
31	18	2024-08-27 16:54:00+06	76.50
78	18	2024-08-24 11:36:00+06	56.50
49	18	2024-08-23 09:32:00+06	78.50
52	18	2024-09-05 09:43:00+06	74.00
5	18	2024-09-06 09:00:00+06	62.50
43	18	2024-08-23 14:06:00+06	73.50
80	19	2024-08-31 11:33:00+06	71.00
82	19	2024-08-28 08:58:00+06	100.00
105	19	2024-09-05 17:48:00+06	84.00
104	19	2024-09-01 11:42:00+06	73.00
20	19	2024-09-04 13:46:00+06	73.50
28	19	2024-09-05 13:32:00+06	57.00
47	19	2024-08-29 16:40:00+06	52.00
44	19	2024-09-04 08:28:00+06	96.50
94	19	2024-09-08 08:52:00+06	76.00
85	19	2024-09-02 15:01:00+06	81.00
84	19	2024-09-05 17:32:00+06	57.50
7	19	2024-08-28 09:01:00+06	51.00
60	19	2024-09-08 12:19:00+06	28.00
11	19	2024-09-04 09:03:00+06	90.50
103	19	2024-08-24 10:00:00+06	46.00
106	19	2024-09-01 15:04:00+06	69.50
38	19	2024-08-30 08:46:00+06	59.00
92	19	2024-09-02 15:45:00+06	65.50
87	19	2024-08-25 17:51:00+06	97.00
75	19	2024-09-03 11:23:00+06	86.00
2	19	2024-08-31 08:53:00+06	87.00
72	19	2024-08-23 15:10:00+06	58.00
101	19	2024-08-27 13:56:00+06	69.50
13	19	2024-09-04 11:43:00+06	75.00
51	19	2024-09-08 15:34:00+06	53.00
10	19	2024-08-28 17:23:00+06	86.50
18	19	2024-08-26 09:47:00+06	73.00
65	19	2024-09-06 12:39:00+06	49.00
46	19	2024-09-02 14:59:00+06	67.50
88	19	2024-09-04 09:39:00+06	46.50
17	20	2024-08-24 14:28:00+06	100.00
42	20	2024-08-30 08:37:00+06	58.00
34	20	2024-09-02 09:11:00+06	90.50
96	20	2024-09-07 12:00:00+06	85.50
67	20	2024-09-01 10:38:00+06	88.50
89	20	2024-08-24 16:48:00+06	75.50
36	20	2024-09-02 10:01:00+06	64.00
83	20	2024-09-08 09:46:00+06	54.50
25	20	2024-09-07 12:17:00+06	86.00
108	21	2024-09-07 16:53:00+06	85.00
62	21	2024-09-05 15:33:00+06	74.00
91	21	2024-08-25 13:55:00+06	52.50
102	21	2024-09-05 16:14:00+06	84.50
71	21	2024-09-07 13:52:00+06	47.00
107	21	2024-08-26 17:18:00+06	42.50
99	21	2024-08-24 14:43:00+06	90.00
95	21	2024-08-26 17:49:00+06	47.50
61	21	2024-08-29 13:57:00+06	62.50
64	21	2024-09-05 11:43:00+06	57.50
97	21	2024-09-04 13:44:00+06	54.00
86	21	2024-08-29 13:35:00+06	100.00
93	21	2024-09-04 09:15:00+06	49.00
100	21	2024-09-01 12:15:00+06	67.50
69	21	2024-08-26 12:16:00+06	80.00
68	21	2024-08-25 15:11:00+06	75.00
66	21	2024-09-04 16:05:00+06	53.00
98	21	2024-08-30 11:50:00+06	71.50
105	21	2024-09-05 10:55:00+06	100.00
104	21	2024-09-01 17:54:00+06	79.50
94	22	2024-09-08 11:11:00+06	67.50
85	22	2024-09-02 13:08:00+06	54.50
103	22	2024-08-24 14:13:00+06	72.00
106	22	2024-09-01 12:27:00+06	33.50
92	22	2024-09-02 17:20:00+06	27.50
87	22	2024-08-25 11:51:00+06	90.00
72	22	2024-08-23 08:26:00+06	30.50
101	22	2024-08-27 12:44:00+06	73.50
70	22	2024-08-24 12:58:00+06	61.50
65	22	2024-09-06 15:54:00+06	77.00
88	22	2024-09-04 17:17:00+06	41.00
96	22	2024-09-07 12:17:00+06	58.50
67	22	2024-09-01 17:50:00+06	71.50
89	22	2024-08-24 15:43:00+06	58.00
109	23	2024-09-08 08:03:00+06	90.00
114	23	2024-08-28 10:42:00+06	96.00
117	23	2024-08-25 16:35:00+06	74.50
119	23	2024-08-31 13:30:00+06	86.50
111	23	2024-08-29 14:18:00+06	76.00
120	23	2024-09-03 13:39:00+06	70.50
110	23	2024-08-29 12:45:00+06	72.50
112	23	2024-08-25 10:48:00+06	76.00
113	23	2024-09-01 08:20:00+06	44.00
37	23	2024-08-25 08:01:00+06	60.50
41	23	2024-08-30 09:56:00+06	100.00
39	23	2024-08-25 17:22:00+06	48.00
115	23	2024-08-25 11:01:00+06	88.00
48	23	2024-09-06 14:52:00+06	69.00
45	23	2024-09-04 14:26:00+06	67.00
40	23	2024-08-27 17:01:00+06	50.00
43	23	2024-08-23 12:40:00+06	56.00
44	23	2024-09-04 12:54:00+06	100.00
38	23	2024-08-30 11:02:00+06	90.50
118	23	2024-09-01 09:08:00+06	97.50
46	23	2024-09-02 10:11:00+06	100.00
42	23	2024-08-30 13:42:00+06	43.50
19	24	2025-01-15 08:30:00+06	63.00
13	24	2025-01-17 08:34:00+06	74.50
9	24	2025-01-21 17:27:00+06	73.00
5	24	2025-01-25 17:55:00+06	67.00
32	24	2025-01-15 16:19:00+06	73.00
119	24	2025-01-22 10:35:00+06	69.00
117	24	2025-01-25 16:34:00+06	54.00
27	24	2025-01-19 12:22:00+06	86.50
12	24	2025-01-26 15:12:00+06	58.00
110	24	2025-01-12 11:24:00+06	67.50
26	24	2025-01-10 09:38:00+06	100.00
22	24	2025-01-22 14:17:00+06	65.50
6	24	2025-01-17 11:32:00+06	66.50
35	24	2025-01-16 09:34:00+06	61.50
30	24	2025-01-14 11:41:00+06	63.50
3	24	2025-01-22 09:28:00+06	48.00
14	24	2025-01-18 09:20:00+06	73.00
88	24	2025-01-23 12:28:00+06	59.00
11	24	2025-01-12 16:11:00+06	76.50
20	24	2025-01-19 17:38:00+06	89.50
21	24	2025-01-23 14:45:00+06	79.00
17	24	2025-01-21 17:29:00+06	69.00
111	24	2025-01-18 16:16:00+06	100.00
24	24	2025-01-26 13:57:00+06	81.50
89	24	2025-01-26 15:24:00+06	71.00
1	24	2025-01-17 11:25:00+06	62.50
96	24	2025-01-16 08:33:00+06	79.50
28	24	2025-01-11 15:27:00+06	27.50
113	24	2025-01-24 17:27:00+06	53.00
112	24	2025-01-15 12:34:00+06	61.50
4	25	2025-01-17 14:14:00+06	89.50
23	25	2025-01-16 11:09:00+06	55.50
18	25	2025-01-12 14:24:00+06	65.50
10	25	2025-01-10 12:10:00+06	59.00
85	25	2025-01-22 08:16:00+06	53.50
86	25	2025-01-14 13:37:00+06	85.00
95	25	2025-01-17 09:32:00+06	78.50
118	25	2025-01-10 08:49:00+06	83.50
19	26	2025-01-15 16:31:00+06	70.50
13	26	2025-01-17 12:22:00+06	33.00
9	26	2025-01-21 09:45:00+06	58.00
12	26	2025-01-26 13:35:00+06	65.50
22	26	2025-01-22 09:50:00+06	85.00
6	26	2025-01-17 15:57:00+06	59.50
14	26	2025-01-18 15:00:00+06	65.50
11	26	2025-01-12 10:23:00+06	100.00
20	26	2025-01-19 15:56:00+06	79.00
21	26	2025-01-23 12:44:00+06	73.50
17	26	2025-01-21 15:49:00+06	59.00
2	26	2025-01-16 11:02:00+06	61.50
1	26	2025-01-17 08:50:00+06	62.50
4	26	2025-01-17 10:28:00+06	50.00
23	26	2025-01-16 16:02:00+06	60.50
18	26	2025-01-12 16:45:00+06	72.50
10	26	2025-01-10 11:16:00+06	53.00
16	26	2025-01-24 16:47:00+06	68.00
49	27	2025-01-16 09:49:00+06	82.00
44	27	2025-01-17 08:15:00+06	100.00
80	27	2025-01-18 09:57:00+06	59.00
53	27	2025-01-17 08:00:00+06	80.00
19	27	2025-01-15 08:28:00+06	86.50
13	27	2025-01-17 16:54:00+06	68.00
5	27	2025-01-25 17:42:00+06	61.00
32	27	2025-01-15 14:16:00+06	49.50
119	27	2025-01-22 14:34:00+06	100.00
75	27	2025-01-10 09:06:00+06	67.00
57	27	2025-01-25 12:43:00+06	82.50
117	27	2025-01-25 11:37:00+06	47.00
48	27	2025-01-24 12:46:00+06	58.50
78	27	2025-01-24 15:18:00+06	68.00
45	27	2025-01-21 11:26:00+06	64.00
27	27	2025-01-19 12:00:00+06	79.50
52	27	2025-01-26 13:55:00+06	46.00
33	27	2025-01-19 13:07:00+06	40.00
116	27	2025-01-16 11:37:00+06	53.50
115	27	2025-01-26 09:26:00+06	42.50
12	27	2025-01-26 16:54:00+06	81.50
110	27	2025-01-12 16:37:00+06	82.00
26	27	2025-01-10 10:11:00+06	94.00
60	27	2025-01-13 16:42:00+06	43.50
22	27	2025-01-22 15:10:00+06	87.50
82	28	2025-01-17 16:18:00+06	76.50
6	28	2025-01-17 09:25:00+06	48.00
73	28	2025-01-23 16:26:00+06	89.00
35	28	2025-01-16 08:05:00+06	64.00
50	28	2025-01-13 11:51:00+06	80.50
59	28	2025-01-17 14:01:00+06	66.00
30	28	2025-01-14 15:51:00+06	54.50
43	28	2025-01-26 14:45:00+06	42.50
3	28	2025-01-22 08:22:00+06	93.50
14	28	2025-01-18 17:24:00+06	78.00
15	28	2025-01-13 17:11:00+06	64.50
74	28	2025-01-10 13:56:00+06	56.50
54	28	2025-01-10 12:06:00+06	73.00
38	28	2025-01-22 13:48:00+06	68.50
84	28	2025-01-15 09:12:00+06	85.00
11	28	2025-01-12 08:58:00+06	99.00
20	28	2025-01-19 09:09:00+06	70.50
21	28	2025-01-23 13:15:00+06	50.50
17	28	2025-01-21 17:12:00+06	88.50
37	28	2025-01-16 17:30:00+06	50.00
111	28	2025-01-18 09:57:00+06	56.50
24	28	2025-01-26 10:58:00+06	83.50
47	28	2025-01-12 15:33:00+06	45.00
56	28	2025-01-25 11:51:00+06	78.50
2	28	2025-01-16 10:45:00+06	78.00
34	29	2025-01-23 17:57:00+06	100.00
46	29	2025-01-15 15:39:00+06	89.00
1	29	2025-01-17 14:22:00+06	72.00
76	29	2025-01-20 08:02:00+06	82.50
83	29	2025-01-23 11:50:00+06	27.50
28	29	2025-01-11 14:44:00+06	36.50
112	29	2025-01-15 11:20:00+06	81.50
4	29	2025-01-17 08:10:00+06	77.00
114	29	2025-01-25 16:46:00+06	88.00
23	29	2025-01-16 09:02:00+06	46.00
81	29	2025-01-17 08:13:00+06	100.00
58	29	2025-01-26 17:21:00+06	68.00
118	29	2025-01-10 10:40:00+06	73.00
41	29	2025-01-17 16:30:00+06	79.00
40	29	2025-01-10 10:07:00+06	63.50
29	29	2025-01-25 13:24:00+06	71.50
16	29	2025-01-24 16:34:00+06	54.50
25	29	2025-01-18 08:56:00+06	67.00
44	30	2025-01-17 09:17:00+06	84.50
119	30	2025-01-22 09:20:00+06	86.50
117	30	2025-01-25 16:28:00+06	94.50
48	30	2025-01-24 13:36:00+06	73.00
45	30	2025-01-21 10:21:00+06	45.50
27	30	2025-01-19 16:24:00+06	80.50
33	30	2025-01-19 16:10:00+06	26.00
116	30	2025-01-16 08:18:00+06	92.00
115	30	2025-01-26 15:54:00+06	95.50
120	30	2025-01-14 17:10:00+06	65.50
110	30	2025-01-12 16:17:00+06	69.00
26	30	2025-01-10 09:54:00+06	63.00
35	30	2025-01-16 17:19:00+06	66.50
30	30	2025-01-14 13:52:00+06	82.50
38	30	2025-01-22 12:09:00+06	91.50
111	30	2025-01-18 09:38:00+06	94.50
47	30	2025-01-12 12:52:00+06	54.00
39	30	2025-01-24 12:31:00+06	84.50
34	30	2025-01-23 08:05:00+06	81.50
46	30	2025-01-15 12:17:00+06	78.50
113	30	2025-01-24 12:48:00+06	74.50
112	30	2025-01-15 11:44:00+06	84.50
114	30	2025-01-25 11:24:00+06	66.50
118	30	2025-01-10 08:49:00+06	78.00
41	30	2025-01-17 15:35:00+06	75.50
40	30	2025-01-10 14:33:00+06	81.00
29	30	2025-01-25 11:29:00+06	77.00
25	30	2025-01-18 10:05:00+06	73.50
49	31	2025-01-16 16:24:00+06	58.50
66	31	2025-01-13 09:02:00+06	91.50
80	31	2025-01-18 13:38:00+06	54.50
53	31	2025-01-17 08:48:00+06	90.00
108	31	2025-01-22 09:31:00+06	82.50
75	31	2025-01-10 08:50:00+06	87.00
55	31	2025-01-19 13:42:00+06	41.00
57	31	2025-01-25 12:58:00+06	65.50
104	31	2025-01-13 16:34:00+06	84.50
52	31	2025-01-26 14:38:00+06	68.00
77	31	2025-01-14 09:25:00+06	64.00
60	31	2025-01-13 09:56:00+06	83.50
51	31	2025-01-11 09:33:00+06	67.50
102	31	2025-01-25 14:10:00+06	66.00
82	31	2025-01-17 13:52:00+06	78.50
106	31	2025-01-16 12:49:00+06	64.50
73	31	2025-01-23 10:07:00+06	100.00
103	31	2025-01-13 15:20:00+06	57.50
50	31	2025-01-13 17:20:00+06	79.00
59	31	2025-01-17 12:03:00+06	55.00
65	32	2025-01-21 15:43:00+06	100.00
74	32	2025-01-10 16:06:00+06	84.50
54	32	2025-01-10 16:55:00+06	100.00
84	32	2025-01-15 17:52:00+06	98.00
61	32	2025-01-17 16:11:00+06	45.50
62	32	2025-01-26 13:09:00+06	52.50
56	32	2025-01-25 17:26:00+06	85.00
70	32	2025-01-13 12:47:00+06	58.00
76	32	2025-01-20 15:20:00+06	92.50
97	32	2025-01-23 08:35:00+06	47.00
99	32	2025-01-17 17:07:00+06	84.50
63	32	2025-01-26 15:29:00+06	68.50
101	32	2025-01-22 16:29:00+06	100.00
71	32	2025-01-12 09:53:00+06	87.50
64	32	2025-01-16 15:53:00+06	86.00
81	32	2025-01-17 14:47:00+06	89.50
58	32	2025-01-26 11:58:00+06	93.00
66	33	2025-01-13 12:54:00+06	50.50
108	33	2025-01-22 11:06:00+06	45.00
104	33	2025-01-13 11:38:00+06	72.50
92	33	2025-01-10 12:04:00+06	73.50
102	33	2025-01-25 17:59:00+06	82.00
90	33	2025-01-23 14:05:00+06	51.50
87	33	2025-01-13 10:37:00+06	89.50
94	33	2025-01-22 14:04:00+06	92.50
65	33	2025-01-21 12:22:00+06	68.00
98	33	2025-01-22 08:46:00+06	43.00
88	33	2025-01-23 08:04:00+06	70.50
61	33	2025-01-17 17:29:00+06	59.50
62	33	2025-01-26 13:38:00+06	81.50
105	33	2025-01-22 09:16:00+06	100.00
89	33	2025-01-26 09:47:00+06	69.50
70	33	2025-01-13 17:20:00+06	38.50
99	33	2025-01-17 10:41:00+06	85.50
63	33	2025-01-26 17:48:00+06	70.00
96	33	2025-01-16 10:00:00+06	77.50
101	33	2025-01-22 14:35:00+06	100.00
91	33	2025-01-17 13:46:00+06	66.00
64	33	2025-01-16 09:41:00+06	46.00
107	33	2025-01-10 11:09:00+06	63.00
93	33	2025-01-16 13:50:00+06	83.00
67	33	2025-01-21 12:07:00+06	86.00
85	34	2025-01-22 09:38:00+06	72.50
86	34	2025-01-14 14:16:00+06	82.00
95	34	2025-01-17 09:10:00+06	89.50
68	34	2025-01-26 13:03:00+06	69.00
49	35	2025-01-16 10:21:00+06	66.00
80	35	2025-01-18 16:14:00+06	71.00
53	35	2025-01-17 16:36:00+06	98.00
79	35	2025-01-15 08:08:00+06	60.00
55	35	2025-01-19 14:14:00+06	68.00
78	35	2025-01-24 08:53:00+06	92.50
60	35	2025-01-13 16:21:00+06	50.00
82	35	2025-01-17 13:49:00+06	97.50
73	35	2025-01-23 14:23:00+06	65.50
50	35	2025-01-13 09:20:00+06	78.50
59	35	2025-01-17 14:10:00+06	69.50
74	35	2025-01-10 13:42:00+06	100.00
54	35	2025-01-10 08:02:00+06	96.50
84	35	2025-01-15 12:16:00+06	82.00
56	35	2025-01-25 15:33:00+06	57.50
76	35	2025-01-20 12:51:00+06	89.50
49	36	2025-01-16 14:58:00+06	63.50
44	36	2025-01-17 14:57:00+06	100.00
80	36	2025-01-18 08:05:00+06	45.50
53	36	2025-01-17 12:41:00+06	75.50
108	36	2025-01-22 08:36:00+06	93.00
19	36	2025-01-15 16:25:00+06	69.50
13	36	2025-01-17 13:34:00+06	47.50
9	36	2025-01-21 14:47:00+06	78.50
5	36	2025-01-25 16:26:00+06	52.50
32	36	2025-01-15 10:41:00+06	78.50
79	36	2025-01-15 14:47:00+06	52.00
72	36	2025-01-23 16:23:00+06	67.50
75	36	2025-01-10 15:54:00+06	94.50
55	36	2025-01-19 10:40:00+06	47.00
78	36	2025-01-24 15:45:00+06	46.00
104	36	2025-01-13 13:40:00+06	78.00
45	36	2025-01-21 14:16:00+06	38.50
27	36	2025-01-19 09:23:00+06	94.00
52	36	2025-01-26 13:15:00+06	90.50
77	36	2025-01-14 09:46:00+06	46.50
33	37	2025-01-19 15:30:00+06	50.50
12	37	2025-01-26 11:42:00+06	79.00
26	37	2025-01-10 16:38:00+06	67.00
92	37	2025-01-10 17:58:00+06	42.50
51	37	2025-01-11 08:15:00+06	35.50
102	37	2025-01-25 15:03:00+06	89.00
82	37	2025-01-17 16:25:00+06	78.50
106	37	2025-01-16 11:44:00+06	57.50
90	37	2025-01-23 15:04:00+06	75.50
87	37	2025-01-13 10:08:00+06	80.50
6	37	2025-01-17 09:38:00+06	70.50
73	37	2025-01-23 14:12:00+06	99.50
35	37	2025-01-16 10:27:00+06	51.00
50	37	2025-01-13 08:49:00+06	78.00
59	37	2025-01-17 10:29:00+06	79.50
43	37	2025-01-26 08:29:00+06	78.00
94	37	2025-01-22 08:10:00+06	82.00
3	37	2025-01-22 10:47:00+06	56.50
14	37	2025-01-18 08:50:00+06	54.50
15	37	2025-01-13 13:34:00+06	51.00
54	38	2025-01-10 15:03:00+06	88.00
38	38	2025-01-22 11:02:00+06	61.00
84	38	2025-01-15 10:10:00+06	79.50
11	38	2025-01-12 16:37:00+06	74.50
61	38	2025-01-17 15:13:00+06	63.00
62	38	2025-01-26 09:17:00+06	63.00
20	38	2025-01-19 13:52:00+06	63.00
21	38	2025-01-23 13:23:00+06	88.00
17	38	2025-01-21 10:56:00+06	100.00
37	38	2025-01-16 17:05:00+06	90.00
47	38	2025-01-12 08:25:00+06	62.50
39	38	2025-01-24 12:10:00+06	45.00
89	38	2025-01-26 10:56:00+06	71.00
56	38	2025-01-25 17:52:00+06	74.50
2	38	2025-01-16 09:53:00+06	100.00
46	38	2025-01-15 13:01:00+06	100.00
76	38	2025-01-20 12:22:00+06	76.50
83	38	2025-01-23 15:59:00+06	60.50
99	38	2025-01-17 15:04:00+06	81.00
96	38	2025-01-16 08:52:00+06	75.50
28	39	2025-01-11 16:26:00+06	57.50
71	39	2025-01-12 13:58:00+06	64.00
4	39	2025-01-17 15:28:00+06	89.50
64	39	2025-01-16 14:11:00+06	69.00
18	39	2025-01-12 17:16:00+06	69.50
67	39	2025-01-21 16:35:00+06	57.50
10	39	2025-01-10 16:33:00+06	72.50
85	39	2025-01-22 17:40:00+06	88.50
86	39	2025-01-14 11:43:00+06	56.50
58	39	2025-01-26 08:27:00+06	86.50
95	39	2025-01-17 17:13:00+06	61.50
68	39	2025-01-26 09:37:00+06	74.00
29	39	2025-01-25 11:00:00+06	63.50
16	39	2025-01-24 11:42:00+06	85.50
25	39	2025-01-18 12:57:00+06	62.00
66	40	2025-01-13 08:47:00+06	65.00
108	40	2025-01-22 17:12:00+06	65.00
102	40	2025-01-25 13:26:00+06	67.00
87	40	2025-01-13 10:31:00+06	88.00
103	40	2025-01-13 16:43:00+06	78.50
94	40	2025-01-22 11:24:00+06	97.50
65	40	2025-01-21 08:37:00+06	75.00
98	40	2025-01-22 13:14:00+06	34.00
61	40	2025-01-17 12:16:00+06	63.00
62	40	2025-01-26 16:34:00+06	48.50
105	40	2025-01-22 14:11:00+06	76.00
89	40	2025-01-26 15:46:00+06	75.50
97	40	2025-01-23 10:23:00+06	37.50
99	40	2025-01-17 14:56:00+06	62.50
96	40	2025-01-16 17:20:00+06	51.50
101	40	2025-01-22 14:46:00+06	100.00
91	40	2025-01-17 11:43:00+06	51.00
64	40	2025-01-16 10:31:00+06	60.00
85	40	2025-01-22 09:35:00+06	78.50
68	40	2025-01-26 10:29:00+06	76.50
44	41	2025-01-17 11:22:00+06	92.00
117	41	2025-01-25 10:22:00+06	75.50
48	41	2025-01-24 16:52:00+06	81.50
115	41	2025-01-26 10:27:00+06	95.50
120	41	2025-01-14 13:30:00+06	73.50
110	41	2025-01-12 11:28:00+06	45.50
43	41	2025-01-26 15:47:00+06	84.50
38	41	2025-01-22 13:34:00+06	60.50
37	41	2025-01-16 14:56:00+06	62.50
111	41	2025-01-18 14:21:00+06	74.00
46	41	2025-01-15 10:02:00+06	73.50
112	41	2025-01-15 14:36:00+06	80.00
114	41	2025-01-25 17:22:00+06	63.00
118	41	2025-01-10 17:40:00+06	65.00
40	41	2025-01-10 11:02:00+06	52.50
149	42	2025-09-02 15:36:00+06	85.00
145	42	2025-08-22 16:03:00+06	64.50
211	42	2025-08-24 15:41:00+06	55.50
128	42	2025-08-23 10:02:00+06	56.50
143	42	2025-08-26 11:54:00+06	56.00
148	42	2025-08-29 12:12:00+06	89.50
137	42	2025-09-04 09:17:00+06	79.50
121	42	2025-08-29 10:59:00+06	54.00
141	42	2025-09-02 11:55:00+06	67.50
146	42	2025-09-05 08:44:00+06	96.00
156	42	2025-08-25 17:22:00+06	95.00
206	42	2025-08-29 09:15:00+06	73.00
230	42	2025-08-27 11:59:00+06	52.50
138	42	2025-08-22 17:50:00+06	89.50
209	42	2025-09-05 14:19:00+06	78.50
234	42	2025-08-23 15:45:00+06	59.50
212	42	2025-08-31 10:50:00+06	39.50
207	42	2025-09-01 15:36:00+06	72.50
120	42	2025-09-02 16:42:00+06	47.50
216	42	2025-09-04 08:06:00+06	48.00
238	42	2025-08-26 08:04:00+06	62.00
151	42	2025-08-22 11:56:00+06	37.50
235	42	2025-08-22 08:05:00+06	82.50
125	42	2025-09-01 14:15:00+06	81.50
132	42	2025-08-30 08:55:00+06	66.50
129	43	2025-08-28 14:08:00+06	80.50
91	43	2025-09-05 16:56:00+06	54.00
142	43	2025-09-02 15:42:00+06	74.50
152	43	2025-08-29 11:28:00+06	28.00
231	43	2025-08-31 09:34:00+06	93.00
130	43	2025-09-05 08:29:00+06	61.50
33	43	2025-08-24 17:15:00+06	48.50
25	43	2025-09-03 15:16:00+06	69.00
139	43	2025-08-29 11:36:00+06	78.50
208	43	2025-09-05 11:20:00+06	47.00
154	43	2025-09-01 12:31:00+06	70.00
150	43	2025-09-07 11:19:00+06	82.50
215	43	2025-08-23 17:34:00+06	100.00
123	43	2025-08-30 10:57:00+06	72.50
210	43	2025-09-01 14:43:00+06	81.50
239	43	2025-08-27 12:52:00+06	76.00
144	43	2025-09-02 15:20:00+06	56.00
229	43	2025-08-22 15:53:00+06	56.50
233	43	2025-08-23 14:42:00+06	59.50
127	43	2025-08-25 15:13:00+06	73.50
136	43	2025-08-23 13:57:00+06	100.00
236	43	2025-08-30 11:27:00+06	74.00
131	43	2025-09-07 12:19:00+06	100.00
213	43	2025-08-29 13:28:00+06	90.50
126	43	2025-09-01 08:46:00+06	56.00
133	44	2025-08-25 15:33:00+06	61.50
237	44	2025-08-30 09:01:00+06	64.00
153	44	2025-08-28 16:45:00+06	72.50
214	44	2025-08-28 09:48:00+06	40.00
122	44	2025-09-02 15:13:00+06	55.50
29	44	2025-08-24 15:14:00+06	63.00
134	44	2025-09-05 08:42:00+06	70.50
240	44	2025-09-04 13:39:00+06	65.00
155	44	2025-09-03 09:25:00+06	54.00
205	44	2025-08-22 17:09:00+06	94.50
140	44	2025-08-31 17:06:00+06	63.50
124	44	2025-09-05 17:43:00+06	57.50
147	44	2025-08-23 09:15:00+06	37.50
232	44	2025-09-07 15:52:00+06	100.00
22	45	2025-08-22 12:38:00+06	91.50
19	45	2025-09-07 13:34:00+06	87.50
11	45	2025-09-02 10:18:00+06	76.50
17	45	2025-08-25 13:25:00+06	100.00
20	45	2025-08-30 09:05:00+06	84.00
21	45	2025-08-27 10:41:00+06	84.50
96	45	2025-09-07 11:15:00+06	81.00
4	45	2025-09-06 15:49:00+06	89.00
18	45	2025-09-06 11:03:00+06	68.50
13	45	2025-08-31 14:08:00+06	62.00
23	45	2025-09-05 09:28:00+06	78.50
113	45	2025-08-27 12:31:00+06	65.00
9	45	2025-08-28 09:05:00+06	72.00
6	45	2025-09-02 16:56:00+06	79.00
5	45	2025-08-23 17:53:00+06	54.50
117	45	2025-09-03 14:41:00+06	66.00
118	45	2025-09-04 11:38:00+06	100.00
35	45	2025-09-04 10:19:00+06	65.50
24	45	2025-08-22 10:31:00+06	76.50
85	45	2025-09-06 17:11:00+06	82.50
14	46	2025-08-25 16:15:00+06	84.00
32	46	2025-09-06 14:44:00+06	72.00
26	46	2025-08-26 15:16:00+06	92.00
27	46	2025-09-04 13:26:00+06	100.00
95	46	2025-08-30 17:08:00+06	64.00
89	46	2025-09-01 17:27:00+06	84.50
1	46	2025-09-06 08:54:00+06	77.00
110	46	2025-08-28 16:55:00+06	94.00
10	46	2025-08-24 13:29:00+06	88.00
86	46	2025-08-28 09:40:00+06	82.50
88	46	2025-08-26 12:18:00+06	69.50
128	47	2025-08-23 17:21:00+06	82.00
143	47	2025-08-26 12:40:00+06	39.50
137	47	2025-09-04 10:04:00+06	71.00
121	47	2025-08-29 15:07:00+06	92.50
141	47	2025-09-02 17:11:00+06	51.50
138	47	2025-08-22 08:35:00+06	98.50
125	47	2025-09-01 09:29:00+06	45.00
132	47	2025-08-30 10:50:00+06	74.00
135	47	2025-09-03 11:28:00+06	84.50
129	47	2025-08-28 08:08:00+06	70.50
142	47	2025-09-02 09:01:00+06	56.00
130	47	2025-09-05 15:07:00+06	46.50
123	47	2025-08-30 15:00:00+06	57.50
127	47	2025-08-25 09:24:00+06	94.50
136	47	2025-08-23 11:52:00+06	100.00
15	47	2025-08-27 11:35:00+06	40.00
131	47	2025-09-07 11:18:00+06	67.00
126	47	2025-09-01 17:00:00+06	63.00
133	47	2025-08-25 15:51:00+06	61.00
134	47	2025-09-05 08:07:00+06	82.50
140	47	2025-08-31 15:12:00+06	78.00
124	47	2025-09-05 08:32:00+06	83.50
22	48	2025-08-22 10:16:00+06	99.50
19	48	2025-09-07 12:58:00+06	87.00
11	48	2025-09-02 13:15:00+06	63.50
17	48	2025-08-25 09:51:00+06	81.00
16	48	2025-09-04 16:44:00+06	72.00
20	48	2025-08-30 15:08:00+06	64.50
21	48	2025-08-27 11:03:00+06	78.00
4	48	2025-09-06 15:29:00+06	77.00
2	48	2025-09-02 09:41:00+06	100.00
18	48	2025-09-06 13:43:00+06	82.50
12	48	2025-08-24 10:14:00+06	80.50
23	48	2025-09-05 11:52:00+06	50.50
9	48	2025-08-28 14:38:00+06	52.00
6	48	2025-09-02 11:43:00+06	56.50
14	48	2025-08-25 11:23:00+06	56.50
1	48	2025-09-06 16:09:00+06	77.50
10	48	2025-08-24 14:14:00+06	87.50
172	49	2025-08-27 14:54:00+06	58.00
158	49	2025-08-29 16:29:00+06	100.00
149	49	2025-09-02 16:52:00+06	80.50
145	49	2025-08-22 13:08:00+06	65.00
128	49	2025-08-23 10:46:00+06	100.00
143	49	2025-08-26 09:13:00+06	77.00
148	49	2025-08-29 11:57:00+06	76.50
196	49	2025-08-29 14:04:00+06	93.00
137	49	2025-09-04 14:14:00+06	95.50
200	49	2025-08-26 15:08:00+06	88.50
121	49	2025-08-29 12:36:00+06	85.00
141	49	2025-09-02 17:59:00+06	46.50
174	49	2025-08-26 09:30:00+06	89.50
146	49	2025-09-05 09:28:00+06	89.00
204	49	2025-09-05 09:49:00+06	91.00
160	49	2025-08-23 09:33:00+06	93.50
156	49	2025-08-25 16:42:00+06	94.50
230	49	2025-08-27 16:59:00+06	40.50
138	49	2025-08-22 12:07:00+06	82.00
234	49	2025-08-23 17:24:00+06	40.00
161	50	2025-09-01 16:03:00+06	55.00
157	50	2025-08-30 14:16:00+06	64.00
120	50	2025-09-02 17:56:00+06	68.50
195	50	2025-08-28 14:38:00+06	84.00
151	50	2025-08-22 11:53:00+06	63.50
235	50	2025-08-22 14:09:00+06	62.50
173	50	2025-08-31 12:22:00+06	63.00
179	50	2025-08-27 10:35:00+06	77.50
125	50	2025-09-01 15:21:00+06	52.50
163	50	2025-08-31 10:20:00+06	82.50
132	50	2025-08-30 17:49:00+06	56.50
203	50	2025-08-28 11:56:00+06	59.00
135	50	2025-09-03 09:59:00+06	70.00
129	50	2025-08-28 09:21:00+06	80.00
152	50	2025-08-29 16:19:00+06	41.00
162	50	2025-08-25 16:55:00+06	76.50
231	50	2025-08-31 11:49:00+06	81.00
130	50	2025-09-05 17:07:00+06	60.50
166	50	2025-08-30 09:38:00+06	75.50
171	50	2025-08-27 12:29:00+06	96.00
168	51	2025-09-02 15:24:00+06	80.00
199	51	2025-08-25 15:14:00+06	77.00
139	51	2025-08-29 17:34:00+06	84.00
150	51	2025-09-07 16:06:00+06	88.50
202	51	2025-09-03 17:42:00+06	98.00
178	51	2025-09-06 12:32:00+06	38.00
180	51	2025-08-22 10:19:00+06	80.50
239	51	2025-08-27 13:26:00+06	51.00
144	51	2025-09-02 08:25:00+06	85.50
201	51	2025-09-05 15:38:00+06	91.00
169	51	2025-08-28 09:54:00+06	60.50
159	51	2025-08-31 10:31:00+06	59.50
170	51	2025-08-25 11:16:00+06	69.00
229	51	2025-08-22 15:21:00+06	79.50
233	51	2025-08-23 14:14:00+06	98.00
127	51	2025-08-25 13:15:00+06	84.50
136	51	2025-08-23 16:27:00+06	100.00
177	51	2025-08-22 08:03:00+06	49.50
236	51	2025-08-30 16:50:00+06	61.50
175	51	2025-08-25 12:02:00+06	45.00
176	52	2025-08-25 13:58:00+06	60.50
194	52	2025-09-03 08:20:00+06	100.00
193	52	2025-08-30 10:21:00+06	63.50
126	52	2025-09-01 12:24:00+06	64.50
133	52	2025-08-25 09:56:00+06	100.00
237	52	2025-08-30 15:08:00+06	57.00
197	52	2025-08-29 08:55:00+06	68.50
153	52	2025-08-28 12:30:00+06	86.00
122	52	2025-09-02 09:42:00+06	66.00
165	52	2025-08-22 16:58:00+06	100.00
134	52	2025-09-05 12:44:00+06	87.00
240	52	2025-09-04 08:59:00+06	87.00
198	52	2025-08-26 08:06:00+06	67.50
155	52	2025-09-03 13:42:00+06	36.00
140	52	2025-08-31 15:41:00+06	100.00
124	52	2025-09-05 12:45:00+06	63.50
164	52	2025-08-27 12:32:00+06	78.00
147	52	2025-08-23 08:54:00+06	79.00
232	52	2025-09-07 08:22:00+06	66.00
22	53	2025-08-22 16:19:00+06	92.50
80	53	2025-09-01 09:34:00+06	73.00
11	53	2025-09-02 13:58:00+06	90.50
17	53	2025-08-25 14:24:00+06	78.00
57	53	2025-09-02 11:08:00+06	54.00
59	53	2025-08-30 11:26:00+06	60.00
56	53	2025-09-01 14:09:00+06	75.00
16	53	2025-09-04 16:00:00+06	55.00
48	53	2025-08-22 12:37:00+06	83.00
20	53	2025-08-30 16:57:00+06	68.50
21	53	2025-08-27 15:37:00+06	93.50
50	53	2025-08-25 12:25:00+06	78.00
34	53	2025-08-24 11:21:00+06	78.00
116	53	2025-09-04 15:06:00+06	95.50
38	53	2025-09-02 09:33:00+06	74.00
4	53	2025-09-06 12:50:00+06	100.00
41	53	2025-09-02 12:56:00+06	89.00
73	53	2025-08-25 15:48:00+06	98.00
54	53	2025-08-24 13:06:00+06	72.00
2	53	2025-09-02 10:12:00+06	83.00
12	53	2025-08-24 13:12:00+06	66.50
13	53	2025-08-31 13:37:00+06	80.00
25	53	2025-09-03 17:57:00+06	74.00
76	53	2025-08-31 12:11:00+06	95.00
5	53	2025-08-23 10:19:00+06	54.00
53	53	2025-08-23 17:08:00+06	71.50
118	53	2025-09-04 15:32:00+06	88.50
24	53	2025-08-22 16:00:00+06	77.50
82	53	2025-08-26 11:39:00+06	84.50
78	53	2025-08-29 15:02:00+06	72.00
15	54	2025-08-27 14:21:00+06	52.50
114	54	2025-09-02 11:07:00+06	57.50
44	54	2025-08-22 16:55:00+06	88.50
14	54	2025-08-25 08:51:00+06	63.50
30	54	2025-09-05 12:16:00+06	76.50
84	54	2025-09-05 10:20:00+06	63.50
26	54	2025-08-26 12:28:00+06	100.00
40	54	2025-08-22 13:59:00+06	64.50
27	54	2025-09-04 15:11:00+06	100.00
45	54	2025-09-06 09:40:00+06	66.00
29	54	2025-08-24 09:28:00+06	78.50
49	54	2025-08-23 08:08:00+06	63.00
3	54	2025-08-25 12:17:00+06	86.50
1	54	2025-09-06 11:29:00+06	68.00
37	54	2025-08-27 09:02:00+06	67.50
75	54	2025-09-07 12:39:00+06	100.00
110	54	2025-08-28 16:35:00+06	99.50
111	54	2025-08-24 16:05:00+06	82.00
81	54	2025-09-01 13:22:00+06	85.00
46	54	2025-08-22 16:06:00+06	77.00
158	55	2025-08-29 17:26:00+06	99.50
149	55	2025-09-02 14:25:00+06	93.00
148	55	2025-08-29 12:31:00+06	86.00
160	55	2025-08-23 14:38:00+06	87.00
156	55	2025-08-25 11:06:00+06	87.50
230	55	2025-08-27 17:56:00+06	61.50
234	55	2025-08-23 09:09:00+06	75.50
161	55	2025-09-01 14:06:00+06	67.50
157	55	2025-08-30 12:44:00+06	93.50
238	55	2025-08-26 10:23:00+06	86.00
151	55	2025-08-22 17:55:00+06	55.50
235	55	2025-08-22 17:46:00+06	86.00
163	55	2025-08-31 16:36:00+06	100.00
152	55	2025-08-29 16:05:00+06	70.50
162	55	2025-08-25 12:33:00+06	84.50
231	55	2025-08-31 10:29:00+06	100.00
166	55	2025-08-30 13:51:00+06	42.50
168	55	2025-09-02 09:33:00+06	76.00
154	55	2025-09-01 12:01:00+06	36.00
150	55	2025-09-07 10:41:00+06	90.50
239	55	2025-08-27 11:49:00+06	76.50
159	55	2025-08-31 11:39:00+06	65.50
167	55	2025-08-28 14:48:00+06	66.00
229	55	2025-08-22 12:54:00+06	62.00
233	55	2025-08-23 16:33:00+06	80.00
236	56	2025-08-30 09:28:00+06	47.50
237	56	2025-08-30 10:49:00+06	53.00
153	56	2025-08-28 17:53:00+06	100.00
165	56	2025-08-22 14:56:00+06	100.00
240	56	2025-09-04 13:43:00+06	100.00
155	56	2025-09-03 11:04:00+06	75.50
164	56	2025-08-27 13:14:00+06	82.50
147	56	2025-08-23 17:04:00+06	56.50
232	56	2025-09-07 09:42:00+06	100.00
48	57	2025-08-22 15:04:00+06	82.50
34	57	2025-08-24 10:03:00+06	71.00
116	57	2025-09-04 08:50:00+06	56.00
38	57	2025-09-02 14:42:00+06	64.50
41	57	2025-09-02 13:44:00+06	97.50
115	57	2025-08-26 16:01:00+06	82.50
47	57	2025-09-04 17:57:00+06	70.00
25	57	2025-09-03 10:32:00+06	61.50
113	57	2025-08-27 14:19:00+06	85.50
117	57	2025-09-03 08:13:00+06	78.00
118	57	2025-09-04 12:32:00+06	100.00
39	57	2025-08-25 08:25:00+06	50.50
35	57	2025-09-04 17:39:00+06	56.00
114	57	2025-09-02 17:36:00+06	83.00
44	57	2025-08-22 08:59:00+06	81.00
30	57	2025-09-05 09:12:00+06	98.50
26	57	2025-08-26 16:35:00+06	95.50
40	57	2025-08-22 13:54:00+06	85.50
29	57	2025-08-24 16:29:00+06	82.00
110	57	2025-08-28 09:36:00+06	97.50
111	58	2025-08-24 14:53:00+06	82.50
46	58	2025-08-22 09:48:00+06	73.00
172	59	2025-08-27 12:57:00+06	62.50
184	59	2025-08-29 10:23:00+06	68.50
217	59	2025-09-06 15:58:00+06	80.50
196	59	2025-08-29 09:51:00+06	84.50
174	59	2025-08-26 08:56:00+06	88.50
204	59	2025-09-05 08:26:00+06	100.00
181	59	2025-08-22 10:27:00+06	87.00
107	59	2025-09-04 11:47:00+06	60.00
219	59	2025-08-23 15:53:00+06	100.00
228	59	2025-08-24 14:37:00+06	54.50
220	59	2025-08-22 15:09:00+06	60.50
190	59	2025-08-31 14:17:00+06	74.00
195	59	2025-08-28 08:55:00+06	60.00
173	59	2025-08-31 08:31:00+06	35.00
179	59	2025-08-27 09:30:00+06	57.50
203	59	2025-08-28 13:37:00+06	62.00
191	59	2025-09-05 09:47:00+06	59.50
226	59	2025-08-27 17:49:00+06	100.00
224	59	2025-09-02 09:37:00+06	86.00
192	59	2025-08-24 13:38:00+06	67.50
187	59	2025-09-03 14:45:00+06	69.50
222	59	2025-08-28 10:41:00+06	75.50
225	59	2025-08-25 16:44:00+06	64.00
171	59	2025-08-27 08:06:00+06	100.00
183	59	2025-08-23 10:49:00+06	81.50
199	59	2025-08-25 12:27:00+06	60.00
186	59	2025-08-30 15:29:00+06	53.00
223	59	2025-08-30 09:16:00+06	73.00
202	59	2025-09-03 15:41:00+06	64.00
178	59	2025-09-06 17:27:00+06	69.00
218	60	2025-08-25 12:32:00+06	81.50
221	60	2025-09-07 08:06:00+06	62.50
180	60	2025-08-22 11:52:00+06	99.50
201	60	2025-09-05 12:58:00+06	100.00
169	60	2025-08-28 14:06:00+06	80.50
170	60	2025-08-25 17:36:00+06	68.50
188	60	2025-09-04 11:23:00+06	98.50
182	60	2025-09-03 15:25:00+06	50.50
177	60	2025-08-22 16:34:00+06	78.50
175	60	2025-08-25 12:33:00+06	51.00
176	60	2025-08-25 14:39:00+06	72.50
194	60	2025-09-03 14:42:00+06	74.50
193	60	2025-08-30 08:54:00+06	70.00
197	60	2025-08-29 11:05:00+06	46.50
227	60	2025-09-03 14:36:00+06	74.00
185	60	2025-09-01 14:59:00+06	38.50
198	60	2025-08-26 17:45:00+06	63.00
189	60	2025-08-28 08:43:00+06	43.50
80	61	2025-09-01 10:22:00+06	80.50
57	61	2025-09-02 17:45:00+06	56.50
59	61	2025-08-30 15:51:00+06	84.50
56	61	2025-09-01 13:25:00+06	100.00
50	61	2025-08-25 17:54:00+06	62.50
73	61	2025-08-25 13:47:00+06	89.50
54	61	2025-08-24 14:24:00+06	72.00
76	61	2025-08-31 14:21:00+06	83.50
53	61	2025-08-23 08:58:00+06	66.50
82	61	2025-08-26 11:07:00+06	78.50
60	61	2025-08-24 15:00:00+06	69.50
51	61	2025-09-01 13:35:00+06	54.00
84	61	2025-09-05 17:12:00+06	74.00
49	61	2025-08-23 09:05:00+06	58.00
52	61	2025-09-02 13:13:00+06	45.50
74	61	2025-08-28 17:34:00+06	65.50
75	61	2025-09-07 11:53:00+06	80.50
184	62	2025-08-29 09:57:00+06	95.50
211	62	2025-08-24 17:29:00+06	53.50
217	62	2025-09-06 14:49:00+06	64.00
219	62	2025-08-23 11:46:00+06	90.00
206	62	2025-08-29 13:59:00+06	57.00
209	62	2025-09-05 15:26:00+06	75.50
228	62	2025-08-24 15:45:00+06	53.00
207	62	2025-09-01 11:54:00+06	73.00
220	62	2025-08-22 11:01:00+06	79.00
216	62	2025-09-04 11:50:00+06	49.00
191	62	2025-09-05 12:18:00+06	86.50
224	62	2025-09-02 08:36:00+06	89.50
192	62	2025-08-24 08:57:00+06	69.00
187	62	2025-09-03 13:03:00+06	79.50
222	62	2025-08-28 14:41:00+06	60.00
225	62	2025-08-25 13:25:00+06	42.50
183	62	2025-08-23 08:26:00+06	59.00
208	62	2025-09-05 14:02:00+06	91.50
186	62	2025-08-30 09:22:00+06	61.50
71	62	2025-08-27 13:43:00+06	93.50
215	63	2025-08-23 09:58:00+06	100.00
223	63	2025-08-30 10:25:00+06	89.00
218	63	2025-08-25 17:49:00+06	75.50
221	63	2025-09-07 09:14:00+06	78.00
188	63	2025-09-04 13:59:00+06	62.00
182	63	2025-09-03 16:55:00+06	71.50
213	63	2025-08-29 16:04:00+06	91.00
227	63	2025-09-03 15:56:00+06	89.50
214	63	2025-08-28 14:58:00+06	94.00
185	63	2025-09-01 08:57:00+06	53.50
205	63	2025-08-22 17:10:00+06	81.00
189	63	2025-08-28 11:05:00+06	81.00
93	64	2025-09-07 10:16:00+06	61.50
99	64	2025-09-04 14:58:00+06	100.00
96	64	2025-09-07 13:28:00+06	60.50
107	64	2025-09-04 15:01:00+06	58.00
102	64	2025-08-30 16:41:00+06	77.50
92	64	2025-08-23 14:38:00+06	64.50
105	64	2025-09-05 12:53:00+06	100.00
67	64	2025-08-25 16:38:00+06	76.50
91	64	2025-09-05 15:18:00+06	59.00
62	64	2025-09-05 16:54:00+06	80.50
61	64	2025-09-05 14:26:00+06	68.50
94	64	2025-09-02 15:45:00+06	94.00
87	64	2025-08-22 17:41:00+06	87.00
104	64	2025-09-04 10:43:00+06	38.00
63	64	2025-08-28 12:13:00+06	75.00
85	64	2025-09-06 08:15:00+06	75.00
66	64	2025-09-02 15:48:00+06	54.50
95	64	2025-08-30 17:57:00+06	56.00
101	64	2025-09-01 09:20:00+06	94.00
89	64	2025-09-01 08:23:00+06	50.00
65	64	2025-08-27 12:23:00+06	100.00
68	64	2025-08-30 15:47:00+06	55.50
86	64	2025-08-28 13:45:00+06	57.00
88	64	2025-08-26 11:32:00+06	69.50
172	65	2025-08-27 15:05:00+06	36.50
196	65	2025-08-29 08:44:00+06	85.50
200	65	2025-08-26 17:33:00+06	77.50
174	65	2025-08-26 16:36:00+06	100.00
204	65	2025-09-05 15:53:00+06	77.00
195	65	2025-08-28 10:34:00+06	68.50
173	65	2025-08-31 10:39:00+06	58.50
179	65	2025-08-27 08:51:00+06	49.00
203	65	2025-08-28 13:08:00+06	62.50
171	65	2025-08-27 12:52:00+06	78.00
199	65	2025-08-25 17:37:00+06	56.50
202	65	2025-09-03 15:09:00+06	85.50
178	65	2025-09-06 17:11:00+06	49.50
180	65	2025-08-22 13:28:00+06	95.50
201	65	2025-09-05 14:21:00+06	84.00
169	65	2025-08-28 08:29:00+06	51.00
170	65	2025-08-25 16:38:00+06	69.50
177	65	2025-08-22 13:55:00+06	69.00
175	65	2025-08-25 13:31:00+06	29.00
176	65	2025-08-25 10:42:00+06	66.50
194	65	2025-09-03 13:07:00+06	90.50
193	65	2025-08-30 11:57:00+06	90.50
77	65	2025-08-30 15:41:00+06	53.50
83	65	2025-09-03 11:39:00+06	49.50
198	65	2025-08-26 14:44:00+06	73.00
80	66	2025-09-01 11:23:00+06	97.00
59	66	2025-08-30 09:02:00+06	72.00
50	66	2025-08-25 17:44:00+06	96.00
73	66	2025-08-25 08:53:00+06	100.00
55	66	2025-09-02 08:29:00+06	56.50
54	66	2025-08-24 09:44:00+06	79.00
76	66	2025-08-31 09:22:00+06	72.00
53	66	2025-08-23 11:02:00+06	70.50
82	66	2025-08-26 12:25:00+06	67.50
60	66	2025-08-24 13:23:00+06	50.00
78	66	2025-08-29 16:53:00+06	81.00
84	66	2025-09-05 12:56:00+06	100.00
49	66	2025-08-23 12:35:00+06	58.00
74	66	2025-08-28 15:31:00+06	75.00
172	67	2025-08-27 14:02:00+06	43.50
184	67	2025-08-29 17:55:00+06	94.50
158	67	2025-08-29 08:13:00+06	99.50
149	67	2025-09-02 14:20:00+06	63.00
145	67	2025-08-22 14:36:00+06	60.00
211	67	2025-08-24 15:08:00+06	67.50
128	67	2025-08-23 15:14:00+06	87.50
143	67	2025-08-26 14:09:00+06	73.50
148	67	2025-08-29 08:46:00+06	83.50
217	67	2025-09-06 08:30:00+06	42.00
48	67	2025-08-22 16:26:00+06	58.00
196	67	2025-08-29 09:22:00+06	80.50
137	67	2025-09-04 17:08:00+06	72.50
200	67	2025-08-26 12:01:00+06	66.50
121	67	2025-08-29 17:31:00+06	67.00
141	67	2025-09-02 16:08:00+06	45.00
174	67	2025-08-26 12:13:00+06	89.00
146	67	2025-09-05 13:24:00+06	64.50
204	67	2025-09-05 12:01:00+06	86.50
160	67	2025-08-23 08:26:00+06	99.50
181	67	2025-08-22 17:12:00+06	65.50
156	67	2025-08-25 16:52:00+06	100.00
107	67	2025-09-04 14:24:00+06	72.00
219	67	2025-08-23 12:36:00+06	89.00
206	67	2025-08-29 13:21:00+06	64.00
138	67	2025-08-22 13:25:00+06	100.00
209	67	2025-09-05 09:48:00+06	100.00
212	67	2025-08-31 13:49:00+06	89.50
228	67	2025-08-24 08:06:00+06	68.00
161	67	2025-09-01 12:12:00+06	39.50
207	68	2025-09-01 11:41:00+06	92.50
157	68	2025-08-30 17:55:00+06	82.00
190	68	2025-08-31 09:12:00+06	83.50
216	68	2025-09-04 14:14:00+06	92.50
195	68	2025-08-28 13:20:00+06	88.50
151	68	2025-08-22 09:53:00+06	47.50
173	68	2025-08-31 15:31:00+06	51.50
179	68	2025-08-27 12:03:00+06	37.00
125	68	2025-09-01 10:14:00+06	66.50
163	68	2025-08-31 17:44:00+06	92.50
132	68	2025-08-30 11:53:00+06	60.50
203	68	2025-08-28 12:54:00+06	73.00
191	68	2025-09-05 15:38:00+06	69.50
226	68	2025-08-27 09:14:00+06	72.50
224	68	2025-09-02 17:34:00+06	56.00
135	68	2025-09-03 17:58:00+06	69.00
192	68	2025-08-24 15:22:00+06	58.50
129	68	2025-08-28 15:08:00+06	47.50
91	68	2025-09-05 12:09:00+06	61.50
142	68	2025-09-02 09:48:00+06	60.50
152	68	2025-08-29 12:02:00+06	38.50
162	68	2025-08-25 16:10:00+06	88.50
130	68	2025-09-05 14:08:00+06	58.50
166	68	2025-08-30 17:24:00+06	50.00
187	68	2025-09-03 10:25:00+06	40.50
222	68	2025-08-28 10:44:00+06	63.00
225	68	2025-08-25 17:52:00+06	64.50
171	68	2025-08-27 14:54:00+06	74.50
183	68	2025-08-23 16:54:00+06	50.00
199	68	2025-08-25 16:43:00+06	78.50
139	69	2025-08-29 14:53:00+06	100.00
208	69	2025-09-05 13:07:00+06	53.00
154	69	2025-09-01 10:19:00+06	62.50
150	69	2025-09-07 17:10:00+06	75.50
186	69	2025-08-30 12:22:00+06	77.50
215	69	2025-08-23 12:46:00+06	100.00
223	69	2025-08-30 08:18:00+06	78.50
202	69	2025-09-03 13:51:00+06	61.00
97	69	2025-08-22 10:38:00+06	60.50
123	69	2025-08-30 13:44:00+06	93.00
178	69	2025-09-06 14:19:00+06	28.50
218	69	2025-08-25 09:15:00+06	91.00
210	69	2025-09-01 08:24:00+06	81.50
221	69	2025-09-07 08:51:00+06	64.00
180	69	2025-08-22 14:07:00+06	100.00
144	69	2025-09-02 08:23:00+06	88.00
201	69	2025-09-05 08:54:00+06	77.50
169	69	2025-08-28 08:13:00+06	64.50
159	69	2025-08-31 13:05:00+06	66.00
167	69	2025-08-28 17:45:00+06	75.00
170	69	2025-08-25 12:53:00+06	86.00
188	69	2025-09-04 15:01:00+06	68.00
182	69	2025-09-03 12:37:00+06	63.00
136	69	2025-08-23 08:09:00+06	100.00
177	69	2025-08-22 09:47:00+06	46.00
175	69	2025-08-25 10:11:00+06	63.50
176	69	2025-08-25 15:49:00+06	47.00
194	69	2025-09-03 16:39:00+06	79.50
131	69	2025-09-07 12:59:00+06	95.00
193	69	2025-08-30 11:45:00+06	82.50
126	70	2025-09-01 14:11:00+06	80.50
66	70	2025-09-02 13:25:00+06	32.50
133	70	2025-08-25 13:05:00+06	54.50
30	70	2025-09-05 15:30:00+06	88.50
197	70	2025-08-29 17:08:00+06	62.00
227	70	2025-09-03 14:56:00+06	86.50
153	70	2025-08-28 11:07:00+06	100.00
214	70	2025-08-28 09:22:00+06	49.50
122	70	2025-09-02 16:58:00+06	19.50
165	70	2025-08-22 13:39:00+06	93.50
185	70	2025-09-01 13:44:00+06	56.00
1	70	2025-09-06 10:20:00+06	70.50
134	70	2025-09-05 12:20:00+06	78.50
198	70	2025-08-26 14:52:00+06	89.50
103	70	2025-08-31 16:52:00+06	72.00
88	70	2025-08-26 11:19:00+06	46.00
155	70	2025-09-03 17:22:00+06	59.00
124	70	2025-09-05 08:08:00+06	44.00
164	70	2025-08-27 12:52:00+06	85.00
189	70	2025-08-28 16:33:00+06	46.00
147	70	2025-08-23 17:38:00+06	60.00
19	71	2025-09-07 16:07:00+06	61.00
11	71	2025-09-02 13:17:00+06	75.50
17	71	2025-08-25 15:16:00+06	90.50
59	71	2025-08-30 12:26:00+06	76.50
56	71	2025-09-01 17:03:00+06	100.00
20	71	2025-08-30 14:47:00+06	92.00
21	71	2025-08-27 12:14:00+06	95.00
50	71	2025-08-25 14:49:00+06	100.00
99	71	2025-09-04 12:25:00+06	100.00
96	71	2025-09-07 13:38:00+06	53.00
102	71	2025-08-30 09:33:00+06	86.50
38	71	2025-09-02 12:52:00+06	100.00
4	71	2025-09-06 14:46:00+06	69.00
73	71	2025-08-25 10:02:00+06	100.00
54	71	2025-08-24 14:49:00+06	71.00
2	71	2025-09-02 11:55:00+06	100.00
18	71	2025-09-06 11:43:00+06	59.50
47	71	2025-09-04 13:27:00+06	54.00
12	71	2025-08-24 16:58:00+06	70.50
43	71	2025-09-05 15:21:00+06	67.50
62	71	2025-09-05 17:19:00+06	55.00
25	71	2025-09-03 08:19:00+06	59.50
61	71	2025-09-05 08:40:00+06	60.00
28	71	2025-09-05 14:38:00+06	31.50
71	71	2025-08-27 11:52:00+06	52.50
64	72	2025-08-26 14:14:00+06	59.00
6	72	2025-09-02 13:38:00+06	57.00
76	72	2025-08-31 08:38:00+06	96.50
87	72	2025-08-22 16:20:00+06	84.50
53	72	2025-08-23 15:08:00+06	73.50
35	72	2025-09-04 10:10:00+06	85.00
82	72	2025-08-26 15:24:00+06	100.00
104	72	2025-09-04 09:49:00+06	88.50
15	72	2025-08-27 14:49:00+06	81.00
44	72	2025-08-22 10:26:00+06	79.00
85	72	2025-09-06 09:52:00+06	95.50
14	72	2025-08-25 09:57:00+06	100.00
32	72	2025-09-06 17:04:00+06	75.00
84	72	2025-09-05 17:33:00+06	92.50
83	72	2025-09-03 10:29:00+06	79.00
26	72	2025-08-26 14:41:00+06	100.00
27	72	2025-09-04 11:35:00+06	99.00
95	72	2025-08-30 15:02:00+06	73.00
89	72	2025-09-01 13:49:00+06	72.50
29	72	2025-08-24 10:56:00+06	73.50
49	72	2025-08-23 08:39:00+06	52.00
3	72	2025-08-25 14:21:00+06	100.00
52	72	2025-09-02 13:17:00+06	56.00
68	72	2025-08-30 13:12:00+06	97.50
37	72	2025-08-27 17:37:00+06	65.50
75	73	2025-09-07 12:05:00+06	100.00
79	73	2025-08-23 17:41:00+06	66.50
10	73	2025-08-24 17:14:00+06	78.00
86	73	2025-08-28 09:32:00+06	74.00
46	73	2025-08-22 13:33:00+06	95.00
184	74	2025-08-29 10:45:00+06	98.00
93	74	2025-09-07 12:45:00+06	44.00
211	74	2025-08-24 09:15:00+06	25.50
217	74	2025-09-06 15:07:00+06	49.50
181	74	2025-08-22 13:07:00+06	80.00
219	74	2025-08-23 17:12:00+06	82.50
206	74	2025-08-29 09:06:00+06	63.50
209	74	2025-09-05 13:36:00+06	84.50
212	74	2025-08-31 08:29:00+06	74.50
228	74	2025-08-24 10:36:00+06	48.50
207	74	2025-09-01 14:57:00+06	40.00
220	74	2025-08-22 11:44:00+06	87.50
190	74	2025-08-31 17:24:00+06	56.50
216	74	2025-09-04 09:30:00+06	53.00
72	74	2025-08-31 11:31:00+06	60.00
191	74	2025-09-05 17:18:00+06	77.00
226	74	2025-08-27 14:42:00+06	92.00
224	74	2025-09-02 09:22:00+06	55.00
192	74	2025-08-24 12:28:00+06	49.00
187	74	2025-09-03 10:45:00+06	79.50
222	75	2025-08-28 16:06:00+06	85.50
225	75	2025-08-25 10:55:00+06	61.00
183	75	2025-08-23 09:17:00+06	47.00
208	75	2025-09-05 16:38:00+06	46.00
186	75	2025-08-30 10:30:00+06	47.00
215	75	2025-08-23 09:12:00+06	65.50
223	75	2025-08-30 17:44:00+06	53.00
218	75	2025-08-25 10:54:00+06	49.50
210	75	2025-09-01 15:27:00+06	59.50
221	75	2025-09-07 08:15:00+06	69.50
188	75	2025-09-04 16:34:00+06	49.00
182	75	2025-09-03 16:23:00+06	47.50
227	75	2025-09-03 09:30:00+06	54.50
214	75	2025-08-28 17:07:00+06	66.50
185	75	2025-09-01 11:26:00+06	52.00
88	75	2025-08-26 09:51:00+06	34.00
205	75	2025-08-22 12:10:00+06	91.50
189	75	2025-08-28 16:19:00+06	45.00
99	76	2025-09-04 08:10:00+06	100.00
96	76	2025-09-07 08:08:00+06	49.50
102	76	2025-08-30 17:44:00+06	78.50
105	76	2025-09-05 15:47:00+06	94.00
91	76	2025-09-05 14:43:00+06	66.50
61	76	2025-09-05 17:56:00+06	47.50
64	76	2025-08-26 13:55:00+06	38.00
94	76	2025-09-02 09:49:00+06	73.50
87	76	2025-08-22 11:10:00+06	81.50
85	76	2025-09-06 09:39:00+06	79.50
66	76	2025-09-02 17:38:00+06	60.50
101	76	2025-09-01 15:33:00+06	94.50
89	76	2025-09-01 17:04:00+06	57.00
65	76	2025-08-27 13:19:00+06	100.00
68	76	2025-08-30 13:41:00+06	90.50
103	76	2025-08-31 11:06:00+06	57.00
158	77	2025-08-29 12:43:00+06	78.50
160	77	2025-08-23 11:33:00+06	85.50
230	77	2025-08-27 09:26:00+06	66.00
234	77	2025-08-23 08:30:00+06	56.00
161	77	2025-09-01 17:02:00+06	63.00
157	77	2025-08-30 12:06:00+06	100.00
238	77	2025-08-26 09:19:00+06	87.50
235	77	2025-08-22 12:39:00+06	71.00
163	77	2025-08-31 09:45:00+06	72.50
162	77	2025-08-25 08:08:00+06	75.50
166	77	2025-08-30 15:14:00+06	84.00
168	77	2025-09-02 13:28:00+06	77.50
113	77	2025-08-27 12:30:00+06	75.50
239	77	2025-08-27 12:39:00+06	85.50
159	77	2025-08-31 08:12:00+06	71.00
167	77	2025-08-28 16:12:00+06	47.00
229	77	2025-08-22 16:35:00+06	56.50
233	77	2025-08-23 09:05:00+06	100.00
236	77	2025-08-30 09:02:00+06	67.00
237	77	2025-08-30 12:33:00+06	75.00
165	77	2025-08-22 14:24:00+06	100.00
240	77	2025-09-04 17:57:00+06	98.00
164	77	2025-08-27 17:15:00+06	75.50
232	77	2025-09-07 10:13:00+06	100.00
48	78	2025-08-22 12:17:00+06	82.00
38	78	2025-09-02 11:18:00+06	75.50
120	78	2025-09-02 11:44:00+06	60.00
43	78	2025-09-05 14:11:00+06	38.00
117	78	2025-09-03 17:58:00+06	68.50
118	78	2025-09-04 11:04:00+06	100.00
114	78	2025-09-02 15:27:00+06	74.00
44	78	2025-08-22 15:44:00+06	83.00
40	78	2025-08-22 10:09:00+06	42.00
37	78	2025-08-27 15:05:00+06	56.00
111	78	2025-08-24 13:21:00+06	93.50
46	78	2025-08-22 14:29:00+06	68.50
235	79	2026-01-24 16:02:00+06	69.50
154	79	2026-01-24 17:43:00+06	35.50
126	79	2026-01-24 12:29:00+06	81.50
28	79	2026-01-23 14:09:00+06	79.50
146	79	2026-01-09 13:45:00+06	95.50
234	79	2026-01-09 12:02:00+06	39.00
122	79	2026-01-16 16:13:00+06	39.00
133	79	2026-01-24 11:22:00+06	51.00
145	79	2026-01-16 10:52:00+06	67.00
153	79	2026-01-19 16:04:00+06	71.50
237	79	2026-01-15 09:09:00+06	65.00
211	79	2026-01-13 15:26:00+06	57.00
230	79	2026-01-17 11:02:00+06	44.00
209	79	2026-01-09 14:14:00+06	90.00
129	79	2026-01-14 16:28:00+06	96.00
121	79	2026-01-16 11:31:00+06	62.00
207	79	2026-01-13 08:45:00+06	60.50
155	79	2026-01-21 10:32:00+06	59.00
127	79	2026-01-10 08:07:00+06	78.00
132	79	2026-01-23 08:22:00+06	58.00
232	79	2026-01-15 10:30:00+06	79.50
123	79	2026-01-10 16:29:00+06	99.00
156	79	2026-01-22 14:30:00+06	59.00
144	79	2026-01-25 14:34:00+06	68.50
137	79	2026-01-19 17:15:00+06	74.50
139	79	2026-01-09 13:23:00+06	100.00
141	79	2026-01-10 17:31:00+06	34.50
240	79	2026-01-21 08:17:00+06	94.50
131	79	2026-01-14 13:52:00+06	89.00
238	79	2026-01-22 15:19:00+06	100.00
206	80	2026-01-21 13:49:00+06	77.00
142	80	2026-01-10 17:39:00+06	80.50
236	80	2026-01-23 16:26:00+06	74.50
125	80	2026-01-14 17:19:00+06	86.00
140	80	2026-01-18 12:45:00+06	100.00
210	80	2026-01-25 15:38:00+06	73.00
229	80	2026-01-09 12:57:00+06	100.00
233	80	2026-01-14 16:30:00+06	90.00
231	80	2026-01-22 12:13:00+06	85.50
213	80	2026-01-22 14:04:00+06	86.00
215	80	2026-01-10 13:52:00+06	100.00
149	80	2026-01-17 10:28:00+06	49.50
130	80	2026-01-16 09:00:00+06	58.00
134	80	2026-01-23 11:16:00+06	100.00
124	80	2026-01-23 10:52:00+06	45.00
14	81	2026-01-21 14:55:00+06	74.00
17	81	2026-01-24 15:14:00+06	86.50
113	81	2026-01-14 16:36:00+06	85.00
4	81	2026-01-17 08:18:00+06	100.00
85	81	2026-01-17 09:27:00+06	81.00
5	81	2026-01-16 11:49:00+06	64.00
20	81	2026-01-23 16:21:00+06	90.50
24	81	2026-01-19 08:14:00+06	90.50
11	81	2026-01-20 14:31:00+06	80.00
9	81	2026-01-11 08:22:00+06	94.00
110	81	2026-01-24 13:31:00+06	82.00
1	81	2026-01-20 12:22:00+06	86.00
95	81	2026-01-14 14:13:00+06	54.00
6	81	2026-01-14 08:13:00+06	72.00
89	81	2026-01-19 14:08:00+06	90.50
22	81	2026-01-14 17:23:00+06	100.00
32	81	2026-01-24 15:29:00+06	65.50
35	81	2026-01-15 16:49:00+06	46.00
23	81	2026-01-19 14:41:00+06	45.50
117	81	2026-01-12 11:10:00+06	63.50
26	81	2026-01-25 14:55:00+06	91.00
27	81	2026-01-14 17:29:00+06	100.00
21	81	2026-01-10 08:16:00+06	90.50
10	81	2026-01-12 08:28:00+06	81.00
18	81	2026-01-25 17:45:00+06	75.00
86	82	2026-01-14 13:08:00+06	87.00
88	82	2026-01-09 17:39:00+06	74.00
19	82	2026-01-10 17:24:00+06	93.00
96	82	2026-01-12 17:30:00+06	100.00
13	82	2026-01-20 08:05:00+06	79.00
118	82	2026-01-17 10:52:00+06	100.00
136	83	2026-01-12 13:05:00+06	79.50
126	83	2026-01-24 12:53:00+06	63.00
128	83	2026-01-12 17:46:00+06	76.50
129	83	2026-01-14 12:09:00+06	54.50
121	83	2026-01-16 17:41:00+06	70.00
127	83	2026-01-10 12:52:00+06	74.00
132	83	2026-01-23 09:36:00+06	65.50
123	83	2026-01-10 15:42:00+06	79.00
137	83	2026-01-19 12:27:00+06	89.00
141	83	2026-01-10 08:17:00+06	56.00
131	83	2026-01-14 08:16:00+06	86.50
142	83	2026-01-10 11:33:00+06	62.00
135	83	2026-01-13 08:37:00+06	65.00
140	83	2026-01-18 09:15:00+06	94.50
134	83	2026-01-23 14:43:00+06	99.50
124	83	2026-01-23 09:08:00+06	30.50
13	83	2026-01-20 09:42:00+06	60.50
14	84	2026-01-21 12:20:00+06	100.00
17	84	2026-01-24 12:53:00+06	94.50
12	84	2026-01-24 16:08:00+06	73.00
4	84	2026-01-17 16:15:00+06	97.00
20	84	2026-01-23 10:17:00+06	80.00
11	84	2026-01-20 10:21:00+06	100.00
9	84	2026-01-11 17:29:00+06	80.50
1	84	2026-01-20 09:12:00+06	82.50
6	84	2026-01-14 13:48:00+06	64.50
22	84	2026-01-14 09:13:00+06	73.50
23	84	2026-01-19 15:21:00+06	56.50
16	84	2026-01-12 16:23:00+06	57.00
10	84	2026-01-12 16:06:00+06	73.00
18	84	2026-01-25 10:05:00+06	74.00
2	84	2026-01-13 15:55:00+06	82.00
19	84	2026-01-10 10:30:00+06	84.00
196	85	2026-01-09 17:12:00+06	51.50
235	85	2026-01-24 10:42:00+06	53.50
136	85	2026-01-12 08:05:00+06	76.50
126	85	2026-01-24 16:32:00+06	85.00
146	85	2026-01-09 08:37:00+06	65.00
122	85	2026-01-16 12:59:00+06	41.00
133	85	2026-01-24 14:15:00+06	61.00
153	85	2026-01-19 16:52:00+06	90.50
166	85	2026-01-22 08:42:00+06	52.00
128	85	2026-01-12 16:34:00+06	78.00
202	85	2026-01-13 16:25:00+06	82.50
237	85	2026-01-15 10:40:00+06	77.50
52	85	2026-01-17 14:25:00+06	67.50
239	85	2026-01-17 15:29:00+06	66.50
165	85	2026-01-21 17:43:00+06	97.00
168	85	2026-01-13 16:02:00+06	60.50
129	85	2026-01-14 09:42:00+06	66.00
159	85	2026-01-17 14:46:00+06	42.50
121	85	2026-01-16 09:22:00+06	70.50
163	85	2026-01-16 17:58:00+06	68.00
147	85	2026-01-19 09:15:00+06	48.00
179	85	2026-01-17 14:27:00+06	46.00
150	85	2026-01-25 17:05:00+06	67.50
170	85	2026-01-23 13:24:00+06	70.50
193	85	2026-01-25 11:42:00+06	74.00
127	86	2026-01-10 08:26:00+06	61.00
132	86	2026-01-23 08:31:00+06	27.50
232	86	2026-01-15 12:24:00+06	57.00
156	86	2026-01-22 16:50:00+06	86.00
203	86	2026-01-16 15:24:00+06	61.50
115	86	2026-01-19 11:05:00+06	42.00
158	86	2026-01-25 17:11:00+06	88.00
43	86	2026-01-20 15:39:00+06	63.50
197	86	2026-01-09 13:15:00+06	67.50
6	86	2026-01-14 13:18:00+06	64.50
144	86	2026-01-25 11:23:00+06	95.50
151	86	2026-01-19 08:56:00+06	29.50
137	86	2026-01-19 13:38:00+06	70.00
139	86	2026-01-09 11:53:00+06	83.50
157	86	2026-01-11 09:02:00+06	86.00
176	86	2026-01-25 10:47:00+06	56.50
169	86	2026-01-10 12:53:00+06	28.50
240	86	2026-01-21 13:44:00+06	68.00
198	86	2026-01-25 10:55:00+06	57.50
236	86	2026-01-23 16:59:00+06	73.50
135	86	2026-01-13 14:22:00+06	51.50
117	86	2026-01-12 08:51:00+06	92.50
125	86	2026-01-14 14:55:00+06	56.50
140	86	2026-01-18 10:54:00+06	87.50
199	86	2026-01-24 10:46:00+06	56.50
204	87	2026-01-09 16:02:00+06	84.50
229	87	2026-01-09 09:06:00+06	56.00
171	87	2026-01-13 09:24:00+06	90.50
233	87	2026-01-14 11:54:00+06	72.00
231	87	2026-01-22 11:17:00+06	83.50
172	87	2026-01-17 17:31:00+06	75.50
201	87	2026-01-13 14:34:00+06	65.50
200	87	2026-01-11 11:11:00+06	54.50
149	87	2026-01-17 16:51:00+06	69.50
130	87	2026-01-16 13:15:00+06	40.00
134	87	2026-01-23 16:44:00+06	71.50
160	87	2026-01-23 15:04:00+06	99.50
162	87	2026-01-18 09:01:00+06	68.50
164	87	2026-01-15 17:43:00+06	38.50
33	87	2026-01-11 12:57:00+06	37.50
124	87	2026-01-23 11:54:00+06	71.00
14	88	2026-01-21 15:43:00+06	79.00
17	88	2026-01-24 08:02:00+06	83.50
4	88	2026-01-17 08:34:00+06	81.00
30	88	2026-01-14 08:38:00+06	88.50
114	88	2026-01-19 10:22:00+06	85.50
5	88	2026-01-16 08:21:00+06	64.00
20	88	2026-01-23 13:40:00+06	63.50
11	88	2026-01-20 10:43:00+06	100.00
110	88	2026-01-24 08:13:00+06	56.50
25	88	2026-01-19 13:15:00+06	66.00
1	88	2026-01-20 17:56:00+06	44.50
34	88	2026-01-25 14:36:00+06	56.50
22	88	2026-01-14 11:22:00+06	78.50
29	88	2026-01-24 16:40:00+06	68.00
26	88	2026-01-25 15:06:00+06	82.00
27	88	2026-01-14 09:17:00+06	97.50
3	88	2026-01-09 17:43:00+06	91.00
21	88	2026-01-10 15:10:00+06	75.00
13	88	2026-01-20 15:38:00+06	68.50
118	88	2026-01-17 14:30:00+06	66.50
235	89	2026-01-24 12:38:00+06	71.50
234	89	2026-01-09 13:28:00+06	51.00
161	89	2026-01-09 17:09:00+06	35.00
237	89	2026-01-15 09:15:00+06	51.50
230	89	2026-01-17 10:41:00+06	42.00
167	89	2026-01-19 11:27:00+06	39.00
239	89	2026-01-17 16:01:00+06	69.00
165	89	2026-01-21 16:39:00+06	97.00
168	89	2026-01-13 17:24:00+06	77.00
159	89	2026-01-17 16:04:00+06	74.00
163	89	2026-01-16 08:45:00+06	88.50
155	89	2026-01-21 12:34:00+06	64.50
147	89	2026-01-19 15:26:00+06	75.50
150	89	2026-01-25 11:26:00+06	83.00
232	89	2026-01-15 12:32:00+06	100.00
156	89	2026-01-22 12:27:00+06	100.00
158	89	2026-01-25 13:14:00+06	89.50
151	89	2026-01-19 17:02:00+06	60.50
157	89	2026-01-11 08:30:00+06	84.50
240	89	2026-01-21 14:23:00+06	66.50
238	89	2026-01-22 12:24:00+06	100.00
229	89	2026-01-09 12:10:00+06	58.50
231	89	2026-01-22 08:45:00+06	100.00
149	89	2026-01-17 11:13:00+06	32.50
160	89	2026-01-23 09:29:00+06	85.50
162	89	2026-01-18 10:38:00+06	41.00
152	89	2026-01-12 17:55:00+06	34.50
164	89	2026-01-15 17:19:00+06	78.50
33	89	2026-01-11 15:59:00+06	46.00
48	90	2026-01-21 09:43:00+06	66.50
40	90	2026-01-19 13:09:00+06	44.50
113	90	2026-01-14 14:56:00+06	86.00
30	90	2026-01-14 15:11:00+06	87.50
114	90	2026-01-19 10:43:00+06	82.50
44	90	2026-01-09 08:53:00+06	74.00
41	90	2026-01-19 12:33:00+06	80.50
38	90	2026-01-17 17:18:00+06	85.00
115	90	2026-01-19 17:38:00+06	80.50
110	90	2026-01-24 15:00:00+06	56.00
25	90	2026-01-19 10:56:00+06	72.00
46	90	2026-01-21 16:15:00+06	100.00
111	90	2026-01-20 09:47:00+06	85.50
34	90	2026-01-25 11:44:00+06	87.50
35	90	2026-01-15 15:21:00+06	61.50
117	90	2026-01-12 14:55:00+06	67.00
29	90	2026-01-24 08:19:00+06	95.00
26	90	2026-01-25 17:24:00+06	98.00
47	90	2026-01-15 11:08:00+06	62.50
116	90	2026-01-21 08:03:00+06	67.50
39	90	2026-01-09 12:04:00+06	57.50
118	90	2026-01-17 11:59:00+06	86.00
196	91	2026-01-09 14:17:00+06	82.00
55	91	2026-01-23 09:19:00+06	62.00
178	91	2026-01-12 17:52:00+06	82.50
202	91	2026-01-13 14:29:00+06	63.00
187	91	2026-01-19 14:00:00+06	53.00
186	91	2026-01-23 09:09:00+06	79.00
183	91	2026-01-14 09:29:00+06	52.50
175	91	2026-01-13 14:12:00+06	68.00
217	91	2026-01-10 10:22:00+06	48.00
194	91	2026-01-23 14:22:00+06	100.00
224	91	2026-01-10 09:43:00+06	46.50
219	91	2026-01-19 13:08:00+06	82.50
195	91	2026-01-11 14:40:00+06	80.00
228	91	2026-01-22 09:28:00+06	42.50
179	91	2026-01-17 11:15:00+06	50.50
182	91	2026-01-15 12:47:00+06	61.00
170	91	2026-01-23 08:20:00+06	50.50
193	91	2026-01-25 10:34:00+06	70.00
184	91	2026-01-16 12:41:00+06	91.50
203	91	2026-01-16 15:55:00+06	68.00
226	92	2026-01-22 17:28:00+06	100.00
177	92	2026-01-11 11:06:00+06	38.00
176	92	2026-01-25 17:17:00+06	85.50
169	92	2026-01-10 11:31:00+06	54.50
198	92	2026-01-25 17:20:00+06	72.50
227	92	2026-01-11 14:19:00+06	93.00
225	92	2026-01-13 12:29:00+06	65.50
199	92	2026-01-24 14:11:00+06	57.50
204	92	2026-01-09 16:54:00+06	85.50
171	92	2026-01-13 12:57:00+06	80.50
172	92	2026-01-17 16:47:00+06	87.00
191	92	2026-01-17 15:05:00+06	82.00
201	92	2026-01-13 12:42:00+06	100.00
222	92	2026-01-14 08:10:00+06	57.50
220	92	2026-01-18 09:23:00+06	56.00
190	92	2026-01-12 09:39:00+06	70.50
181	92	2026-01-18 15:25:00+06	73.00
221	92	2026-01-24 16:27:00+06	80.00
74	93	2026-01-16 15:34:00+06	66.00
51	93	2026-01-19 15:12:00+06	73.00
54	93	2026-01-17 13:48:00+06	96.50
75	93	2026-01-13 16:27:00+06	79.50
84	93	2026-01-21 16:50:00+06	73.00
60	93	2026-01-23 11:24:00+06	66.00
80	93	2026-01-18 11:36:00+06	57.50
73	93	2026-01-19 09:57:00+06	100.00
53	93	2026-01-17 13:45:00+06	72.50
57	93	2026-01-24 15:37:00+06	52.00
49	93	2026-01-25 15:14:00+06	86.50
50	93	2026-01-16 12:31:00+06	68.00
56	93	2026-01-09 17:21:00+06	84.00
59	93	2026-01-23 09:54:00+06	95.50
76	93	2026-01-23 15:51:00+06	59.00
218	94	2026-01-16 15:09:00+06	50.00
192	94	2026-01-12 15:29:00+06	64.50
223	94	2026-01-18 11:33:00+06	93.50
214	94	2026-01-10 13:47:00+06	77.50
211	94	2026-01-13 12:37:00+06	64.00
209	94	2026-01-09 11:19:00+06	100.00
187	94	2026-01-19 13:28:00+06	71.00
186	94	2026-01-23 09:30:00+06	74.00
183	94	2026-01-14 09:39:00+06	42.50
217	94	2026-01-10 15:14:00+06	47.50
207	94	2026-01-13 14:54:00+06	73.50
224	94	2026-01-10 12:50:00+06	59.00
219	94	2026-01-19 15:37:00+06	100.00
228	94	2026-01-22 12:33:00+06	92.50
182	94	2026-01-15 12:43:00+06	65.50
185	94	2026-01-09 15:58:00+06	42.50
184	94	2026-01-16 17:27:00+06	97.50
70	94	2026-01-09 08:26:00+06	71.00
208	94	2026-01-23 12:56:00+06	69.00
205	94	2026-01-22 16:49:00+06	100.00
206	94	2026-01-21 16:28:00+06	53.50
227	94	2026-01-11 16:04:00+06	99.50
189	94	2026-01-25 11:01:00+06	91.50
213	94	2026-01-22 11:28:00+06	100.00
191	94	2026-01-17 13:58:00+06	55.00
215	95	2026-01-10 16:52:00+06	98.50
222	95	2026-01-14 08:10:00+06	91.50
220	95	2026-01-18 16:41:00+06	58.50
221	95	2026-01-24 15:47:00+06	82.50
91	96	2026-01-11 13:26:00+06	53.00
102	96	2026-01-17 16:06:00+06	92.50
62	96	2026-01-13 17:33:00+06	76.00
105	96	2026-01-12 10:22:00+06	91.00
85	96	2026-01-17 14:59:00+06	77.50
107	96	2026-01-24 09:59:00+06	62.50
87	96	2026-01-22 09:00:00+06	80.00
61	96	2026-01-21 12:30:00+06	66.50
68	96	2026-01-12 16:08:00+06	67.50
93	96	2026-01-12 16:40:00+06	54.00
99	96	2026-01-21 13:26:00+06	75.00
95	96	2026-01-14 16:07:00+06	89.50
66	96	2026-01-10 09:06:00+06	77.50
92	96	2026-01-21 08:39:00+06	48.50
101	96	2026-01-10 11:01:00+06	78.50
89	96	2026-01-19 08:24:00+06	60.50
94	96	2026-01-20 09:44:00+06	51.50
63	96	2026-01-22 13:09:00+06	78.50
86	96	2026-01-14 08:50:00+06	70.00
67	96	2026-01-25 12:12:00+06	52.00
88	97	2026-01-09 08:46:00+06	57.50
65	97	2026-01-10 17:03:00+06	79.00
96	97	2026-01-12 13:40:00+06	75.50
196	98	2026-01-09 10:37:00+06	78.50
202	98	2026-01-13 08:49:00+06	91.00
194	98	2026-01-23 09:28:00+06	95.50
195	98	2026-01-11 11:09:00+06	88.00
170	98	2026-01-23 10:19:00+06	71.50
193	98	2026-01-25 09:11:00+06	98.00
203	98	2026-01-16 08:51:00+06	54.00
173	98	2026-01-25 10:53:00+06	36.50
177	98	2026-01-11 09:12:00+06	85.50
176	98	2026-01-25 13:43:00+06	87.50
169	98	2026-01-10 16:32:00+06	34.00
198	98	2026-01-25 17:10:00+06	33.50
199	98	2026-01-24 15:43:00+06	78.00
204	98	2026-01-09 17:30:00+06	83.50
171	98	2026-01-13 08:25:00+06	100.00
201	98	2026-01-13 12:23:00+06	87.50
200	98	2026-01-11 17:43:00+06	53.00
74	99	2026-01-16 16:18:00+06	93.00
82	99	2026-01-14 09:10:00+06	92.00
55	99	2026-01-23 08:15:00+06	61.00
54	99	2026-01-17 14:56:00+06	83.50
84	99	2026-01-21 11:55:00+06	92.00
60	99	2026-01-23 13:57:00+06	31.50
78	99	2026-01-09 11:09:00+06	75.00
80	99	2026-01-18 08:16:00+06	66.00
73	99	2026-01-19 14:57:00+06	100.00
53	99	2026-01-17 13:38:00+06	85.50
49	99	2026-01-25 09:47:00+06	89.00
50	99	2026-01-16 16:10:00+06	92.00
59	99	2026-01-23 14:14:00+06	73.50
76	99	2026-01-23 13:00:00+06	84.50
196	100	2026-01-09 15:38:00+06	77.00
55	100	2026-01-23 09:47:00+06	51.50
136	100	2026-01-12 14:58:00+06	90.00
154	100	2026-01-24 15:40:00+06	68.00
126	100	2026-01-24 15:48:00+06	53.50
146	100	2026-01-09 17:53:00+06	72.50
133	100	2026-01-24 16:22:00+06	78.00
218	100	2026-01-16 14:05:00+06	76.50
145	100	2026-01-16 17:17:00+06	62.50
153	100	2026-01-19 16:36:00+06	71.50
166	100	2026-01-22 10:11:00+06	35.00
192	100	2026-01-12 13:25:00+06	84.50
128	100	2026-01-12 16:58:00+06	91.50
212	100	2026-01-16 12:06:00+06	80.00
223	100	2026-01-18 15:59:00+06	100.00
202	100	2026-01-13 16:12:00+06	54.50
211	100	2026-01-13 11:33:00+06	68.00
209	100	2026-01-09 10:49:00+06	80.00
167	100	2026-01-19 09:59:00+06	79.00
186	100	2026-01-23 11:39:00+06	74.50
183	101	2026-01-14 11:34:00+06	57.50
165	101	2026-01-21 12:30:00+06	100.00
175	101	2026-01-13 08:40:00+06	58.00
159	101	2026-01-17 16:57:00+06	52.50
194	101	2026-01-23 12:09:00+06	95.50
121	101	2026-01-16 15:42:00+06	48.50
163	101	2026-01-16 11:04:00+06	93.50
207	101	2026-01-13 14:28:00+06	64.50
147	101	2026-01-19 16:18:00+06	82.00
224	101	2026-01-10 14:16:00+06	58.50
219	101	2026-01-19 14:45:00+06	100.00
195	101	2026-01-11 13:16:00+06	69.00
228	101	2026-01-22 12:54:00+06	61.50
150	101	2026-01-25 16:24:00+06	73.50
182	101	2026-01-15 17:52:00+06	75.50
170	101	2026-01-23 12:42:00+06	49.00
193	101	2026-01-25 15:59:00+06	81.50
132	101	2026-01-23 13:47:00+06	34.50
185	101	2026-01-09 11:01:00+06	28.50
184	101	2026-01-16 17:26:00+06	100.00
123	102	2026-01-10 16:11:00+06	63.00
156	102	2026-01-22 13:23:00+06	84.50
203	102	2026-01-16 14:19:00+06	48.00
173	102	2026-01-25 15:31:00+06	41.50
158	102	2026-01-25 13:02:00+06	75.00
208	102	2026-01-23 12:36:00+06	65.50
197	102	2026-01-09 15:45:00+06	63.00
226	102	2026-01-22 16:38:00+06	100.00
144	102	2026-01-25 11:23:00+06	88.50
92	102	2026-01-21 11:24:00+06	47.50
137	102	2026-01-19 14:04:00+06	84.00
139	102	2026-01-09 12:06:00+06	74.50
131	102	2026-01-14 10:46:00+06	76.50
198	102	2026-01-25 17:04:00+06	67.50
206	102	2026-01-21 10:38:00+06	67.00
142	102	2026-01-10 11:35:00+06	67.00
135	102	2026-01-13 09:54:00+06	60.00
125	102	2026-01-14 16:18:00+06	90.50
227	102	2026-01-11 11:05:00+06	81.00
225	102	2026-01-13 11:29:00+06	87.50
199	103	2026-01-24 13:05:00+06	58.00
210	103	2026-01-25 08:26:00+06	61.50
204	103	2026-01-09 12:16:00+06	62.00
216	103	2026-01-25 17:03:00+06	68.00
171	103	2026-01-13 17:36:00+06	91.50
77	103	2026-01-19 11:56:00+06	31.00
191	103	2026-01-17 16:22:00+06	79.00
201	103	2026-01-13 08:17:00+06	82.50
215	103	2026-01-10 12:46:00+06	100.00
200	103	2026-01-11 12:45:00+06	59.50
149	103	2026-01-17 16:33:00+06	75.50
222	103	2026-01-14 14:54:00+06	82.00
130	103	2026-01-16 11:18:00+06	68.00
134	103	2026-01-23 16:51:00+06	76.50
160	103	2026-01-23 12:15:00+06	96.00
162	103	2026-01-18 08:51:00+06	70.50
39	103	2026-01-09 08:04:00+06	68.00
190	103	2026-01-12 11:24:00+06	71.00
181	103	2026-01-18 10:15:00+06	83.00
45	103	2026-01-10 13:07:00+06	62.00
164	104	2026-01-15 11:42:00+06	86.50
82	105	2026-01-14 12:18:00+06	63.50
71	105	2026-01-19 10:47:00+06	84.00
14	105	2026-01-21 17:43:00+06	54.00
102	105	2026-01-17 13:47:00+06	92.00
17	105	2026-01-24 15:14:00+06	100.00
62	105	2026-01-13 08:01:00+06	64.50
12	105	2026-01-24 08:42:00+06	69.50
4	105	2026-01-17 15:15:00+06	100.00
83	105	2026-01-22 17:46:00+06	50.00
54	105	2026-01-17 12:50:00+06	71.50
85	105	2026-01-17 17:59:00+06	59.50
87	105	2026-01-22 12:09:00+06	75.50
15	105	2026-01-15 13:21:00+06	77.50
52	105	2026-01-17 14:03:00+06	68.00
37	105	2026-01-15 09:26:00+06	61.00
44	105	2026-01-09 17:56:00+06	100.00
20	105	2026-01-23 13:29:00+06	78.50
75	105	2026-01-13 09:24:00+06	95.00
68	105	2026-01-12 15:00:00+06	70.50
99	105	2026-01-21 16:24:00+06	100.00
84	105	2026-01-21 08:47:00+06	83.00
11	105	2026-01-20 15:47:00+06	100.00
38	105	2026-01-17 11:57:00+06	57.00
79	105	2026-01-24 16:35:00+06	69.50
43	105	2026-01-20 10:54:00+06	60.00
46	105	2026-01-21 16:24:00+06	71.50
95	105	2026-01-14 12:46:00+06	62.00
6	105	2026-01-14 09:24:00+06	50.50
104	105	2026-01-24 10:14:00+06	76.50
32	105	2026-01-24 09:02:00+06	67.50
35	106	2026-01-15 11:02:00+06	60.50
73	106	2026-01-19 11:25:00+06	93.00
29	106	2026-01-24 14:42:00+06	65.50
53	106	2026-01-17 08:53:00+06	68.50
49	106	2026-01-25 13:34:00+06	86.00
26	106	2026-01-25 13:51:00+06	80.00
27	106	2026-01-14 10:39:00+06	71.00
3	106	2026-01-09 11:16:00+06	67.00
50	106	2026-01-16 14:53:00+06	67.50
56	106	2026-01-09 13:52:00+06	84.00
21	106	2026-01-10 10:36:00+06	87.50
64	106	2026-01-12 10:48:00+06	62.00
10	106	2026-01-12 13:11:00+06	76.50
18	106	2026-01-25 17:01:00+06	71.00
59	106	2026-01-23 11:11:00+06	72.00
86	106	2026-01-14 12:14:00+06	71.00
2	106	2026-01-13 09:54:00+06	86.00
19	106	2026-01-10 09:48:00+06	58.00
76	106	2026-01-23 17:10:00+06	74.00
96	106	2026-01-12 12:51:00+06	68.00
62	107	2026-01-13 15:54:00+06	81.50
212	107	2026-01-16 17:27:00+06	81.50
223	107	2026-01-18 09:29:00+06	74.00
98	107	2026-01-22 08:34:00+06	75.00
214	107	2026-01-10 08:16:00+06	94.50
209	107	2026-01-09 13:47:00+06	85.50
187	107	2026-01-19 08:11:00+06	73.50
224	107	2026-01-10 08:53:00+06	57.50
219	107	2026-01-19 14:40:00+06	91.00
185	107	2026-01-09 13:47:00+06	50.00
184	107	2026-01-16 09:07:00+06	81.50
226	107	2026-01-22 08:49:00+06	100.00
206	107	2026-01-21 12:20:00+06	93.50
227	107	2026-01-11 09:26:00+06	73.00
225	107	2026-01-13 10:50:00+06	83.50
210	107	2026-01-25 11:40:00+06	61.50
216	107	2026-01-25 10:27:00+06	60.00
97	107	2026-01-21 17:43:00+06	55.50
191	107	2026-01-17 15:44:00+06	99.00
215	107	2026-01-10 13:28:00+06	82.00
222	107	2026-01-14 11:56:00+06	92.00
190	107	2026-01-12 17:09:00+06	91.50
181	107	2026-01-18 16:05:00+06	41.00
221	107	2026-01-24 14:14:00+06	66.00
91	108	2026-01-11 15:06:00+06	64.00
102	108	2026-01-17 16:19:00+06	65.00
105	108	2026-01-12 08:17:00+06	88.00
85	108	2026-01-17 11:54:00+06	85.50
87	108	2026-01-22 14:45:00+06	98.50
68	108	2026-01-12 12:34:00+06	74.50
99	108	2026-01-21 11:15:00+06	93.50
101	108	2026-01-10 13:50:00+06	100.00
89	108	2026-01-19 09:51:00+06	99.00
94	108	2026-01-20 10:50:00+06	83.50
65	108	2026-01-10 11:17:00+06	87.50
234	109	2026-01-09 16:42:00+06	60.00
166	109	2026-01-22 14:56:00+06	84.00
161	109	2026-01-09 14:22:00+06	63.50
237	109	2026-01-15 08:53:00+06	64.50
230	109	2026-01-17 08:22:00+06	67.00
239	109	2026-01-17 14:45:00+06	71.50
168	109	2026-01-13 08:33:00+06	72.50
159	109	2026-01-17 14:11:00+06	69.50
163	109	2026-01-16 09:50:00+06	85.50
232	109	2026-01-15 12:50:00+06	67.50
110	109	2026-01-24 12:48:00+06	46.50
158	109	2026-01-25 11:27:00+06	76.00
157	109	2026-01-11 14:14:00+06	78.00
240	109	2026-01-21 14:22:00+06	86.50
238	109	2026-01-22 14:19:00+06	96.00
236	109	2026-01-23 16:44:00+06	67.50
229	109	2026-01-09 11:24:00+06	70.00
233	109	2026-01-14 08:28:00+06	100.00
160	109	2026-01-23 16:50:00+06	87.00
164	109	2026-01-15 08:42:00+06	85.50
48	110	2026-01-21 10:13:00+06	81.00
120	110	2026-01-14 12:09:00+06	43.50
114	110	2026-01-19 14:18:00+06	80.00
37	110	2026-01-15 17:13:00+06	75.50
44	110	2026-01-09 12:48:00+06	81.00
38	110	2026-01-17 10:45:00+06	51.50
46	110	2026-01-21 12:58:00+06	95.00
111	110	2026-01-20 10:04:00+06	99.50
117	110	2026-01-12 11:48:00+06	85.50
118	110	2026-01-17 17:08:00+06	91.00
242	111	2026-08-26 17:23:00+06	\N
273	111	2026-09-01 14:10:00+06	\N
330	111	2026-09-04 11:57:00+06	\N
350	111	2026-09-05 10:09:00+06	\N
328	111	2026-09-02 09:09:00+06	\N
51	111	2026-09-03 11:02:00+06	\N
107	111	2026-08-24 10:34:00+06	\N
57	111	2026-09-03 15:15:00+06	\N
331	111	2026-08-24 13:13:00+06	\N
352	111	2026-08-22 09:41:00+06	\N
261	111	2026-08-22 17:44:00+06	\N
41	111	2026-08-24 12:42:00+06	\N
83	111	2026-09-02 10:13:00+06	\N
77	111	2026-08-27 08:58:00+06	\N
360	111	2026-09-04 15:50:00+06	\N
76	111	2026-08-30 13:13:00+06	\N
56	111	2026-08-30 13:24:00+06	\N
336	111	2026-08-22 16:03:00+06	\N
258	111	2026-09-07 12:13:00+06	\N
45	111	2026-08-29 13:53:00+06	\N
359	111	2026-09-05 08:27:00+06	\N
79	111	2026-08-27 10:07:00+06	\N
272	111	2026-08-24 13:31:00+06	\N
265	111	2026-08-27 16:37:00+06	\N
40	111	2026-08-24 08:27:00+06	\N
245	112	2026-09-02 14:25:00+06	98.00
82	112	2026-09-03 09:36:00+06	68.00
72	112	2026-09-05 17:23:00+06	74.50
43	112	2026-09-03 08:45:00+06	76.50
70	112	2026-08-27 15:51:00+06	55.50
39	112	2026-09-05 09:00:00+06	60.00
44	112	2026-09-02 10:23:00+06	95.50
355	112	2026-08-26 09:49:00+06	58.00
354	112	2026-09-02 17:41:00+06	54.50
356	112	2026-09-04 11:34:00+06	93.00
104	112	2026-08-26 09:56:00+06	55.00
269	112	2026-09-06 15:55:00+06	63.00
67	112	2026-08-31 09:09:00+06	47.00
81	112	2026-08-25 16:22:00+06	47.00
68	112	2026-08-22 16:13:00+06	67.00
251	112	2026-08-31 10:49:00+06	99.00
263	112	2026-09-02 14:38:00+06	49.00
60	112	2026-09-06 17:44:00+06	56.00
37	112	2026-09-06 17:57:00+06	81.00
357	112	2026-09-01 09:31:00+06	69.00
259	112	2026-08-30 08:41:00+06	76.00
252	112	2026-09-05 17:30:00+06	80.50
33	112	2026-09-03 10:21:00+06	49.50
74	112	2026-08-28 16:20:00+06	74.50
333	112	2026-08-25 14:52:00+06	87.50
335	113	2026-09-07 14:42:00+06	80.00
65	113	2026-08-28 13:10:00+06	100.00
55	113	2026-09-06 13:59:00+06	66.00
329	113	2026-09-06 11:49:00+06	53.50
353	113	2026-08-22 13:29:00+06	93.00
105	113	2026-08-25 09:28:00+06	52.00
71	113	2026-08-27 13:03:00+06	45.00
63	113	2026-09-03 11:20:00+06	56.00
73	113	2026-08-29 11:52:00+06	100.00
264	113	2026-09-07 16:13:00+06	30.50
274	113	2026-08-28 15:05:00+06	49.00
38	113	2026-09-02 12:09:00+06	74.00
246	113	2026-09-07 09:02:00+06	72.50
267	113	2026-09-06 10:54:00+06	66.00
256	113	2026-08-25 13:36:00+06	75.00
80	113	2026-08-29 09:32:00+06	63.50
244	113	2026-08-22 12:10:00+06	60.50
276	113	2026-09-05 16:46:00+06	84.50
275	113	2026-08-26 14:03:00+06	82.50
75	113	2026-08-23 14:03:00+06	82.00
84	113	2026-09-04 14:11:00+06	90.00
99	113	2026-08-29 17:13:00+06	78.50
106	113	2026-08-28 11:37:00+06	44.50
253	113	2026-08-22 12:03:00+06	70.00
50	113	2026-08-23 16:03:00+06	65.50
46	114	2026-08-22 08:59:00+06	\N
52	114	2026-09-01 16:16:00+06	\N
358	114	2026-08-28 14:24:00+06	\N
349	114	2026-09-05 08:32:00+06	\N
98	114	2026-08-31 08:18:00+06	\N
257	114	2026-08-26 17:41:00+06	\N
54	114	2026-08-24 17:58:00+06	\N
64	114	2026-08-27 15:55:00+06	\N
250	114	2026-09-04 10:30:00+06	\N
241	114	2026-08-29 13:52:00+06	\N
97	114	2026-08-28 10:15:00+06	\N
101	114	2026-08-31 10:37:00+06	\N
326	114	2026-08-26 15:28:00+06	\N
325	114	2026-08-22 13:27:00+06	\N
243	114	2026-08-24 14:42:00+06	\N
254	114	2026-09-06 09:19:00+06	\N
62	114	2026-08-30 17:54:00+06	\N
53	114	2026-09-04 11:42:00+06	\N
78	114	2026-08-23 17:24:00+06	\N
49	114	2026-08-27 11:38:00+06	\N
102	114	2026-09-06 15:51:00+06	\N
351	114	2026-08-25 15:44:00+06	\N
48	114	2026-08-23 16:53:00+06	\N
247	114	2026-09-03 15:48:00+06	\N
266	114	2026-08-26 08:08:00+06	\N
255	115	2026-09-03 13:16:00+06	\N
47	115	2026-08-27 15:43:00+06	\N
270	115	2026-08-28 13:02:00+06	\N
271	115	2026-08-29 14:43:00+06	\N
59	115	2026-08-27 15:39:00+06	\N
66	115	2026-08-25 10:22:00+06	\N
120	115	2026-09-01 10:49:00+06	\N
332	115	2026-08-25 12:36:00+06	\N
145	116	2026-09-02 15:35:00+06	\N
233	116	2026-09-07 08:09:00+06	\N
142	116	2026-08-24 17:52:00+06	\N
207	116	2026-09-05 17:48:00+06	\N
235	116	2026-09-02 11:45:00+06	\N
123	116	2026-09-07 09:25:00+06	\N
125	116	2026-09-06 15:20:00+06	\N
134	116	2026-09-06 13:42:00+06	\N
209	116	2026-09-03 13:11:00+06	\N
133	116	2026-09-03 11:29:00+06	\N
155	116	2026-08-22 12:49:00+06	\N
156	116	2026-08-24 16:56:00+06	\N
146	116	2026-08-26 08:49:00+06	\N
131	116	2026-09-01 15:19:00+06	\N
153	116	2026-09-03 11:47:00+06	\N
210	116	2026-09-07 09:05:00+06	\N
229	116	2026-09-01 13:49:00+06	\N
137	116	2026-08-31 09:03:00+06	\N
139	116	2026-09-07 16:05:00+06	\N
206	116	2026-08-27 13:15:00+06	\N
211	117	2026-08-25 10:24:00+06	43.50
130	117	2026-08-30 12:02:00+06	87.00
144	117	2026-09-02 09:58:00+06	98.00
132	117	2026-09-05 11:47:00+06	58.00
126	117	2026-09-02 11:14:00+06	69.00
237	117	2026-09-01 14:23:00+06	79.50
215	117	2026-09-03 09:49:00+06	88.00
213	117	2026-08-28 13:47:00+06	77.00
240	117	2026-09-01 12:47:00+06	85.50
231	117	2026-09-03 12:46:00+06	90.50
140	117	2026-08-24 17:49:00+06	90.00
260	118	2026-08-25 13:16:00+06	70.50
242	118	2026-08-26 11:58:00+06	62.50
27	118	2026-08-29 13:41:00+06	100.00
15	118	2026-08-29 11:24:00+06	80.00
88	118	2026-09-04 16:35:00+06	59.50
95	118	2026-08-31 09:16:00+06	75.00
51	118	2026-09-03 15:33:00+06	72.50
107	118	2026-08-24 16:12:00+06	54.50
57	118	2026-09-03 13:14:00+06	60.50
261	118	2026-08-22 17:52:00+06	87.50
41	118	2026-08-24 08:06:00+06	91.00
83	118	2026-09-02 10:41:00+06	81.00
77	118	2026-08-27 12:47:00+06	66.00
32	118	2026-09-01 09:15:00+06	57.50
111	118	2026-08-26 16:11:00+06	95.50
76	118	2026-08-30 14:07:00+06	97.00
56	118	2026-08-30 17:36:00+06	70.50
258	118	2026-09-07 09:57:00+06	77.50
45	118	2026-08-29 15:54:00+06	76.00
116	118	2026-09-02 09:30:00+06	69.00
29	118	2026-08-29 12:16:00+06	43.50
79	118	2026-08-27 11:44:00+06	86.50
85	118	2026-08-28 17:34:00+06	100.00
40	118	2026-08-24 10:26:00+06	60.00
245	118	2026-09-02 10:03:00+06	77.00
82	118	2026-09-03 16:29:00+06	100.00
72	118	2026-09-05 14:59:00+06	66.00
115	118	2026-09-04 15:48:00+06	97.00
26	118	2026-09-01 11:42:00+06	89.00
43	118	2026-09-03 13:49:00+06	73.50
118	119	2026-09-05 14:00:00+06	\N
70	119	2026-08-27 09:35:00+06	\N
34	119	2026-08-31 14:44:00+06	\N
25	119	2026-09-05 14:32:00+06	\N
39	119	2026-09-05 08:57:00+06	\N
44	119	2026-09-02 16:55:00+06	\N
113	119	2026-09-07 17:27:00+06	\N
87	119	2026-09-02 10:19:00+06	\N
103	119	2026-08-25 14:04:00+06	\N
104	119	2026-08-26 17:08:00+06	\N
117	119	2026-08-27 15:01:00+06	\N
67	119	2026-08-31 12:46:00+06	\N
81	119	2026-08-25 16:23:00+06	\N
68	119	2026-08-22 17:26:00+06	\N
251	119	2026-08-31 14:57:00+06	\N
60	119	2026-09-06 13:23:00+06	\N
37	119	2026-09-06 11:38:00+06	\N
259	119	2026-08-30 15:14:00+06	\N
252	119	2026-09-05 10:27:00+06	\N
33	119	2026-09-03 17:14:00+06	\N
28	119	2026-08-28 13:29:00+06	\N
74	119	2026-08-28 16:01:00+06	\N
55	119	2026-09-06 16:29:00+06	\N
105	119	2026-08-25 14:46:00+06	\N
71	119	2026-08-27 16:36:00+06	\N
93	119	2026-08-22 16:39:00+06	\N
63	119	2026-09-03 16:14:00+06	\N
73	119	2026-08-29 15:27:00+06	\N
61	119	2026-09-05 14:32:00+06	\N
264	119	2026-09-07 15:36:00+06	\N
38	120	2026-09-02 16:46:00+06	\N
256	120	2026-08-25 11:32:00+06	\N
80	120	2026-08-29 12:44:00+06	\N
96	120	2026-08-29 16:36:00+06	\N
244	120	2026-08-22 17:55:00+06	\N
75	120	2026-08-23 12:13:00+06	\N
84	120	2026-09-04 11:29:00+06	\N
99	120	2026-08-29 08:00:00+06	\N
106	120	2026-08-28 15:00:00+06	\N
253	120	2026-08-22 12:36:00+06	\N
50	120	2026-08-23 08:48:00+06	\N
46	120	2026-08-22 12:44:00+06	\N
52	120	2026-09-01 14:07:00+06	\N
130	120	2026-08-30 11:41:00+06	\N
89	120	2026-09-05 14:21:00+06	\N
98	120	2026-08-31 09:52:00+06	\N
257	120	2026-08-26 10:35:00+06	\N
35	120	2026-08-24 16:59:00+06	\N
54	120	2026-08-24 13:23:00+06	\N
64	120	2026-08-27 13:59:00+06	\N
250	120	2026-09-04 11:09:00+06	\N
241	120	2026-08-29 17:21:00+06	\N
114	120	2026-08-23 09:26:00+06	\N
94	120	2026-09-06 11:24:00+06	\N
91	120	2026-08-30 10:08:00+06	\N
97	120	2026-08-28 14:01:00+06	\N
101	120	2026-08-31 13:53:00+06	\N
30	120	2026-08-22 17:34:00+06	\N
243	120	2026-08-24 12:14:00+06	\N
254	120	2026-09-06 13:00:00+06	\N
53	121	2026-09-04 10:49:00+06	94.00
78	121	2026-08-23 08:52:00+06	59.50
49	121	2026-08-27 17:24:00+06	82.00
102	121	2026-09-06 10:29:00+06	74.50
48	121	2026-08-23 13:28:00+06	78.00
247	121	2026-09-03 15:48:00+06	69.50
92	121	2026-08-27 16:26:00+06	69.50
255	121	2026-09-03 12:40:00+06	89.00
59	121	2026-08-27 09:21:00+06	51.00
66	121	2026-08-25 15:47:00+06	82.50
120	121	2026-09-01 14:44:00+06	64.00
142	122	2026-08-24 17:22:00+06	99.00
135	122	2026-08-26 09:12:00+06	71.00
123	122	2026-09-07 14:26:00+06	91.50
129	122	2026-08-25 17:10:00+06	74.50
134	122	2026-09-06 12:14:00+06	55.50
141	122	2026-09-07 10:16:00+06	38.50
137	122	2026-08-31 10:52:00+06	70.00
121	122	2026-09-03 13:06:00+06	80.50
128	122	2026-08-24 10:45:00+06	72.00
132	122	2026-09-05 14:04:00+06	65.50
126	122	2026-09-02 08:03:00+06	52.00
136	122	2026-08-26 17:29:00+06	76.00
140	122	2026-08-24 14:43:00+06	71.00
260	123	2026-08-25 08:15:00+06	\N
273	123	2026-09-01 13:54:00+06	\N
281	123	2026-08-23 15:16:00+06	\N
88	123	2026-09-04 15:03:00+06	\N
350	123	2026-09-05 13:05:00+06	\N
292	123	2026-09-02 10:20:00+06	\N
95	123	2026-08-31 08:28:00+06	\N
107	123	2026-08-24 14:38:00+06	\N
295	123	2026-08-23 17:32:00+06	\N
291	123	2026-08-30 15:14:00+06	\N
352	123	2026-08-22 14:24:00+06	\N
261	123	2026-08-22 17:41:00+06	\N
298	123	2026-09-07 17:24:00+06	\N
284	123	2026-09-04 13:24:00+06	\N
289	123	2026-09-05 13:44:00+06	\N
313	123	2026-08-29 17:38:00+06	\N
293	123	2026-08-22 08:53:00+06	\N
258	123	2026-09-07 12:27:00+06	\N
359	123	2026-09-05 09:02:00+06	\N
272	123	2026-08-24 11:09:00+06	\N
265	124	2026-08-27 08:16:00+06	61.50
85	124	2026-08-28 09:24:00+06	79.00
245	124	2026-09-02 17:15:00+06	63.00
72	124	2026-09-05 17:56:00+06	47.00
290	124	2026-08-29 13:27:00+06	62.00
320	124	2026-08-24 16:04:00+06	27.00
70	124	2026-08-27 10:23:00+06	44.50
86	124	2026-09-07 08:45:00+06	59.50
354	124	2026-09-02 11:16:00+06	76.00
300	124	2026-08-23 16:32:00+06	73.00
87	124	2026-09-02 13:27:00+06	100.00
103	124	2026-08-25 10:04:00+06	90.50
356	124	2026-09-04 12:29:00+06	46.50
104	124	2026-08-26 16:29:00+06	42.00
269	124	2026-09-06 15:36:00+06	79.50
323	124	2026-08-22 17:06:00+06	52.00
67	124	2026-08-31 16:14:00+06	63.50
319	124	2026-08-23 15:02:00+06	42.00
68	124	2026-08-22 15:20:00+06	64.50
251	124	2026-08-31 16:47:00+06	83.50
263	125	2026-09-02 12:24:00+06	75.00
324	125	2026-08-25 15:07:00+06	87.00
278	125	2026-09-01 13:31:00+06	68.00
357	125	2026-09-01 08:05:00+06	70.50
322	125	2026-08-23 09:46:00+06	72.00
259	125	2026-08-30 11:41:00+06	76.50
286	125	2026-09-01 13:10:00+06	81.50
252	125	2026-09-05 13:46:00+06	52.00
318	125	2026-09-06 12:21:00+06	72.50
315	125	2026-09-06 15:00:00+06	51.00
65	125	2026-08-28 08:17:00+06	100.00
287	125	2026-08-25 12:15:00+06	54.00
353	125	2026-08-22 08:52:00+06	97.50
105	125	2026-08-25 17:50:00+06	98.50
299	125	2026-08-26 08:37:00+06	84.00
71	125	2026-08-27 12:12:00+06	43.50
93	125	2026-08-22 15:16:00+06	54.50
63	125	2026-09-03 11:16:00+06	95.00
61	125	2026-09-05 10:12:00+06	59.50
264	125	2026-09-07 10:32:00+06	52.00
274	126	2026-08-28 12:05:00+06	\N
246	126	2026-09-07 12:59:00+06	\N
296	126	2026-09-02 17:50:00+06	\N
267	126	2026-09-06 17:28:00+06	\N
256	126	2026-08-25 08:00:00+06	\N
96	126	2026-08-29 09:09:00+06	\N
244	126	2026-08-22 17:25:00+06	\N
276	126	2026-09-05 09:37:00+06	\N
275	126	2026-08-26 12:49:00+06	\N
99	126	2026-08-29 12:55:00+06	\N
253	126	2026-08-22 16:58:00+06	\N
280	126	2026-08-22 15:29:00+06	\N
358	126	2026-08-28 08:38:00+06	\N
288	126	2026-09-02 08:21:00+06	\N
277	126	2026-09-03 13:23:00+06	\N
349	126	2026-09-05 10:00:00+06	\N
89	126	2026-09-05 16:56:00+06	\N
282	126	2026-09-03 10:30:00+06	\N
98	126	2026-08-31 13:47:00+06	\N
257	126	2026-08-26 13:54:00+06	\N
316	127	2026-09-05 12:30:00+06	38.00
64	127	2026-08-27 17:46:00+06	68.00
250	127	2026-09-04 16:20:00+06	86.00
294	127	2026-09-05 17:36:00+06	57.50
241	127	2026-08-29 15:46:00+06	62.00
94	127	2026-09-06 17:03:00+06	72.50
97	127	2026-08-28 10:52:00+06	86.50
101	127	2026-08-31 15:45:00+06	95.50
243	127	2026-08-24 15:09:00+06	54.50
254	127	2026-09-06 10:30:00+06	91.00
62	127	2026-08-30 14:05:00+06	55.00
102	127	2026-09-06 17:38:00+06	100.00
351	127	2026-08-25 08:52:00+06	90.00
247	127	2026-09-03 16:30:00+06	63.50
92	127	2026-08-27 10:37:00+06	66.00
321	127	2026-09-05 10:37:00+06	99.00
314	127	2026-08-30 17:31:00+06	62.50
270	127	2026-08-28 16:20:00+06	53.50
271	127	2026-08-29 08:54:00+06	95.00
66	127	2026-08-25 08:42:00+06	52.00
230	128	2026-08-29 17:38:00+06	67.50
204	129	2026-08-26 08:40:00+06	100.00
233	129	2026-09-07 15:05:00+06	77.50
150	129	2026-08-30 13:18:00+06	67.00
135	129	2026-08-26 11:25:00+06	63.00
232	129	2026-09-05 15:18:00+06	93.50
166	129	2026-08-25 09:56:00+06	39.00
236	129	2026-09-06 12:27:00+06	59.50
125	129	2026-09-06 17:44:00+06	56.50
201	129	2026-08-23 16:39:00+06	60.50
129	129	2026-08-25 12:29:00+06	78.50
172	129	2026-08-22 11:03:00+06	64.50
134	129	2026-09-06 15:39:00+06	97.50
176	129	2026-08-23 13:10:00+06	61.50
133	129	2026-09-03 12:42:00+06	71.50
156	129	2026-08-24 08:11:00+06	100.00
160	129	2026-08-25 11:46:00+06	68.00
146	129	2026-08-26 09:01:00+06	62.00
158	129	2026-08-26 10:52:00+06	100.00
200	129	2026-08-27 13:12:00+06	70.50
153	129	2026-09-03 09:03:00+06	100.00
229	129	2026-09-01 12:55:00+06	71.50
124	129	2026-08-27 09:56:00+06	47.00
157	129	2026-09-05 11:21:00+06	69.00
137	129	2026-08-31 08:14:00+06	90.50
203	129	2026-08-28 08:09:00+06	71.50
168	129	2026-08-28 13:52:00+06	66.00
162	129	2026-09-04 13:38:00+06	62.50
139	129	2026-09-07 16:36:00+06	88.50
121	129	2026-09-03 12:51:00+06	67.50
170	129	2026-08-31 11:29:00+06	66.00
171	130	2026-09-04 17:07:00+06	70.00
197	130	2026-09-05 16:51:00+06	59.00
239	130	2026-08-24 12:52:00+06	100.00
128	130	2026-08-24 17:21:00+06	74.00
144	130	2026-09-02 14:54:00+06	100.00
198	130	2026-08-26 15:17:00+06	63.00
196	130	2026-09-04 11:49:00+06	91.50
126	130	2026-09-02 09:33:00+06	60.00
237	130	2026-09-01 15:50:00+06	65.50
202	130	2026-09-01 15:38:00+06	80.00
193	130	2026-08-28 08:57:00+06	86.50
149	130	2026-08-23 15:58:00+06	72.50
240	130	2026-09-01 16:32:00+06	86.50
136	130	2026-08-26 10:26:00+06	100.00
231	130	2026-09-03 09:18:00+06	83.00
199	130	2026-08-23 10:33:00+06	75.00
163	130	2026-08-29 09:07:00+06	92.50
140	130	2026-08-24 15:44:00+06	89.50
165	130	2026-08-27 17:20:00+06	85.00
273	131	2026-09-01 17:19:00+06	90.50
281	131	2026-08-23 11:55:00+06	80.50
1	131	2026-08-26 10:10:00+06	63.50
154	131	2026-09-05 17:22:00+06	49.00
352	131	2026-08-22 08:43:00+06	64.00
284	131	2026-09-04 13:59:00+06	96.00
360	131	2026-09-04 11:02:00+06	74.50
12	131	2026-09-06 14:55:00+06	80.00
359	131	2026-09-05 13:49:00+06	100.00
272	131	2026-08-24 17:30:00+06	68.50
265	131	2026-08-27 16:43:00+06	83.00
236	131	2026-09-06 14:10:00+06	68.00
283	131	2026-08-25 09:13:00+06	50.50
355	131	2026-08-26 16:12:00+06	100.00
354	131	2026-09-02 08:12:00+06	93.00
356	131	2026-09-04 14:11:00+06	83.00
269	131	2026-09-06 12:37:00+06	100.00
2	131	2026-08-25 11:55:00+06	100.00
278	131	2026-09-01 08:14:00+06	56.50
9	131	2026-08-22 16:05:00+06	95.50
357	131	2026-09-01 08:39:00+06	51.50
286	131	2026-09-01 16:26:00+06	95.00
287	131	2026-08-25 10:52:00+06	78.50
4	131	2026-09-03 11:56:00+06	79.00
274	131	2026-08-28 09:39:00+06	78.00
267	132	2026-09-06 11:18:00+06	\N
276	132	2026-09-05 12:41:00+06	\N
275	132	2026-08-26 09:37:00+06	\N
280	132	2026-08-22 17:44:00+06	\N
358	132	2026-08-28 14:07:00+06	\N
5	132	2026-08-24 12:39:00+06	\N
279	132	2026-08-24 08:14:00+06	\N
288	132	2026-09-02 11:23:00+06	\N
277	132	2026-09-03 11:03:00+06	\N
349	132	2026-09-05 12:35:00+06	\N
3	132	2026-08-26 16:45:00+06	\N
351	132	2026-08-25 08:59:00+06	\N
266	132	2026-08-26 13:05:00+06	\N
271	132	2026-08-29 15:38:00+06	\N
11	132	2026-09-07 12:31:00+06	\N
10	132	2026-09-07 09:15:00+06	\N
6	132	2026-08-28 14:30:00+06	\N
150	133	2026-08-30 11:04:00+06	51.50
232	133	2026-09-05 11:22:00+06	79.50
235	133	2026-09-02 09:33:00+06	80.50
159	133	2026-08-27 17:41:00+06	73.50
155	133	2026-08-22 11:19:00+06	70.50
156	133	2026-08-24 16:28:00+06	92.00
160	133	2026-08-25 17:01:00+06	88.50
234	133	2026-09-07 17:09:00+06	70.50
158	133	2026-08-26 16:29:00+06	85.00
164	133	2026-08-28 14:43:00+06	63.50
229	133	2026-09-01 14:25:00+06	80.50
157	133	2026-09-05 11:04:00+06	82.50
168	133	2026-08-28 12:37:00+06	77.00
151	133	2026-09-03 08:12:00+06	34.50
147	133	2026-08-29 16:54:00+06	58.50
237	133	2026-09-01 12:59:00+06	47.50
240	133	2026-09-01 10:52:00+06	96.50
231	133	2026-09-03 14:14:00+06	93.50
163	133	2026-08-29 10:45:00+06	72.00
165	133	2026-08-27 16:47:00+06	74.00
27	134	2026-08-29 17:20:00+06	100.00
15	134	2026-08-29 08:54:00+06	69.00
14	134	2026-08-31 12:55:00+06	85.00
88	134	2026-09-04 14:13:00+06	87.50
292	134	2026-09-02 10:46:00+06	67.00
95	134	2026-08-31 10:23:00+06	77.00
348	134	2026-08-29 09:32:00+06	79.50
1	134	2026-08-26 15:30:00+06	70.00
295	134	2026-08-23 15:14:00+06	56.00
291	134	2026-08-30 15:36:00+06	56.00
298	134	2026-09-07 14:49:00+06	80.50
337	134	2026-08-26 08:20:00+06	51.50
346	134	2026-08-31 14:04:00+06	65.00
32	134	2026-09-01 08:13:00+06	65.50
289	134	2026-09-05 11:33:00+06	66.50
313	134	2026-08-29 09:42:00+06	60.50
111	134	2026-08-26 11:57:00+06	97.00
293	134	2026-08-22 16:55:00+06	63.00
12	134	2026-09-06 14:09:00+06	85.50
45	134	2026-08-29 14:15:00+06	70.00
310	134	2026-08-28 10:47:00+06	72.50
116	134	2026-09-02 14:55:00+06	55.00
29	134	2026-08-29 09:37:00+06	61.00
19	134	2026-08-27 10:11:00+06	66.00
85	134	2026-08-28 16:47:00+06	92.00
40	134	2026-08-24 08:09:00+06	72.50
20	134	2026-08-24 12:31:00+06	88.50
338	134	2026-08-30 16:32:00+06	66.00
307	134	2026-09-03 12:55:00+06	92.00
185	134	2026-08-27 16:11:00+06	72.50
115	135	2026-09-04 10:03:00+06	94.50
26	135	2026-09-01 10:54:00+06	96.50
290	135	2026-08-29 12:56:00+06	54.50
320	135	2026-08-24 15:11:00+06	70.50
309	135	2026-09-06 17:07:00+06	83.50
118	135	2026-09-05 17:51:00+06	90.00
308	135	2026-08-31 14:20:00+06	68.00
86	135	2026-09-07 16:13:00+06	84.00
25	135	2026-09-05 14:56:00+06	54.50
44	135	2026-09-02 08:59:00+06	76.00
113	135	2026-09-07 14:54:00+06	74.00
300	135	2026-08-23 10:27:00+06	100.00
87	135	2026-09-02 16:04:00+06	100.00
345	135	2026-08-25 13:36:00+06	74.50
341	135	2026-09-06 17:28:00+06	72.50
117	135	2026-08-27 15:22:00+06	67.50
323	135	2026-08-22 16:42:00+06	66.00
22	135	2026-08-27 08:53:00+06	90.50
2	135	2026-08-25 16:27:00+06	80.00
319	135	2026-08-23 14:31:00+06	47.50
324	135	2026-08-25 11:47:00+06	44.50
24	135	2026-09-01 10:48:00+06	91.50
304	135	2026-08-31 16:41:00+06	40.50
37	135	2026-09-06 10:39:00+06	85.50
322	135	2026-08-23 14:56:00+06	51.50
318	135	2026-09-06 17:12:00+06	70.00
33	135	2026-09-03 17:44:00+06	58.50
315	135	2026-09-06 10:12:00+06	65.50
299	135	2026-08-26 10:24:00+06	100.00
305	135	2026-08-25 11:56:00+06	62.50
4	136	2026-09-03 15:21:00+06	\N
339	136	2026-09-02 17:10:00+06	\N
93	136	2026-08-22 16:13:00+06	\N
38	136	2026-09-02 12:27:00+06	\N
301	136	2026-08-22 08:24:00+06	\N
13	136	2026-09-06 14:41:00+06	\N
302	136	2026-08-23 11:13:00+06	\N
296	136	2026-09-02 16:33:00+06	\N
96	136	2026-08-29 12:08:00+06	\N
110	136	2026-08-24 16:15:00+06	\N
197	136	2026-09-05 15:53:00+06	\N
46	136	2026-08-22 08:46:00+06	\N
17	136	2026-08-30 14:51:00+06	\N
5	136	2026-08-24 15:30:00+06	\N
342	136	2026-09-04 13:09:00+06	\N
89	136	2026-09-05 08:28:00+06	\N
35	136	2026-08-24 08:15:00+06	\N
3	136	2026-08-26 16:31:00+06	\N
189	136	2026-09-04 13:56:00+06	\N
316	136	2026-09-05 09:34:00+06	\N
294	136	2026-09-05 10:57:00+06	\N
114	136	2026-08-23 14:22:00+06	\N
94	136	2026-09-06 08:40:00+06	\N
91	136	2026-08-30 17:56:00+06	\N
311	136	2026-09-02 12:00:00+06	\N
30	136	2026-08-22 16:13:00+06	\N
18	136	2026-08-30 09:59:00+06	\N
21	136	2026-08-22 13:46:00+06	\N
303	136	2026-08-27 10:34:00+06	\N
48	136	2026-08-23 10:13:00+06	\N
92	137	2026-08-27 17:11:00+06	\N
16	137	2026-08-24 14:46:00+06	\N
344	137	2026-08-26 11:19:00+06	\N
340	137	2026-09-01 16:01:00+06	\N
321	137	2026-09-05 13:49:00+06	\N
314	137	2026-08-30 10:43:00+06	\N
47	137	2026-08-27 17:47:00+06	\N
120	137	2026-09-01 17:42:00+06	\N
10	137	2026-09-07 14:12:00+06	\N
204	138	2026-08-26 15:09:00+06	\N
201	138	2026-08-23 15:25:00+06	\N
172	138	2026-08-22 09:39:00+06	\N
176	138	2026-08-23 10:07:00+06	\N
179	138	2026-09-04 08:32:00+06	\N
203	138	2026-08-28 13:34:00+06	\N
169	138	2026-08-29 14:18:00+06	\N
170	138	2026-08-31 13:30:00+06	\N
171	138	2026-09-04 10:47:00+06	\N
52	138	2026-09-01 09:24:00+06	\N
198	138	2026-08-26 16:49:00+06	\N
193	138	2026-08-28 12:35:00+06	\N
199	138	2026-08-23 12:46:00+06	\N
15	139	2026-08-29 15:40:00+06	65.50
14	139	2026-08-31 15:50:00+06	74.50
225	139	2026-08-25 12:46:00+06	46.50
328	139	2026-09-02 12:46:00+06	80.00
348	139	2026-08-29 09:15:00+06	40.00
51	139	2026-09-03 15:59:00+06	48.50
57	139	2026-09-03 10:36:00+06	65.50
331	139	2026-08-24 16:54:00+06	49.00
83	139	2026-09-02 11:04:00+06	61.50
337	139	2026-08-26 14:30:00+06	66.00
77	139	2026-08-27 17:39:00+06	79.50
346	139	2026-08-31 09:34:00+06	60.50
347	139	2026-08-30 16:01:00+06	77.00
76	139	2026-08-30 10:28:00+06	100.00
56	139	2026-08-30 17:24:00+06	83.00
336	139	2026-08-22 17:05:00+06	58.50
310	139	2026-08-28 09:34:00+06	90.50
79	139	2026-08-27 17:07:00+06	68.50
19	139	2026-08-27 15:06:00+06	93.50
20	139	2026-08-24 15:16:00+06	90.50
338	140	2026-08-30 08:58:00+06	55.00
307	140	2026-09-03 17:14:00+06	68.00
82	140	2026-09-03 13:30:00+06	100.00
309	140	2026-09-06 09:18:00+06	100.00
308	140	2026-08-31 12:55:00+06	100.00
343	140	2026-08-30 11:57:00+06	51.50
341	140	2026-09-06 17:59:00+06	61.50
22	140	2026-08-27 12:24:00+06	90.50
216	140	2026-09-04 13:05:00+06	81.00
81	140	2026-08-25 08:54:00+06	48.00
24	140	2026-09-01 14:18:00+06	100.00
60	140	2026-09-06 08:04:00+06	27.50
304	140	2026-08-31 13:13:00+06	44.00
74	140	2026-08-28 10:44:00+06	86.00
333	140	2026-08-25 12:22:00+06	75.00
55	140	2026-09-06 10:00:00+06	55.50
329	140	2026-09-06 10:34:00+06	56.00
305	140	2026-08-25 10:02:00+06	51.00
339	140	2026-09-02 17:12:00+06	83.00
73	140	2026-08-29 16:57:00+06	90.50
301	141	2026-08-22 09:11:00+06	98.50
13	141	2026-09-06 11:37:00+06	77.00
302	141	2026-08-23 11:42:00+06	63.50
80	141	2026-08-29 12:40:00+06	80.50
75	141	2026-08-23 13:42:00+06	100.00
84	141	2026-09-04 12:19:00+06	75.50
50	141	2026-08-23 13:26:00+06	71.50
17	141	2026-08-30 13:19:00+06	85.00
52	141	2026-09-01 10:51:00+06	49.50
54	141	2026-08-24 16:58:00+06	95.00
334	141	2026-08-24 15:14:00+06	29.50
311	141	2026-09-02 11:50:00+06	67.00
326	141	2026-08-26 17:28:00+06	68.50
325	141	2026-08-22 08:26:00+06	72.50
53	141	2026-09-04 14:50:00+06	75.50
18	141	2026-08-30 17:37:00+06	82.00
21	141	2026-08-22 14:46:00+06	100.00
303	141	2026-08-27 09:37:00+06	55.00
78	141	2026-08-23 12:51:00+06	77.00
49	141	2026-08-27 16:23:00+06	62.00
16	142	2026-08-24 15:09:00+06	31.50
344	142	2026-08-26 10:27:00+06	57.50
340	142	2026-09-01 13:26:00+06	71.00
23	142	2026-08-24 09:49:00+06	65.00
59	142	2026-08-27 12:48:00+06	83.50
332	142	2026-08-25 17:11:00+06	72.00
228	143	2026-08-22 16:27:00+06	\N
227	143	2026-09-02 08:47:00+06	\N
207	143	2026-09-05 13:56:00+06	\N
219	143	2026-09-07 12:02:00+06	\N
209	143	2026-09-03 12:05:00+06	\N
222	143	2026-08-28 10:19:00+06	\N
220	143	2026-08-29 08:38:00+06	\N
205	143	2026-09-07 13:58:00+06	\N
182	143	2026-08-29 13:49:00+06	\N
208	143	2026-09-02 11:38:00+06	\N
186	143	2026-08-22 15:37:00+06	\N
224	143	2026-09-05 16:23:00+06	\N
206	143	2026-08-27 08:10:00+06	\N
211	143	2026-08-25 16:19:00+06	\N
214	143	2026-08-31 12:29:00+06	\N
189	143	2026-09-04 14:07:00+06	\N
184	143	2026-08-28 10:29:00+06	\N
215	143	2026-09-03 08:10:00+06	\N
213	143	2026-08-28 09:59:00+06	\N
191	143	2026-08-25 15:06:00+06	\N
221	143	2026-08-26 08:31:00+06	\N
223	143	2026-08-22 10:27:00+06	\N
192	143	2026-08-28 12:18:00+06	\N
218	143	2026-09-02 12:41:00+06	\N
27	144	2026-08-29 13:32:00+06	\N
88	144	2026-09-04 13:03:00+06	\N
292	144	2026-09-02 16:22:00+06	\N
95	144	2026-08-31 10:44:00+06	\N
107	144	2026-08-24 12:46:00+06	\N
295	144	2026-08-23 17:02:00+06	\N
291	144	2026-08-30 08:03:00+06	\N
298	144	2026-09-07 12:36:00+06	\N
83	144	2026-09-02 14:12:00+06	\N
32	144	2026-09-01 11:10:00+06	\N
289	144	2026-09-05 15:05:00+06	\N
313	144	2026-08-29 12:07:00+06	\N
293	144	2026-08-22 13:11:00+06	\N
29	144	2026-08-29 08:39:00+06	\N
85	144	2026-08-28 12:06:00+06	\N
72	144	2026-09-05 17:28:00+06	\N
26	144	2026-09-01 17:00:00+06	\N
290	144	2026-08-29 14:08:00+06	\N
320	144	2026-08-24 09:18:00+06	\N
70	144	2026-08-27 17:43:00+06	\N
34	144	2026-08-31 08:41:00+06	\N
86	144	2026-09-07 15:17:00+06	\N
25	144	2026-09-05 12:29:00+06	\N
178	144	2026-09-07 10:37:00+06	\N
300	144	2026-08-23 09:46:00+06	\N
87	145	2026-09-02 11:42:00+06	72.00
103	145	2026-08-25 12:45:00+06	69.00
104	145	2026-08-26 16:18:00+06	46.00
323	145	2026-08-22 15:44:00+06	60.00
67	145	2026-08-31 08:11:00+06	67.50
319	145	2026-08-23 10:53:00+06	72.50
68	145	2026-08-22 09:00:00+06	69.00
324	145	2026-08-25 17:29:00+06	45.00
322	145	2026-08-23 13:20:00+06	53.00
318	145	2026-09-06 13:06:00+06	63.50
33	145	2026-09-03 13:28:00+06	55.50
315	145	2026-09-06 09:42:00+06	38.50
28	145	2026-08-28 08:09:00+06	24.00
65	145	2026-08-28 11:18:00+06	74.50
105	145	2026-08-25 09:51:00+06	56.50
299	145	2026-08-26 10:06:00+06	85.50
71	145	2026-08-27 08:27:00+06	80.50
93	145	2026-08-22 15:35:00+06	48.00
63	145	2026-09-03 11:35:00+06	55.00
61	145	2026-09-05 13:16:00+06	69.00
296	145	2026-09-02 16:58:00+06	92.50
96	145	2026-08-29 14:57:00+06	66.00
99	145	2026-08-29 11:26:00+06	100.00
106	145	2026-08-28 14:48:00+06	61.50
89	145	2026-09-05 14:39:00+06	51.50
98	146	2026-08-31 17:01:00+06	50.00
35	146	2026-08-24 12:45:00+06	59.50
316	146	2026-09-05 16:14:00+06	69.00
64	146	2026-08-27 17:38:00+06	56.00
294	146	2026-09-05 16:58:00+06	48.50
94	146	2026-09-06 09:18:00+06	78.00
91	146	2026-08-30 08:26:00+06	57.50
175	146	2026-08-22 09:59:00+06	51.50
97	146	2026-08-28 17:28:00+06	44.50
101	146	2026-08-31 08:02:00+06	85.50
30	146	2026-08-22 11:45:00+06	64.00
62	146	2026-08-30 14:29:00+06	66.00
102	146	2026-09-06 10:39:00+06	52.50
92	146	2026-08-27 17:44:00+06	82.50
321	146	2026-09-05 14:07:00+06	55.50
314	146	2026-08-30 16:02:00+06	46.00
66	146	2026-08-25 14:34:00+06	47.00
204	147	2026-08-26 13:35:00+06	\N
201	147	2026-08-23 09:01:00+06	\N
176	147	2026-08-23 12:08:00+06	\N
177	147	2026-09-06 16:36:00+06	\N
200	147	2026-08-27 11:58:00+06	\N
203	147	2026-08-28 15:37:00+06	\N
170	147	2026-08-31 14:52:00+06	\N
171	147	2026-09-04 14:14:00+06	\N
196	147	2026-09-04 10:24:00+06	\N
202	147	2026-09-01 14:17:00+06	\N
193	147	2026-08-28 14:16:00+06	\N
199	147	2026-08-23 10:07:00+06	\N
195	147	2026-08-28 11:48:00+06	\N
260	148	2026-08-25 14:53:00+06	59.00
242	148	2026-08-26 14:25:00+06	47.50
273	148	2026-09-01 13:26:00+06	59.00
281	148	2026-08-23 17:37:00+06	98.00
88	148	2026-09-04 12:23:00+06	43.00
330	148	2026-09-04 17:10:00+06	64.00
292	148	2026-09-02 08:31:00+06	31.50
328	148	2026-09-02 13:49:00+06	56.00
348	148	2026-08-29 08:14:00+06	99.50
295	148	2026-08-23 15:15:00+06	54.50
291	148	2026-08-30 11:05:00+06	57.50
331	148	2026-08-24 13:19:00+06	51.50
261	148	2026-08-22 09:55:00+06	89.00
298	148	2026-09-07 16:17:00+06	83.00
284	148	2026-09-04 15:51:00+06	83.00
337	148	2026-08-26 13:26:00+06	34.50
346	148	2026-08-31 10:29:00+06	37.00
289	148	2026-09-05 14:40:00+06	76.00
313	148	2026-08-29 11:11:00+06	44.00
111	148	2026-08-26 12:43:00+06	90.50
293	148	2026-08-22 13:27:00+06	71.00
347	148	2026-08-30 17:27:00+06	75.00
336	148	2026-08-22 12:18:00+06	37.00
258	148	2026-09-07 17:17:00+06	79.50
310	148	2026-08-28 09:43:00+06	97.00
116	148	2026-09-02 13:35:00+06	45.00
272	148	2026-08-24 09:39:00+06	75.50
265	148	2026-08-27 13:13:00+06	77.50
245	148	2026-09-02 15:46:00+06	58.00
338	148	2026-08-30 09:20:00+06	47.50
307	149	2026-09-03 08:17:00+06	58.50
115	149	2026-09-04 12:59:00+06	84.00
283	149	2026-08-25 08:23:00+06	65.50
290	149	2026-08-29 12:15:00+06	45.00
309	149	2026-09-06 16:59:00+06	98.50
118	149	2026-09-05 11:05:00+06	100.00
129	149	2026-08-25 13:42:00+06	96.50
308	149	2026-08-31 15:23:00+06	62.50
178	149	2026-09-07 14:07:00+06	44.50
172	149	2026-08-22 12:46:00+06	69.00
113	149	2026-09-07 17:52:00+06	100.00
300	149	2026-08-23 13:16:00+06	92.50
343	149	2026-08-30 11:57:00+06	30.00
345	149	2026-08-25 15:15:00+06	63.50
341	149	2026-09-06 09:01:00+06	88.50
141	149	2026-09-07 15:15:00+06	58.50
117	149	2026-08-27 15:29:00+06	58.00
269	149	2026-09-06 16:33:00+06	93.50
323	149	2026-08-22 10:55:00+06	82.50
251	149	2026-08-31 16:12:00+06	97.50
263	149	2026-09-02 08:39:00+06	77.00
324	149	2026-08-25 12:08:00+06	54.50
278	149	2026-09-01 16:10:00+06	48.50
304	149	2026-08-31 14:58:00+06	52.50
152	149	2026-09-05 16:02:00+06	48.00
322	149	2026-08-23 10:09:00+06	64.50
259	149	2026-08-30 15:04:00+06	97.50
286	149	2026-09-01 16:59:00+06	70.00
252	149	2026-09-05 09:37:00+06	86.50
318	149	2026-09-06 11:20:00+06	73.00
315	150	2026-09-06 10:24:00+06	\N
333	150	2026-08-25 15:59:00+06	\N
335	150	2026-09-07 15:59:00+06	\N
179	150	2026-09-04 10:10:00+06	\N
287	150	2026-08-25 17:23:00+06	\N
122	150	2026-08-31 15:56:00+06	\N
329	150	2026-09-06 17:23:00+06	\N
299	150	2026-08-26 09:00:00+06	\N
305	150	2026-08-25 09:56:00+06	\N
339	150	2026-09-02 15:23:00+06	\N
264	150	2026-09-07 09:56:00+06	\N
301	150	2026-08-22 17:43:00+06	\N
302	150	2026-08-23 17:32:00+06	\N
246	150	2026-09-07 14:52:00+06	\N
296	150	2026-09-02 17:01:00+06	\N
267	150	2026-09-06 12:15:00+06	\N
256	150	2026-08-25 17:47:00+06	\N
244	150	2026-08-22 15:41:00+06	\N
110	150	2026-08-24 13:55:00+06	\N
276	150	2026-09-05 11:45:00+06	\N
253	150	2026-08-22 16:01:00+06	\N
280	150	2026-08-22 09:13:00+06	\N
279	150	2026-08-24 14:35:00+06	\N
214	150	2026-08-31 08:17:00+06	\N
288	150	2026-09-02 16:56:00+06	\N
277	150	2026-09-03 17:28:00+06	\N
342	150	2026-09-04 12:28:00+06	\N
282	150	2026-09-03 10:04:00+06	\N
257	150	2026-08-26 16:59:00+06	\N
189	150	2026-09-04 15:00:00+06	\N
316	151	2026-09-05 16:17:00+06	\N
250	151	2026-09-04 09:53:00+06	\N
294	151	2026-09-05 16:49:00+06	\N
334	151	2026-08-24 10:17:00+06	\N
241	151	2026-08-29 15:07:00+06	\N
114	151	2026-08-23 09:43:00+06	\N
311	151	2026-09-02 17:27:00+06	\N
326	151	2026-08-26 15:00:00+06	\N
325	151	2026-08-22 16:18:00+06	\N
243	151	2026-08-24 09:36:00+06	\N
254	151	2026-09-06 16:43:00+06	\N
151	151	2026-09-03 16:57:00+06	\N
303	151	2026-08-27 08:02:00+06	\N
247	151	2026-09-03 17:57:00+06	\N
266	151	2026-08-26 12:26:00+06	\N
344	151	2026-08-26 14:45:00+06	\N
340	151	2026-09-01 17:53:00+06	\N
255	151	2026-09-03 10:16:00+06	\N
321	151	2026-09-05 16:25:00+06	\N
314	151	2026-08-30 12:05:00+06	\N
270	151	2026-08-28 10:01:00+06	\N
271	151	2026-08-29 15:19:00+06	\N
66	151	2026-08-25 17:47:00+06	\N
120	151	2026-09-01 15:42:00+06	\N
332	151	2026-08-25 17:55:00+06	\N
204	152	2026-08-26 16:11:00+06	99.00
145	152	2026-09-02 16:51:00+06	88.00
225	152	2026-08-25 13:42:00+06	57.00
154	152	2026-09-05 09:46:00+06	64.00
142	152	2026-08-24 15:23:00+06	82.50
228	152	2026-08-22 12:15:00+06	60.50
150	152	2026-08-30 12:43:00+06	81.00
135	152	2026-08-26 14:27:00+06	74.00
227	152	2026-09-02 10:22:00+06	80.00
123	152	2026-09-07 13:56:00+06	96.50
219	152	2026-09-07 14:27:00+06	100.00
190	152	2026-08-22 17:21:00+06	70.50
125	152	2026-09-06 08:14:00+06	69.00
134	152	2026-09-06 10:22:00+06	93.00
159	152	2026-08-27 15:34:00+06	89.00
181	152	2026-08-24 11:15:00+06	67.00
209	152	2026-09-03 14:04:00+06	94.50
133	152	2026-09-03 09:55:00+06	74.00
216	152	2026-09-04 14:23:00+06	90.00
156	152	2026-08-24 17:02:00+06	91.50
160	152	2026-08-25 09:49:00+06	71.50
146	152	2026-08-26 17:31:00+06	89.50
158	152	2026-08-26 08:06:00+06	100.00
131	152	2026-09-01 09:58:00+06	100.00
200	152	2026-08-27 12:23:00+06	54.00
226	153	2026-08-26 10:41:00+06	\N
153	153	2026-09-03 13:40:00+06	\N
210	153	2026-09-07 16:42:00+06	\N
164	153	2026-08-28 08:47:00+06	\N
182	153	2026-08-29 17:55:00+06	\N
137	153	2026-08-31 15:11:00+06	\N
208	153	2026-09-02 09:01:00+06	\N
186	153	2026-08-22 16:44:00+06	\N
162	153	2026-09-04 11:41:00+06	\N
139	153	2026-09-07 16:33:00+06	\N
224	153	2026-09-05 15:28:00+06	\N
183	153	2026-09-04 16:41:00+06	\N
206	153	2026-08-27 08:14:00+06	\N
171	153	2026-09-04 13:25:00+06	\N
211	153	2026-08-25 12:17:00+06	\N
197	153	2026-09-05 09:34:00+06	\N
130	153	2026-08-30 12:14:00+06	\N
128	153	2026-08-24 12:42:00+06	\N
144	153	2026-09-02 15:59:00+06	\N
198	153	2026-08-26 13:00:00+06	\N
175	153	2026-08-22 08:30:00+06	\N
196	153	2026-09-04 15:00:00+06	\N
126	153	2026-09-02 11:30:00+06	\N
147	153	2026-08-29 17:41:00+06	\N
202	153	2026-09-01 15:23:00+06	\N
184	154	2026-08-28 08:01:00+06	68.00
193	154	2026-08-28 09:48:00+06	95.50
149	154	2026-08-23 16:54:00+06	79.00
191	154	2026-08-25 13:14:00+06	73.00
136	154	2026-08-26 08:24:00+06	100.00
223	154	2026-08-22 14:03:00+06	95.50
167	154	2026-08-31 10:32:00+06	58.50
199	154	2026-08-23 11:49:00+06	52.00
195	154	2026-08-28 08:42:00+06	91.50
163	154	2026-08-29 15:33:00+06	74.00
192	154	2026-08-28 10:43:00+06	100.00
165	154	2026-08-27 10:24:00+06	100.00
218	154	2026-09-02 09:47:00+06	76.00
27	155	2026-08-29 09:23:00+06	\N
15	155	2026-08-29 14:35:00+06	\N
14	155	2026-08-31 08:54:00+06	\N
88	155	2026-09-04 10:35:00+06	\N
330	155	2026-09-04 13:32:00+06	\N
328	155	2026-09-02 11:35:00+06	\N
348	155	2026-08-29 16:08:00+06	\N
1	155	2026-08-26 08:01:00+06	\N
51	155	2026-09-03 17:55:00+06	\N
57	155	2026-09-03 14:43:00+06	\N
331	155	2026-08-24 15:02:00+06	\N
41	155	2026-08-24 09:22:00+06	\N
83	155	2026-09-02 15:10:00+06	\N
337	155	2026-08-26 16:24:00+06	\N
77	155	2026-08-27 12:07:00+06	\N
346	155	2026-08-31 08:13:00+06	\N
32	155	2026-09-01 13:06:00+06	\N
111	155	2026-08-26 16:39:00+06	\N
347	155	2026-08-30 17:43:00+06	\N
12	155	2026-09-06 15:38:00+06	\N
76	156	2026-08-30 08:10:00+06	67.50
56	156	2026-08-30 09:52:00+06	68.50
336	156	2026-08-22 14:55:00+06	50.50
45	156	2026-08-29 10:01:00+06	83.50
310	156	2026-08-28 09:19:00+06	78.50
207	156	2026-09-05 09:44:00+06	49.00
116	156	2026-09-02 09:33:00+06	47.00
29	156	2026-08-29 08:56:00+06	75.00
79	156	2026-08-27 13:46:00+06	62.50
19	156	2026-08-27 12:30:00+06	77.50
40	156	2026-08-24 17:15:00+06	54.00
20	156	2026-08-24 17:29:00+06	83.50
338	156	2026-08-30 12:09:00+06	77.50
307	156	2026-09-03 12:45:00+06	60.50
82	156	2026-09-03 12:26:00+06	76.50
115	156	2026-09-04 12:07:00+06	57.00
26	156	2026-09-01 10:17:00+06	76.00
43	156	2026-09-03 15:34:00+06	74.50
309	156	2026-09-06 16:11:00+06	86.50
118	156	2026-09-05 09:58:00+06	100.00
34	157	2026-08-31 13:44:00+06	75.00
308	157	2026-08-31 10:40:00+06	84.50
39	157	2026-09-05 10:53:00+06	67.00
44	157	2026-09-02 09:59:00+06	82.00
113	157	2026-09-07 11:08:00+06	81.50
343	157	2026-08-30 14:17:00+06	50.50
345	157	2026-08-25 17:11:00+06	75.50
22	157	2026-08-27 10:25:00+06	63.50
81	157	2026-08-25 14:38:00+06	88.00
2	157	2026-08-25 09:01:00+06	87.50
24	157	2026-09-01 09:15:00+06	66.50
60	157	2026-09-06 11:51:00+06	63.50
304	157	2026-08-31 15:59:00+06	37.50
9	157	2026-08-22 17:25:00+06	57.50
37	157	2026-09-06 11:52:00+06	51.50
28	157	2026-08-28 17:57:00+06	84.50
74	157	2026-08-28 08:57:00+06	66.50
333	157	2026-08-25 10:14:00+06	55.00
335	157	2026-09-07 14:49:00+06	94.50
55	157	2026-09-06 10:18:00+06	67.50
329	158	2026-09-06 09:31:00+06	56.00
182	158	2026-08-29 12:08:00+06	87.50
305	158	2026-08-25 09:53:00+06	67.00
4	158	2026-09-03 13:06:00+06	74.00
208	158	2026-09-02 08:16:00+06	41.50
339	158	2026-09-02 15:53:00+06	77.00
93	158	2026-08-22 13:42:00+06	49.50
73	158	2026-08-29 15:13:00+06	100.00
38	158	2026-09-02 13:47:00+06	68.00
301	158	2026-08-22 10:26:00+06	81.00
13	158	2026-09-06 10:05:00+06	70.50
302	158	2026-08-23 10:17:00+06	89.00
80	158	2026-08-29 16:59:00+06	70.50
110	158	2026-08-24 14:50:00+06	73.50
75	158	2026-08-23 12:22:00+06	58.00
84	158	2026-09-04 11:23:00+06	66.50
50	158	2026-08-23 17:15:00+06	99.50
46	158	2026-08-22 13:24:00+06	61.00
17	158	2026-08-30 15:32:00+06	100.00
52	158	2026-09-01 09:35:00+06	70.00
5	159	2026-08-24 16:31:00+06	69.00
342	159	2026-09-04 10:12:00+06	54.50
35	159	2026-08-24 12:36:00+06	62.50
3	159	2026-08-26 11:11:00+06	47.50
189	159	2026-09-04 12:09:00+06	66.50
54	159	2026-08-24 12:45:00+06	68.50
334	159	2026-08-24 10:23:00+06	52.50
114	159	2026-08-23 10:37:00+06	94.50
311	159	2026-09-02 10:40:00+06	98.50
326	159	2026-08-26 15:39:00+06	70.50
30	159	2026-08-22 10:50:00+06	90.00
325	159	2026-08-22 17:27:00+06	97.50
53	159	2026-09-04 16:15:00+06	97.50
18	159	2026-08-30 09:14:00+06	39.50
21	159	2026-08-22 12:30:00+06	98.00
78	159	2026-08-23 17:26:00+06	62.00
49	159	2026-08-27 14:24:00+06	65.50
48	159	2026-08-23 09:54:00+06	100.00
16	159	2026-08-24 16:04:00+06	38.50
344	159	2026-08-26 10:33:00+06	53.00
340	160	2026-09-01 12:38:00+06	\N
23	160	2026-08-24 13:46:00+06	\N
47	160	2026-08-27 16:58:00+06	\N
59	160	2026-08-27 09:37:00+06	\N
11	160	2026-09-07 08:37:00+06	\N
120	160	2026-09-01 09:17:00+06	\N
332	160	2026-08-25 11:57:00+06	\N
10	160	2026-09-07 15:08:00+06	\N
6	160	2026-08-28 10:17:00+06	\N
225	161	2026-08-25 09:40:00+06	\N
227	161	2026-09-02 11:49:00+06	\N
219	161	2026-09-07 14:00:00+06	\N
185	161	2026-08-27 17:17:00+06	\N
190	161	2026-08-22 15:58:00+06	\N
209	161	2026-09-03 14:31:00+06	\N
216	161	2026-09-04 13:50:00+06	\N
226	161	2026-08-26 08:45:00+06	\N
222	161	2026-08-28 11:38:00+06	\N
210	161	2026-09-07 08:47:00+06	\N
61	161	2026-09-05 17:13:00+06	\N
224	161	2026-09-05 08:50:00+06	\N
96	161	2026-08-29 11:49:00+06	\N
206	161	2026-08-27 12:20:00+06	\N
214	161	2026-08-31 13:56:00+06	\N
187	161	2026-08-26 12:41:00+06	\N
64	161	2026-08-27 12:25:00+06	\N
184	161	2026-08-28 10:37:00+06	\N
215	161	2026-09-03 10:29:00+06	\N
191	161	2026-08-25 14:21:00+06	\N
221	161	2026-08-26 09:29:00+06	\N
223	161	2026-08-22 17:27:00+06	\N
15	162	2026-08-29 08:04:00+06	71.00
14	162	2026-08-31 09:06:00+06	90.50
281	162	2026-08-23 08:30:00+06	85.00
350	162	2026-09-05 08:25:00+06	73.00
1	162	2026-08-26 08:44:00+06	66.00
352	162	2026-08-22 14:06:00+06	81.50
284	162	2026-09-04 13:09:00+06	100.00
360	162	2026-09-04 16:17:00+06	86.00
359	162	2026-09-05 15:53:00+06	89.50
19	162	2026-08-27 13:35:00+06	91.50
20	162	2026-08-24 09:35:00+06	82.00
283	162	2026-08-25 10:37:00+06	49.00
355	162	2026-08-26 15:19:00+06	58.50
354	162	2026-09-02 09:29:00+06	68.00
356	162	2026-09-04 11:24:00+06	47.00
22	162	2026-08-27 12:48:00+06	80.50
2	162	2026-08-25 16:50:00+06	68.00
24	162	2026-09-01 14:56:00+06	87.50
278	162	2026-09-01 16:30:00+06	70.50
9	162	2026-08-22 16:53:00+06	67.50
286	162	2026-09-01 17:24:00+06	100.00
287	162	2026-08-25 14:22:00+06	49.00
353	162	2026-08-22 09:13:00+06	95.50
4	162	2026-09-03 13:38:00+06	100.00
13	162	2026-09-06 10:19:00+06	100.00
280	163	2026-08-22 12:37:00+06	\N
17	163	2026-08-30 08:57:00+06	\N
358	163	2026-08-28 09:08:00+06	\N
5	163	2026-08-24 08:03:00+06	\N
279	163	2026-08-24 08:10:00+06	\N
288	163	2026-09-02 14:33:00+06	\N
277	163	2026-09-03 10:41:00+06	\N
349	163	2026-09-05 17:45:00+06	\N
282	163	2026-09-03 10:24:00+06	\N
3	163	2026-08-26 17:26:00+06	\N
18	163	2026-08-30 15:22:00+06	\N
21	163	2026-08-22 10:34:00+06	\N
351	163	2026-08-25 13:08:00+06	\N
16	163	2026-08-24 14:06:00+06	\N
23	163	2026-08-24 08:57:00+06	\N
167	163	2026-08-31 11:30:00+06	\N
11	163	2026-09-07 09:29:00+06	\N
10	163	2026-09-07 09:12:00+06	\N
6	163	2026-08-28 09:31:00+06	\N
232	164	2026-09-05 08:49:00+06	\N
166	164	2026-08-25 11:56:00+06	\N
236	164	2026-09-06 14:38:00+06	\N
40	164	2026-08-24 10:21:00+06	\N
43	164	2026-09-03 12:44:00+06	\N
159	164	2026-08-27 12:17:00+06	\N
160	164	2026-08-25 11:12:00+06	\N
234	164	2026-09-07 16:43:00+06	\N
158	164	2026-08-26 17:23:00+06	\N
164	164	2026-08-28 08:38:00+06	\N
157	164	2026-09-05 11:46:00+06	\N
168	164	2026-08-28 09:01:00+06	\N
239	164	2026-08-24 14:13:00+06	\N
237	164	2026-09-01 17:07:00+06	\N
240	164	2026-09-01 11:21:00+06	\N
163	164	2026-08-29 16:14:00+06	\N
230	164	2026-08-29 15:25:00+06	\N
75	165	2026-12-14 12:28:00+06	\N
60	165	2026-12-17 11:11:00+06	\N
50	165	2026-12-14 09:52:00+06	\N
329	165	2026-12-29 15:09:00+06	\N
55	165	2026-12-19 10:26:00+06	\N
104	165	2026-12-25 10:26:00+06	\N
353	165	2026-12-23 11:42:00+06	\N
275	165	2026-12-22 17:36:00+06	\N
269	165	2026-12-26 13:17:00+06	\N
38	165	2026-12-19 16:10:00+06	\N
355	165	2026-12-23 15:56:00+06	\N
37	165	2026-12-27 10:21:00+06	\N
251	165	2026-12-25 13:57:00+06	\N
39	165	2026-12-16 14:40:00+06	\N
126	166	2026-12-29 13:30:00+06	\N
140	166	2026-12-22 14:41:00+06	\N
144	166	2026-12-23 11:29:00+06	\N
231	166	2026-12-16 11:54:00+06	\N
215	166	2026-12-27 08:27:00+06	\N
130	166	2026-12-26 15:46:00+06	\N
132	166	2026-12-24 08:46:00+06	\N
41	167	2026-12-15 12:35:00+06	\N
83	167	2026-12-15 09:48:00+06	\N
77	167	2026-12-23 12:38:00+06	\N
247	167	2026-12-18 15:10:00+06	\N
242	167	2026-12-28 10:08:00+06	\N
49	167	2026-12-16 11:43:00+06	\N
261	167	2026-12-29 09:41:00+06	\N
57	167	2026-12-25 10:57:00+06	\N
32	167	2026-12-14 14:23:00+06	\N
85	167	2026-12-22 13:24:00+06	\N
76	167	2026-12-13 11:18:00+06	\N
126	168	2026-12-29 11:32:00+06	\N
140	168	2026-12-22 14:56:00+06	\N
121	168	2026-12-29 13:41:00+06	\N
136	168	2026-12-29 09:15:00+06	\N
132	168	2026-12-24 15:57:00+06	\N
123	168	2026-12-19 10:43:00+06	\N
324	169	2026-12-16 09:17:00+06	\N
351	169	2026-12-25 14:15:00+06	\N
290	169	2026-12-17 14:33:00+06	\N
247	169	2026-12-18 12:43:00+06	\N
271	169	2026-12-13 12:32:00+06	\N
94	169	2026-12-16 10:20:00+06	\N
86	169	2026-12-25 09:31:00+06	\N
241	169	2026-12-26 17:19:00+06	\N
87	169	2026-12-18 11:13:00+06	\N
353	169	2026-12-23 17:49:00+06	\N
85	169	2026-12-22 14:06:00+06	\N
269	169	2026-12-26 16:02:00+06	\N
278	169	2026-12-26 16:24:00+06	\N
251	169	2026-12-25 09:26:00+06	\N
243	169	2026-12-23 14:50:00+06	\N
294	169	2026-12-28 08:22:00+06	\N
126	170	2026-12-29 12:43:00+06	\N
140	170	2026-12-22 11:20:00+06	\N
153	170	2026-12-24 15:03:00+06	\N
125	170	2026-12-17 17:37:00+06	\N
144	170	2026-12-23 13:23:00+06	\N
239	170	2026-12-14 13:29:00+06	\N
231	170	2026-12-16 15:18:00+06	\N
229	170	2026-12-26 09:00:00+06	\N
121	170	2026-12-29 13:15:00+06	\N
136	170	2026-12-29 08:50:00+06	\N
156	170	2026-12-20 12:19:00+06	\N
4	171	2026-12-16 14:41:00+06	\N
281	171	2026-12-18 12:14:00+06	\N
360	171	2026-12-18 15:58:00+06	\N
283	171	2026-12-18 17:45:00+06	\N
269	171	2026-12-26 10:45:00+06	\N
355	171	2026-12-23 13:38:00+06	\N
278	171	2026-12-26 13:09:00+06	\N
231	172	2026-12-16 15:52:00+06	\N
229	172	2026-12-26 14:17:00+06	\N
157	172	2026-12-22 16:14:00+06	\N
156	172	2026-12-20 08:46:00+06	\N
348	173	2026-12-24 09:28:00+06	\N
295	173	2026-12-16 17:12:00+06	\N
19	173	2026-12-26 16:57:00+06	\N
298	173	2026-12-26 12:18:00+06	\N
118	173	2026-12-20 08:12:00+06	\N
290	173	2026-12-17 13:09:00+06	\N
320	173	2026-12-18 10:52:00+06	\N
25	173	2026-12-16 13:43:00+06	\N
86	173	2026-12-25 17:32:00+06	\N
309	173	2026-12-13 09:27:00+06	\N
293	173	2026-12-25 09:58:00+06	\N
87	173	2026-12-18 11:38:00+06	\N
117	173	2026-12-29 15:45:00+06	\N
32	173	2026-12-14 16:13:00+06	\N
85	173	2026-12-22 16:42:00+06	\N
113	173	2026-12-15 12:53:00+06	\N
37	173	2026-12-27 16:38:00+06	\N
291	173	2026-12-14 17:47:00+06	\N
24	173	2026-12-22 11:51:00+06	\N
301	174	2026-12-19 14:51:00+06	\N
325	174	2026-12-18 14:17:00+06	\N
83	174	2026-12-15 12:22:00+06	\N
19	174	2026-12-26 10:41:00+06	\N
75	174	2026-12-14 14:40:00+06	\N
77	174	2026-12-23 14:51:00+06	\N
50	174	2026-12-14 12:36:00+06	\N
329	174	2026-12-29 15:24:00+06	\N
55	174	2026-12-19 15:09:00+06	\N
18	174	2026-12-17 12:07:00+06	\N
309	174	2026-12-13 12:04:00+06	\N
49	174	2026-12-16 11:51:00+06	\N
54	174	2026-12-25 17:15:00+06	\N
17	174	2026-12-15 10:29:00+06	\N
57	174	2026-12-25 15:30:00+06	\N
303	174	2026-12-17 14:00:00+06	\N
328	174	2026-12-24 09:14:00+06	\N
76	174	2026-12-13 12:29:00+06	\N
24	174	2026-12-22 08:35:00+06	\N
96	175	2026-12-13 08:14:00+06	\N
71	175	2026-12-23 12:25:00+06	\N
94	175	2026-12-16 09:31:00+06	\N
91	175	2026-12-24 08:15:00+06	\N
87	175	2026-12-18 09:08:00+06	\N
35	175	2026-12-17 14:34:00+06	\N
316	175	2026-12-25 09:08:00+06	\N
319	175	2026-12-25 09:53:00+06	\N
348	176	2026-12-24 13:59:00+06	\N
324	176	2026-12-16 11:15:00+06	\N
295	176	2026-12-16 09:49:00+06	\N
298	176	2026-12-26 17:45:00+06	\N
118	176	2026-12-20 15:25:00+06	\N
309	176	2026-12-13 11:01:00+06	\N
293	176	2026-12-25 17:00:00+06	\N
261	176	2026-12-29 11:31:00+06	\N
331	176	2026-12-28 15:26:00+06	\N
117	176	2026-12-29 17:16:00+06	\N
281	176	2026-12-18 10:23:00+06	\N
113	176	2026-12-15 13:58:00+06	\N
328	176	2026-12-24 14:58:00+06	\N
283	176	2026-12-18 16:02:00+06	\N
269	176	2026-12-26 10:22:00+06	\N
251	176	2026-12-25 15:02:00+06	\N
291	176	2026-12-14 09:41:00+06	\N
218	177	2026-12-29 16:32:00+06	\N
204	177	2026-12-16 13:56:00+06	\N
125	177	2026-12-17 14:49:00+06	\N
192	177	2026-12-23 08:36:00+06	\N
219	177	2026-12-29 12:02:00+06	\N
145	177	2026-12-19 14:56:00+06	\N
184	177	2026-12-17 12:31:00+06	\N
131	177	2026-12-16 16:57:00+06	\N
136	177	2026-12-29 10:05:00+06	\N
156	177	2026-12-20 08:14:00+06	\N
123	177	2026-12-19 09:08:00+06	\N
4	178	2026-12-16 16:47:00+06	\N
301	178	2026-12-19 14:19:00+06	\N
325	178	2026-12-18 17:36:00+06	\N
19	178	2026-12-26 12:14:00+06	\N
75	178	2026-12-14 14:40:00+06	\N
118	178	2026-12-20 10:14:00+06	\N
60	178	2026-12-17 11:14:00+06	\N
342	178	2026-12-17 10:04:00+06	\N
50	178	2026-12-14 14:20:00+06	\N
34	178	2026-12-21 08:18:00+06	\N
329	178	2026-12-29 17:18:00+06	\N
5	178	2026-12-17 15:07:00+06	\N
55	178	2026-12-19 09:18:00+06	\N
309	178	2026-12-13 10:44:00+06	\N
49	178	2026-12-16 11:23:00+06	\N
54	178	2026-12-25 14:18:00+06	\N
52	178	2026-12-29 14:15:00+06	\N
17	178	2026-12-15 08:41:00+06	\N
113	178	2026-12-15 10:38:00+06	\N
35	178	2026-12-17 17:21:00+06	\N
38	178	2026-12-19 15:52:00+06	\N
76	178	2026-12-13 08:57:00+06	\N
37	178	2026-12-27 17:09:00+06	\N
39	178	2026-12-16 09:24:00+06	\N
110	178	2026-12-25 15:19:00+06	\N
24	179	2026-12-22 10:35:00+06	\N
4	180	2026-12-16 12:02:00+06	\N
19	180	2026-12-26 13:24:00+06	\N
350	180	2026-12-29 11:18:00+06	\N
353	180	2026-12-23 13:23:00+06	\N
281	180	2026-12-18 09:29:00+06	\N
360	180	2026-12-18 09:54:00+06	\N
355	180	2026-12-23 11:37:00+06	\N
278	180	2026-12-26 09:34:00+06	\N
24	180	2026-12-22 17:26:00+06	\N
213	166	2026-12-22 00:49:42.267034+06	\N
233	164	2026-09-07 09:41:00+06	88.00
6	181	2026-12-22 00:50:46.162691+06	\N
\.


--
-- Data for Name: faculties; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.faculties (faculty_id, name, dean_name) FROM stdin;
1	Information Technology	Nurlan Asanov
2	Natural Sciences	Gulnara Isaeva
3	Economics and Business	Talant Osmonov
4	Humanities	Elena Morozova
5	Engineering	Bakyt Sydykov
\.


--
-- Data for Name: instructors; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.instructors (instructor_id, department_id, supervisor_id, full_name, email, "position", salary, hired_on) FROM stdin;
1	1	\N	Azamat Bekov	instructor1@example.edu	Professor	91200.00	2005-11-28
2	1	1	Ainura Toktogulova	instructor2@example.edu	Associate Professor	67400.00	2009-12-13
3	1	1	Ruslan Kim	instructor3@example.edu	Senior Lecturer	58800.00	2015-01-27
4	1	2	Meerim Sadykova	instructor4@example.edu	Lecturer	49700.00	2018-08-14
6	2	5	Olga Petrova	instructor6@example.edu	Associate Professor	71700.00	2009-10-10
7	2	5	Daniyar Alymov	instructor7@example.edu	Senior Lecturer	54500.00	2017-01-16
8	2	6	Begimai Usenova	instructor8@example.edu	Lecturer	45600.00	2020-12-09
9	3	\N	Viktor Sokolov	instructor9@example.edu	Professor	86300.00	2006-10-16
10	3	9	Cholpon Mamytova	instructor10@example.edu	Associate Professor	70200.00	2013-05-18
11	3	9	Emil Karimov	instructor11@example.edu	Senior Lecturer	65900.00	2015-04-12
12	3	10	Zarina Abdyldaeva	instructor12@example.edu	Lecturer	47400.00	2020-07-08
14	4	13	Irina Volkova	instructor14@example.edu	Associate Professor	80000.00	2012-11-16
15	4	13	Adilet Moldoev	instructor15@example.edu	Senior Lecturer	62800.00	2013-12-27
16	4	14	Asel Ryskulova	instructor16@example.edu	Lecturer	43000.00	2020-08-09
17	5	\N	Sergei Lebedev	instructor17@example.edu	Professor	94500.00	2008-08-27
18	5	17	Nargiza Ergeshova	instructor18@example.edu	Associate Professor	74600.00	2011-03-30
19	5	17	Ulan Tashiev	instructor19@example.edu	Senior Lecturer	61100.00	2014-12-04
20	5	18	Dinara Kasymova	instructor20@example.edu	Lecturer	48400.00	2020-02-28
22	6	21	Tatiana Orlova	instructor22@example.edu	Associate Professor	83400.00	2009-10-15
23	6	21	Kanat Baisalov	instructor23@example.edu	Senior Lecturer	63300.00	2016-04-23
24	6	22	Aizada Mukanbetova	instructor24@example.edu	Lecturer	45300.00	2020-01-19
26	7	25	Jyldyz Akmatova	instructor26@example.edu	Associate Professor	69300.00	2011-08-22
27	7	25	Oleg Romanov	instructor27@example.edu	Senior Lecturer	52600.00	2014-04-06
28	7	26	Nurgul Satybaldieva	instructor28@example.edu	Lecturer	48500.00	2019-11-08
29	8	\N	Janybek Orozov	instructor29@example.edu	Professor	91500.00	2006-07-05
30	8	29	Marina Belova	instructor30@example.edu	Associate Professor	71300.00	2009-11-07
31	8	29	Erlan Kudaibergenov	instructor31@example.edu	Senior Lecturer	58300.00	2016-07-09
32	8	30	Saltanat Omurova	instructor32@example.edu	Lecturer	49300.00	2018-04-13
34	9	33	Kunduz Alieva	instructor34@example.edu	Associate Professor	81700.00	2012-11-19
35	9	33	Mirlan Toktosunov	instructor35@example.edu	Senior Lecturer	52300.00	2014-01-30
36	9	34	Anna Smirnova	instructor36@example.edu	Lecturer	49500.00	2019-08-17
37	10	\N	Askar Jumaliev	instructor37@example.edu	Professor	91300.00	2008-10-31
25	7	17	Timur Ibraimov	instructor25@example.edu	Professor	105800.00	2006-11-04
21	6	17	Almaz Shamshiev	instructor21@example.edu	Professor	86600.00	2005-09-08
33	9	29	Pavel Zaitsev	instructor33@example.edu	Professor	95600.00	2007-05-07
13	4	9	Kubanych Nurmatov	instructor13@example.edu	Professor	86700.00	2007-02-06
5	2	1	Marat Dzhumabaev	instructor5@example.edu	Professor	103600.00	2008-05-27
38	10	37	Rahat Kydyrova	instructor38@example.edu	Associate Professor	85100.00	2012-09-24
39	10	37	Igor Novikov	instructor39@example.edu	Senior Lecturer	64200.00	2015-09-14
40	10	38	Altynai Bekbolotova	instructor40@example.edu	Lecturer	49300.00	2018-06-30
\.


--
-- Data for Name: payments; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.payments (payment_id, student_id, term_id, amount, paid_on, pay_method) FROM stdin;
1	16	1	12800.00	2024-09-02	card
2	34	1	9900.00	2024-09-02	card
3	54	1	24700.00	2024-09-02	cash
4	102	1	15300.00	2024-09-02	bank
5	5	1	14400.00	2024-09-03	bank
6	22	1	8800.00	2024-09-03	card
7	55	1	12350.00	2024-09-03	card
8	105	1	15300.00	2024-09-03	bank
9	27	1	19800.00	2024-09-04	bank
10	28	1	7150.00	2024-09-04	card
11	30	1	19800.00	2024-09-04	card
12	90	1	13200.00	2024-09-04	cash
13	92	1	11520.00	2024-09-04	bank
14	97	1	6300.00	2024-09-04	bank
15	104	1	9180.00	2024-09-04	bank
16	2	1	14400.00	2024-09-05	bank
17	75	1	18900.00	2024-09-05	card
18	81	1	18900.00	2024-09-05	cash
19	101	1	9180.00	2024-09-05	bank
20	14	1	15360.00	2024-09-06	bank
21	32	1	11880.00	2024-09-06	bank
22	77	1	11340.00	2024-09-06	bank
23	89	1	11520.00	2024-09-06	bank
24	118	1	9775.00	2024-09-06	cash
25	31	1	9900.00	2024-09-07	card
26	40	1	9500.00	2024-09-07	card
27	116	1	8970.00	2024-09-07	cash
28	11	1	14400.00	2024-09-08	bank
29	35	1	11880.00	2024-09-08	bank
30	61	1	10625.00	2024-09-08	cash
31	84	1	25650.00	2024-09-08	card
32	91	1	9600.00	2024-09-08	card
33	21	1	25600.00	2024-09-09	bank
34	59	1	14820.00	2024-09-09	bank
35	95	1	11520.00	2024-09-09	bank
36	71	1	12750.00	2024-09-10	bank
37	72	1	12500.00	2024-09-10	card
38	86	1	11520.00	2024-09-10	bank
39	88	1	9600.00	2024-09-10	bank
40	103	1	7650.00	2024-09-10	bank
41	1	1	12000.00	2024-09-11	bank
42	6	1	24000.00	2024-09-11	bank
43	10	1	8250.00	2024-09-11	card
44	57	1	18200.00	2024-09-11	card
45	63	1	8750.00	2024-09-11	card
46	66	1	21250.00	2024-09-11	bank
47	112	1	9775.00	2024-09-11	card
48	49	1	12350.00	2024-09-12	bank
49	70	1	7500.00	2024-09-12	cash
50	73	1	12825.00	2024-09-12	card
51	113	1	11730.00	2024-09-12	card
52	115	1	9775.00	2024-09-12	cash
53	117	1	19550.00	2024-09-12	bank
54	9	1	24000.00	2024-09-13	bank
55	23	1	15360.00	2024-09-13	card
56	37	1	7000.00	2024-09-13	card
57	38	1	11400.00	2024-09-13	cash
58	76	1	12825.00	2024-09-13	card
59	114	1	19550.00	2024-09-13	bank
60	17	1	15360.00	2024-09-14	card
61	39	1	14000.00	2024-09-14	bank
62	79	1	12825.00	2024-09-14	cash
63	19	1	12800.00	2024-09-15	bank
64	96	1	19200.00	2024-09-15	bank
65	110	1	11730.00	2024-09-15	bank
66	12	1	24000.00	2024-09-16	card
67	13	1	12800.00	2024-09-16	bank
68	85	1	9600.00	2024-09-16	bank
69	106	1	7650.00	2024-09-16	bank
70	7	1	12000.00	2024-09-17	card
71	48	1	19000.00	2024-09-17	card
72	94	1	9600.00	2024-09-17	bank
73	82	1	12825.00	2024-09-18	card
74	109	1	9775.00	2024-09-18	card
75	120	1	19550.00	2024-09-18	cash
76	43	1	9500.00	2024-09-19	bank
77	53	1	14820.00	2024-09-19	card
78	119	1	11730.00	2024-09-19	card
79	8	1	7200.00	2024-09-20	card
80	67	1	10625.00	2024-09-20	card
81	111	1	19550.00	2024-09-20	card
82	24	1	17600.00	2024-09-21	bank
83	44	1	11400.00	2024-09-21	card
84	80	1	15390.00	2024-09-21	card
85	83	1	15390.00	2024-09-21	bank
86	98	1	4320.00	2024-09-21	cash
87	100	1	7650.00	2024-09-21	card
88	16	1	7680.00	2024-10-04	card
89	34	1	5940.00	2024-10-04	bank
90	5	1	9600.00	2024-10-05	card
91	22	1	5280.00	2024-10-05	card
92	55	1	7410.00	2024-10-05	cash
93	28	1	4290.00	2024-10-06	cash
94	92	1	7680.00	2024-10-06	card
95	97	1	3780.00	2024-10-06	bank
96	104	1	6120.00	2024-10-06	card
97	107	1	6120.00	2024-10-06	bank
98	2	1	9600.00	2024-10-07	cash
99	101	1	6120.00	2024-10-07	bank
100	14	1	10240.00	2024-10-08	bank
101	32	1	7920.00	2024-10-08	cash
102	77	1	7560.00	2024-10-08	bank
103	89	1	7680.00	2024-10-08	cash
104	118	1	5865.00	2024-10-08	bank
105	31	1	5940.00	2024-10-09	bank
106	40	1	5700.00	2024-10-09	card
107	11	1	9600.00	2024-10-10	card
108	35	1	7920.00	2024-10-10	bank
109	61	1	6375.00	2024-10-10	bank
110	91	1	5760.00	2024-10-10	card
111	59	1	9880.00	2024-10-11	card
112	95	1	7680.00	2024-10-11	bank
113	71	1	8500.00	2024-10-12	bank
114	86	1	7680.00	2024-10-12	bank
115	88	1	5760.00	2024-10-12	card
116	103	1	4590.00	2024-10-12	bank
117	1	1	7200.00	2024-10-13	card
118	10	1	4950.00	2024-10-13	bank
119	112	1	5865.00	2024-10-13	card
120	49	1	7410.00	2024-10-14	bank
121	70	1	4500.00	2024-10-14	card
122	73	1	7695.00	2024-10-14	cash
123	113	1	7820.00	2024-10-14	bank
124	115	1	5865.00	2024-10-14	cash
125	23	1	10240.00	2024-10-15	bank
126	37	1	4200.00	2024-10-15	card
127	38	1	7600.00	2024-10-15	card
128	76	1	7695.00	2024-10-15	card
129	17	1	10240.00	2024-10-16	bank
130	79	1	7695.00	2024-10-16	bank
131	19	1	7680.00	2024-10-17	card
132	110	1	7820.00	2024-10-17	card
133	13	1	7680.00	2024-10-18	bank
134	85	1	5760.00	2024-10-18	bank
135	106	1	4590.00	2024-10-18	card
136	7	1	7200.00	2024-10-19	card
137	94	1	5760.00	2024-10-19	cash
138	82	1	7695.00	2024-10-20	card
139	109	1	5865.00	2024-10-20	bank
140	43	1	5700.00	2024-10-21	card
141	53	1	9880.00	2024-10-21	bank
142	64	1	6375.00	2024-10-21	card
143	119	1	7820.00	2024-10-21	card
144	8	1	4800.00	2024-10-22	card
145	67	1	6375.00	2024-10-22	card
146	44	1	7600.00	2024-10-23	card
147	80	1	10260.00	2024-10-23	bank
148	83	1	10260.00	2024-10-23	card
149	98	1	2880.00	2024-10-23	cash
150	100	1	4590.00	2024-10-23	bank
151	16	1	5120.00	2024-11-05	card
152	34	1	3960.00	2024-11-05	card
153	22	1	3520.00	2024-11-06	cash
154	55	1	4940.00	2024-11-06	bank
155	28	1	2860.00	2024-11-07	card
156	97	1	2520.00	2024-11-07	bank
157	118	1	3910.00	2024-11-09	bank
158	31	1	3960.00	2024-11-10	bank
159	40	1	3800.00	2024-11-10	bank
160	61	1	4250.00	2024-11-11	bank
161	91	1	3840.00	2024-11-11	card
162	88	1	3840.00	2024-11-13	bank
163	103	1	3060.00	2024-11-13	card
164	1	1	4800.00	2024-11-14	card
165	10	1	3300.00	2024-11-14	card
166	112	1	3910.00	2024-11-14	bank
167	49	1	4940.00	2024-11-15	card
168	70	1	3000.00	2024-11-15	bank
169	73	1	5130.00	2024-11-15	cash
170	115	1	3910.00	2024-11-15	bank
171	37	1	2800.00	2024-11-16	cash
172	76	1	5130.00	2024-11-16	cash
173	79	1	5130.00	2024-11-17	bank
174	19	1	5120.00	2024-11-18	bank
175	13	1	5120.00	2024-11-19	card
176	85	1	3840.00	2024-11-19	card
177	106	1	3060.00	2024-11-19	card
178	7	1	4800.00	2024-11-20	cash
179	94	1	3840.00	2024-11-20	cash
180	82	1	5130.00	2024-11-21	cash
181	109	1	3910.00	2024-11-21	card
182	43	1	3800.00	2024-11-22	bank
183	64	1	4250.00	2024-11-22	card
184	67	1	4250.00	2024-11-23	bank
185	100	1	3060.00	2024-11-24	bank
186	30	2	13200.00	2025-01-20	cash
187	75	2	17550.00	2025-01-20	card
188	88	2	3600.00	2025-01-20	card
189	102	2	15300.00	2025-01-20	cash
190	104	2	6480.00	2025-01-20	cash
191	19	2	12000.00	2025-01-21	bank
192	67	2	5000.00	2025-01-21	bank
193	80	2	14580.00	2025-01-21	bank
194	114	2	16100.00	2025-01-21	bank
195	27	2	18700.00	2025-01-22	card
196	38	2	11400.00	2025-01-22	bank
197	81	2	10800.00	2025-01-22	bank
198	82	2	12150.00	2025-01-22	bank
199	105	2	7200.00	2025-01-22	card
200	106	2	4050.00	2025-01-22	cash
201	6	2	22500.00	2025-01-23	bank
202	76	2	12150.00	2025-01-23	card
203	79	2	6750.00	2025-01-23	bank
204	11	2	13500.00	2025-01-24	card
205	63	2	8750.00	2025-01-24	cash
206	66	2	15000.00	2025-01-24	card
207	85	2	9600.00	2025-01-24	bank
208	118	2	9775.00	2025-01-24	bank
209	2	2	10800.00	2025-01-25	cash
210	13	2	12000.00	2025-01-26	card
211	28	2	6600.00	2025-01-26	card
212	17	2	14400.00	2025-01-27	bank
213	53	2	14040.00	2025-01-27	card
214	55	2	9100.00	2025-01-27	card
215	64	2	10625.00	2025-01-27	bank
216	5	2	10800.00	2025-01-28	card
217	57	2	10400.00	2025-01-28	card
218	97	2	4050.00	2025-01-28	cash
219	101	2	6480.00	2025-01-28	cash
220	10	2	8250.00	2025-01-29	bank
221	39	2	10000.00	2025-01-29	card
222	61	2	10625.00	2025-01-29	bank
223	95	2	7920.00	2025-01-29	cash
224	96	2	19200.00	2025-01-29	bank
225	21	2	24000.00	2025-01-30	bank
226	32	2	7920.00	2025-01-30	cash
227	72	2	6250.00	2025-01-30	bank
228	73	2	12150.00	2025-01-30	cash
229	119	2	8280.00	2025-01-30	bank
230	48	2	14000.00	2025-01-31	cash
231	116	2	6210.00	2025-01-31	bank
232	1	2	7500.00	2025-02-01	bank
233	16	2	9600.00	2025-02-01	bank
234	44	2	11400.00	2025-02-01	bank
235	91	2	4800.00	2025-02-01	bank
236	92	2	5760.00	2025-02-01	bank
237	94	2	7800.00	2025-02-01	cash
238	40	2	7000.00	2025-02-02	card
239	71	2	6750.00	2025-02-02	cash
240	23	2	9600.00	2025-02-03	bank
241	49	2	11700.00	2025-02-03	bank
242	70	2	4375.00	2025-02-03	bank
243	86	2	7920.00	2025-02-03	bank
244	107	2	1620.00	2025-02-03	card
245	112	2	9775.00	2025-02-03	bank
246	113	2	5520.00	2025-02-03	bank
247	117	2	19550.00	2025-02-03	bank
248	9	2	16500.00	2025-02-04	card
249	24	2	11200.00	2025-02-04	cash
250	35	2	11220.00	2025-02-04	card
251	59	2	14040.00	2025-02-04	cash
252	90	2	9600.00	2025-02-04	cash
253	98	2	4320.00	2025-02-04	card
254	99	2	15300.00	2025-02-04	bank
255	115	2	8050.00	2025-02-04	bank
256	22	2	8000.00	2025-02-05	bank
257	43	2	7000.00	2025-02-05	card
258	103	2	4050.00	2025-02-05	cash
259	12	2	22500.00	2025-02-06	card
260	111	2	19550.00	2025-02-06	card
261	120	2	11500.00	2025-02-06	bank
262	89	2	11520.00	2025-02-07	card
263	110	2	11730.00	2025-02-07	bank
264	14	2	14400.00	2025-02-08	card
265	83	2	7290.00	2025-02-08	card
266	84	2	24300.00	2025-02-08	bank
267	88	2	2160.00	2025-02-21	card
268	104	2	4320.00	2025-02-21	bank
269	19	2	7200.00	2025-02-22	bank
270	67	2	3000.00	2025-02-22	card
271	80	2	9720.00	2025-02-22	bank
272	38	2	7600.00	2025-02-23	card
273	82	2	7290.00	2025-02-23	card
274	106	2	2430.00	2025-02-23	card
275	76	2	7290.00	2025-02-24	bank
276	79	2	4050.00	2025-02-24	cash
277	11	2	9000.00	2025-02-25	card
278	85	2	5760.00	2025-02-25	cash
279	118	2	5865.00	2025-02-25	card
280	2	2	7200.00	2025-02-26	card
281	13	2	7200.00	2025-02-27	card
282	28	2	3960.00	2025-02-27	bank
283	17	2	9600.00	2025-02-28	card
284	53	2	9360.00	2025-02-28	bank
285	55	2	5460.00	2025-02-28	cash
286	64	2	6375.00	2025-02-28	cash
287	77	2	4860.00	2025-02-28	bank
288	5	2	7200.00	2025-03-01	card
289	37	2	4200.00	2025-03-01	bank
290	97	2	2430.00	2025-03-01	card
291	101	2	4320.00	2025-03-01	bank
292	10	2	4950.00	2025-03-02	bank
293	61	2	6375.00	2025-03-02	bank
294	95	2	5280.00	2025-03-02	bank
295	32	2	5280.00	2025-03-03	bank
296	73	2	7290.00	2025-03-03	card
297	119	2	5520.00	2025-03-03	card
298	116	2	4140.00	2025-03-04	card
299	1	2	4500.00	2025-03-05	card
300	16	2	5760.00	2025-03-05	bank
301	44	2	7600.00	2025-03-05	card
302	91	2	2880.00	2025-03-05	bank
303	92	2	3840.00	2025-03-05	bank
304	94	2	4680.00	2025-03-05	cash
305	40	2	4200.00	2025-03-06	card
306	71	2	4500.00	2025-03-06	card
307	23	2	6400.00	2025-03-07	bank
308	49	2	7020.00	2025-03-07	cash
309	70	2	2625.00	2025-03-07	cash
310	86	2	5280.00	2025-03-07	cash
311	107	2	1080.00	2025-03-07	bank
312	112	2	5865.00	2025-03-07	bank
313	113	2	3680.00	2025-03-07	card
314	34	2	2970.00	2025-03-08	bank
315	35	2	7480.00	2025-03-08	bank
316	59	2	9360.00	2025-03-08	card
317	98	2	2880.00	2025-03-08	bank
318	115	2	4830.00	2025-03-08	card
319	22	2	4800.00	2025-03-09	cash
320	43	2	4200.00	2025-03-09	bank
321	103	2	2430.00	2025-03-09	card
322	89	2	7680.00	2025-03-11	bank
323	110	2	7820.00	2025-03-11	cash
324	14	2	9600.00	2025-03-12	card
325	83	2	4860.00	2025-03-12	bank
326	88	2	1440.00	2025-03-25	card
327	19	2	4800.00	2025-03-26	bank
328	67	2	2000.00	2025-03-26	cash
329	82	2	4860.00	2025-03-27	bank
330	106	2	1620.00	2025-03-27	bank
331	76	2	4860.00	2025-03-28	bank
332	79	2	2700.00	2025-03-28	bank
333	85	2	3840.00	2025-03-29	bank
334	118	2	3910.00	2025-03-29	card
335	13	2	4800.00	2025-03-31	card
336	28	2	2640.00	2025-03-31	bank
337	55	2	3640.00	2025-04-01	bank
338	64	2	4250.00	2025-04-01	cash
339	37	2	2800.00	2025-04-02	cash
340	97	2	1620.00	2025-04-02	card
341	10	2	3300.00	2025-04-03	cash
342	61	2	4250.00	2025-04-03	bank
343	73	2	4860.00	2025-04-04	card
344	1	2	3000.00	2025-04-06	cash
345	16	2	3840.00	2025-04-06	bank
346	91	2	1920.00	2025-04-06	bank
347	94	2	3120.00	2025-04-06	card
348	40	2	2800.00	2025-04-07	bank
349	49	2	4680.00	2025-04-08	card
350	70	2	1750.00	2025-04-08	bank
351	112	2	3910.00	2025-04-08	bank
352	34	2	1980.00	2025-04-09	cash
353	115	2	3220.00	2025-04-09	card
354	22	2	3200.00	2025-04-10	card
355	43	2	2800.00	2025-04-10	bank
356	103	2	1620.00	2025-04-10	cash
357	6	3	18000.00	2025-09-01	card
358	22	3	8800.00	2025-09-01	bank
359	49	3	11700.00	2025-09-01	card
360	110	3	8280.00	2025-09-01	bank
361	124	3	12000.00	2025-09-01	bank
362	137	3	15360.00	2025-09-01	bank
363	172	3	12350.00	2025-09-01	card
364	217	3	7650.00	2025-09-01	cash
365	2	3	10800.00	2025-09-02	cash
366	61	3	8750.00	2025-09-02	cash
367	75	3	17550.00	2025-09-02	card
368	95	3	9360.00	2025-09-02	bank
369	107	3	7020.00	2025-09-02	bank
370	187	3	10625.00	2025-09-02	bank
371	28	3	2750.00	2025-09-03	cash
372	82	3	12150.00	2025-09-03	bank
373	115	3	2300.00	2025-09-03	card
374	125	3	14400.00	2025-09-03	cash
375	136	3	12800.00	2025-09-03	cash
376	207	3	19200.00	2025-09-03	card
377	223	3	7650.00	2025-09-03	bank
378	231	3	14950.00	2025-09-03	cash
379	10	3	9000.00	2025-09-04	bank
380	71	3	6000.00	2025-09-04	cash
381	72	3	6250.00	2025-09-04	bank
382	76	3	12150.00	2025-09-04	cash
383	121	3	12000.00	2025-09-04	bank
384	145	3	7150.00	2025-09-04	card
385	158	3	11400.00	2025-09-04	bank
386	178	3	12350.00	2025-09-04	bank
387	183	3	21250.00	2025-09-04	bank
388	216	3	19200.00	2025-09-04	bank
389	222	3	15300.00	2025-09-04	card
390	233	3	11730.00	2025-09-04	card
391	66	3	17500.00	2025-09-05	bank
392	77	3	4050.00	2025-09-05	bank
393	99	3	12600.00	2025-09-05	bank
394	127	3	8250.00	2025-09-05	bank
395	193	3	12825.00	2025-09-05	bank
396	202	3	12825.00	2025-09-05	bank
397	48	3	17000.00	2025-09-06	card
398	79	3	3375.00	2025-09-06	cash
399	96	3	21600.00	2025-09-06	bank
400	97	3	2250.00	2025-09-06	bank
401	120	3	13800.00	2025-09-06	bank
402	201	3	25650.00	2025-09-06	bank
403	209	3	11520.00	2025-09-06	cash
404	5	3	7200.00	2025-09-07	card
405	17	3	15360.00	2025-09-07	bank
406	54	3	23400.00	2025-09-07	cash
407	169	3	12350.00	2025-09-07	bank
408	190	3	8750.00	2025-09-07	cash
409	194	3	15390.00	2025-09-07	bank
410	227	3	9180.00	2025-09-07	bank
411	9	3	10500.00	2025-09-08	bank
412	13	3	6400.00	2025-09-08	cash
413	38	3	10200.00	2025-09-08	bank
414	85	3	10800.00	2025-09-08	cash
415	150	3	19800.00	2025-09-08	bank
416	180	3	24700.00	2025-09-08	card
417	212	3	9360.00	2025-09-08	bank
418	214	3	9600.00	2025-09-08	card
419	225	3	15300.00	2025-09-08	cash
420	11	3	14400.00	2025-09-09	card
421	12	3	18000.00	2025-09-09	bank
422	34	3	4400.00	2025-09-09	cash
423	55	3	3250.00	2025-09-09	card
424	57	3	10400.00	2025-09-09	bank
425	91	3	10200.00	2025-09-09	bank
426	102	3	12600.00	2025-09-09	card
427	103	3	4500.00	2025-09-09	cash
428	105	3	8100.00	2025-09-09	card
429	146	3	8580.00	2025-09-09	card
430	238	3	6900.00	2025-09-09	bank
431	39	3	4000.00	2025-09-10	bank
432	67	3	2500.00	2025-09-10	bank
433	84	3	24300.00	2025-09-10	card
434	148	3	9900.00	2025-09-10	card
435	173	3	14820.00	2025-09-10	cash
436	186	3	21250.00	2025-09-10	cash
437	224	3	9180.00	2025-09-10	bank
438	228	3	15300.00	2025-09-10	bank
439	126	3	24000.00	2025-09-11	bank
440	155	3	11880.00	2025-09-11	bank
441	157	3	9500.00	2025-09-11	card
442	164	3	11400.00	2025-09-11	cash
443	175	3	12350.00	2025-09-11	cash
444	188	3	12750.00	2025-09-11	card
445	23	3	6720.00	2025-09-12	bank
446	24	3	12800.00	2025-09-12	cash
447	59	3	14040.00	2025-09-12	bank
448	81	3	5400.00	2025-09-12	cash
449	101	3	4860.00	2025-09-12	card
450	111	3	13800.00	2025-09-12	bank
451	122	3	11700.00	2025-09-12	cash
452	141	3	25600.00	2025-09-12	bank
453	147	3	19800.00	2025-09-12	card
454	184	3	10625.00	2025-09-12	bank
455	192	3	21250.00	2025-09-12	card
456	195	3	25650.00	2025-09-12	card
457	213	3	7200.00	2025-09-12	bank
458	218	3	9180.00	2025-09-12	cash
459	219	3	15300.00	2025-09-12	card
460	44	3	10200.00	2025-09-13	bank
461	53	3	14040.00	2025-09-13	cash
462	104	3	4860.00	2025-09-13	card
463	118	3	9200.00	2025-09-13	card
464	131	3	9900.00	2025-09-13	cash
465	135	3	20800.00	2025-09-13	cash
466	139	3	10400.00	2025-09-13	bank
467	19	3	9600.00	2025-09-14	bank
468	43	3	4500.00	2025-09-14	cash
469	92	3	2880.00	2025-09-14	cash
470	114	3	13800.00	2025-09-14	bank
471	181	3	8750.00	2025-09-14	cash
472	185	3	12750.00	2025-09-14	bank
473	198	3	25650.00	2025-09-14	card
474	200	3	12150.00	2025-09-14	bank
475	237	3	19550.00	2025-09-14	card
476	240	3	19550.00	2025-09-14	card
477	16	3	5600.00	2025-09-15	card
478	113	3	8280.00	2025-09-15	card
479	123	3	16500.00	2025-09-15	bank
480	151	3	9900.00	2025-09-15	bank
481	203	3	15390.00	2025-09-15	card
482	229	3	9775.00	2025-09-15	bank
483	27	3	14300.00	2025-09-16	bank
484	37	3	6500.00	2025-09-16	bank
485	116	3	5520.00	2025-09-16	cash
486	117	3	13800.00	2025-09-16	card
487	132	3	24000.00	2025-09-16	cash
488	133	3	12800.00	2025-09-16	card
489	153	3	19800.00	2025-09-16	card
490	210	3	15600.00	2025-09-16	card
491	63	3	5000.00	2025-09-17	bank
492	64	3	6250.00	2025-09-17	bank
493	80	3	10530.00	2025-09-17	card
494	88	3	10800.00	2025-09-17	bank
495	154	3	7150.00	2025-09-17	bank
496	159	3	19000.00	2025-09-17	card
497	174	3	24700.00	2025-09-17	card
498	239	3	11730.00	2025-09-17	cash
499	40	3	6000.00	2025-09-18	bank
500	83	3	8100.00	2025-09-18	card
501	128	3	14400.00	2025-09-18	bank
502	167	3	8400.00	2025-09-18	bank
503	221	3	9180.00	2025-09-18	cash
504	232	3	9775.00	2025-09-18	bank
505	1	3	12000.00	2025-09-19	card
506	89	3	12960.00	2025-09-19	card
507	94	3	5400.00	2025-09-19	cash
508	177	3	24700.00	2025-09-19	bank
509	196	3	12825.00	2025-09-19	bank
510	230	3	11730.00	2025-09-19	cash
511	14	3	15360.00	2025-09-20	bank
512	21	3	25600.00	2025-09-20	card
513	32	3	5940.00	2025-09-20	bank
514	35	3	8580.00	2025-09-20	card
515	73	3	12150.00	2025-09-20	bank
516	160	3	9500.00	2025-09-20	bank
517	166	3	9500.00	2025-09-20	card
518	199	3	12825.00	2025-09-20	cash
519	22	3	5280.00	2025-10-03	card
520	49	3	7020.00	2025-10-03	bank
521	110	3	5520.00	2025-10-03	bank
522	124	3	7200.00	2025-10-03	bank
523	137	3	10240.00	2025-10-03	card
524	172	3	7410.00	2025-10-03	card
525	217	3	4590.00	2025-10-03	bank
526	61	3	5250.00	2025-10-04	card
527	95	3	6240.00	2025-10-04	bank
528	107	3	4680.00	2025-10-04	bank
529	182	3	8500.00	2025-10-04	card
530	187	3	6375.00	2025-10-04	card
531	28	3	1650.00	2025-10-05	bank
532	82	3	7290.00	2025-10-05	card
533	86	3	6240.00	2025-10-05	card
534	115	3	1380.00	2025-10-05	card
535	125	3	9600.00	2025-10-05	card
536	136	3	7680.00	2025-10-05	bank
537	223	3	4590.00	2025-10-05	cash
538	10	3	5400.00	2025-10-06	card
539	71	3	4000.00	2025-10-06	bank
540	76	3	7290.00	2025-10-06	bank
541	121	3	7200.00	2025-10-06	card
542	145	3	4290.00	2025-10-06	cash
543	158	3	7600.00	2025-10-06	cash
544	178	3	7410.00	2025-10-06	card
545	233	3	7820.00	2025-10-06	bank
546	77	3	2700.00	2025-10-07	card
547	127	3	4950.00	2025-10-07	bank
548	193	3	7695.00	2025-10-07	bank
549	202	3	7695.00	2025-10-07	bank
550	79	3	2025.00	2025-10-08	card
551	97	3	1350.00	2025-10-08	cash
552	209	3	7680.00	2025-10-08	bank
553	5	3	4800.00	2025-10-09	cash
554	17	3	10240.00	2025-10-09	cash
555	190	3	5250.00	2025-10-09	bank
556	194	3	10260.00	2025-10-09	card
557	227	3	6120.00	2025-10-09	card
558	13	3	3840.00	2025-10-10	cash
559	38	3	6800.00	2025-10-10	cash
560	85	3	6480.00	2025-10-10	bank
561	212	3	6240.00	2025-10-10	card
562	214	3	5760.00	2025-10-10	cash
563	11	3	9600.00	2025-10-11	cash
564	34	3	2640.00	2025-10-11	card
565	55	3	1950.00	2025-10-11	card
566	91	3	6120.00	2025-10-11	bank
567	103	3	2700.00	2025-10-11	bank
568	146	3	5720.00	2025-10-11	card
569	238	3	4140.00	2025-10-11	cash
570	67	3	1500.00	2025-10-12	bank
571	148	3	5940.00	2025-10-12	bank
572	173	3	9880.00	2025-10-12	bank
573	224	3	6120.00	2025-10-12	card
574	155	3	7920.00	2025-10-13	bank
575	157	3	5700.00	2025-10-13	card
576	164	3	7600.00	2025-10-13	card
577	175	3	7410.00	2025-10-13	card
578	188	3	8500.00	2025-10-13	card
579	23	3	4480.00	2025-10-14	bank
580	59	3	9360.00	2025-10-14	card
581	101	3	3240.00	2025-10-14	card
582	122	3	7800.00	2025-10-14	bank
583	184	3	6375.00	2025-10-14	cash
584	218	3	6120.00	2025-10-14	cash
585	44	3	6800.00	2025-10-15	cash
586	53	3	9360.00	2025-10-15	card
587	104	3	3240.00	2025-10-15	bank
588	118	3	5520.00	2025-10-15	bank
589	131	3	6600.00	2025-10-15	bank
590	139	3	6240.00	2025-10-15	bank
591	19	3	5760.00	2025-10-16	cash
592	43	3	2700.00	2025-10-16	bank
593	92	3	1920.00	2025-10-16	card
594	181	3	5250.00	2025-10-16	card
595	185	3	8500.00	2025-10-16	bank
596	200	3	8100.00	2025-10-16	card
597	215	3	7680.00	2025-10-16	card
598	16	3	3360.00	2025-10-17	bank
599	113	3	5520.00	2025-10-17	card
600	151	3	5940.00	2025-10-17	cash
601	203	3	10260.00	2025-10-17	bank
602	229	3	5865.00	2025-10-17	card
603	37	3	3900.00	2025-10-18	card
604	116	3	3680.00	2025-10-18	cash
605	133	3	7680.00	2025-10-18	card
606	64	3	3750.00	2025-10-19	cash
607	80	3	7020.00	2025-10-19	card
608	88	3	6480.00	2025-10-19	card
609	154	3	4290.00	2025-10-19	cash
610	239	3	7820.00	2025-10-19	cash
611	40	3	3600.00	2025-10-20	bank
612	83	3	5400.00	2025-10-20	bank
613	128	3	9600.00	2025-10-20	cash
614	167	3	5600.00	2025-10-20	card
615	221	3	6120.00	2025-10-20	cash
616	232	3	5865.00	2025-10-20	card
617	1	3	7200.00	2025-10-21	bank
618	89	3	8640.00	2025-10-21	bank
619	94	3	3240.00	2025-10-21	bank
620	152	3	7920.00	2025-10-21	card
621	196	3	7695.00	2025-10-21	bank
622	230	3	7820.00	2025-10-21	bank
623	14	3	10240.00	2025-10-22	bank
624	32	3	3960.00	2025-10-22	bank
625	35	3	5720.00	2025-10-22	bank
626	73	3	7290.00	2025-10-22	card
627	160	3	5700.00	2025-10-22	bank
628	166	3	5700.00	2025-10-22	bank
629	199	3	7695.00	2025-10-22	bank
630	22	3	3520.00	2025-11-04	bank
631	49	3	4680.00	2025-11-04	bank
632	124	3	4800.00	2025-11-04	cash
633	172	3	4940.00	2025-11-04	card
634	217	3	3060.00	2025-11-04	card
635	61	3	3500.00	2025-11-05	bank
636	187	3	4250.00	2025-11-05	cash
637	28	3	1100.00	2025-11-06	card
638	82	3	4860.00	2025-11-06	bank
639	115	3	920.00	2025-11-06	cash
640	136	3	5120.00	2025-11-06	card
641	223	3	3060.00	2025-11-06	card
642	10	3	3600.00	2025-11-07	cash
643	76	3	4860.00	2025-11-07	bank
644	121	3	4800.00	2025-11-07	bank
645	145	3	2860.00	2025-11-07	cash
646	178	3	4940.00	2025-11-07	card
647	127	3	3300.00	2025-11-08	card
648	193	3	5130.00	2025-11-08	card
649	202	3	5130.00	2025-11-08	bank
650	79	3	1350.00	2025-11-09	bank
651	97	3	900.00	2025-11-09	card
652	169	3	4940.00	2025-11-10	bank
653	190	3	3500.00	2025-11-10	card
654	13	3	2560.00	2025-11-11	bank
655	85	3	4320.00	2025-11-11	cash
656	214	3	3840.00	2025-11-11	bank
657	34	3	1760.00	2025-11-12	card
658	55	3	1300.00	2025-11-12	card
659	91	3	4080.00	2025-11-12	bank
660	103	3	1800.00	2025-11-12	card
661	238	3	2760.00	2025-11-12	card
662	67	3	1000.00	2025-11-13	bank
663	148	3	3960.00	2025-11-13	card
664	157	3	3800.00	2025-11-14	card
665	175	3	4940.00	2025-11-14	card
666	184	3	4250.00	2025-11-15	cash
667	118	3	3680.00	2025-11-16	bank
668	139	3	4160.00	2025-11-16	cash
669	19	3	3840.00	2025-11-17	cash
670	43	3	1800.00	2025-11-17	card
671	181	3	3500.00	2025-11-17	card
672	16	3	2240.00	2025-11-18	cash
673	151	3	3960.00	2025-11-18	cash
674	229	3	3910.00	2025-11-18	card
675	37	3	2600.00	2025-11-19	card
676	133	3	5120.00	2025-11-19	card
677	64	3	2500.00	2025-11-20	bank
678	88	3	4320.00	2025-11-20	card
679	154	3	2860.00	2025-11-20	card
680	40	3	2400.00	2025-11-21	bank
681	232	3	3910.00	2025-11-21	bank
682	1	3	4800.00	2025-11-22	card
683	94	3	2160.00	2025-11-22	bank
684	196	3	5130.00	2025-11-22	bank
685	73	3	4860.00	2025-11-23	bank
686	160	3	3800.00	2025-11-23	card
687	166	3	3800.00	2025-11-23	cash
688	199	3	5130.00	2025-11-23	card
689	98	4	2700.00	2026-01-19	bank
690	104	4	1620.00	2026-01-19	bank
691	120	4	5750.00	2026-01-19	bank
692	201	4	24300.00	2026-01-19	cash
693	237	4	19550.00	2026-01-19	cash
694	2	4	5400.00	2026-01-20	bank
695	6	4	19500.00	2026-01-20	cash
696	9	4	9000.00	2026-01-20	card
697	122	4	6300.00	2026-01-20	bank
698	158	4	11400.00	2026-01-20	cash
699	216	4	12000.00	2026-01-20	card
700	13	4	8800.00	2026-01-21	card
701	17	4	13440.00	2026-01-21	cash
702	22	4	8800.00	2026-01-21	cash
703	55	4	8450.00	2026-01-21	card
704	117	4	17250.00	2026-01-21	card
705	139	4	9600.00	2026-01-21	cash
706	145	4	4400.00	2026-01-21	card
707	193	4	12150.00	2026-01-21	bank
708	195	4	18900.00	2026-01-21	card
709	212	4	7200.00	2026-01-21	bank
710	5	4	7200.00	2026-01-22	card
711	11	4	12600.00	2026-01-22	bank
712	32	4	3960.00	2026-01-22	card
713	110	4	11040.00	2026-01-22	card
714	127	4	7500.00	2026-01-22	cash
715	167	4	6000.00	2026-01-22	card
716	215	4	11520.00	2026-01-22	bank
717	218	4	4320.00	2026-01-22	cash
718	231	4	13800.00	2026-01-22	bank
719	238	4	7475.00	2026-01-22	cash
720	1	4	8250.00	2026-01-23	bank
721	43	4	3500.00	2026-01-23	card
722	92	4	6480.00	2026-01-23	card
723	115	4	4025.00	2026-01-23	card
724	118	4	9200.00	2026-01-23	card
725	131	4	9900.00	2026-01-23	card
726	146	4	7920.00	2026-01-23	bank
727	207	4	13200.00	2026-01-23	card
728	44	4	6600.00	2026-01-24	bank
729	48	4	8000.00	2026-01-24	card
730	59	4	7800.00	2026-01-24	bank
731	96	4	12000.00	2026-01-24	bank
732	123	4	16500.00	2026-01-24	card
733	136	4	9600.00	2026-01-24	cash
734	172	4	5200.00	2026-01-24	card
735	222	4	15300.00	2026-01-24	cash
736	225	4	12600.00	2026-01-24	cash
737	19	4	7200.00	2026-01-25	cash
738	73	4	6750.00	2026-01-25	card
739	114	4	14950.00	2026-01-25	bank
740	153	4	13200.00	2026-01-25	bank
741	221	4	6480.00	2026-01-25	card
742	233	4	8280.00	2026-01-25	card
743	14	4	13440.00	2026-01-26	cash
744	57	4	3900.00	2026-01-26	cash
745	97	4	2250.00	2026-01-26	bank
746	101	4	3780.00	2026-01-26	card
747	175	4	5850.00	2026-01-26	bank
748	187	4	7500.00	2026-01-26	bank
749	219	4	15300.00	2026-01-26	bank
750	39	4	8000.00	2026-01-27	bank
751	61	4	2500.00	2026-01-27	card
752	64	4	1875.00	2026-01-27	bank
753	71	4	2250.00	2026-01-27	cash
754	77	4	4050.00	2026-01-27	cash
755	151	4	4950.00	2026-01-27	card
756	152	4	3300.00	2026-01-27	bank
757	166	4	7000.00	2026-01-27	cash
758	181	4	8750.00	2026-01-27	bank
759	227	4	9180.00	2026-01-27	card
760	80	4	5670.00	2026-01-28	bank
761	160	4	9500.00	2026-01-28	card
762	164	4	11400.00	2026-01-28	card
763	173	4	7800.00	2026-01-28	card
764	178	4	2600.00	2026-01-28	cash
765	196	4	12150.00	2026-01-28	bank
766	198	4	24300.00	2026-01-28	card
767	199	4	12150.00	2026-01-28	bank
768	35	4	5940.00	2026-01-29	card
769	76	4	6750.00	2026-01-29	card
770	94	4	4200.00	2026-01-29	card
771	95	4	7200.00	2026-01-29	cash
772	125	4	10800.00	2026-01-29	cash
773	157	4	7000.00	2026-01-29	cash
774	202	4	12150.00	2026-01-29	card
775	223	4	5850.00	2026-01-29	cash
776	230	4	8970.00	2026-01-29	bank
777	12	4	9000.00	2026-01-30	card
778	16	4	2400.00	2026-01-30	bank
779	63	4	5000.00	2026-01-30	cash
780	99	4	9000.00	2026-01-30	card
781	141	4	9600.00	2026-01-30	cash
782	183	4	15000.00	2026-01-30	card
783	214	4	4800.00	2026-01-30	bank
784	102	4	9000.00	2026-01-31	card
785	132	4	22500.00	2026-01-31	bank
786	184	4	10625.00	2026-01-31	bank
787	192	4	10000.00	2026-01-31	cash
788	194	4	11340.00	2026-01-31	bank
789	200	4	11340.00	2026-01-31	bank
790	217	4	3150.00	2026-01-31	card
791	24	4	4800.00	2026-02-01	card
792	67	4	2500.00	2026-02-01	card
793	83	4	2430.00	2026-02-01	card
794	88	4	4200.00	2026-02-01	bank
795	137	4	14400.00	2026-02-01	bank
796	159	4	19000.00	2026-02-01	card
797	224	4	9180.00	2026-02-01	card
798	53	4	7800.00	2026-02-02	cash
799	66	4	5000.00	2026-02-02	bank
800	70	4	1875.00	2026-02-02	cash
801	75	4	8100.00	2026-02-02	bank
802	82	4	4725.00	2026-02-02	card
803	86	4	7200.00	2026-02-02	card
804	111	4	9200.00	2026-02-02	card
805	126	4	22500.00	2026-02-02	card
806	135	4	19200.00	2026-02-02	card
807	147	4	15400.00	2026-02-02	cash
808	150	4	15400.00	2026-02-02	bank
809	169	4	8450.00	2026-02-02	card
810	185	4	9750.00	2026-02-02	card
811	190	4	8750.00	2026-02-02	bank
812	203	4	14580.00	2026-02-02	card
813	209	4	11520.00	2026-02-02	cash
814	10	4	6750.00	2026-02-03	cash
815	54	4	13000.00	2026-02-03	bank
816	89	4	7200.00	2026-02-03	cash
817	124	4	7500.00	2026-02-03	card
818	186	4	15000.00	2026-02-03	bank
819	21	4	17600.00	2026-02-04	card
820	28	4	1650.00	2026-02-04	bank
821	84	4	13500.00	2026-02-04	card
822	113	4	4140.00	2026-02-04	bank
823	116	4	2070.00	2026-02-04	bank
824	128	4	10800.00	2026-02-04	card
825	177	4	11700.00	2026-02-04	bank
826	228	4	10800.00	2026-02-04	card
827	229	4	9775.00	2026-02-04	card
828	232	4	9775.00	2026-02-04	bank
829	23	4	5760.00	2026-02-05	cash
830	30	4	8800.00	2026-02-05	cash
831	37	4	4000.00	2026-02-05	bank
832	85	4	7800.00	2026-02-05	cash
833	154	4	4400.00	2026-02-05	bank
834	155	4	5280.00	2026-02-05	bank
835	34	4	4400.00	2026-02-06	card
836	38	4	6600.00	2026-02-06	bank
837	79	4	2025.00	2026-02-06	card
838	105	4	6300.00	2026-02-06	card
839	107	4	2160.00	2026-02-06	cash
840	182	4	9000.00	2026-02-06	card
841	210	4	15600.00	2026-02-06	bank
842	213	4	7200.00	2026-02-06	bank
843	240	4	19550.00	2026-02-06	bank
844	27	4	12100.00	2026-02-07	bank
845	40	4	1500.00	2026-02-07	card
846	49	4	6500.00	2026-02-07	bank
847	91	4	4200.00	2026-02-07	cash
848	121	4	11250.00	2026-02-07	bank
849	133	4	9600.00	2026-02-07	cash
850	239	4	9660.00	2026-02-07	bank
851	98	4	1800.00	2026-02-20	cash
852	104	4	1080.00	2026-02-20	card
853	2	4	3600.00	2026-02-21	bank
854	122	4	4200.00	2026-02-21	card
855	158	4	7600.00	2026-02-21	card
856	13	4	5280.00	2026-02-22	card
857	17	4	8960.00	2026-02-22	cash
858	22	4	5280.00	2026-02-22	card
859	55	4	5070.00	2026-02-22	card
860	139	4	5760.00	2026-02-22	bank
861	145	4	2640.00	2026-02-22	cash
862	193	4	7290.00	2026-02-22	bank
863	212	4	4800.00	2026-02-22	card
864	5	4	4800.00	2026-02-23	cash
865	11	4	8400.00	2026-02-23	card
866	32	4	2640.00	2026-02-23	bank
867	110	4	7360.00	2026-02-23	card
868	127	4	4500.00	2026-02-23	bank
869	167	4	4000.00	2026-02-23	card
870	215	4	7680.00	2026-02-23	bank
871	218	4	2880.00	2026-02-23	bank
872	238	4	4485.00	2026-02-23	cash
873	1	4	4950.00	2026-02-24	card
874	43	4	2100.00	2026-02-24	card
875	92	4	4320.00	2026-02-24	cash
876	115	4	2415.00	2026-02-24	cash
877	118	4	5520.00	2026-02-24	bank
878	131	4	6600.00	2026-02-24	card
879	146	4	5280.00	2026-02-24	bank
880	44	4	4400.00	2026-02-25	card
881	59	4	5200.00	2026-02-25	bank
882	136	4	5760.00	2026-02-25	card
883	172	4	3120.00	2026-02-25	bank
884	19	4	4320.00	2026-02-26	bank
885	73	4	4050.00	2026-02-26	bank
886	221	4	4320.00	2026-02-26	card
887	233	4	5520.00	2026-02-26	cash
888	14	4	8960.00	2026-02-27	card
889	97	4	1350.00	2026-02-27	bank
890	101	4	2520.00	2026-02-27	bank
891	175	4	3510.00	2026-02-27	card
892	187	4	4500.00	2026-02-27	bank
893	61	4	1500.00	2026-02-28	cash
894	64	4	1125.00	2026-02-28	bank
895	71	4	1500.00	2026-02-28	card
896	77	4	2700.00	2026-02-28	card
897	151	4	2970.00	2026-02-28	bank
898	152	4	2200.00	2026-02-28	card
899	166	4	4200.00	2026-02-28	bank
900	181	4	5250.00	2026-02-28	card
901	227	4	6120.00	2026-02-28	cash
902	80	4	3780.00	2026-03-01	bank
903	160	4	5700.00	2026-03-01	cash
904	173	4	5200.00	2026-03-01	bank
905	178	4	1560.00	2026-03-01	bank
906	196	4	7290.00	2026-03-01	cash
907	199	4	7290.00	2026-03-01	card
908	35	4	3960.00	2026-03-02	bank
909	76	4	4050.00	2026-03-02	bank
910	94	4	2520.00	2026-03-02	card
911	95	4	4800.00	2026-03-02	bank
912	125	4	7200.00	2026-03-02	card
913	157	4	4200.00	2026-03-02	bank
914	202	4	7290.00	2026-03-02	card
915	223	4	3510.00	2026-03-02	card
916	230	4	5980.00	2026-03-02	card
917	16	4	1440.00	2026-03-03	card
918	214	4	2880.00	2026-03-03	card
919	184	4	6375.00	2026-03-04	card
920	194	4	7560.00	2026-03-04	card
921	200	4	7560.00	2026-03-04	cash
922	217	4	1890.00	2026-03-04	cash
923	67	4	1500.00	2026-03-05	bank
924	83	4	1620.00	2026-03-05	card
925	88	4	2520.00	2026-03-05	card
926	137	4	9600.00	2026-03-05	bank
927	224	4	6120.00	2026-03-05	card
928	53	4	5200.00	2026-03-06	bank
929	70	4	1125.00	2026-03-06	card
930	82	4	2835.00	2026-03-06	bank
931	86	4	4800.00	2026-03-06	cash
932	169	4	5070.00	2026-03-06	card
933	185	4	6500.00	2026-03-06	cash
934	190	4	5250.00	2026-03-06	bank
935	209	4	7680.00	2026-03-06	bank
936	10	4	4050.00	2026-03-07	cash
937	89	4	4800.00	2026-03-07	card
938	124	4	4500.00	2026-03-07	bank
939	28	4	990.00	2026-03-08	card
940	113	4	2760.00	2026-03-08	bank
941	116	4	1380.00	2026-03-08	bank
942	128	4	7200.00	2026-03-08	card
943	232	4	5865.00	2026-03-08	bank
944	23	4	3840.00	2026-03-09	bank
945	37	4	2400.00	2026-03-09	card
946	85	4	4680.00	2026-03-09	cash
947	154	4	2640.00	2026-03-09	cash
948	155	4	3520.00	2026-03-09	bank
949	34	4	2640.00	2026-03-10	cash
950	38	4	4400.00	2026-03-10	card
951	79	4	1215.00	2026-03-10	card
952	107	4	1440.00	2026-03-10	bank
953	182	4	6000.00	2026-03-10	card
954	40	4	900.00	2026-03-11	card
955	49	4	3900.00	2026-03-11	bank
956	91	4	2520.00	2026-03-11	bank
957	121	4	6750.00	2026-03-11	bank
958	133	4	5760.00	2026-03-11	bank
959	239	4	6440.00	2026-03-11	bank
960	13	4	3520.00	2026-03-26	card
961	22	4	3520.00	2026-03-26	bank
962	55	4	3380.00	2026-03-26	card
963	139	4	3840.00	2026-03-26	bank
964	145	4	1760.00	2026-03-26	cash
965	193	4	4860.00	2026-03-26	bank
966	127	4	3000.00	2026-03-27	card
967	238	4	2990.00	2026-03-27	cash
968	1	4	3300.00	2026-03-28	card
969	43	4	1400.00	2026-03-28	cash
970	115	4	1610.00	2026-03-28	cash
971	136	4	3840.00	2026-03-29	card
972	172	4	2080.00	2026-03-29	cash
973	19	4	2880.00	2026-03-30	card
974	73	4	2700.00	2026-03-30	card
975	97	4	900.00	2026-03-31	bank
976	175	4	2340.00	2026-03-31	card
977	187	4	3000.00	2026-03-31	card
978	61	4	1000.00	2026-04-01	card
979	64	4	750.00	2026-04-01	bank
980	151	4	1980.00	2026-04-01	bank
981	166	4	2800.00	2026-04-01	card
982	181	4	3500.00	2026-04-01	card
983	160	4	3800.00	2026-04-02	cash
984	178	4	1040.00	2026-04-02	card
985	196	4	4860.00	2026-04-02	bank
986	76	4	2700.00	2026-04-03	bank
987	94	4	1680.00	2026-04-03	card
988	157	4	2800.00	2026-04-03	bank
989	202	4	4860.00	2026-04-03	cash
990	223	4	2340.00	2026-04-03	bank
991	16	4	960.00	2026-04-04	bank
992	214	4	1920.00	2026-04-04	card
993	184	4	4250.00	2026-04-05	bank
994	217	4	1260.00	2026-04-05	bank
995	67	4	1000.00	2026-04-06	cash
996	88	4	1680.00	2026-04-06	cash
997	70	4	750.00	2026-04-07	bank
998	82	4	1890.00	2026-04-07	bank
999	169	4	3380.00	2026-04-07	cash
1000	190	4	3500.00	2026-04-07	bank
1001	10	4	2700.00	2026-04-08	card
1002	124	4	3000.00	2026-04-08	cash
1003	28	4	660.00	2026-04-09	bank
1004	229	4	3910.00	2026-04-09	card
1005	232	4	3910.00	2026-04-09	bank
1006	37	4	1600.00	2026-04-10	bank
1007	85	4	3120.00	2026-04-10	bank
1008	154	4	1760.00	2026-04-10	card
1009	34	4	1760.00	2026-04-11	cash
1010	79	4	810.00	2026-04-11	bank
1011	40	4	600.00	2026-04-12	card
1012	49	4	2600.00	2026-04-12	card
1013	91	4	1680.00	2026-04-12	card
1014	121	4	4500.00	2026-04-12	card
1015	133	4	3840.00	2026-04-12	card
1016	19	5	12800.00	2026-09-01	card
1017	98	5	8640.00	2026-09-01	card
1018	110	5	9660.00	2026-09-01	bank
1019	113	5	11730.00	2026-09-01	card
1020	190	5	6250.00	2026-09-01	bank
1021	192	5	11250.00	2026-09-01	bank
1022	193	5	12150.00	2026-09-01	bank
1023	223	5	6300.00	2026-09-01	card
1024	252	5	24000.00	2026-09-01	bank
1025	274	5	7150.00	2026-09-01	card
1026	286	5	9500.00	2026-09-01	bank
1027	300	5	24700.00	2026-09-01	cash
1028	345	5	12600.00	2026-09-01	cash
1029	86	5	10080.00	2026-09-02	cash
1030	125	5	11700.00	2026-09-02	card
1031	200	5	11340.00	2026-09-02	card
1032	213	5	9600.00	2026-09-02	card
1033	215	5	9360.00	2026-09-02	bank
1034	232	5	6900.00	2026-09-02	bank
1035	254	5	15360.00	2026-09-02	bank
1036	257	5	15360.00	2026-09-02	bank
1037	266	5	8580.00	2026-09-02	card
1038	277	5	9500.00	2026-09-02	cash
1039	314	5	15390.00	2026-09-02	bank
1040	336	5	19200.00	2026-09-02	card
1041	38	5	9000.00	2026-09-03	bank
1042	49	5	9100.00	2026-09-03	bank
1043	59	5	10920.00	2026-09-03	bank
1044	61	5	11250.00	2026-09-03	bank
1045	184	5	8750.00	2026-09-03	card
1046	187	5	3125.00	2026-09-03	card
1047	229	5	6900.00	2026-09-03	bank
1048	253	5	12800.00	2026-09-03	cash
1049	350	5	8280.00	2026-09-03	bank
1050	13	5	12800.00	2026-09-04	card
1051	30	5	18700.00	2026-09-04	card
1052	105	5	14400.00	2026-09-04	bank
1053	240	5	18400.00	2026-09-04	card
1054	259	5	12800.00	2026-09-04	card
1055	310	5	10625.00	2026-09-04	cash
1056	357	5	14950.00	2026-09-04	bank
1057	10	5	13500.00	2026-09-05	card
1058	11	5	12600.00	2026-09-05	cash
1059	24	5	25600.00	2026-09-05	cash
1060	97	5	7200.00	2026-09-05	cash
1061	101	5	8640.00	2026-09-05	card
1062	196	5	9450.00	2026-09-05	card
1063	272	5	11880.00	2026-09-05	cash
1064	305	5	12750.00	2026-09-05	card
1065	115	5	9775.00	2026-09-06	bank
1066	153	5	14300.00	2026-09-06	card
1067	154	5	5500.00	2026-09-06	card
1068	166	5	4000.00	2026-09-06	cash
1069	318	5	25650.00	2026-09-06	bank
1070	342	5	12600.00	2026-09-06	bank
1071	360	5	13800.00	2026-09-06	cash
1072	17	5	15360.00	2026-09-07	card
1073	91	5	7200.00	2026-09-07	card
1074	92	5	12240.00	2026-09-07	cash
1075	111	5	19550.00	2026-09-07	card
1076	118	5	9775.00	2026-09-07	cash
1077	158	5	10200.00	2026-09-07	bank
1078	219	5	12600.00	2026-09-07	card
1079	303	5	15000.00	2026-09-07	card
1080	54	5	18200.00	2026-09-08	card
1081	75	5	18900.00	2026-09-08	bank
1082	79	5	9450.00	2026-09-08	card
1083	99	5	14400.00	2026-09-08	bank
1084	216	5	15600.00	2026-09-08	card
1085	228	5	8100.00	2026-09-08	card
1086	237	5	18400.00	2026-09-08	cash
1087	255	5	17600.00	2026-09-08	bank
1088	283	5	7000.00	2026-09-08	bank
1089	288	5	19000.00	2026-09-08	bank
1090	309	5	21250.00	2026-09-08	bank
1091	332	5	11520.00	2026-09-08	card
1092	34	5	7150.00	2026-09-09	card
1093	37	5	7500.00	2026-09-09	card
1094	67	5	10000.00	2026-09-09	bank
1095	96	5	26400.00	2026-09-09	bank
1096	120	5	23000.00	2026-09-09	card
1097	121	5	5250.00	2026-09-09	cash
1098	131	5	8100.00	2026-09-09	bank
1099	177	5	6500.00	2026-09-09	card
1100	207	5	15600.00	2026-09-09	bank
1101	230	5	6210.00	2026-09-09	bank
1102	270	5	14300.00	2026-09-09	bank
1103	298	5	12350.00	2026-09-09	card
1104	315	5	25650.00	2026-09-09	card
1105	321	5	25650.00	2026-09-09	card
1106	72	5	20000.00	2026-09-10	card
1107	102	5	14400.00	2026-09-10	bank
1108	126	5	24000.00	2026-09-10	card
1109	141	5	12800.00	2026-09-10	card
1110	155	5	5280.00	2026-09-10	bank
1111	199	5	12150.00	2026-09-10	card
1112	311	5	12750.00	2026-09-10	bank
1113	328	5	9600.00	2026-09-10	bank
1114	333	5	19200.00	2026-09-10	cash
1115	344	5	9180.00	2026-09-10	cash
1116	22	5	12800.00	2026-09-11	card
1117	39	5	11000.00	2026-09-11	bank
1118	43	5	7500.00	2026-09-11	cash
1119	242	5	9900.00	2026-09-11	bank
1120	246	5	19500.00	2026-09-11	card
1121	287	5	11400.00	2026-09-11	card
1122	301	5	10625.00	2026-09-11	card
1123	302	5	12750.00	2026-09-11	card
1124	324	5	25650.00	2026-09-11	bank
1125	5	5	16200.00	2026-09-12	bank
1126	27	5	18700.00	2026-09-12	cash
1127	73	5	9450.00	2026-09-12	bank
1128	89	5	12240.00	2026-09-12	cash
1129	95	5	12240.00	2026-09-12	bank
1130	132	5	10500.00	2026-09-12	cash
1131	136	5	9600.00	2026-09-12	card
1132	157	5	6000.00	2026-09-12	bank
1133	175	5	6500.00	2026-09-12	bank
1134	239	5	5520.00	2026-09-12	bank
1135	265	5	9900.00	2026-09-12	bank
1136	359	5	11730.00	2026-09-12	card
1137	9	5	21000.00	2026-09-13	card
1138	80	5	11340.00	2026-09-13	bank
1139	81	5	18900.00	2026-09-13	card
1140	107	5	8640.00	2026-09-13	bank
1141	123	5	18000.00	2026-09-13	bank
1142	164	5	7800.00	2026-09-13	bank
1143	172	5	8450.00	2026-09-13	bank
1144	279	5	14000.00	2026-09-13	card
1145	356	5	11730.00	2026-09-13	card
1146	14	5	15360.00	2026-09-14	cash
1147	55	5	9100.00	2026-09-14	cash
1148	82	5	9450.00	2026-09-14	card
1149	84	5	18900.00	2026-09-14	card
1150	133	5	10400.00	2026-09-14	bank
1151	151	5	4950.00	2026-09-14	bank
1152	169	5	2600.00	2026-09-14	card
1153	178	5	6500.00	2026-09-14	bank
1154	183	5	6250.00	2026-09-14	bank
1155	185	5	6750.00	2026-09-14	card
1156	218	5	4860.00	2026-09-14	bank
1157	245	5	14400.00	2026-09-14	bank
1158	261	5	25600.00	2026-09-14	bank
1159	323	5	15390.00	2026-09-14	card
1160	340	5	7650.00	2026-09-14	bank
1161	341	5	6480.00	2026-09-14	card
1162	351	5	19550.00	2026-09-14	card
1163	355	5	6900.00	2026-09-14	cash
1164	2	5	16200.00	2026-09-15	bank
1165	28	5	7150.00	2026-09-15	cash
1166	44	5	9000.00	2026-09-15	card
1167	128	5	10800.00	2026-09-15	bank
1168	159	5	13000.00	2026-09-15	bank
1169	167	5	5400.00	2026-09-15	card
1170	181	5	3125.00	2026-09-15	card
1171	281	5	11400.00	2026-09-15	card
1172	291	5	24700.00	2026-09-15	card
1173	325	5	9600.00	2026-09-15	card
1174	346	5	7650.00	2026-09-15	bank
1175	23	5	11520.00	2026-09-16	card
1176	35	5	11220.00	2026-09-16	card
1177	103	5	5850.00	2026-09-16	card
1178	124	5	3000.00	2026-09-16	card
1179	137	5	15360.00	2026-09-16	bank
1180	146	5	8580.00	2026-09-16	bank
1181	203	5	10530.00	2026-09-16	card
1182	227	5	7560.00	2026-09-16	bank
1183	278	5	11400.00	2026-09-16	card
1184	292	5	12350.00	2026-09-16	bank
1185	334	5	7800.00	2026-09-16	cash
1186	83	5	15390.00	2026-09-17	bank
1187	106	5	4950.00	2026-09-17	card
1188	147	5	9900.00	2026-09-17	bank
1189	231	5	13800.00	2026-09-17	card
1190	271	5	9900.00	2026-09-17	card
1191	294	5	24700.00	2026-09-17	bank
1192	353	5	8280.00	2026-09-17	bank
1193	76	5	9450.00	2026-09-18	cash
1194	114	5	19550.00	2026-09-18	bank
1195	160	5	8500.00	2026-09-18	card
1196	182	5	10500.00	2026-09-18	cash
1197	202	5	9450.00	2026-09-18	card
1198	210	5	16800.00	2026-09-18	cash
1199	233	5	8280.00	2026-09-18	card
1200	330	5	15600.00	2026-09-18	bank
1201	343	5	5850.00	2026-09-18	bank
1202	352	5	9775.00	2026-09-18	bank
1203	32	5	11220.00	2026-09-19	card
1204	57	5	18200.00	2026-09-19	cash
1205	77	5	11340.00	2026-09-19	cash
1206	117	5	13800.00	2026-09-19	bank
1207	135	5	19200.00	2026-09-19	bank
1208	152	5	3300.00	2026-09-19	bank
1209	195	5	13500.00	2026-09-19	bank
1210	198	5	17550.00	2026-09-19	card
1211	201	5	17550.00	2026-09-19	bank
1212	214	5	8400.00	2026-09-19	bank
1213	295	5	12350.00	2026-09-19	card
1214	304	5	10625.00	2026-09-19	cash
1215	316	5	12825.00	2026-09-19	bank
1216	12	5	21000.00	2026-09-20	card
1217	48	5	15000.00	2026-09-20	card
1218	71	5	12000.00	2026-09-20	card
1219	88	5	16200.00	2026-09-20	cash
1220	104	5	8640.00	2026-09-20	cash
1221	139	5	10400.00	2026-09-20	cash
1222	225	5	11700.00	2026-09-20	bank
1223	247	5	12000.00	2026-09-20	bank
1224	276	5	19800.00	2026-09-20	bank
1225	307	5	10625.00	2026-09-20	cash
1226	308	5	12750.00	2026-09-20	card
1227	337	5	7650.00	2026-09-20	bank
1228	349	5	9775.00	2026-09-20	cash
1229	19	5	7680.00	2026-10-03	card
1230	70	5	6000.00	2026-10-03	bank
1231	98	5	5760.00	2026-10-03	card
1232	110	5	6440.00	2026-10-03	cash
1233	113	5	7820.00	2026-10-03	card
1234	190	5	3750.00	2026-10-03	card
1235	193	5	7290.00	2026-10-03	bank
1236	223	5	3780.00	2026-10-03	bank
1237	286	5	5700.00	2026-10-03	card
1238	86	5	6720.00	2026-10-04	card
1239	125	5	7800.00	2026-10-04	bank
1240	200	5	7560.00	2026-10-04	cash
1241	215	5	6240.00	2026-10-04	bank
1242	232	5	4140.00	2026-10-04	bank
1243	254	5	10240.00	2026-10-04	card
1244	257	5	10240.00	2026-10-04	card
1245	277	5	5700.00	2026-10-04	cash
1246	314	5	10260.00	2026-10-04	cash
1247	38	5	6000.00	2026-10-05	card
1248	49	5	5460.00	2026-10-05	card
1249	61	5	6750.00	2026-10-05	bank
1250	184	5	5250.00	2026-10-05	bank
1251	187	5	1875.00	2026-10-05	card
1252	229	5	4140.00	2026-10-05	card
1253	253	5	7680.00	2026-10-05	bank
1254	350	5	5520.00	2026-10-05	card
1255	13	5	7680.00	2026-10-06	cash
1256	40	5	5700.00	2026-10-06	bank
1257	94	5	6120.00	2026-10-06	card
1258	259	5	7680.00	2026-10-06	card
1259	310	5	6375.00	2026-10-06	card
1260	10	5	8100.00	2026-10-07	bank
1261	11	5	8400.00	2026-10-07	card
1262	97	5	4320.00	2026-10-07	bank
1263	101	5	5760.00	2026-10-07	bank
1264	145	5	2970.00	2026-10-07	cash
1265	196	5	5670.00	2026-10-07	bank
1266	272	5	7920.00	2026-10-07	cash
1267	305	5	8500.00	2026-10-07	bank
1268	115	5	5865.00	2026-10-08	card
1269	166	5	2400.00	2026-10-08	bank
1270	1	5	8100.00	2026-10-09	card
1271	17	5	10240.00	2026-10-09	card
1272	92	5	8160.00	2026-10-09	bank
1273	118	5	5865.00	2026-10-09	bank
1274	158	5	6800.00	2026-10-09	bank
1275	244	5	7200.00	2026-10-09	card
1276	329	5	7680.00	2026-10-09	card
1277	53	5	7280.00	2026-10-10	bank
1278	79	5	5670.00	2026-10-10	cash
1279	283	5	4200.00	2026-10-10	card
1280	332	5	7680.00	2026-10-10	card
1281	37	5	4500.00	2026-10-11	bank
1282	67	5	6000.00	2026-10-11	card
1283	131	5	5400.00	2026-10-11	bank
1284	230	5	4140.00	2026-10-11	bank
1285	298	5	7410.00	2026-10-11	card
1286	116	5	7820.00	2026-10-12	bank
1287	155	5	3520.00	2026-10-12	bank
1288	199	5	7290.00	2026-10-12	bank
1289	311	5	8500.00	2026-10-12	cash
1290	328	5	5760.00	2026-10-12	bank
1291	344	5	6120.00	2026-10-12	card
1292	22	5	7680.00	2026-10-13	card
1293	43	5	4500.00	2026-10-13	bank
1294	221	5	3240.00	2026-10-13	cash
1295	242	5	6600.00	2026-10-13	card
1296	287	5	7600.00	2026-10-13	card
1297	301	5	6375.00	2026-10-13	card
1298	302	5	8500.00	2026-10-13	bank
1299	95	5	8160.00	2026-10-14	bank
1300	136	5	5760.00	2026-10-14	card
1301	157	5	3600.00	2026-10-14	card
1302	175	5	3900.00	2026-10-14	bank
1303	239	5	3680.00	2026-10-14	bank
1304	265	5	5940.00	2026-10-14	bank
1305	338	5	6120.00	2026-10-14	card
1306	359	5	7820.00	2026-10-14	card
1307	80	5	7560.00	2026-10-15	card
1308	85	5	6120.00	2026-10-15	bank
1309	107	5	5760.00	2026-10-15	card
1310	164	5	5200.00	2026-10-15	card
1311	172	5	5070.00	2026-10-15	bank
1312	356	5	7820.00	2026-10-15	card
1313	14	5	10240.00	2026-10-16	card
1314	55	5	5460.00	2026-10-16	bank
1315	64	5	7875.00	2026-10-16	card
1316	82	5	5670.00	2026-10-16	card
1317	122	5	3000.00	2026-10-16	bank
1318	133	5	6240.00	2026-10-16	cash
1319	151	5	2970.00	2026-10-16	card
1320	169	5	1560.00	2026-10-16	cash
1321	178	5	3900.00	2026-10-16	bank
1322	185	5	4500.00	2026-10-16	cash
1323	218	5	3240.00	2026-10-16	cash
1324	323	5	10260.00	2026-10-16	bank
1325	340	5	4590.00	2026-10-16	card
1326	341	5	4320.00	2026-10-16	card
1327	2	5	10800.00	2026-10-17	cash
1328	16	5	7680.00	2026-10-17	bank
1329	28	5	4290.00	2026-10-17	bank
1330	128	5	7200.00	2026-10-17	cash
1331	181	5	1875.00	2026-10-17	bank
1332	209	5	8640.00	2026-10-17	card
1333	281	5	7600.00	2026-10-17	bank
1334	325	5	5760.00	2026-10-17	bank
1335	346	5	4590.00	2026-10-17	cash
1336	23	5	7680.00	2026-10-18	bank
1337	35	5	7480.00	2026-10-18	bank
1338	103	5	3510.00	2026-10-18	card
1339	124	5	1800.00	2026-10-18	card
1340	137	5	10240.00	2026-10-18	bank
1341	146	5	5720.00	2026-10-18	bank
1342	203	5	7020.00	2026-10-18	cash
1343	227	5	5040.00	2026-10-18	bank
1344	278	5	7600.00	2026-10-18	bank
1345	292	5	7410.00	2026-10-18	bank
1346	83	5	10260.00	2026-10-19	bank
1347	106	5	2970.00	2026-10-19	card
1348	271	5	5940.00	2026-10-19	card
1349	353	5	5520.00	2026-10-19	cash
1350	76	5	5670.00	2026-10-20	card
1351	160	5	5100.00	2026-10-20	card
1352	182	5	7000.00	2026-10-20	bank
1353	202	5	5670.00	2026-10-20	cash
1354	224	5	5040.00	2026-10-20	card
1355	233	5	5520.00	2026-10-20	bank
1356	343	5	3510.00	2026-10-20	card
1357	32	5	7480.00	2026-10-21	cash
1358	77	5	7560.00	2026-10-21	card
1359	152	5	2200.00	2026-10-21	bank
1360	295	5	7410.00	2026-10-21	bank
1361	304	5	6375.00	2026-10-21	bank
1362	316	5	7695.00	2026-10-21	card
1363	71	5	8000.00	2026-10-22	bank
1364	88	5	9720.00	2026-10-22	bank
1365	104	5	5760.00	2026-10-22	cash
1366	139	5	6240.00	2026-10-22	card
1367	247	5	7200.00	2026-10-22	card
1368	307	5	6375.00	2026-10-22	bank
1369	337	5	4590.00	2026-10-22	bank
1370	349	5	5865.00	2026-10-22	card
1371	19	5	5120.00	2026-11-04	card
1372	70	5	4000.00	2026-11-04	bank
1373	193	5	4860.00	2026-11-04	bank
1374	223	5	2520.00	2026-11-04	card
1375	274	5	2860.00	2026-11-04	cash
1376	286	5	3800.00	2026-11-04	card
1377	232	5	2760.00	2026-11-05	card
1378	277	5	3800.00	2026-11-05	cash
1379	49	5	3640.00	2026-11-06	cash
1380	61	5	4500.00	2026-11-06	card
1381	184	5	3500.00	2026-11-06	card
1382	187	5	1250.00	2026-11-06	cash
1383	229	5	2760.00	2026-11-06	card
1384	253	5	5120.00	2026-11-06	bank
1385	13	5	5120.00	2026-11-07	bank
1386	40	5	3800.00	2026-11-07	bank
1387	94	5	4080.00	2026-11-07	card
1388	259	5	5120.00	2026-11-07	card
1389	310	5	4250.00	2026-11-07	cash
1390	10	5	5400.00	2026-11-08	cash
1391	97	5	2880.00	2026-11-08	cash
1392	145	5	1980.00	2026-11-08	bank
1393	115	5	3910.00	2026-11-09	bank
1394	154	5	2200.00	2026-11-09	card
1395	166	5	1600.00	2026-11-09	card
1396	1	5	5400.00	2026-11-10	bank
1397	91	5	2880.00	2026-11-10	bank
1398	118	5	3910.00	2026-11-10	card
1399	244	5	4800.00	2026-11-10	bank
1400	79	5	3780.00	2026-11-11	bank
1401	283	5	2800.00	2026-11-11	bank
1402	34	5	2860.00	2026-11-12	bank
1403	37	5	3000.00	2026-11-12	card
1404	67	5	4000.00	2026-11-12	cash
1405	121	5	2100.00	2026-11-12	bank
1406	298	5	4940.00	2026-11-12	card
1407	199	5	4860.00	2026-11-13	card
1408	22	5	5120.00	2026-11-14	bank
1409	43	5	3000.00	2026-11-14	cash
1410	301	5	4250.00	2026-11-14	bank
1411	73	5	3780.00	2026-11-15	bank
1412	136	5	3840.00	2026-11-15	card
1413	157	5	2400.00	2026-11-15	card
1414	175	5	2600.00	2026-11-15	card
1415	265	5	3960.00	2026-11-15	card
1416	85	5	4080.00	2026-11-16	bank
1417	172	5	3380.00	2026-11-16	bank
1418	55	5	3640.00	2026-11-17	bank
1419	82	5	3780.00	2026-11-17	card
1420	133	5	4160.00	2026-11-17	cash
1421	151	5	1980.00	2026-11-17	card
1422	169	5	1040.00	2026-11-17	card
1423	178	5	2600.00	2026-11-17	card
1424	340	5	3060.00	2026-11-17	cash
1425	355	5	2760.00	2026-11-17	bank
1426	28	5	2860.00	2026-11-18	cash
1427	181	5	1250.00	2026-11-18	card
1428	325	5	3840.00	2026-11-18	bank
1429	346	5	3060.00	2026-11-18	bank
1430	103	5	2340.00	2026-11-19	bank
1431	124	5	1200.00	2026-11-19	bank
1432	292	5	4940.00	2026-11-19	card
1433	334	5	3120.00	2026-11-19	card
1434	106	5	1980.00	2026-11-20	bank
1435	271	5	3960.00	2026-11-20	cash
1436	76	5	3780.00	2026-11-21	bank
1437	160	5	3400.00	2026-11-21	bank
1438	202	5	3780.00	2026-11-21	card
1439	343	5	2340.00	2026-11-21	card
1440	352	5	3910.00	2026-11-21	card
1441	214	5	3360.00	2026-11-22	card
1442	295	5	4940.00	2026-11-22	cash
1443	304	5	4250.00	2026-11-22	bank
1444	316	5	5130.00	2026-11-22	bank
1445	88	5	6480.00	2026-11-23	bank
1446	139	5	4160.00	2026-11-23	cash
1447	247	5	4800.00	2026-11-23	cash
1448	337	5	3060.00	2026-11-23	bank
1449	349	5	3910.00	2026-11-23	card
1450	14	1	10240.00	2024-10-08	bank
1451	97	3	2250.00	2025-09-06	bank
1452	13	4	8800.00	2026-01-21	card
1453	181	4	5250.00	2026-02-28	card
1454	213	6	3000.00	2026-12-22	card
1455	362	6	5000.00	2026-12-22	bank
1460	5	6	1000.00	2026-12-22	card
1461	5	6	1000.00	2026-12-22	card
\.


--
-- Data for Name: prerequisites; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.prerequisites (course_id, required_course_id) FROM stdin;
2	1
3	2
4	3
6	5
7	6
8	7
10	9
11	10
12	11
14	13
15	14
16	15
18	17
19	18
20	19
22	21
23	22
24	23
26	25
27	26
28	27
30	29
31	30
32	31
34	33
35	34
36	35
38	37
39	38
40	39
12	1
19	9
4	1
\.


--
-- Data for Name: program_courses; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.program_courses (program_id, course_id, semester_no, is_required) FROM stdin;
1	1	1	t
1	9	1	t
1	29	1	t
1	5	1	f
1	37	5	t
1	13	5	t
1	17	5	t
1	33	5	f
2	5	1	t
2	1	1	t
2	9	1	t
2	29	1	f
2	37	5	t
2	21	5	t
2	17	5	t
2	33	5	f
3	9	1	t
3	13	1	t
3	1	1	t
3	29	1	f
3	17	5	t
3	25	5	t
3	5	5	t
3	33	5	f
4	13	1	t
4	9	1	t
4	29	1	t
4	37	1	f
4	1	5	t
4	5	5	t
4	33	5	t
4	17	5	f
5	17	1	t
5	9	1	t
5	25	1	t
5	29	1	f
5	21	5	t
5	33	5	t
5	1	5	t
5	5	5	f
6	21	1	t
6	17	1	t
6	29	1	t
6	33	1	f
6	25	5	t
6	9	5	t
6	1	5	t
6	5	5	f
7	25	1	t
7	17	1	t
7	9	1	t
7	29	1	f
7	21	5	t
7	1	5	t
7	33	5	t
7	5	5	f
8	29	1	t
8	33	1	t
8	21	1	t
8	1	1	f
8	5	5	t
8	17	5	t
8	25	5	t
8	9	5	f
9	33	1	t
9	29	1	t
9	17	1	t
9	21	1	f
9	1	5	t
9	25	5	t
9	5	5	t
9	9	5	f
10	37	1	t
10	13	1	t
10	9	1	t
10	1	1	f
10	29	5	t
10	5	5	t
10	17	5	t
10	33	5	f
1	2	2	t
1	10	2	t
1	30	2	t
1	6	2	f
1	38	6	t
1	14	6	t
1	18	6	t
1	34	6	f
2	6	2	t
2	2	2	t
2	10	2	t
2	30	2	f
2	38	6	t
2	22	6	t
2	18	6	t
2	34	6	f
3	10	2	t
3	14	2	t
3	2	2	t
3	30	2	f
3	18	6	t
3	26	6	t
3	6	6	t
3	34	6	f
4	14	2	t
4	10	2	t
4	30	2	t
4	38	2	f
4	2	6	t
4	6	6	t
4	34	6	t
4	18	6	f
5	18	2	t
5	10	2	t
5	26	2	t
5	30	2	f
5	22	6	t
5	34	6	t
5	2	6	t
5	6	6	f
6	22	2	t
6	18	2	t
6	30	2	t
6	34	2	f
6	26	6	t
6	10	6	t
6	2	6	t
6	6	6	f
7	26	2	t
7	18	2	t
7	10	2	t
7	30	2	f
7	22	6	t
7	2	6	t
7	34	6	t
7	6	6	f
8	30	2	t
8	34	2	t
8	22	2	t
8	2	2	f
8	6	6	t
8	18	6	t
8	26	6	t
8	10	6	f
9	34	2	t
9	30	2	t
9	18	2	t
9	22	2	f
9	2	6	t
9	26	6	t
9	6	6	t
9	10	6	f
10	38	2	t
10	14	2	t
10	10	2	t
10	2	2	f
10	30	6	t
10	6	6	t
10	18	6	t
10	34	6	f
1	3	3	t
1	11	3	t
1	31	3	t
1	7	3	f
2	7	3	t
2	3	3	t
2	11	3	t
2	31	3	f
3	11	3	t
3	15	3	t
3	3	3	t
3	31	3	f
4	15	3	t
4	11	3	t
4	31	3	t
4	39	3	f
5	19	3	t
5	11	3	t
5	27	3	t
5	31	3	f
6	23	3	t
6	19	3	t
6	31	3	t
6	35	3	f
7	27	3	t
7	19	3	t
7	11	3	t
7	31	3	f
8	31	3	t
8	35	3	t
8	23	3	t
8	3	3	f
9	35	3	t
9	31	3	t
9	19	3	t
9	23	3	f
10	39	3	t
10	15	3	t
10	11	3	t
10	3	3	f
1	4	4	t
1	12	4	t
1	32	4	t
1	8	4	f
2	8	4	t
2	4	4	t
2	12	4	t
2	32	4	f
3	12	4	t
3	16	4	t
3	4	4	t
3	32	4	f
4	16	4	t
4	12	4	t
4	32	4	t
4	40	4	f
5	20	4	t
5	12	4	t
5	28	4	t
5	32	4	f
6	24	4	t
6	20	4	t
6	32	4	t
6	36	4	f
7	28	4	t
7	20	4	t
7	12	4	t
7	32	4	f
8	32	4	t
8	36	4	t
8	24	4	t
8	4	4	f
9	36	4	t
9	32	4	t
9	20	4	t
9	24	4	f
10	40	4	t
10	16	4	t
10	12	4	t
10	4	4	f
\.


--
-- Data for Name: programs; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.programs (program_id, department_id, name, degree, price_per_credit) FROM stdin;
1	1	Computer Science	Bachelor	1500.00
2	2	Software Engineering	Bachelor	1600.00
3	3	Applied Mathematics	Bachelor	1100.00
4	4	Physics	Bachelor	1000.00
5	5	Economics	Bachelor	1300.00
6	6	Management	Bachelor	1250.00
7	7	Finance and Accounting	Bachelor	1350.00
8	8	Linguistics	Bachelor	1200.00
9	9	History	Bachelor	900.00
10	10	Electrical Engineering	Bachelor	1150.00
\.


--
-- Data for Name: rooms; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.rooms (room_id, building, room_no, seat_count, room_type) FROM stdin;
1	Main	101	120	lecture
2	Main	102	90	lecture
3	Main	203	60	lecture
4	Main	204	60	lecture
5	Main	305	45	lecture
6	North	106	40	seminar
7	North	107	40	seminar
8	North	208	36	seminar
9	North	209	36	seminar
10	North	310	30	seminar
11	Lab	111	30	laboratory
12	Lab	112	30	laboratory
13	Lab	213	30	laboratory
14	Lab	214	32	laboratory
15	Lab	315	32	laboratory
16	New	101	50	lecture
18	New	103	40	lecture
\.


--
-- Data for Name: schedule; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.schedule (schedule_id, section_id, room_id, weekday, pair_no) FROM stdin;
1	1	1	1	1
2	1	8	2	2
3	2	15	3	3
4	2	7	4	4
5	3	14	5	5
6	3	6	6	6
7	4	7	1	2
8	4	14	2	3
9	5	12	3	5
10	5	4	4	6
11	6	6	3	4
12	6	13	4	5
13	7	5	5	1
14	7	12	6	2
15	8	5	5	6
16	8	6	6	1
17	9	13	1	3
18	9	5	2	4
19	10	4	1	4
20	10	11	2	5
21	11	3	3	6
22	11	4	4	1
23	12	10	1	5
24	12	2	2	6
25	13	11	5	2
26	13	3	6	3
27	14	2	5	3
28	14	9	6	4
29	15	3	3	1
30	15	10	4	2
31	16	1	1	6
32	16	2	2	1
33	17	9	3	2
34	17	1	4	3
35	18	2	1	1
36	18	9	2	2
37	19	8	5	4
38	19	15	6	5
39	20	1	3	3
40	20	8	4	4
41	21	15	5	5
42	21	7	6	6
43	22	8	1	2
44	22	15	2	3
45	23	7	3	4
46	23	14	4	5
47	24	1	1	1
48	24	8	2	2
49	25	15	3	3
50	25	7	4	4
51	26	14	5	5
52	26	6	6	6
53	27	5	5	6
54	27	6	6	1
55	28	6	3	4
56	28	13	4	5
57	29	7	1	2
58	29	14	2	3
59	30	13	1	3
60	30	5	2	4
61	31	5	5	1
62	31	12	6	2
63	32	12	3	5
64	32	4	4	6
65	33	4	1	4
66	33	11	2	5
67	34	3	3	6
68	34	4	4	1
69	35	11	5	2
70	35	3	6	3
71	36	3	3	1
72	36	10	4	2
73	37	2	5	3
74	37	9	6	4
75	38	10	1	5
76	38	2	2	6
77	39	1	1	6
78	39	2	2	1
79	40	9	3	2
80	40	1	4	3
81	41	8	5	4
82	41	15	6	5
83	42	1	1	1
84	42	8	2	2
85	43	7	1	2
86	43	14	2	3
87	44	15	3	3
88	44	7	4	4
89	45	14	5	5
90	45	6	6	6
91	46	6	3	4
92	46	13	4	5
93	47	13	1	3
94	47	5	2	4
95	48	5	5	6
96	48	6	6	1
97	49	12	3	5
98	49	4	4	6
99	50	5	5	1
100	50	12	6	2
101	51	11	5	2
102	51	3	6	3
103	52	4	1	4
104	52	11	2	5
105	53	3	3	6
106	53	4	4	1
107	54	10	1	5
108	54	2	2	6
109	55	2	5	3
110	55	9	6	4
111	56	1	1	6
112	56	2	2	1
113	57	3	3	1
114	57	10	4	2
115	58	9	3	2
116	58	1	4	3
117	59	2	1	1
118	59	9	2	2
119	60	8	5	4
120	60	15	6	5
121	61	1	3	3
122	61	8	4	4
123	62	15	5	5
124	62	7	6	6
125	63	8	1	2
126	63	15	2	3
127	64	7	3	4
128	64	14	4	5
129	65	6	5	6
130	65	7	6	1
131	66	14	1	3
132	66	6	2	4
133	67	13	3	5
134	67	5	4	6
135	68	11	1	5
136	68	3	2	6
137	69	6	5	1
138	69	13	6	2
139	70	4	3	6
140	70	5	4	1
141	71	5	1	4
142	71	12	2	5
143	72	4	3	1
144	72	11	4	2
145	73	12	5	2
146	73	4	6	3
147	74	3	5	3
148	74	10	6	4
149	75	10	3	2
150	75	2	4	3
151	76	2	1	6
152	76	3	2	1
153	77	3	1	1
154	77	10	2	2
155	78	9	5	4
156	78	1	6	5
157	79	1	1	1
158	79	8	2	2
159	80	14	5	5
160	80	6	6	6
161	81	15	3	3
162	81	7	4	4
163	82	7	1	2
164	82	14	2	3
165	83	6	3	4
166	83	13	4	5
167	84	5	5	6
168	84	6	6	1
169	85	12	3	5
170	85	4	4	6
171	86	5	5	1
172	86	12	6	2
173	87	4	1	4
174	87	11	2	5
175	88	13	1	3
176	88	5	2	4
177	89	11	5	2
178	89	3	6	3
179	90	3	3	6
180	90	4	4	1
181	91	10	1	5
182	91	2	2	6
183	92	3	3	1
184	92	10	4	2
185	93	2	5	3
186	93	9	6	4
187	94	9	3	2
188	94	1	4	3
189	95	2	1	1
190	95	9	2	2
191	96	8	5	4
192	96	15	6	5
193	97	1	1	6
194	97	2	2	1
195	98	1	3	3
196	98	8	4	4
197	99	15	5	5
198	99	7	6	6
199	100	8	1	2
200	100	15	2	3
201	101	14	1	3
202	101	6	2	4
203	102	7	3	4
204	102	14	4	5
205	103	13	3	5
206	103	5	4	6
207	104	6	5	1
208	104	13	6	2
209	105	5	1	4
210	105	12	2	5
211	106	6	5	6
212	106	7	6	1
213	107	12	5	2
214	107	4	6	3
215	108	4	3	6
216	108	5	4	1
217	109	4	3	1
218	109	11	4	2
219	110	11	1	5
220	110	3	2	6
221	111	5	5	6
222	111	6	6	1
223	112	14	5	5
224	112	6	6	6
225	113	1	1	1
226	113	8	2	2
227	114	15	3	3
228	114	7	4	4
229	115	13	1	3
230	115	5	2	4
231	116	7	1	2
232	116	14	2	3
233	117	6	3	4
234	117	13	4	5
235	118	12	3	5
236	118	4	4	6
237	119	3	3	6
238	119	4	4	1
239	120	5	5	1
240	120	12	6	2
241	121	4	1	4
242	121	11	2	5
243	122	11	5	2
244	122	3	6	3
245	123	3	3	1
246	123	10	4	2
247	124	2	1	1
248	124	9	2	2
249	125	10	1	5
250	125	2	2	6
251	126	1	3	3
252	126	8	4	4
253	127	2	5	3
254	127	9	6	4
255	128	1	1	6
256	128	2	2	1
257	129	8	5	4
258	129	15	6	5
259	130	9	3	2
260	130	1	4	3
261	131	15	5	5
262	131	7	6	6
263	132	7	3	4
264	132	14	4	5
265	133	6	5	6
266	133	7	6	1
267	134	5	1	4
268	134	12	2	5
269	135	4	3	6
270	135	5	4	1
271	136	14	1	3
272	136	6	2	4
273	137	13	3	5
274	137	5	4	6
275	138	6	5	1
276	138	13	6	2
277	139	12	5	2
278	139	4	6	3
279	140	4	3	1
280	140	11	4	2
281	141	2	1	6
282	141	3	2	1
283	142	11	1	5
284	142	3	2	6
285	143	3	5	3
286	143	10	6	4
287	144	2	3	3
288	144	9	4	4
289	145	1	5	5
290	145	8	6	6
291	146	10	3	2
292	146	2	4	3
293	147	9	5	4
294	147	1	6	5
295	148	15	1	3
296	148	7	2	4
297	149	8	3	4
298	149	15	4	5
299	150	7	5	6
300	150	8	6	1
301	151	6	1	4
302	151	13	2	5
303	152	14	3	5
304	152	6	4	6
305	153	9	1	2
306	153	1	2	3
307	154	7	5	1
308	154	14	6	2
309	155	13	5	2
310	155	5	6	3
311	156	5	3	6
312	156	6	4	1
313	157	4	5	3
314	157	11	6	4
315	158	12	1	5
316	158	4	2	6
317	159	5	3	1
318	159	12	4	2
319	160	3	1	6
320	160	4	2	1
321	161	11	3	2
322	161	3	4	3
323	162	4	1	1
324	162	11	2	2
325	163	3	3	3
326	163	10	4	4
327	164	10	5	4
328	164	2	6	5
329	165	14	5	5
330	165	6	6	6
331	166	1	1	1
332	166	8	2	2
333	167	6	3	4
334	167	13	4	5
335	168	7	1	2
336	168	14	2	3
337	169	5	5	6
338	169	6	6	1
339	170	13	1	3
340	170	5	2	4
341	171	12	3	5
342	171	4	4	6
343	172	5	5	1
344	172	12	6	2
345	173	4	1	4
346	173	11	2	5
347	174	3	3	6
348	174	4	4	1
349	175	11	5	2
350	175	3	6	3
351	176	3	3	1
352	176	10	4	2
353	177	10	1	5
354	177	2	2	6
355	178	9	3	2
356	178	1	4	3
357	179	2	5	3
358	179	9	6	4
359	180	2	1	1
360	180	9	2	2
361	181	15	3	3
362	181	7	4	4
363	182	8	1	2
364	182	15	2	3
365	183	3	1	1
366	183	10	2	2
367	184	1	1	6
368	184	2	2	1
369	185	8	5	4
370	185	15	6	5
\.


--
-- Data for Name: sections; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.sections (section_id, course_id, term_id, instructor_id, section_no, capacity, status) FROM stdin;
1	1	1	2	1	25	closed
2	1	1	4	2	25	closed
3	1	1	4	3	25	closed
4	5	1	5	1	30	closed
5	9	1	11	1	20	closed
6	9	1	9	2	20	closed
7	9	1	12	3	20	closed
8	9	1	9	4	20	closed
9	9	1	10	5	20	closed
10	13	1	14	1	25	closed
11	13	1	15	2	25	closed
12	17	1	20	1	30	closed
13	17	1	17	2	30	closed
14	21	1	23	1	20	closed
15	21	1	22	2	20	closed
16	25	1	28	1	25	closed
17	29	1	30	1	30	closed
18	29	1	32	2	30	closed
19	29	1	30	3	30	closed
20	29	1	32	4	30	closed
21	33	1	34	1	20	closed
22	33	1	35	2	20	closed
23	37	1	38	1	25	closed
24	2	2	1	1	30	closed
25	2	2	1	2	30	closed
26	6	2	5	1	20	closed
27	10	2	11	1	25	closed
28	10	2	10	2	25	closed
29	10	2	9	3	25	closed
30	14	2	13	1	30	closed
31	18	2	19	1	20	closed
32	18	2	18	2	20	closed
33	22	2	23	1	25	closed
34	22	2	23	2	25	closed
35	26	2	26	1	30	closed
36	30	2	30	1	20	closed
37	30	2	32	2	20	closed
38	30	2	29	3	20	closed
39	30	2	32	4	20	closed
40	34	2	33	1	25	closed
41	38	2	37	1	30	closed
42	1	3	3	1	25	closed
43	1	3	4	2	25	closed
44	1	3	3	3	25	closed
45	3	3	3	1	20	closed
46	3	3	4	2	20	closed
47	5	3	7	1	30	closed
48	7	3	5	1	25	closed
49	9	3	9	1	20	closed
50	9	3	10	2	20	closed
51	9	3	12	3	20	closed
52	9	3	11	4	20	closed
53	11	3	11	1	30	closed
54	11	3	12	2	30	closed
55	13	3	16	1	25	closed
56	13	3	16	2	25	closed
57	15	3	13	1	20	closed
58	15	3	16	2	20	closed
59	17	3	19	1	30	closed
60	17	3	17	2	30	closed
61	19	3	19	1	25	closed
62	21	3	21	1	20	closed
63	21	3	21	2	20	closed
64	23	3	22	1	30	closed
65	25	3	25	1	25	closed
66	27	3	26	1	20	closed
67	29	3	29	1	30	closed
68	29	3	32	2	30	closed
69	29	3	29	3	30	closed
70	29	3	30	4	30	closed
71	31	3	29	1	25	closed
72	31	3	32	2	25	closed
73	31	3	30	3	25	closed
74	33	3	35	1	20	closed
75	33	3	36	2	20	closed
76	35	3	35	1	30	closed
77	37	3	40	1	25	closed
78	39	3	38	1	20	closed
79	2	4	1	1	30	closed
80	2	4	2	2	30	closed
81	4	4	1	1	25	closed
82	4	4	3	2	25	closed
83	6	4	6	1	20	closed
84	8	4	6	1	30	closed
85	10	4	10	1	25	closed
86	10	4	11	2	25	closed
87	10	4	11	3	25	closed
88	12	4	9	1	20	closed
89	14	4	15	1	30	closed
90	16	4	14	1	25	closed
91	18	4	19	1	20	closed
92	18	4	20	2	20	closed
93	20	4	20	1	30	closed
94	22	4	23	1	25	closed
95	22	4	24	2	25	closed
96	24	4	23	1	20	closed
97	24	4	22	2	20	closed
98	26	4	28	1	30	closed
99	28	4	28	1	25	closed
100	30	4	29	1	20	closed
101	30	4	32	2	20	closed
102	30	4	30	3	20	closed
103	30	4	32	4	20	closed
104	30	4	32	5	20	closed
105	32	4	32	1	30	closed
106	32	4	30	2	30	closed
107	34	4	34	1	25	closed
108	36	4	33	1	20	closed
109	38	4	40	1	30	closed
110	40	4	38	1	25	closed
111	1	5	3	1	25	open
112	1	5	2	2	25	closed
113	1	5	1	3	25	closed
114	1	5	1	4	25	open
115	1	5	3	5	25	open
116	3	5	2	1	20	open
117	3	5	2	2	20	closed
118	5	5	5	1	30	closed
119	5	5	6	2	30	open
120	5	5	5	3	30	open
121	5	5	5	4	30	closed
122	7	5	6	1	25	closed
123	9	5	10	1	20	open
124	9	5	12	2	20	closed
125	9	5	9	3	20	closed
126	9	5	12	4	20	open
127	9	5	10	5	20	closed
128	9	5	10	6	20	closed
129	11	5	11	1	30	closed
130	11	5	10	2	30	closed
131	13	5	13	1	25	closed
132	13	5	16	2	25	open
133	15	5	16	1	20	closed
134	17	5	19	1	30	closed
135	17	5	19	2	30	closed
136	17	5	17	3	30	open
137	17	5	17	4	30	open
138	19	5	18	1	25	open
139	21	5	21	1	20	closed
140	21	5	22	2	20	closed
141	21	5	23	3	20	closed
142	21	5	21	4	20	closed
143	23	5	22	1	30	open
144	25	5	28	1	25	open
145	25	5	28	2	25	closed
146	25	5	26	3	25	closed
147	27	5	27	1	20	open
148	29	5	31	1	30	closed
149	29	5	30	2	30	closed
150	29	5	30	3	30	open
151	29	5	32	4	30	open
152	31	5	31	1	25	closed
153	31	5	29	2	25	open
154	31	5	31	3	25	closed
155	33	5	34	1	20	open
156	33	5	33	2	20	closed
157	33	5	35	3	20	closed
158	33	5	34	4	20	closed
159	33	5	34	5	20	closed
160	33	5	35	6	20	open
161	35	5	35	1	30	open
162	37	5	40	1	25	closed
163	37	5	40	2	25	open
164	39	5	37	1	20	open
165	2	6	3	1	30	open
166	4	6	1	1	25	open
167	6	6	6	1	20	open
168	8	6	5	1	30	open
169	10	6	12	1	25	open
170	12	6	12	1	20	open
171	14	6	14	1	30	open
172	16	6	16	1	25	open
173	18	6	20	1	20	open
174	22	6	22	1	25	open
175	26	6	28	1	30	open
176	30	6	30	1	20	open
177	32	6	29	1	30	open
178	34	6	36	1	25	open
179	34	6	33	2	25	open
180	38	6	40	1	30	open
181	3	6	2	9	1	open
182	16	5	14	9	15	open
183	28	5	27	9	15	open
185	40	6	38	9	20	open
184	36	6	34	9	20	closed
\.


--
-- Data for Name: student_groups; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.student_groups (group_id, program_id, curator_id, name, start_year) FROM stdin;
1	1	4	CS-24	2024
2	2	7	SE-24	2024
3	3	10	AM-24	2024
4	4	15	PH-24	2024
5	5	\N	EC-24	2024
6	6	22	MG-24	2024
7	7	26	FA-24	2024
8	8	30	LN-24	2024
9	9	\N	HS-24	2024
10	10	40	EE-24	2024
11	1	4	CS-25	2025
12	2	7	SE-25	2025
13	3	\N	AM-25	2025
14	4	16	PH-25	2025
15	5	19	EC-25	2025
16	6	22	MG-25	2025
17	7	26	FA-25	2025
18	8	32	LN-25	2025
19	9	36	HS-25	2025
20	10	\N	EE-25	2025
21	1	2	CS-26	2026
22	2	8	SE-26	2026
23	3	10	AM-26	2026
24	4	16	PH-26	2026
25	5	18	EC-26	2026
26	6	22	MG-26	2026
27	7	\N	FA-26	2026
28	8	30	LN-26	2026
29	9	35	HS-26	2026
30	10	38	EE-26	2026
\.


--
-- Data for Name: student_profiles; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.student_profiles (student_id, birth_date, phone, city, address) FROM stdin;
1	2005-08-27	+996 555 100037	Bishkek	Building 2
2	2005-04-16	+996 555 100074	Osh	Building 3
3	2005-10-02	+996 555 100111	Talas	Building 4
4	2005-11-15	+996 555 100148	Bishkek	\N
5	2004-11-14	+996 555 100185	Bishkek	\N
6	2005-06-03	+996 555 100222	Talas	Building 7
7	2005-04-25	+996 555 100259	Bishkek	\N
8	2005-10-26	+996 555 100296	Karakol	Building 9
9	2005-12-02	+996 555 100333	Naryn	Building 10
10	2005-07-10	+996 555 100370	Jalal-Abad	\N
11	2005-03-23	+996 555 100407	Talas	Building 12
12	2004-10-13	+996 555 100444	Bishkek	\N
13	2005-03-16	+996 555 100481	Talas	Building 14
14	2005-06-11	+996 555 100518	Karakol	Building 15
15	2005-12-21	+996 555 100555	Karakol	Building 16
16	2005-11-28	+996 555 100592	Osh	Building 17
17	2005-08-24	+996 555 100629	Talas	Building 18
18	2005-11-12	+996 555 100666	Osh	\N
19	2005-07-01	+996 555 100703	Naryn	Building 20
20	2005-08-11	+996 555 100740	Jalal-Abad	Building 21
21	2005-03-05	+996 555 100777	Naryn	Building 22
22	2004-09-03	+996 555 100814	Jalal-Abad	Building 23
23	2004-12-19	+996 555 100851	Jalal-Abad	Building 24
24	2005-09-10	+996 555 100888	Bishkek	Building 25
25	2005-10-09	+996 555 100925	Talas	Building 26
26	2004-09-23	+996 555 100962	Talas	Building 27
27	2005-11-23	+996 555 100999	Talas	Building 28
28	2005-06-02	+996 555 101036	Tokmok	\N
29	2005-08-23	+996 555 101073	Osh	\N
30	2005-04-20	+996 555 101110	Naryn	Building 31
31	2005-01-05	+996 555 101147	Tokmok	Building 32
32	2005-11-19	+996 555 101184	Karakol	Building 33
33	2005-12-03	+996 555 101221	Naryn	Building 34
34	2004-10-19	+996 555 101258	Tokmok	Building 35
35	2005-05-06	+996 555 101295	Naryn	Building 36
36	2005-09-27	+996 555 101332	Talas	Building 37
37	2004-12-18	+996 555 101369	Tokmok	Building 38
38	2004-12-18	+996 555 101406	Bishkek	\N
39	2005-09-28	+996 555 101443	Bishkek	\N
40	2004-12-29	+996 555 101480	Osh	Building 41
41	2005-10-07	+996 555 101517	Osh	\N
42	2004-12-24	+996 555 101554	Naryn	\N
43	2005-04-03	+996 555 101591	Bishkek	\N
44	2005-03-01	+996 555 101628	Bishkek	Building 45
45	2005-12-23	+996 555 101665	Bishkek	Building 46
46	2005-11-17	+996 555 101702	Tokmok	\N
47	2005-06-18	+996 555 101739	Bishkek	Building 48
48	2005-08-08	+996 555 101776	Bishkek	\N
49	2004-12-13	+996 555 101813	Karakol	Building 50
50	2005-12-19	+996 555 101850	Osh	Building 51
51	2004-08-23	+996 555 101887	Bishkek	Building 52
52	2005-01-11	+996 555 101924	Bishkek	Building 53
53	2005-12-02	+996 555 101961	Bishkek	Building 54
54	2005-10-31	+996 555 101998	Bishkek	Building 55
55	2005-03-24	+996 555 102035	Talas	Building 56
56	2005-12-27	+996 555 102072	Karakol	Building 57
57	2005-07-24	+996 555 102109	Osh	Building 58
58	2005-11-14	+996 555 102146	Bishkek	Building 59
59	2005-12-14	+996 555 102183	Jalal-Abad	\N
60	2004-10-27	+996 555 102220	Jalal-Abad	\N
61	2004-08-30	+996 555 102257	Naryn	Building 62
62	2004-09-18	+996 555 102294	Talas	\N
63	2004-12-20	+996 555 102331	Jalal-Abad	\N
64	2005-10-24	+996 555 102368	Tokmok	Building 65
65	2005-01-28	+996 555 102405	Jalal-Abad	Building 66
66	2005-09-02	+996 555 102442	Talas	Building 67
67	2004-11-12	+996 555 102479	Bishkek	Building 68
68	2004-11-04	+996 555 102516	Bishkek	Building 69
69	2005-01-09	+996 555 102553	Naryn	Building 70
70	2005-01-03	+996 555 102590	Bishkek	\N
71	2005-11-21	+996 555 102627	Osh	Building 72
72	2004-10-02	+996 555 102664	Naryn	Building 73
73	2005-08-18	+996 555 102701	Talas	Building 74
74	2005-07-25	+996 555 102738	Bishkek	Building 75
75	2004-09-28	+996 555 102775	Talas	Building 76
76	2005-05-09	+996 555 102812	Tokmok	Building 77
77	2005-01-04	+996 555 102849	Osh	Building 78
78	2005-01-23	+996 555 102886	Osh	Building 79
79	2004-11-26	+996 555 102923	Osh	Building 80
80	2005-11-18	+996 555 102960	Talas	Building 81
81	2005-06-25	+996 555 102997	Tokmok	Building 82
82	2005-06-01	+996 555 103034	Karakol	Building 83
83	2005-04-06	+996 555 103071	Naryn	Building 84
84	2005-03-23	+996 555 103108	Talas	Building 85
85	2004-11-20	+996 555 103145	Bishkek	Building 86
86	2005-11-23	+996 555 103182	Talas	Building 87
87	2005-04-02	+996 555 103219	Osh	Building 88
88	2005-01-15	+996 555 103256	Karakol	Building 89
89	2004-10-14	+996 555 103293	Tokmok	\N
90	2004-10-25	+996 555 103330	Tokmok	Building 1
91	2005-12-29	+996 555 103367	Naryn	Building 2
92	2004-11-06	+996 555 103404	Osh	Building 3
93	2005-08-22	+996 555 103441	Bishkek	Building 4
94	2005-03-07	+996 555 103478	Naryn	Building 5
95	2005-11-30	+996 555 103515	Jalal-Abad	Building 6
96	2004-12-14	+996 555 103552	Karakol	\N
97	2004-10-31	+996 555 103589	Jalal-Abad	Building 8
98	2006-01-01	+996 555 103626	Bishkek	\N
99	2005-04-05	+996 555 103663	Tokmok	Building 10
100	2004-12-24	+996 555 103700	Jalal-Abad	\N
101	2004-09-11	+996 555 103737	Bishkek	\N
102	2004-12-23	+996 555 103774	Talas	Building 13
103	2004-10-04	+996 555 103811	Bishkek	Building 14
104	2005-10-24	+996 555 103848	Bishkek	\N
105	2004-10-18	+996 555 103885	Bishkek	Building 16
106	2004-10-23	+996 555 103922	Talas	Building 17
107	2005-05-20	+996 555 103959	Tokmok	Building 18
108	2005-06-04	+996 555 103996	Bishkek	Building 19
109	2005-12-15	+996 555 104033	Jalal-Abad	Building 20
110	2005-10-25	+996 555 104070	Bishkek	Building 21
111	2005-08-06	+996 555 104107	Jalal-Abad	Building 22
112	2005-11-25	+996 555 104144	Osh	\N
113	2005-03-08	+996 555 104181	Karakol	\N
114	2005-12-19	+996 555 104218	Tokmok	Building 25
115	2004-09-19	+996 555 104255	Bishkek	Building 26
116	2004-10-23	+996 555 104292	Bishkek	Building 27
117	2005-07-31	+996 555 104329	Bishkek	Building 28
118	2004-09-07	+996 555 104366	Tokmok	\N
119	2005-03-14	+996 555 104403	Karakol	\N
120	2005-03-19	+996 555 104440	Talas	Building 31
121	2006-04-13	+996 555 104477	Talas	Building 32
122	2005-12-04	+996 555 104514	Bishkek	\N
123	2006-01-26	+996 555 104551	Jalal-Abad	Building 34
124	2006-05-07	+996 555 104588	Talas	Building 35
125	2006-06-06	+996 555 104625	Naryn	\N
126	2005-10-01	+996 555 104662	Talas	Building 37
127	2006-03-03	+996 555 104699	Karakol	Building 38
128	2005-12-25	+996 555 104736	Karakol	Building 39
129	2005-11-25	+996 555 104773	Jalal-Abad	Building 40
130	2006-03-15	+996 555 104810	Bishkek	\N
131	2006-07-15	+996 555 104847	Karakol	Building 42
132	2005-11-17	+996 555 104884	Bishkek	Building 43
133	2006-03-30	+996 555 104921	Bishkek	Building 44
134	2006-09-03	+996 555 104958	Osh	Building 45
135	2006-09-05	+996 555 104995	Bishkek	Building 46
136	2006-10-26	+996 555 105032	Karakol	Building 47
137	2006-10-23	+996 555 105069	Talas	Building 48
138	2005-11-19	+996 555 105106	Osh	Building 49
139	2006-12-09	+996 555 105143	Naryn	Building 50
140	2006-10-13	+996 555 105180	Naryn	\N
141	2006-03-31	+996 555 105217	Tokmok	Building 52
142	2006-03-25	+996 555 105254	Tokmok	Building 53
143	2006-05-17	+996 555 105291	Karakol	Building 54
144	2006-02-02	+996 555 105328	Bishkek	Building 55
145	2005-08-24	+996 555 105365	Jalal-Abad	Building 56
146	2006-07-04	+996 555 105402	Bishkek	\N
147	2006-05-16	+996 555 105439	Osh	Building 58
148	2005-09-03	+996 555 105476	Naryn	\N
149	2006-02-04	+996 555 105513	Talas	Building 60
150	2006-10-19	+996 555 105550	Bishkek	\N
151	2005-09-05	+996 555 105587	Karakol	Building 62
152	2006-11-18	+996 555 105624	Karakol	Building 63
153	2006-04-19	+996 555 105661	Talas	Building 64
154	2006-04-20	+996 555 105698	Jalal-Abad	Building 65
155	2006-04-26	+996 555 105735	Bishkek	Building 66
156	2006-05-04	+996 555 105772	Naryn	Building 67
157	2005-09-27	+996 555 105809	Bishkek	Building 68
158	2005-12-08	+996 555 105846	Tokmok	Building 69
159	2006-01-12	+996 555 105883	Talas	Building 70
160	2006-07-13	+996 555 105920	Bishkek	Building 71
161	2005-10-20	+996 555 105957	Talas	Building 72
162	2005-10-16	+996 555 105994	Naryn	Building 73
163	2006-05-22	+996 555 106031	Bishkek	Building 74
164	2006-11-28	+996 555 106068	Bishkek	\N
165	2005-11-11	+996 555 106105	Karakol	Building 76
166	2006-01-27	+996 555 106142	Osh	Building 77
167	2006-10-07	+996 555 106179	Talas	\N
168	2006-11-21	+996 555 106216	Naryn	Building 79
169	2006-09-12	+996 555 106253	Jalal-Abad	Building 80
170	2005-08-22	+996 555 106290	Bishkek	Building 81
171	2006-10-18	+996 555 106327	Bishkek	Building 82
172	2006-06-05	+996 555 106364	Bishkek	\N
173	2006-11-26	+996 555 106401	Tokmok	Building 84
174	2006-09-12	+996 555 106438	Bishkek	Building 85
175	2006-12-04	+996 555 106475	Jalal-Abad	Building 86
176	2006-06-28	+996 555 106512	Karakol	Building 87
177	2006-08-28	+996 555 106549	Naryn	Building 88
178	2006-09-01	+996 555 106586	Bishkek	Building 89
179	2005-12-07	+996 555 106623	Naryn	Building 90
180	2006-05-16	+996 555 106660	Osh	Building 1
181	2006-09-05	+996 555 106697	Tokmok	Building 2
182	2006-03-21	+996 555 106734	Bishkek	Building 3
183	2006-10-07	+996 555 106771	Talas	\N
184	2006-01-06	+996 555 106808	Naryn	Building 5
185	2005-11-18	+996 555 106845	Tokmok	Building 6
186	2005-09-21	+996 555 106882	Osh	Building 7
187	2006-12-30	+996 555 106919	Bishkek	Building 8
188	2006-09-28	+996 555 106956	Karakol	Building 9
189	2006-11-22	+996 555 106993	Talas	Building 10
190	2006-12-27	+996 555 107030	Talas	Building 11
191	2005-11-24	+996 555 107067	Tokmok	Building 12
192	2005-11-25	+996 555 107104	Talas	Building 13
193	2005-12-08	+996 555 107141	Jalal-Abad	Building 14
194	2006-06-26	+996 555 107178	Bishkek	Building 15
195	2006-12-28	+996 555 107215	Osh	Building 16
196	2005-12-10	+996 555 107252	Jalal-Abad	Building 17
197	2006-07-18	+996 555 107289	Tokmok	\N
198	2005-09-03	+996 555 107326	Naryn	Building 19
199	2006-06-24	+996 555 107363	Osh	Building 20
200	2006-02-23	+996 555 107400	Osh	Building 21
201	2005-12-31	+996 555 107437	Tokmok	\N
202	2005-09-11	+996 555 107474	Naryn	Building 23
203	2006-12-08	+996 555 107511	Jalal-Abad	Building 24
204	2006-02-21	+996 555 107548	Bishkek	\N
205	2006-09-23	+996 555 107585	Tokmok	Building 26
206	2006-04-26	+996 555 107622	Osh	Building 27
207	2005-11-17	+996 555 107659	Bishkek	Building 28
208	2005-10-10	+996 555 107696	Bishkek	Building 29
209	2005-11-22	+996 555 107733	Karakol	Building 30
210	2006-10-10	+996 555 107770	Bishkek	Building 31
211	2005-12-14	+996 555 107807	Tokmok	Building 32
212	2006-11-04	+996 555 107844	Naryn	Building 33
213	2006-08-21	+996 555 107881	Karakol	Building 34
214	2005-12-09	+996 555 107918	Osh	Building 35
215	2005-08-27	+996 555 107955	Talas	\N
216	2006-03-26	+996 555 107992	Osh	Building 37
217	2006-11-19	+996 555 108029	Karakol	Building 38
218	2006-04-11	+996 555 108066	Osh	Building 39
219	2006-06-28	+996 555 108103	Naryn	Building 40
220	2006-10-11	+996 555 108140	Karakol	\N
221	2005-10-18	+996 555 108177	Karakol	Building 42
222	2006-12-16	+996 555 108214	Tokmok	Building 43
223	2006-02-26	+996 555 108251	Osh	Building 44
224	2006-06-12	+996 555 108288	Tokmok	\N
225	2006-07-25	+996 555 108325	Tokmok	\N
226	2005-11-11	+996 555 108362	Talas	Building 47
227	2006-08-27	+996 555 108399	Karakol	Building 48
228	2005-11-08	+996 555 108436	Bishkek	Building 49
229	2006-01-16	+996 555 108473	Talas	Building 50
230	2006-12-02	+996 555 108510	Bishkek	\N
231	2006-05-31	+996 555 108547	Jalal-Abad	Building 52
232	2006-11-21	+996 555 108584	Osh	Building 53
233	2006-06-16	+996 555 108621	Tokmok	Building 54
234	2006-01-20	+996 555 108658	Naryn	Building 55
235	2006-09-21	+996 555 108695	Bishkek	Building 56
236	2005-09-06	+996 555 108732	Osh	Building 57
237	2006-08-31	+996 555 108769	Naryn	\N
238	2006-06-12	+996 555 108806	Bishkek	Building 59
239	2006-09-23	+996 555 108843	Osh	Building 60
240	2005-09-08	+996 555 108880	Karakol	Building 61
241	2007-03-16	+996 555 108917	Naryn	Building 62
242	2007-10-17	+996 555 108954	Jalal-Abad	Building 63
243	2006-12-01	+996 555 108991	Bishkek	Building 64
244	2006-12-28	+996 555 109028	Bishkek	Building 65
245	2006-12-11	+996 555 109065	Karakol	\N
246	2006-08-21	+996 555 109102	Talas	Building 67
247	2007-08-11	+996 555 109139	Karakol	Building 68
248	2006-10-22	+996 555 109176	Osh	\N
249	2007-11-21	+996 555 109213	Tokmok	Building 70
250	2007-05-17	+996 555 109250	Tokmok	Building 71
251	2007-09-13	+996 555 109287	Bishkek	Building 72
252	2007-04-19	+996 555 109324	Tokmok	\N
253	2007-06-06	+996 555 109361	Talas	\N
254	2007-10-05	+996 555 109398	Bishkek	Building 75
255	2007-03-18	+996 555 109435	Tokmok	\N
256	2007-10-18	+996 555 109472	Jalal-Abad	Building 77
257	2006-10-17	+996 555 109509	Tokmok	Building 78
258	2006-09-17	+996 555 109546	Jalal-Abad	\N
259	2007-12-26	+996 555 109583	Bishkek	Building 80
260	2007-06-04	+996 555 109620	Karakol	\N
261	2007-01-09	+996 555 109657	Naryn	Building 82
262	2007-09-19	+996 555 109694	Bishkek	Building 83
263	2006-08-29	+996 555 109731	Naryn	Building 84
264	2006-08-23	+996 555 109768	Karakol	Building 85
265	2007-04-22	+996 555 109805	Jalal-Abad	Building 86
266	2006-12-10	+996 555 109842	Bishkek	Building 87
267	2007-03-19	+996 555 109879	Bishkek	Building 88
268	2007-01-06	+996 555 109916	Bishkek	\N
269	2006-09-10	+996 555 109953	Bishkek	Building 90
270	2006-09-23	+996 555 109990	Karakol	Building 1
271	2007-06-19	+996 555 110027	Jalal-Abad	\N
272	2007-10-24	+996 555 110064	Bishkek	Building 3
273	2006-12-13	+996 555 110101	Naryn	Building 4
274	2007-07-15	+996 555 110138	Talas	Building 5
275	2007-06-20	+996 555 110175	Bishkek	Building 6
276	2007-07-30	+996 555 110212	Karakol	Building 7
277	2006-11-10	+996 555 110249	Bishkek	Building 8
278	2007-05-17	+996 555 110286	Tokmok	Building 9
279	2007-01-18	+996 555 110323	Karakol	Building 10
280	2006-11-15	+996 555 110360	Tokmok	Building 11
281	2006-10-17	+996 555 110397	Bishkek	Building 12
282	2007-08-16	+996 555 110434	Bishkek	Building 13
283	2006-11-30	+996 555 110471	Tokmok	Building 14
284	2007-08-05	+996 555 110508	Jalal-Abad	\N
285	2006-12-22	+996 555 110545	Karakol	Building 16
286	2006-10-12	+996 555 110582	Bishkek	\N
287	2007-09-19	+996 555 110619	Jalal-Abad	Building 18
288	2007-11-09	+996 555 110656	Bishkek	Building 19
289	2007-09-25	+996 555 110693	Bishkek	\N
290	2007-01-03	+996 555 110730	Bishkek	\N
291	2006-09-10	+996 555 110767	Bishkek	Building 22
292	2007-06-19	+996 555 110804	Bishkek	Building 23
293	2007-05-31	+996 555 110841	Bishkek	Building 24
294	2007-08-28	+996 555 110878	Bishkek	Building 25
295	2007-08-09	+996 555 110915	Talas	\N
296	2007-07-08	+996 555 110952	Tokmok	Building 27
297	2006-11-29	+996 555 110989	Osh	Building 28
298	2007-06-01	+996 555 111026	Bishkek	Building 29
299	2007-05-08	+996 555 111063	Bishkek	\N
300	2007-02-13	+996 555 111100	Naryn	\N
301	2006-10-19	+996 555 111137	Bishkek	\N
302	2007-06-04	+996 555 111174	Talas	\N
303	2007-10-08	+996 555 111211	Bishkek	Building 34
304	2007-05-25	+996 555 111248	Naryn	Building 35
305	2007-06-21	+996 555 111285	Talas	Building 36
306	2007-03-19	+996 555 111322	Bishkek	Building 37
307	2006-12-04	+996 555 111359	Bishkek	\N
308	2007-10-18	+996 555 111396	Tokmok	Building 39
309	2007-04-22	+996 555 111433	Bishkek	Building 40
310	2007-07-07	+996 555 111470	Karakol	Building 41
311	2007-11-09	+996 555 111507	Talas	Building 42
312	2007-03-26	+996 555 111544	Talas	\N
313	2007-12-10	+996 555 111581	Osh	Building 44
314	2007-08-01	+996 555 111618	Talas	\N
315	2007-12-19	+996 555 111655	Talas	Building 46
316	2007-10-12	+996 555 111692	Talas	Building 47
317	2007-02-04	+996 555 111729	Bishkek	Building 48
318	2006-09-29	+996 555 111766	Bishkek	Building 49
319	2006-09-19	+996 555 111803	Osh	\N
320	2007-05-16	+996 555 111840	Tokmok	Building 51
321	2007-10-24	+996 555 111877	Bishkek	Building 52
322	2007-09-27	+996 555 111914	Karakol	Building 53
323	2007-03-07	+996 555 111951	Naryn	Building 54
324	2007-07-15	+996 555 111988	Bishkek	Building 55
325	2006-09-16	+996 555 112025	Tokmok	Building 56
326	2007-01-09	+996 555 112062	Tokmok	Building 57
327	2007-03-21	+996 555 112099	Talas	Building 58
328	2007-01-29	+996 555 112136	Jalal-Abad	Building 59
329	2007-09-11	+996 555 112173	Naryn	Building 60
330	2007-01-30	+996 555 112210	Osh	Building 61
331	2006-10-01	+996 555 112247	Tokmok	Building 62
332	2007-07-03	+996 555 112284	Naryn	Building 63
333	2006-11-15	+996 555 112321	Bishkek	Building 64
334	2007-05-25	+996 555 112358	Bishkek	Building 65
335	2007-10-26	+996 555 112395	Bishkek	Building 66
336	2007-08-20	+996 555 112432	Karakol	Building 67
337	2007-06-08	+996 555 112469	Karakol	Building 68
338	2006-11-04	+996 555 112506	Bishkek	Building 69
339	2007-03-16	+996 555 112543	Karakol	\N
340	2007-01-17	+996 555 112580	Naryn	Building 71
341	2007-05-14	+996 555 112617	Bishkek	Building 72
342	2007-02-21	+996 555 112654	Osh	Building 73
343	2007-02-23	+996 555 112691	Talas	\N
344	2007-08-05	+996 555 112728	Jalal-Abad	Building 75
345	2006-12-11	+996 555 112765	Talas	\N
346	2007-04-29	+996 555 112802	Bishkek	\N
347	2007-04-27	+996 555 112839	Tokmok	Building 78
348	2007-03-07	+996 555 112876	Karakol	Building 79
349	2007-08-25	+996 555 112913	Bishkek	Building 80
350	2007-09-30	+996 555 112950	Osh	\N
351	2006-09-14	+996 555 112987	Osh	\N
352	2008-01-01	+996 555 113024	Bishkek	Building 83
353	2007-11-01	+996 555 113061	Naryn	Building 84
354	2007-06-17	+996 555 113098	Talas	Building 85
355	2007-12-21	+996 555 113135	Tokmok	Building 86
356	2007-08-26	+996 555 113172	Karakol	Building 87
357	2007-03-07	+996 555 113209	Bishkek	Building 88
358	2007-10-01	+996 555 113246	Bishkek	Building 89
359	2007-03-14	+996 555 113283	Bishkek	\N
360	2007-08-02	+996 555 113320	Osh	\N
362	2008-03-14	+996 555 700700	Naryn	\N
\.


--
-- Data for Name: students; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.students (student_id, group_id, full_name, email, status, funding, admitted_on) FROM stdin;
362	21	Ermek Asanov	ermek.asanov@student.example.edu	active	contract	2026-08-25
1	1	Madina Duishenova	madina.duishenova1@student.example.edu	active	contract	2024-08-19
2	1	Nursultan Bakirov	nursultan.bakirov2@student.example.edu	active	contract	2024-08-15
3	1	Perizat Saparova	perizat.saparova3@student.example.edu	active	budget	2024-08-16
4	1	Aibek Imanaliev	aibek.imanaliev4@student.example.edu	active	budget	2024-08-18
5	1	Kamila Osmonalieva	kamila.osmonalieva5@student.example.edu	active	contract	2024-08-23
6	1	Bektur Matveev	bektur.matveev6@student.example.edu	active	contract	2024-08-11
7	1	Aliya Abdyrakhmanova	aliya.abdyrakhmanova7@student.example.edu	academic leave	contract	2024-08-21
8	1	Eldar Matveev	eldar.matveev8@student.example.edu	expelled	contract	2024-08-27
9	1	Darya Toktomusheva	darya.toktomusheva9@student.example.edu	active	contract	2024-08-23
10	1	Tilek Turgunov	tilek.turgunov10@student.example.edu	active	contract	2024-08-17
11	1	Darya Ermekova	darya.ermekova11@student.example.edu	active	contract	2024-08-11
12	1	Samat Zhunusov	samat.zhunusov12@student.example.edu	active	contract	2024-08-13
13	2	Madina Toktomusheva	madina.toktomusheva13@student.example.edu	active	contract	2024-08-25
14	2	Samat Ermekov	samat.ermekov14@student.example.edu	active	contract	2024-08-11
15	2	Nurai Matveeva	nurai.matveeva15@student.example.edu	active	budget	2024-08-12
16	2	Maksim Niyazov	maksim.niyazov16@student.example.edu	active	contract	2024-08-21
17	2	Madina Kadyrova	madina.kadyrova17@student.example.edu	active	contract	2024-08-18
18	2	Eldar Ermekov	eldar.ermekov18@student.example.edu	active	budget	2024-08-14
19	2	Aidai Rakhimova	aidai.rakhimova19@student.example.edu	active	contract	2024-08-26
20	2	Aibek Niyazov	aibek.niyazov20@student.example.edu	active	budget	2024-08-13
21	2	Elina Galieva	elina.galieva21@student.example.edu	active	contract	2024-08-19
22	2	Tilek Pak	tilek.pak22@student.example.edu	active	contract	2024-08-27
23	2	Aidai Turgunova	aidai.turgunova23@student.example.edu	active	contract	2024-08-19
24	2	Tilek Toktomushev	tilek.toktomushev24@student.example.edu	active	contract	2024-08-24
25	3	Jibek Kozlova	jibek.kozlova25@student.example.edu	active	budget	2024-08-14
26	3	Amir Rakhimov	amir.rakhimov26@student.example.edu	active	budget	2024-08-12
27	3	Aliya Galieva	aliya.galieva27@student.example.edu	active	contract	2024-08-23
28	3	Bektur Ermekov	bektur.ermekov28@student.example.edu	active	contract	2024-08-18
29	3	Gulzat Bakirova	gulzat.bakirova29@student.example.edu	active	budget	2024-08-22
30	3	Denis Zhunusov	denis.zhunusov30@student.example.edu	active	contract	2024-08-19
31	3	Nazik Turgunova	nazik.turgunova31@student.example.edu	academic leave	contract	2024-08-19
32	3	Maksim Bakirov	maksim.bakirov32@student.example.edu	active	contract	2024-08-21
33	3	Nurai Bakirova	nurai.bakirova33@student.example.edu	active	budget	2024-08-18
34	3	Bektur Kozlov	bektur.kozlov34@student.example.edu	active	contract	2024-08-14
35	3	Bermet Matveeva	bermet.matveeva35@student.example.edu	active	contract	2024-08-11
36	3	Dastan Bakirov	dastan.bakirov36@student.example.edu	academic leave	budget	2024-08-21
37	4	Aliya Asanbekova	aliya.asanbekova37@student.example.edu	active	contract	2024-08-27
38	4	Islam Imanaliev	islam.imanaliev38@student.example.edu	active	contract	2024-08-13
39	4	Nurai Pak	nurai.pak39@student.example.edu	active	contract	2024-08-13
40	4	Denis Jakypov	denis.jakypov40@student.example.edu	active	contract	2024-08-21
41	4	Jibek Bakirova	jibek.bakirova41@student.example.edu	active	budget	2024-08-23
42	4	Syimyk Kadyrov	syimyk.kadyrov42@student.example.edu	academic leave	budget	2024-08-12
43	4	Sofia Saparova	sofia.saparova43@student.example.edu	active	contract	2024-08-17
44	4	Tilek Matveev	tilek.matveev44@student.example.edu	active	contract	2024-08-20
45	4	Sofia Turgunova	sofia.turgunova45@student.example.edu	active	budget	2024-08-18
46	4	Amir Toktomushev	amir.toktomushev46@student.example.edu	active	budget	2024-08-20
47	4	Aidai Kozlova	aidai.kozlova47@student.example.edu	active	budget	2024-08-15
48	4	Dastan Asanbekov	dastan.asanbekov48@student.example.edu	active	contract	2024-08-18
49	5	Kamila Duishenova	kamila.duishenova49@student.example.edu	active	contract	2024-08-15
50	5	Artem Kozlov	artem.kozlov50@student.example.edu	active	budget	2024-08-19
51	5	Bermet Zhunusova	bermet.zhunusova51@student.example.edu	active	budget	2024-08-25
52	5	Dastan Saparov	dastan.saparov52@student.example.edu	active	budget	2024-08-15
53	5	Nazik Rakhimova	nazik.rakhimova53@student.example.edu	active	contract	2024-08-14
54	5	Nursultan Kozlov	nursultan.kozlov54@student.example.edu	active	contract	2024-08-15
55	5	Sofia Matveeva	sofia.matveeva55@student.example.edu	active	contract	2024-08-13
56	5	Chyngyz Bakirov	chyngyz.bakirov56@student.example.edu	active	budget	2024-08-17
57	5	Sofia Pak	sofia.pak57@student.example.edu	active	contract	2024-08-17
58	5	Alikhan Duishenov	alikhan.duishenov58@student.example.edu	academic leave	budget	2024-08-11
59	5	Polina Zhunusova	polina.zhunusova59@student.example.edu	active	contract	2024-08-27
60	5	Nurdin Rakhimov	nurdin.rakhimov60@student.example.edu	active	budget	2024-08-22
61	6	Darya Asanbekova	darya.asanbekova61@student.example.edu	active	contract	2024-08-10
62	6	Nursultan Rakhimov	nursultan.rakhimov62@student.example.edu	active	budget	2024-08-15
63	6	Kamila Toktomusheva	kamila.toktomusheva63@student.example.edu	active	contract	2024-08-15
64	6	Syimyk Osmonaliev	syimyk.osmonaliev64@student.example.edu	active	contract	2024-08-15
65	6	Aliya Pak	aliya.pak65@student.example.edu	active	budget	2024-08-22
66	6	Denis Bakirov	denis.bakirov66@student.example.edu	active	contract	2024-08-10
67	6	Aigerim Kadyrova	aigerim.kadyrova67@student.example.edu	active	contract	2024-08-13
68	6	Tilek Pak	tilek.pak68@student.example.edu	active	budget	2024-08-13
69	6	Perizat Kadyrova	perizat.kadyrova69@student.example.edu	expelled	budget	2024-08-11
70	6	Nurdin Galiev	nurdin.galiev70@student.example.edu	active	contract	2024-08-12
71	6	Polina Ermekova	polina.ermekova71@student.example.edu	active	contract	2024-08-10
72	6	Denis Zhunusov	denis.zhunusov72@student.example.edu	active	contract	2024-08-18
73	7	Nazik Matveeva	nazik.matveeva73@student.example.edu	active	contract	2024-08-27
74	7	Bektur Duishenov	bektur.duishenov74@student.example.edu	active	budget	2024-08-15
75	7	Darya Toktomusheva	darya.toktomusheva75@student.example.edu	active	contract	2024-08-11
76	7	Dastan Duishenov	dastan.duishenov76@student.example.edu	active	contract	2024-08-13
77	7	Gulzat Choroeva	gulzat.choroeva77@student.example.edu	active	contract	2024-08-19
78	7	Denis Turgunov	denis.turgunov78@student.example.edu	active	budget	2024-08-24
79	7	Nazik Ermekova	nazik.ermekova79@student.example.edu	active	contract	2024-08-18
80	7	Maksim Saparov	maksim.saparov80@student.example.edu	active	contract	2024-08-25
81	7	Aliya Abdyrakhmanova	aliya.abdyrakhmanova81@student.example.edu	active	contract	2024-08-23
82	7	Aibek Jakypov	aibek.jakypov82@student.example.edu	active	contract	2024-08-26
83	7	Kamila Duishenova	kamila.duishenova83@student.example.edu	active	contract	2024-08-11
84	7	Tilek Duishenov	tilek.duishenov84@student.example.edu	active	contract	2024-08-11
85	8	Aigerim Bakirova	aigerim.bakirova85@student.example.edu	active	contract	2024-08-26
86	8	Amir Pak	amir.pak86@student.example.edu	active	contract	2024-08-24
87	8	Aliya Osmonalieva	aliya.osmonalieva87@student.example.edu	active	budget	2024-08-18
88	8	Samat Asanbekov	samat.asanbekov88@student.example.edu	active	contract	2024-08-16
89	8	Jibek Saparova	jibek.saparova89@student.example.edu	active	contract	2024-08-20
90	8	Maksim Duishenov	maksim.duishenov90@student.example.edu	academic leave	contract	2024-08-24
91	8	Perizat Abdyrakhmanova	perizat.abdyrakhmanova91@student.example.edu	active	contract	2024-08-12
92	8	Samat Ermekov	samat.ermekov92@student.example.edu	active	contract	2024-08-14
93	8	Darya Duishenova	darya.duishenova93@student.example.edu	active	budget	2024-08-23
94	8	Chyngyz Bakirov	chyngyz.bakirov94@student.example.edu	active	contract	2024-08-25
95	8	Sofia Zhunusova	sofia.zhunusova95@student.example.edu	active	contract	2024-08-22
96	8	Maksim Rakhimov	maksim.rakhimov96@student.example.edu	active	contract	2024-08-12
97	9	Polina Pak	polina.pak97@student.example.edu	active	contract	2024-08-17
98	9	Nursultan Bakirov	nursultan.bakirov98@student.example.edu	active	contract	2024-08-14
99	9	Gulzat Bakirova	gulzat.bakirova99@student.example.edu	active	contract	2024-08-13
100	9	Tilek Galiev	tilek.galiev100@student.example.edu	academic leave	contract	2024-08-10
101	9	Nurai Imanalieva	nurai.imanalieva101@student.example.edu	active	contract	2024-08-24
102	9	Amir Duishenov	amir.duishenov102@student.example.edu	active	contract	2024-08-18
103	9	Elina Niyazova	elina.niyazova103@student.example.edu	active	contract	2024-08-23
104	9	Bektur Turgunov	bektur.turgunov104@student.example.edu	active	contract	2024-08-13
105	9	Sofia Bakirova	sofia.bakirova105@student.example.edu	active	contract	2024-08-18
106	9	Maksim Zhunusov	maksim.zhunusov106@student.example.edu	active	contract	2024-08-15
107	9	Nazik Pak	nazik.pak107@student.example.edu	active	contract	2024-08-16
108	9	Tilek Choroev	tilek.choroev108@student.example.edu	expelled	budget	2024-08-15
109	10	Aigerim Jakypova	aigerim.jakypova109@student.example.edu	academic leave	contract	2024-08-27
110	10	Bektur Jakypov	bektur.jakypov110@student.example.edu	active	contract	2024-08-16
111	10	Aruuke Zhunusova	aruuke.zhunusova111@student.example.edu	active	contract	2024-08-20
112	10	Aibek Kozlov	aibek.kozlov112@student.example.edu	expelled	contract	2024-08-12
113	10	Kamila Asanbekova	kamila.asanbekova113@student.example.edu	active	contract	2024-08-20
114	10	Nurdin Turgunov	nurdin.turgunov114@student.example.edu	active	contract	2024-08-18
115	10	Nazik Rakhimova	nazik.rakhimova115@student.example.edu	active	contract	2024-08-20
116	10	Artem Abdyrakhmanov	artem.abdyrakhmanov116@student.example.edu	active	contract	2024-08-10
117	10	Aigerim Saparova	aigerim.saparova117@student.example.edu	active	contract	2024-08-18
118	10	Nurdin Niyazov	nurdin.niyazov118@student.example.edu	active	contract	2024-08-23
119	10	Aliya Matveeva	aliya.matveeva119@student.example.edu	academic leave	contract	2024-08-18
120	10	Maksim Pak	maksim.pak120@student.example.edu	active	contract	2024-08-26
121	11	Nazik Ermekova	nazik.ermekova121@student.example.edu	active	contract	2025-08-21
122	11	Nurdin Ermekov	nurdin.ermekov122@student.example.edu	active	contract	2025-08-12
123	11	Jibek Osmonalieva	jibek.osmonalieva123@student.example.edu	active	contract	2025-08-18
124	11	Syimyk Osmonaliev	syimyk.osmonaliev124@student.example.edu	active	contract	2025-08-11
125	11	Bermet Saparova	bermet.saparova125@student.example.edu	active	contract	2025-08-15
126	11	Nursultan Bakirov	nursultan.bakirov126@student.example.edu	active	contract	2025-08-11
127	11	Gulzat Jakypova	gulzat.jakypova127@student.example.edu	academic leave	contract	2025-08-26
128	11	Amir Niyazov	amir.niyazov128@student.example.edu	active	contract	2025-08-17
129	11	Nazik Toktomusheva	nazik.toktomusheva129@student.example.edu	active	budget	2025-08-17
130	11	Maksim Rakhimov	maksim.rakhimov130@student.example.edu	active	budget	2025-08-20
131	11	Kamila Asanbekova	kamila.asanbekova131@student.example.edu	active	contract	2025-08-18
132	11	Tilek Imanaliev	tilek.imanaliev132@student.example.edu	active	contract	2025-08-16
133	12	Darya Kozlova	darya.kozlova133@student.example.edu	active	contract	2025-08-13
134	12	Islam Imanaliev	islam.imanaliev134@student.example.edu	active	budget	2025-08-21
135	12	Bermet Imanalieva	bermet.imanalieva135@student.example.edu	active	contract	2025-08-23
136	12	Nursultan Ermekov	nursultan.ermekov136@student.example.edu	active	contract	2025-08-11
137	12	Aidai Bakirova	aidai.bakirova137@student.example.edu	active	contract	2025-08-25
138	12	Aibek Jakypov	aibek.jakypov138@student.example.edu	expelled	budget	2025-08-11
139	12	Polina Zhunusova	polina.zhunusova139@student.example.edu	active	contract	2025-08-25
140	12	Alikhan Jakypov	alikhan.jakypov140@student.example.edu	active	budget	2025-08-27
141	12	Bermet Pak	bermet.pak141@student.example.edu	active	contract	2025-08-12
142	12	Maksim Galiev	maksim.galiev142@student.example.edu	active	budget	2025-08-27
143	12	Darya Saparova	darya.saparova143@student.example.edu	expelled	budget	2025-08-15
144	12	Samat Galiev	samat.galiev144@student.example.edu	active	budget	2025-08-10
145	13	Aliya Jakypova	aliya.jakypova145@student.example.edu	active	contract	2025-08-12
146	13	Alikhan Niyazov	alikhan.niyazov146@student.example.edu	active	contract	2025-08-11
147	13	Polina Kadyrova	polina.kadyrova147@student.example.edu	active	contract	2025-08-26
148	13	Aibek Duishenov	aibek.duishenov148@student.example.edu	academic leave	contract	2025-08-20
149	13	Elina Kadyrova	elina.kadyrova149@student.example.edu	active	budget	2025-08-15
150	13	Maksim Choroev	maksim.choroev150@student.example.edu	active	contract	2025-08-25
151	13	Kamila Imanalieva	kamila.imanalieva151@student.example.edu	active	contract	2025-08-12
152	13	Alikhan Choroev	alikhan.choroev152@student.example.edu	active	contract	2025-08-14
153	13	Bermet Imanalieva	bermet.imanalieva153@student.example.edu	active	contract	2025-08-15
154	13	Nursultan Pak	nursultan.pak154@student.example.edu	active	contract	2025-08-19
155	13	Perizat Pak	perizat.pak155@student.example.edu	active	contract	2025-08-12
156	13	Maksim Duishenov	maksim.duishenov156@student.example.edu	active	budget	2025-08-16
157	14	Madina Duishenova	madina.duishenova157@student.example.edu	active	contract	2025-08-21
158	14	Alikhan Jakypov	alikhan.jakypov158@student.example.edu	active	contract	2025-08-10
159	14	Madina Matveeva	madina.matveeva159@student.example.edu	active	contract	2025-08-16
160	14	Amir Zhunusov	amir.zhunusov160@student.example.edu	active	contract	2025-08-13
161	14	Elina Bakirova	elina.bakirova161@student.example.edu	active	budget	2025-08-17
162	14	Bektur Osmonaliev	bektur.osmonaliev162@student.example.edu	active	budget	2025-08-24
163	14	Nurai Asanbekova	nurai.asanbekova163@student.example.edu	active	budget	2025-08-22
164	14	Bektur Niyazov	bektur.niyazov164@student.example.edu	active	contract	2025-08-14
165	14	Polina Imanalieva	polina.imanalieva165@student.example.edu	active	budget	2025-08-14
166	14	Dastan Jakypov	dastan.jakypov166@student.example.edu	active	contract	2025-08-16
167	14	Perizat Rakhimova	perizat.rakhimova167@student.example.edu	active	contract	2025-08-17
168	14	Samat Kadyrov	samat.kadyrov168@student.example.edu	active	budget	2025-08-15
169	15	Perizat Imanalieva	perizat.imanalieva169@student.example.edu	active	contract	2025-08-17
170	15	Amir Imanaliev	amir.imanaliev170@student.example.edu	active	budget	2025-08-13
171	15	Aigerim Imanalieva	aigerim.imanalieva171@student.example.edu	active	budget	2025-08-11
172	15	Islam Zhunusov	islam.zhunusov172@student.example.edu	active	contract	2025-08-12
173	15	Madina Toktomusheva	madina.toktomusheva173@student.example.edu	active	contract	2025-08-10
174	15	Chyngyz Choroev	chyngyz.choroev174@student.example.edu	expelled	contract	2025-08-12
175	15	Bermet Kadyrova	bermet.kadyrova175@student.example.edu	active	contract	2025-08-27
176	15	Maksim Duishenov	maksim.duishenov176@student.example.edu	active	budget	2025-08-23
177	15	Jibek Imanalieva	jibek.imanalieva177@student.example.edu	active	contract	2025-08-16
178	15	Dastan Bakirov	dastan.bakirov178@student.example.edu	active	contract	2025-08-20
179	15	Nazik Abdyrakhmanova	nazik.abdyrakhmanova179@student.example.edu	active	budget	2025-08-19
180	15	Amir Rakhimov	amir.rakhimov180@student.example.edu	expelled	contract	2025-08-20
181	16	Aliya Asanbekova	aliya.asanbekova181@student.example.edu	active	contract	2025-08-14
182	16	Eldar Bakirov	eldar.bakirov182@student.example.edu	active	contract	2025-08-18
183	16	Aliya Saparova	aliya.saparova183@student.example.edu	active	contract	2025-08-17
184	16	Dastan Jakypov	dastan.jakypov184@student.example.edu	active	contract	2025-08-13
185	16	Darya Bakirova	darya.bakirova185@student.example.edu	active	contract	2025-08-25
186	16	Samat Choroev	samat.choroev186@student.example.edu	active	contract	2025-08-14
187	16	Bermet Kozlova	bermet.kozlova187@student.example.edu	active	contract	2025-08-13
188	16	Tilek Toktomushev	tilek.toktomushev188@student.example.edu	academic leave	contract	2025-08-15
189	16	Jibek Kozlova	jibek.kozlova189@student.example.edu	active	budget	2025-08-12
190	16	Samat Toktomushev	samat.toktomushev190@student.example.edu	active	contract	2025-08-21
191	16	Jibek Rakhimova	jibek.rakhimova191@student.example.edu	active	budget	2025-08-17
192	16	Eldar Rakhimov	eldar.rakhimov192@student.example.edu	active	contract	2025-08-25
193	17	Aigerim Kozlova	aigerim.kozlova193@student.example.edu	active	contract	2025-08-27
194	17	Chyngyz Ermekov	chyngyz.ermekov194@student.example.edu	academic leave	contract	2025-08-24
195	17	Kamila Galieva	kamila.galieva195@student.example.edu	active	contract	2025-08-24
196	17	Bektur Abdyrakhmanov	bektur.abdyrakhmanov196@student.example.edu	active	contract	2025-08-16
197	17	Aruuke Abdyrakhmanova	aruuke.abdyrakhmanova197@student.example.edu	active	budget	2025-08-14
198	17	Islam Saparov	islam.saparov198@student.example.edu	active	contract	2025-08-23
199	17	Perizat Niyazova	perizat.niyazova199@student.example.edu	active	contract	2025-08-18
200	17	Eldar Saparov	eldar.saparov200@student.example.edu	active	contract	2025-08-19
201	17	Aruuke Rakhimova	aruuke.rakhimova201@student.example.edu	active	contract	2025-08-13
202	17	Islam Kozlov	islam.kozlov202@student.example.edu	active	contract	2025-08-14
203	17	Perizat Imanalieva	perizat.imanalieva203@student.example.edu	active	contract	2025-08-19
204	17	Dastan Galiev	dastan.galiev204@student.example.edu	active	budget	2025-08-19
205	18	Aliya Rakhimova	aliya.rakhimova205@student.example.edu	active	budget	2025-08-19
206	18	Bektur Abdyrakhmanov	bektur.abdyrakhmanov206@student.example.edu	active	budget	2025-08-14
207	18	Madina Pak	madina.pak207@student.example.edu	active	contract	2025-08-16
208	18	Bektur Zhunusov	bektur.zhunusov208@student.example.edu	active	budget	2025-08-15
209	18	Perizat Jakypova	perizat.jakypova209@student.example.edu	active	contract	2025-08-19
210	18	Nursultan Asanbekov	nursultan.asanbekov210@student.example.edu	active	contract	2025-08-14
211	18	Elina Galieva	elina.galieva211@student.example.edu	active	budget	2025-08-13
212	18	Islam Turgunov	islam.turgunov212@student.example.edu	academic leave	contract	2025-08-20
213	18	Gulzat Osmonalieva	gulzat.osmonalieva213@student.example.edu	active	contract	2025-08-21
214	18	Bektur Choroev	bektur.choroev214@student.example.edu	active	contract	2025-08-11
215	18	Jibek Matveeva	jibek.matveeva215@student.example.edu	active	contract	2025-08-20
216	18	Dastan Choroev	dastan.choroev216@student.example.edu	active	contract	2025-08-17
217	19	Darya Saparova	darya.saparova217@student.example.edu	active	contract	2025-08-18
218	19	Tilek Imanaliev	tilek.imanaliev218@student.example.edu	active	contract	2025-08-21
219	19	Gulzat Kozlova	gulzat.kozlova219@student.example.edu	active	contract	2025-08-15
220	19	Syimyk Ermekov	syimyk.ermekov220@student.example.edu	active	budget	2025-08-15
221	19	Jibek Galieva	jibek.galieva221@student.example.edu	active	contract	2025-08-13
222	19	Amir Matveev	amir.matveev222@student.example.edu	active	contract	2025-08-16
223	19	Jibek Jakypova	jibek.jakypova223@student.example.edu	active	contract	2025-08-15
224	19	Syimyk Kozlov	syimyk.kozlov224@student.example.edu	active	contract	2025-08-20
225	19	Aidai Pak	aidai.pak225@student.example.edu	active	contract	2025-08-10
226	19	Dastan Kadyrov	dastan.kadyrov226@student.example.edu	active	budget	2025-08-13
227	19	Aruuke Jakypova	aruuke.jakypova227@student.example.edu	active	contract	2025-08-26
228	19	Islam Bakirov	islam.bakirov228@student.example.edu	active	contract	2025-08-10
229	20	Polina Jakypova	polina.jakypova229@student.example.edu	active	contract	2025-08-23
230	20	Alikhan Bakirov	alikhan.bakirov230@student.example.edu	active	contract	2025-08-11
231	20	Gulzat Abdyrakhmanova	gulzat.abdyrakhmanova231@student.example.edu	active	contract	2025-08-13
232	20	Alikhan Toktomushev	alikhan.toktomushev232@student.example.edu	active	contract	2025-08-12
233	20	Aidai Choroeva	aidai.choroeva233@student.example.edu	active	contract	2025-08-19
234	20	Alikhan Imanaliev	alikhan.imanaliev234@student.example.edu	active	budget	2025-08-10
235	20	Aliya Toktomusheva	aliya.toktomusheva235@student.example.edu	active	budget	2025-08-15
236	20	Nursultan Imanaliev	nursultan.imanaliev236@student.example.edu	active	budget	2025-08-11
237	20	Darya Turgunova	darya.turgunova237@student.example.edu	active	contract	2025-08-12
238	20	Maksim Osmonaliev	maksim.osmonaliev238@student.example.edu	expelled	contract	2025-08-27
239	20	Aigerim Imanalieva	aigerim.imanalieva239@student.example.edu	active	contract	2025-08-23
240	20	Maksim Zhunusov	maksim.zhunusov240@student.example.edu	active	contract	2025-08-23
241	21	Polina Turgunova	polina.turgunova241@student.example.edu	active	budget	2026-08-25
242	21	Eldar Choroev	eldar.choroev242@student.example.edu	active	contract	2026-08-19
243	21	Aliya Imanalieva	aliya.imanalieva243@student.example.edu	active	budget	2026-08-16
244	21	Islam Kadyrov	islam.kadyrov244@student.example.edu	active	contract	2026-08-26
245	21	Aigerim Choroeva	aigerim.choroeva245@student.example.edu	active	contract	2026-08-12
246	21	Denis Niyazov	denis.niyazov246@student.example.edu	active	contract	2026-08-15
247	21	Kamila Ermekova	kamila.ermekova247@student.example.edu	active	contract	2026-08-25
248	21	Islam Kozlov	islam.kozlov248@student.example.edu	active	budget	2026-08-13
249	21	Polina Niyazova	polina.niyazova249@student.example.edu	active	contract	2026-08-26
250	21	Nursultan Kadyrov	nursultan.kadyrov250@student.example.edu	active	budget	2026-08-20
251	21	Darya Galieva	darya.galieva251@student.example.edu	active	budget	2026-08-12
252	21	Dastan Abdyrakhmanov	dastan.abdyrakhmanov252@student.example.edu	active	contract	2026-08-16
253	22	Gulzat Duishenova	gulzat.duishenova253@student.example.edu	active	contract	2026-08-11
254	22	Nursultan Rakhimov	nursultan.rakhimov254@student.example.edu	active	contract	2026-08-24
255	22	Aigerim Imanalieva	aigerim.imanalieva255@student.example.edu	active	contract	2026-08-20
256	22	Tilek Matveev	tilek.matveev256@student.example.edu	active	budget	2026-08-15
257	22	Kamila Kadyrova	kamila.kadyrova257@student.example.edu	active	contract	2026-08-10
258	22	Syimyk Galiev	syimyk.galiev258@student.example.edu	active	contract	2026-08-25
259	22	Nurai Imanalieva	nurai.imanalieva259@student.example.edu	active	contract	2026-08-10
260	22	Nursultan Toktomushev	nursultan.toktomushev260@student.example.edu	active	budget	2026-08-12
261	22	Jibek Saparova	jibek.saparova261@student.example.edu	active	contract	2026-08-15
262	22	Bektur Galiev	bektur.galiev262@student.example.edu	active	budget	2026-08-12
263	22	Aruuke Galieva	aruuke.galieva263@student.example.edu	active	budget	2026-08-12
264	22	Nurdin Niyazov	nurdin.niyazov264@student.example.edu	active	budget	2026-08-12
265	23	Bermet Zhunusova	bermet.zhunusova265@student.example.edu	active	contract	2026-08-26
266	23	Nurdin Jakypov	nurdin.jakypov266@student.example.edu	active	contract	2026-08-11
267	23	Madina Saparova	madina.saparova267@student.example.edu	active	budget	2026-08-21
268	23	Islam Kadyrov	islam.kadyrov268@student.example.edu	active	contract	2026-08-23
269	23	Polina Niyazova	polina.niyazova269@student.example.edu	active	contract	2026-08-20
270	23	Nurdin Zhunusov	nurdin.zhunusov270@student.example.edu	active	contract	2026-08-23
271	23	Nazik Saparova	nazik.saparova271@student.example.edu	active	contract	2026-08-12
272	23	Samat Abdyrakhmanov	samat.abdyrakhmanov272@student.example.edu	active	contract	2026-08-22
273	23	Jibek Abdyrakhmanova	jibek.abdyrakhmanova273@student.example.edu	active	budget	2026-08-17
274	23	Chyngyz Choroev	chyngyz.choroev274@student.example.edu	active	contract	2026-08-26
275	23	Jibek Jakypova	jibek.jakypova275@student.example.edu	active	budget	2026-08-26
276	23	Nurdin Matveev	nurdin.matveev276@student.example.edu	active	contract	2026-08-16
277	24	Aliya Saparova	aliya.saparova277@student.example.edu	active	contract	2026-08-27
278	24	Samat Kozlov	samat.kozlov278@student.example.edu	active	contract	2026-08-14
279	24	Kamila Asanbekova	kamila.asanbekova279@student.example.edu	active	contract	2026-08-17
280	24	Chyngyz Osmonaliev	chyngyz.osmonaliev280@student.example.edu	active	budget	2026-08-18
281	24	Aidai Abdyrakhmanova	aidai.abdyrakhmanova281@student.example.edu	active	contract	2026-08-27
282	24	Syimyk Jakypov	syimyk.jakypov282@student.example.edu	active	budget	2026-08-16
283	24	Kamila Galieva	kamila.galieva283@student.example.edu	active	contract	2026-08-25
284	24	Islam Ermekov	islam.ermekov284@student.example.edu	active	budget	2026-08-15
285	24	Jibek Zhunusova	jibek.zhunusova285@student.example.edu	active	contract	2026-08-23
286	24	Artem Choroev	artem.choroev286@student.example.edu	active	contract	2026-08-20
287	24	Darya Galieva	darya.galieva287@student.example.edu	active	contract	2026-08-13
288	24	Aibek Ermekov	aibek.ermekov288@student.example.edu	active	contract	2026-08-13
289	25	Elina Matveeva	elina.matveeva289@student.example.edu	active	budget	2026-08-15
290	25	Artem Choroev	artem.choroev290@student.example.edu	active	budget	2026-08-21
291	25	Polina Choroeva	polina.choroeva291@student.example.edu	active	contract	2026-08-21
292	25	Artem Pak	artem.pak292@student.example.edu	active	contract	2026-08-14
293	25	Aidai Abdyrakhmanova	aidai.abdyrakhmanova293@student.example.edu	active	budget	2026-08-16
294	25	Samat Rakhimov	samat.rakhimov294@student.example.edu	active	contract	2026-08-24
295	25	Jibek Imanalieva	jibek.imanalieva295@student.example.edu	active	contract	2026-08-12
296	25	Islam Kozlov	islam.kozlov296@student.example.edu	active	budget	2026-08-23
297	25	Elina Ermekova	elina.ermekova297@student.example.edu	active	budget	2026-08-13
298	25	Amir Pak	amir.pak298@student.example.edu	active	contract	2026-08-19
299	25	Aruuke Ermekova	aruuke.ermekova299@student.example.edu	active	budget	2026-08-15
300	25	Syimyk Matveev	syimyk.matveev300@student.example.edu	active	contract	2026-08-25
301	26	Aliya Pak	aliya.pak301@student.example.edu	active	contract	2026-08-15
302	26	Maksim Osmonaliev	maksim.osmonaliev302@student.example.edu	active	contract	2026-08-14
303	26	Aruuke Zhunusova	aruuke.zhunusova303@student.example.edu	active	contract	2026-08-15
304	26	Denis Matveev	denis.matveev304@student.example.edu	active	contract	2026-08-27
305	26	Aidai Galieva	aidai.galieva305@student.example.edu	active	contract	2026-08-23
306	26	Bektur Matveev	bektur.matveev306@student.example.edu	active	contract	2026-08-27
307	26	Kamila Turgunova	kamila.turgunova307@student.example.edu	active	contract	2026-08-22
308	26	Maksim Kozlov	maksim.kozlov308@student.example.edu	active	contract	2026-08-23
309	26	Jibek Kadyrova	jibek.kadyrova309@student.example.edu	active	contract	2026-08-11
310	26	Eldar Turgunov	eldar.turgunov310@student.example.edu	active	contract	2026-08-15
311	26	Aliya Ermekova	aliya.ermekova311@student.example.edu	active	contract	2026-08-19
312	26	Syimyk Abdyrakhmanov	syimyk.abdyrakhmanov312@student.example.edu	active	budget	2026-08-12
313	27	Gulzat Jakypova	gulzat.jakypova313@student.example.edu	active	budget	2026-08-22
314	27	Islam Asanbekov	islam.asanbekov314@student.example.edu	active	contract	2026-08-14
315	27	Nurai Toktomusheva	nurai.toktomusheva315@student.example.edu	active	contract	2026-08-25
316	27	Nursultan Imanaliev	nursultan.imanaliev316@student.example.edu	active	contract	2026-08-22
317	27	Gulzat Matveeva	gulzat.matveeva317@student.example.edu	active	contract	2026-08-12
318	27	Tilek Pak	tilek.pak318@student.example.edu	active	contract	2026-08-14
319	27	Madina Galieva	madina.galieva319@student.example.edu	active	budget	2026-08-14
320	27	Amir Asanbekov	amir.asanbekov320@student.example.edu	active	budget	2026-08-12
321	27	Polina Toktomusheva	polina.toktomusheva321@student.example.edu	active	contract	2026-08-11
322	27	Islam Toktomushev	islam.toktomushev322@student.example.edu	active	budget	2026-08-11
323	27	Aliya Choroeva	aliya.choroeva323@student.example.edu	active	contract	2026-08-14
324	27	Syimyk Matveev	syimyk.matveev324@student.example.edu	active	contract	2026-08-25
325	28	Bermet Abdyrakhmanova	bermet.abdyrakhmanova325@student.example.edu	active	contract	2026-08-21
326	28	Islam Zhunusov	islam.zhunusov326@student.example.edu	active	budget	2026-08-14
327	28	Aliya Jakypova	aliya.jakypova327@student.example.edu	active	budget	2026-08-17
328	28	Nursultan Galiev	nursultan.galiev328@student.example.edu	active	contract	2026-08-22
329	28	Aliya Jakypova	aliya.jakypova329@student.example.edu	active	contract	2026-08-12
330	28	Syimyk Asanbekov	syimyk.asanbekov330@student.example.edu	active	contract	2026-08-11
331	28	Gulzat Niyazova	gulzat.niyazova331@student.example.edu	active	budget	2026-08-17
332	28	Samat Jakypov	samat.jakypov332@student.example.edu	active	contract	2026-08-23
333	28	Gulzat Osmonalieva	gulzat.osmonalieva333@student.example.edu	active	contract	2026-08-15
334	28	Denis Imanaliev	denis.imanaliev334@student.example.edu	active	contract	2026-08-16
335	28	Gulzat Jakypova	gulzat.jakypova335@student.example.edu	active	budget	2026-08-19
336	28	Islam Jakypov	islam.jakypov336@student.example.edu	active	contract	2026-08-19
337	29	Aruuke Niyazova	aruuke.niyazova337@student.example.edu	active	contract	2026-08-12
338	29	Artem Abdyrakhmanov	artem.abdyrakhmanov338@student.example.edu	active	contract	2026-08-11
339	29	Kamila Saparova	kamila.saparova339@student.example.edu	active	contract	2026-08-14
340	29	Alikhan Kadyrov	alikhan.kadyrov340@student.example.edu	active	contract	2026-08-21
341	29	Bermet Choroeva	bermet.choroeva341@student.example.edu	active	contract	2026-08-20
342	29	Nurdin Galiev	nurdin.galiev342@student.example.edu	active	contract	2026-08-17
343	29	Nazik Toktomusheva	nazik.toktomusheva343@student.example.edu	active	contract	2026-08-14
344	29	Chyngyz Kadyrov	chyngyz.kadyrov344@student.example.edu	active	contract	2026-08-10
345	29	Nurai Bakirova	nurai.bakirova345@student.example.edu	active	contract	2026-08-19
346	29	Eldar Niyazov	eldar.niyazov346@student.example.edu	active	contract	2026-08-19
347	29	Jibek Pak	jibek.pak347@student.example.edu	active	budget	2026-08-16
348	29	Islam Matveev	islam.matveev348@student.example.edu	active	budget	2026-08-14
349	30	Madina Matveeva	madina.matveeva349@student.example.edu	active	contract	2026-08-24
350	30	Bektur Choroev	bektur.choroev350@student.example.edu	active	contract	2026-08-11
351	30	Polina Jakypova	polina.jakypova351@student.example.edu	active	contract	2026-08-27
352	30	Denis Toktomushev	denis.toktomushev352@student.example.edu	active	contract	2026-08-21
353	30	Nazik Abdyrakhmanova	nazik.abdyrakhmanova353@student.example.edu	active	contract	2026-08-26
354	30	Syimyk Matveev	syimyk.matveev354@student.example.edu	active	budget	2026-08-25
355	30	Gulzat Galieva	gulzat.galieva355@student.example.edu	active	contract	2026-08-21
356	30	Amir Rakhimov	amir.rakhimov356@student.example.edu	active	contract	2026-08-11
357	30	Aidai Duishenova	aidai.duishenova357@student.example.edu	active	contract	2026-08-10
358	30	Maksim Turgunov	maksim.turgunov358@student.example.edu	active	budget	2026-08-22
359	30	Polina Matveeva	polina.matveeva359@student.example.edu	active	contract	2026-08-20
360	30	Alikhan Pak	alikhan.pak360@student.example.edu	active	contract	2026-08-11
\.


--
-- Data for Name: terms; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.terms (term_id, name, starts_on, ends_on) FROM stdin;
1	Fall 2024	2024-09-02	2024-12-28
2	Spring 2025	2025-01-20	2025-05-31
3	Fall 2025	2025-09-01	2025-12-27
4	Spring 2026	2026-01-19	2026-05-30
5	Fall 2026	2026-09-01	2026-12-30
6	Spring 2027	2027-01-18	2027-05-29
\.


--
-- Data for Name: tuition_accounts; Type: TABLE DATA; Schema: uni; Owner: uni_admin
--

COPY uni.tuition_accounts (student_id, term_id, charged, paid) FROM stdin;
213	6	3600.00	3000.00
144	4	0.00	0.00
60	2	0.00	0.00
362	6	0.00	5000.00
6	6	6000.00	0.00
29	4	0.00	0.00
93	5	0.00	0.00
205	4	0.00	0.00
25	2	0.00	0.00
6	5	21000.00	0.00
52	4	0.00	0.00
62	2	0.00	0.00
136	6	17600.00	0.00
4	1	0.00	0.00
208	4	0.00	0.00
29	5	0.00	0.00
87	2	0.00	0.00
189	4	0.00	0.00
258	5	25600.00	0.00
50	5	0.00	0.00
26	3	0.00	0.00
62	1	0.00	0.00
316	6	6750.00	0.00
220	5	0.00	0.00
156	4	0.00	0.00
52	3	0.00	0.00
211	4	0.00	0.00
342	6	4500.00	0.00
331	6	0.00	0.00
241	5	0.00	0.00
45	3	0.00	0.00
74	5	0.00	0.00
226	3	0.00	0.00
65	1	0.00	0.00
25	4	0.00	0.00
93	3	0.00	0.00
74	1	0.00	0.00
140	4	0.00	0.00
33	3	0.00	0.00
3	3	0.00	0.00
149	4	0.00	0.00
313	5	0.00	0.00
68	5	0.00	0.00
26	2	0.00	0.00
320	5	0.00	0.00
162	5	0.00	0.00
74	4	0.00	0.00
170	5	0.00	0.00
20	4	0.00	0.00
56	3	0.00	0.00
134	5	0.00	0.00
60	1	0.00	0.00
157	6	3000.00	0.00
296	5	0.00	0.00
165	4	0.00	0.00
280	5	0.00	0.00
329	6	13200.00	0.00
20	3	0.00	0.00
50	4	0.00	0.00
189	3	0.00	0.00
96	6	6000.00	0.00
37	6	12000.00	0.00
189	5	0.00	0.00
18	2	0.00	0.00
153	6	5500.00	0.00
41	1	0.00	0.00
131	6	4500.00	0.00
104	6	2700.00	0.00
18	4	0.00	0.00
143	3	0.00	0.00
171	5	0.00	0.00
239	6	5750.00	0.00
234	4	0.00	0.00
256	5	0.00	0.00
93	4	0.00	0.00
62	5	0.00	0.00
83	6	8100.00	0.00
50	6	0.00	0.00
32	6	7700.00	0.00
26	5	0.00	0.00
324	6	12150.00	0.00
234	3	0.00	0.00
41	3	0.00	0.00
275	6	0.00	0.00
291	6	11700.00	0.00
250	5	0.00	0.00
46	5	0.00	0.00
60	5	0.00	0.00
25	6	0.00	0.00
74	3	0.00	0.00
293	5	0.00	0.00
87	3	0.00	0.00
108	2	0.00	0.00
360	6	11500.00	0.00
134	4	0.00	0.00
78	3	0.00	0.00
130	4	0.00	0.00
33	1	0.00	0.00
51	4	0.00	0.00
3	4	0.00	0.00
218	6	2700.00	0.00
319	6	0.00	0.00
4	2	0.00	0.00
293	6	0.00	0.00
36	1	0.00	0.00
284	5	0.00	0.00
299	5	0.00	0.00
29	2	0.00	0.00
220	3	0.00	0.00
125	6	12000.00	0.00
91	6	6000.00	0.00
156	5	0.00	0.00
51	5	0.00	0.00
57	6	7800.00	0.00
339	5	15300.00	0.00
163	5	0.00	0.00
138	3	0.00	0.00
54	2	23400.00	0.00
24	6	27200.00	0.00
113	6	16100.00	0.00
353	6	13800.00	0.00
25	3	0.00	0.00
192	6	3750.00	0.00
46	1	0.00	0.00
68	3	0.00	0.00
179	4	0.00	0.00
171	4	0.00	0.00
242	6	4500.00	0.00
71	6	6250.00	0.00
55	6	14300.00	0.00
75	6	14850.00	0.00
204	3	0.00	0.00
47	4	0.00	0.00
144	3	0.00	0.00
156	6	0.00	0.00
123	6	9000.00	0.00
68	4	0.00	0.00
85	6	13200.00	0.00
4	5	0.00	0.00
15	4	0.00	0.00
205	3	0.00	0.00
65	3	0.00	0.00
170	4	0.00	0.00
60	4	0.00	0.00
15	5	0.00	0.00
350	6	5750.00	0.00
117	6	10350.00	0.00
149	3	0.00	0.00
176	3	0.00	0.00
283	6	10000.00	0.00
38	6	8000.00	0.00
41	5	0.00	0.00
49	6	14300.00	0.00
320	6	0.00	0.00
264	5	0.00	0.00
149	5	0.00	0.00
45	2	0.00	0.00
56	2	0.00	0.00
52	2	0.00	0.00
51	3	0.00	0.00
52	6	0.00	0.00
3	2	0.00	0.00
77	6	8100.00	0.00
144	6	0.00	0.00
33	2	0.00	0.00
20	1	0.00	0.00
247	6	10500.00	0.00
46	2	0.00	0.00
5	6	7500.00	2000.00
191	4	0.00	0.00
17	6	12800.00	0.00
50	1	0.00	0.00
25	5	0.00	0.00
39	6	8000.00	0.00
251	5	0.00	0.00
47	2	0.00	0.00
281	6	15000.00	0.00
251	6	0.00	0.00
3	1	0.00	0.00
269	5	19800.00	0.00
176	4	0.00	0.00
21	5	25600.00	0.00
65	4	0.00	0.00
47	5	0.00	0.00
62	4	0.00	0.00
204	6	0.00	0.00
69	1	0.00	0.00
226	4	0.00	0.00
163	3	0.00	0.00
204	4	0.00	0.00
335	5	0.00	0.00
243	5	0.00	0.00
231	6	12650.00	0.00
290	5	0.00	0.00
355	6	14950.00	0.00
162	3	0.00	0.00
26	1	0.00	0.00
29	3	0.00	0.00
121	6	12000.00	0.00
78	1	0.00	0.00
145	6	3300.00	0.00
140	6	0.00	0.00
168	4	0.00	0.00
41	2	0.00	0.00
87	6	0.00	0.00
197	4	0.00	0.00
132	6	9000.00	0.00
271	6	4400.00	0.00
130	5	0.00	0.00
68	1	0.00	0.00
129	3	0.00	0.00
208	5	0.00	0.00
30	3	14300.00	0.00
269	6	18700.00	0.00
319	5	0.00	0.00
56	1	0.00	0.00
46	4	0.00	0.00
295	6	11700.00	0.00
42	1	0.00	0.00
126	6	16500.00	0.00
62	3	0.00	0.00
179	3	0.00	0.00
220	4	0.00	0.00
162	4	0.00	0.00
278	6	14000.00	0.00
208	3	0.00	0.00
18	6	0.00	0.00
171	3	0.00	0.00
170	3	0.00	0.00
142	3	0.00	0.00
140	5	0.00	0.00
60	3	0.00	0.00
78	4	0.00	0.00
25	1	0.00	0.00
110	6	5750.00	0.00
54	6	10400.00	0.00
236	5	0.00	0.00
33	5	0.00	0.00
41	4	0.00	0.00
94	6	10800.00	0.00
161	3	0.00	0.00
161	4	0.00	0.00
58	1	0.00	0.00
74	2	0.00	0.00
205	5	0.00	0.00
63	5	20000.00	0.00
235	5	0.00	0.00
86	6	9600.00	0.00
144	5	0.00	0.00
47	3	0.00	0.00
328	6	9600.00	0.00
4	4	0.00	0.00
184	6	3750.00	0.00
33	4	0.00	0.00
50	3	0.00	0.00
347	5	0.00	0.00
3	5	0.00	0.00
168	5	0.00	0.00
150	5	14300.00	0.00
51	1	0.00	0.00
289	5	0.00	0.00
206	5	0.00	0.00
65	5	0.00	0.00
50	2	0.00	0.00
290	6	0.00	0.00
354	5	0.00	0.00
26	4	0.00	0.00
51	2	0.00	0.00
236	4	0.00	0.00
211	3	0.00	0.00
142	4	0.00	0.00
348	5	0.00	0.00
206	3	0.00	0.00
130	6	0.00	0.00
226	5	0.00	0.00
15	2	0.00	0.00
41	6	0.00	0.00
18	5	0.00	0.00
19	6	27200.00	0.00
358	5	0.00	0.00
20	5	0.00	0.00
34	6	5500.00	0.00
309	6	21250.00	0.00
58	2	0.00	0.00
87	5	0.00	0.00
263	5	0.00	0.00
301	6	10000.00	0.00
267	5	0.00	0.00
204	5	0.00	0.00
235	3	0.00	0.00
326	5	0.00	0.00
45	1	0.00	0.00
176	5	0.00	0.00
222	5	8100.00	0.00
18	3	0.00	0.00
140	3	0.00	0.00
325	6	9600.00	0.00
168	3	0.00	0.00
219	6	2700.00	0.00
298	6	11700.00	0.00
163	4	0.00	0.00
118	6	16100.00	0.00
99	1	15300.00	0.00
129	5	0.00	0.00
197	5	0.00	0.00
261	6	12800.00	0.00
47	1	0.00	0.00
229	6	9200.00	0.00
282	5	0.00	0.00
191	5	0.00	0.00
76	6	14850.00	0.00
29	1	0.00	0.00
303	6	3750.00	0.00
93	2	0.00	0.00
275	5	0.00	0.00
46	3	0.00	0.00
108	1	0.00	0.00
78	5	0.00	0.00
215	6	3600.00	0.00
78	2	0.00	0.00
179	5	0.00	0.00
4	6	0.00	0.00
20	2	0.00	0.00
68	2	0.00	0.00
15	3	0.00	0.00
134	3	0.00	0.00
45	4	0.00	0.00
56	5	0.00	0.00
236	3	0.00	0.00
211	5	0.00	0.00
142	5	0.00	0.00
129	4	0.00	0.00
348	6	0.00	0.00
52	1	0.00	0.00
87	4	0.00	0.00
206	4	0.00	0.00
65	2	0.00	0.00
52	5	0.00	0.00
4	3	0.00	0.00
331	5	0.00	0.00
93	1	0.00	0.00
156	3	0.00	0.00
273	5	0.00	0.00
235	4	0.00	0.00
130	3	0.00	0.00
56	4	0.00	0.00
351	6	4600.00	0.00
87	1	0.00	0.00
165	3	0.00	0.00
45	5	0.00	0.00
186	5	11250.00	0.00
18	1	0.00	0.00
66	5	26250.00	0.00
191	3	0.00	0.00
35	6	11000.00	0.00
60	6	0.00	0.00
234	5	0.00	0.00
15	1	0.00	0.00
165	5	0.00	0.00
322	5	0.00	0.00
241	6	0.00	0.00
243	6	0.00	0.00
294	6	5200.00	0.00
260	5	0.00	0.00
197	3	0.00	0.00
71	4	3750.00	3750.00
91	5	14400.00	10080.00
67	5	20000.00	20000.00
17	5	25600.00	25600.00
295	5	24700.00	24700.00
182	4	15000.00	15000.00
302	5	21250.00	21250.00
97	2	8100.00	8100.00
213	4	7200.00	7200.00
177	3	24700.00	24700.00
53	2	23400.00	23400.00
349	5	19550.00	19550.00
247	5	24000.00	24000.00
96	4	12000.00	12000.00
115	5	19550.00	19550.00
202	5	18900.00	18900.00
107	4	3600.00	3600.00
110	2	19550.00	19550.00
32	3	9900.00	9900.00
238	4	14950.00	14950.00
53	1	24700.00	24700.00
19	5	25600.00	25600.00
244	5	24000.00	12000.00
175	3	24700.00	24700.00
22	2	16000.00	16000.00
148	3	19800.00	19800.00
17	2	24000.00	24000.00
43	3	9000.00	9000.00
336	5	19200.00	19200.00
76	3	24300.00	24300.00
76	5	18900.00	18900.00
61	2	21250.00	21250.00
223	4	11700.00	11700.00
107	2	2700.00	2700.00
187	5	6250.00	6250.00
73	4	13500.00	13500.00
94	5	20400.00	10200.00
95	5	20400.00	20400.00
59	5	18200.00	10920.00
66	2	15000.00	15000.00
147	3	19800.00	19800.00
89	1	19200.00	19200.00
240	5	18400.00	18400.00
198	3	25650.00	25650.00
169	3	24700.00	17290.00
49	1	24700.00	24700.00
298	5	24700.00	24700.00
75	5	18900.00	18900.00
113	2	9200.00	9200.00
80	3	17550.00	17550.00
137	3	25600.00	25600.00
95	1	19200.00	19200.00
77	4	6750.00	6750.00
19	2	24000.00	24000.00
107	5	14400.00	14400.00
104	2	10800.00	10800.00
125	5	19500.00	19500.00
177	5	6500.00	6500.00
118	5	19550.00	19550.00
77	1	18900.00	18900.00
63	1	8750.00	8750.00
111	1	19550.00	19550.00
323	5	25650.00	25650.00
32	2	13200.00	13200.00
131	5	13500.00	13500.00
221	5	8100.00	3240.00
240	4	19550.00	19550.00
54	4	13000.00	13000.00
24	5	25600.00	25600.00
32	4	6600.00	6600.00
27	4	12100.00	12100.00
103	5	11700.00	11700.00
139	4	19200.00	19200.00
145	3	14300.00	14300.00
11	2	22500.00	22500.00
24	1	17600.00	17600.00
1	1	24000.00	24000.00
141	3	25600.00	25600.00
121	4	22500.00	22500.00
231	4	13800.00	13800.00
64	3	12500.00	12500.00
94	3	10800.00	10800.00
107	1	15300.00	6120.00
34	1	19800.00	19800.00
181	4	17500.00	22750.00
224	5	12600.00	5040.00
118	4	18400.00	14720.00
10	1	16500.00	16500.00
223	3	15300.00	15300.00
67	4	5000.00	5000.00
55	2	18200.00	18200.00
39	2	10000.00	10000.00
190	3	17500.00	17500.00
37	1	14000.00	14000.00
81	1	18900.00	18900.00
10	2	16500.00	16500.00
73	3	24300.00	24300.00
89	5	20400.00	12240.00
31	1	19800.00	19800.00
230	4	14950.00	14950.00
152	3	19800.00	7920.00
151	3	19800.00	19800.00
86	1	19200.00	19200.00
277	5	19000.00	19000.00
11	3	24000.00	24000.00
22	3	17600.00	17600.00
228	4	10800.00	10800.00
128	4	18000.00	18000.00
124	4	15000.00	15000.00
99	3	12600.00	12600.00
79	2	13500.00	13500.00
172	5	16900.00	16900.00
24	3	12800.00	12800.00
131	4	16500.00	16500.00
218	4	7200.00	7200.00
39	5	11000.00	11000.00
115	2	16100.00	16100.00
110	4	18400.00	18400.00
95	3	15600.00	15600.00
158	5	17000.00	17000.00
94	4	8400.00	8400.00
173	4	13000.00	13000.00
111	3	13800.00	13800.00
72	1	12500.00	12500.00
23	1	25600.00	25600.00
146	3	14300.00	14300.00
80	5	18900.00	18900.00
14	4	22400.00	22400.00
101	1	15300.00	15300.00
71	5	20000.00	20000.00
88	4	8400.00	8400.00
217	3	15300.00	15300.00
16	3	11200.00	11200.00
16	2	19200.00	19200.00
175	5	13000.00	13000.00
76	4	13500.00	13500.00
291	5	24700.00	24700.00
63	3	5000.00	5000.00
112	2	19550.00	19550.00
96	2	19200.00	19200.00
30	1	19800.00	19800.00
114	1	19550.00	19550.00
215	3	19200.00	7680.00
120	4	5750.00	5750.00
316	5	25650.00	25650.00
324	5	25650.00	25650.00
181	5	6250.00	6250.00
105	4	6300.00	6300.00
97	3	4500.00	6750.00
167	3	14000.00	14000.00
99	5	14400.00	14400.00
153	4	13200.00	13200.00
98	4	4500.00	4500.00
353	5	13800.00	13800.00
43	1	19000.00	19000.00
207	4	13200.00	13200.00
124	5	6000.00	6000.00
124	3	24000.00	24000.00
186	4	15000.00	15000.00
80	2	24300.00	24300.00
70	1	15000.00	15000.00
82	1	25650.00	25650.00
178	5	13000.00	13000.00
55	3	6500.00	6500.00
333	5	19200.00	19200.00
66	1	21250.00	21250.00
16	4	4800.00	4800.00
172	4	10400.00	10400.00
5	5	27000.00	16200.00
77	3	6750.00	6750.00
54	3	23400.00	23400.00
24	4	4800.00	4800.00
63	4	5000.00	5000.00
113	4	6900.00	6900.00
9	3	10500.00	10500.00
76	2	24300.00	24300.00
27	2	18700.00	18700.00
259	5	25600.00	25600.00
345	5	12600.00	12600.00
48	1	19000.00	19000.00
210	4	15600.00	15600.00
212	3	15600.00	15600.00
40	3	12000.00	12000.00
49	3	23400.00	23400.00
195	5	13500.00	13500.00
54	1	24700.00	24700.00
343	5	11700.00	11700.00
34	3	8800.00	8800.00
57	5	18200.00	18200.00
169	5	5200.00	5200.00
61	3	17500.00	17500.00
200	3	20250.00	20250.00
237	3	19550.00	19550.00
79	5	18900.00	18900.00
92	4	10800.00	10800.00
89	4	12000.00	12000.00
34	4	8800.00	8800.00
314	5	25650.00	25650.00
116	2	10350.00	10350.00
147	5	9900.00	9900.00
133	4	19200.00	19200.00
37	2	14000.00	7000.00
14	1	25600.00	35840.00
178	4	5200.00	5200.00
337	5	15300.00	15300.00
11	5	21000.00	21000.00
230	3	19550.00	19550.00
201	4	24300.00	24300.00
75	4	8100.00	8100.00
106	1	15300.00	15300.00
88	1	19200.00	19200.00
67	3	5000.00	5000.00
7	1	24000.00	24000.00
203	4	24300.00	14580.00
157	5	12000.00	12000.00
105	2	7200.00	7200.00
145	5	9900.00	4950.00
227	4	15300.00	15300.00
174	3	24700.00	24700.00
70	2	8750.00	8750.00
281	5	19000.00	19000.00
233	3	19550.00	19550.00
159	3	19000.00	19000.00
44	4	11000.00	11000.00
49	2	23400.00	23400.00
30	2	13200.00	13200.00
28	4	3300.00	3300.00
110	5	16100.00	16100.00
9	1	24000.00	24000.00
133	5	20800.00	20800.00
28	3	5500.00	5500.00
96	1	19200.00	19200.00
35	3	14300.00	14300.00
27	3	14300.00	14300.00
118	1	19550.00	19550.00
12	5	21000.00	21000.00
201	5	17550.00	17550.00
21	1	25600.00	25600.00
98	5	14400.00	14400.00
22	4	17600.00	17600.00
89	2	19200.00	19200.00
169	4	16900.00	16900.00
21	4	17600.00	17600.00
145	4	8800.00	8800.00
40	5	19000.00	9500.00
57	1	18200.00	18200.00
212	4	12000.00	12000.00
53	5	18200.00	7280.00
272	5	19800.00	19800.00
66	4	5000.00	5000.00
84	5	18900.00	18900.00
91	2	9600.00	9600.00
40	1	19000.00	19000.00
228	5	8100.00	8100.00
237	5	18400.00	18400.00
76	1	25650.00	25650.00
23	3	11200.00	11200.00
137	4	24000.00	24000.00
125	3	24000.00	24000.00
131	3	16500.00	16500.00
115	4	8050.00	8050.00
310	5	21250.00	21250.00
199	4	24300.00	19440.00
137	5	25600.00	25600.00
84	4	13500.00	13500.00
136	4	19200.00	19200.00
114	2	16100.00	16100.00
94	1	19200.00	19200.00
135	5	19200.00	19200.00
116	4	3450.00	3450.00
2	5	27000.00	27000.00
341	5	10800.00	10800.00
116	5	19550.00	7820.00
2	1	24000.00	24000.00
79	4	4050.00	4050.00
225	4	12600.00	12600.00
200	4	18900.00	18900.00
166	4	14000.00	14000.00
185	5	11250.00	11250.00
5	4	12000.00	12000.00
180	3	24700.00	24700.00
123	4	16500.00	16500.00
172	3	24700.00	24700.00
120	5	23000.00	23000.00
95	4	12000.00	12000.00
83	2	12150.00	12150.00
81	5	18900.00	18900.00
346	5	15300.00	15300.00
119	1	19550.00	19550.00
53	4	13000.00	13000.00
308	5	21250.00	12750.00
75	1	18900.00	18900.00
97	5	14400.00	14400.00
38	5	15000.00	15000.00
9	4	9000.00	9000.00
35	5	18700.00	18700.00
196	5	18900.00	15120.00
181	3	17500.00	17500.00
85	5	20400.00	10200.00
117	2	19550.00	19550.00
79	3	6750.00	6750.00
332	5	19200.00	19200.00
19	3	19200.00	19200.00
27	5	18700.00	18700.00
199	3	25650.00	25650.00
185	3	21250.00	21250.00
27	1	19800.00	19800.00
21	2	24000.00	24000.00
61	1	21250.00	21250.00
227	5	12600.00	12600.00
59	4	13000.00	13000.00
102	4	9000.00	9000.00
85	3	21600.00	21600.00
132	5	10500.00	10500.00
80	1	25650.00	25650.00
214	5	16800.00	11760.00
39	4	8000.00	8000.00
105	3	8100.00	8100.00
75	2	17550.00	17550.00
44	2	19000.00	19000.00
183	4	15000.00	15000.00
57	2	10400.00	10400.00
17	1	25600.00	25600.00
221	3	15300.00	15300.00
219	5	12600.00	12600.00
117	1	19550.00	19550.00
231	5	13800.00	13800.00
286	5	19000.00	19000.00
240	3	19550.00	19550.00
17	4	22400.00	22400.00
213	5	9600.00	9600.00
12	3	18000.00	18000.00
77	2	12150.00	4860.00
178	3	24700.00	24700.00
151	4	9900.00	9900.00
224	4	15300.00	15300.00
121	3	24000.00	24000.00
122	5	7500.00	3000.00
233	4	13800.00	13800.00
150	3	19800.00	19800.00
184	5	17500.00	17500.00
222	4	15300.00	15300.00
104	1	15300.00	15300.00
61	5	22500.00	22500.00
231	3	14950.00	14950.00
106	2	8100.00	8100.00
44	1	19000.00	19000.00
1	4	16500.00	16500.00
99	2	15300.00	15300.00
209	4	19200.00	19200.00
195	4	18900.00	18900.00
82	3	24300.00	24300.00
122	3	19500.00	19500.00
114	4	14950.00	14950.00
307	5	21250.00	17000.00
75	3	17550.00	17550.00
28	2	13200.00	13200.00
157	3	19000.00	19000.00
164	3	19000.00	19000.00
103	2	8100.00	8100.00
255	5	17600.00	17600.00
184	3	21250.00	21250.00
360	5	13800.00	13800.00
230	5	10350.00	10350.00
154	5	11000.00	7700.00
44	5	15000.00	9000.00
40	2	14000.00	14000.00
351	5	19550.00	19550.00
301	5	21250.00	21250.00
111	4	9200.00	9200.00
187	3	21250.00	21250.00
103	1	15300.00	15300.00
88	2	7200.00	7200.00
67	1	21250.00	21250.00
321	5	25650.00	25650.00
2	2	18000.00	18000.00
330	5	15600.00	15600.00
252	5	24000.00	24000.00
34	2	9900.00	4950.00
254	5	25600.00	25600.00
92	5	20400.00	20400.00
167	4	10000.00	10000.00
79	1	25650.00	25650.00
359	5	19550.00	19550.00
9	2	16500.00	16500.00
294	5	24700.00	24700.00
12	4	9000.00	9000.00
96	5	26400.00	26400.00
225	5	11700.00	11700.00
114	5	19550.00	19550.00
125	4	18000.00	18000.00
64	5	26250.00	7875.00
117	5	13800.00	13800.00
215	4	19200.00	19200.00
242	5	16500.00	16500.00
209	5	21600.00	8640.00
352	5	19550.00	13685.00
88	5	32400.00	32400.00
187	4	15000.00	15000.00
126	4	22500.00	22500.00
88	3	21600.00	21600.00
5	1	24000.00	24000.00
166	5	8000.00	8000.00
22	5	25600.00	25600.00
16	5	25600.00	7680.00
100	1	15300.00	15300.00
28	5	14300.00	14300.00
132	3	24000.00	24000.00
101	5	14400.00	14400.00
90	2	9600.00	9600.00
91	3	20400.00	20400.00
22	1	17600.00	17600.00
305	5	21250.00	21250.00
72	5	20000.00	20000.00
110	3	13800.00	13800.00
132	4	22500.00	22500.00
14	2	24000.00	24000.00
98	1	7200.00	7200.00
222	3	15300.00	15300.00
118	3	18400.00	18400.00
84	2	24300.00	24300.00
30	4	8800.00	8800.00
304	5	21250.00	21250.00
94	2	15600.00	15600.00
239	3	19550.00	19550.00
232	5	13800.00	13800.00
194	3	25650.00	25650.00
38	2	19000.00	19000.00
71	3	10000.00	10000.00
121	5	10500.00	7350.00
55	1	24700.00	24700.00
270	5	14300.00	14300.00
55	5	18200.00	18200.00
91	4	8400.00	8400.00
279	5	14000.00	14000.00
147	4	15400.00	15400.00
229	3	19550.00	19550.00
118	2	19550.00	19550.00
92	1	19200.00	19200.00
117	3	13800.00	13800.00
70	5	20000.00	10000.00
35	1	19800.00	19800.00
37	5	15000.00	15000.00
309	5	21250.00	21250.00
355	5	13800.00	9660.00
13	5	25600.00	25600.00
193	5	24300.00	24300.00
49	5	18200.00	18200.00
2	3	18000.00	10800.00
96	3	21600.00	21600.00
329	5	19200.00	7680.00
39	3	4000.00	4000.00
217	4	6300.00	6300.00
136	3	25600.00	25600.00
107	3	11700.00	11700.00
83	3	13500.00	13500.00
43	2	14000.00	14000.00
190	4	17500.00	17500.00
139	3	20800.00	20800.00
198	4	24300.00	24300.00
54	5	18200.00	18200.00
8	1	12000.00	12000.00
83	4	4050.00	4050.00
99	4	9000.00	9000.00
86	5	16800.00	16800.00
120	1	19550.00	19550.00
103	3	9000.00	9000.00
155	3	19800.00	19800.00
215	5	15600.00	15600.00
146	5	14300.00	14300.00
182	3	21250.00	8500.00
283	5	14000.00	14000.00
105	5	14400.00	14400.00
325	5	19200.00	19200.00
104	5	14400.00	14400.00
151	5	9900.00	9900.00
101	2	10800.00	10800.00
315	5	25650.00	25650.00
35	4	9900.00	9900.00
67	2	10000.00	10000.00
82	4	9450.00	9450.00
158	3	19000.00	19000.00
195	3	25650.00	25650.00
232	3	19550.00	19550.00
16	1	25600.00	25600.00
192	4	10000.00	10000.00
183	5	6250.00	6250.00
70	4	3750.00	3750.00
245	5	24000.00	14400.00
48	3	17000.00	17000.00
115	3	4600.00	4600.00
159	5	13000.00	13000.00
116	1	14950.00	8970.00
225	3	15300.00	15300.00
10	3	18000.00	18000.00
64	2	21250.00	21250.00
154	4	8800.00	8800.00
13	4	17600.00	26400.00
80	4	9450.00	9450.00
32	5	18700.00	18700.00
190	5	12500.00	10000.00
19	4	14400.00	14400.00
201	3	25650.00	25650.00
111	5	19550.00	19550.00
40	4	3000.00	3000.00
216	4	12000.00	12000.00
43	4	7000.00	7000.00
2	4	9000.00	9000.00
154	3	14300.00	14300.00
21	3	25600.00	25600.00
192	5	11250.00	11250.00
102	2	15300.00	15300.00
188	3	21250.00	21250.00
59	2	23400.00	23400.00
356	5	19550.00	19550.00
219	4	15300.00	15300.00
39	1	14000.00	14000.00
334	5	15600.00	10920.00
207	5	15600.00	15600.00
274	5	14300.00	10010.00
157	4	14000.00	14000.00
11	1	24000.00	24000.00
110	1	19550.00	19550.00
203	5	17550.00	17550.00
101	3	8100.00	8100.00
14	5	25600.00	25600.00
10	5	27000.00	27000.00
115	1	19550.00	19550.00
116	3	9200.00	9200.00
342	5	12600.00	12600.00
48	4	8000.00	8000.00
233	5	13800.00	13800.00
37	3	13000.00	13000.00
6	1	24000.00	24000.00
59	1	24700.00	24700.00
210	3	15600.00	15600.00
192	3	21250.00	21250.00
84	1	25650.00	25650.00
311	5	21250.00	21250.00
48	2	14000.00	14000.00
135	3	20800.00	20800.00
160	5	17000.00	17000.00
106	5	9900.00	9900.00
196	4	24300.00	24300.00
82	5	18900.00	18900.00
186	3	21250.00	21250.00
122	4	10500.00	10500.00
173	3	24700.00	24700.00
86	4	12000.00	12000.00
23	4	9600.00	9600.00
101	4	6300.00	6300.00
221	4	10800.00	10800.00
133	3	25600.00	25600.00
64	1	21250.00	10625.00
38	1	19000.00	19000.00
127	3	16500.00	16500.00
214	3	19200.00	19200.00
198	5	17550.00	17550.00
164	4	19000.00	11400.00
109	1	19550.00	19550.00
57	4	3900.00	3900.00
28	1	14300.00	14300.00
6	4	19500.00	19500.00
113	3	13800.00	13800.00
261	5	25600.00	25600.00
37	4	8000.00	8000.00
219	3	15300.00	15300.00
202	4	24300.00	24300.00
120	3	13800.00	13800.00
90	1	13200.00	13200.00
340	5	15300.00	15300.00
61	4	5000.00	5000.00
102	1	15300.00	15300.00
6	3	18000.00	18000.00
159	4	19000.00	19000.00
83	1	25650.00	25650.00
1	3	24000.00	24000.00
271	5	19800.00	19800.00
72	3	6250.00	6250.00
49	4	13000.00	13000.00
105	1	15300.00	15300.00
202	3	25650.00	25650.00
104	3	8100.00	8100.00
5	3	12000.00	12000.00
357	5	14950.00	14950.00
9	5	21000.00	21000.00
318	5	25650.00	25650.00
86	2	13200.00	13200.00
123	3	16500.00	16500.00
160	4	19000.00	19000.00
239	5	9200.00	9200.00
153	5	14300.00	14300.00
209	3	19200.00	19200.00
38	4	11000.00	11000.00
10	4	13500.00	13500.00
35	2	18700.00	18700.00
344	5	15300.00	15300.00
265	5	19800.00	19800.00
127	4	15000.00	15000.00
30	5	18700.00	18700.00
11	4	21000.00	21000.00
13	1	25600.00	25600.00
13	3	12800.00	12800.00
216	5	15600.00	15600.00
288	5	19000.00	19000.00
34	5	14300.00	10010.00
119	2	13800.00	13800.00
83	5	25650.00	25650.00
114	3	13800.00	13800.00
128	3	24000.00	24000.00
92	3	4800.00	4800.00
84	3	24300.00	24300.00
224	3	15300.00	15300.00
57	3	10400.00	10400.00
164	5	13000.00	13000.00
13	2	24000.00	24000.00
223	5	12600.00	12600.00
82	2	24300.00	24300.00
193	3	25650.00	25650.00
152	4	5500.00	5500.00
64	4	3750.00	3750.00
136	5	19200.00	19200.00
23	2	16000.00	16000.00
210	5	16800.00	16800.00
112	1	19550.00	19550.00
229	4	19550.00	13685.00
89	3	21600.00	21600.00
139	5	20800.00	20800.00
73	2	24300.00	24300.00
193	4	24300.00	24300.00
141	5	12800.00	12800.00
32	1	19800.00	19800.00
177	4	11700.00	11700.00
155	4	8800.00	8800.00
300	5	24700.00	24700.00
328	5	19200.00	15360.00
185	4	16250.00	16250.00
97	1	12600.00	12600.00
287	5	19000.00	19000.00
85	4	15600.00	15600.00
111	2	19550.00	19550.00
350	5	13800.00	13800.00
113	1	19550.00	19550.00
253	5	25600.00	25600.00
158	4	19000.00	19000.00
85	1	19200.00	19200.00
303	5	15000.00	15000.00
59	3	23400.00	23400.00
91	1	19200.00	19200.00
102	5	14400.00	14400.00
19	1	25600.00	25600.00
77	5	18900.00	18900.00
128	5	18000.00	18000.00
167	5	9000.00	5400.00
246	5	19500.00	19500.00
184	4	21250.00	21250.00
63	2	8750.00	8750.00
257	5	25600.00	25600.00
117	4	17250.00	17250.00
278	5	19000.00	19000.00
55	4	16900.00	16900.00
48	5	15000.00	15000.00
1	2	15000.00	15000.00
175	4	11700.00	11700.00
126	3	24000.00	24000.00
152	5	5500.00	5500.00
120	2	11500.00	11500.00
200	5	18900.00	18900.00
218	5	8100.00	8100.00
338	5	15300.00	6120.00
92	2	9600.00	9600.00
86	3	15600.00	6240.00
146	4	13200.00	13200.00
266	5	14300.00	8580.00
182	5	17500.00	17500.00
203	3	25650.00	25650.00
153	3	19800.00	19800.00
81	2	10800.00	10800.00
81	3	5400.00	5400.00
216	3	19200.00	19200.00
12	1	24000.00	24000.00
104	4	2700.00	2700.00
73	1	25650.00	25650.00
17	3	25600.00	25600.00
123	5	18000.00	18000.00
232	4	19550.00	19550.00
199	5	24300.00	24300.00
150	4	15400.00	15400.00
85	2	19200.00	19200.00
135	4	19200.00	19200.00
141	4	9600.00	9600.00
71	1	21250.00	21250.00
95	2	13200.00	13200.00
38	3	17000.00	17000.00
6	2	22500.00	22500.00
237	4	19550.00	19550.00
155	5	8800.00	8800.00
97	4	4500.00	4500.00
160	3	19000.00	19000.00
183	3	21250.00	21250.00
113	5	19550.00	19550.00
196	3	25650.00	25650.00
229	5	13800.00	13800.00
239	4	16100.00	16100.00
207	3	19200.00	19200.00
276	5	19800.00	19800.00
227	3	15300.00	15300.00
12	2	22500.00	22500.00
72	2	6250.00	6250.00
66	3	17500.00	17500.00
73	5	18900.00	13230.00
23	5	19200.00	19200.00
98	2	7200.00	7200.00
102	3	12600.00	12600.00
238	3	13800.00	13800.00
228	3	15300.00	15300.00
194	4	18900.00	18900.00
166	3	19000.00	19000.00
71	2	11250.00	11250.00
1	5	27000.00	13500.00
126	5	24000.00	24000.00
5	2	18000.00	18000.00
14	3	25600.00	25600.00
292	5	24700.00	24700.00
218	3	15300.00	15300.00
44	3	17000.00	17000.00
214	4	9600.00	9600.00
213	3	7200.00	7200.00
43	5	15000.00	15000.00
24	2	11200.00	11200.00
53	3	23400.00	23400.00
\.


--
-- Name: audit_log_operation_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.audit_log_operation_id_seq', 29, true);


--
-- Name: courses_course_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.courses_course_id_seq', 42, true);


--
-- Name: departments_department_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.departments_department_id_seq', 10, true);


--
-- Name: faculties_faculty_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.faculties_faculty_id_seq', 5, true);


--
-- Name: instructors_instructor_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.instructors_instructor_id_seq', 40, true);


--
-- Name: payments_payment_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.payments_payment_id_seq', 1470, true);


--
-- Name: programs_program_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.programs_program_id_seq', 10, true);


--
-- Name: rooms_room_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.rooms_room_id_seq', 23, true);


--
-- Name: schedule_schedule_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.schedule_schedule_id_seq', 370, true);


--
-- Name: sections_section_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.sections_section_id_seq', 185, true);


--
-- Name: student_groups_group_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.student_groups_group_id_seq', 30, true);


--
-- Name: students_student_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.students_student_id_seq', 362, true);


--
-- Name: terms_term_id_seq; Type: SEQUENCE SET; Schema: uni; Owner: uni_admin
--

SELECT pg_catalog.setval('uni.terms_term_id_seq', 6, true);


--
-- Name: measurements measurements_pkey; Type: CONSTRAINT; Schema: perf; Owner: postgres
--

ALTER TABLE ONLY perf.measurements
    ADD CONSTRAINT measurements_pkey PRIMARY KEY (stage, no);


--
-- Name: test_queries test_queries_pkey; Type: CONSTRAINT; Schema: perf; Owner: postgres
--

ALTER TABLE ONLY perf.test_queries
    ADD CONSTRAINT test_queries_pkey PRIMARY KEY (no);


--
-- Name: results results_pkey; Type: CONSTRAINT; Schema: testing; Owner: postgres
--

ALTER TABLE ONLY testing.results
    ADD CONSTRAINT results_pkey PRIMARY KEY (no);


--
-- Name: attendance attendance_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.attendance
    ADD CONSTRAINT attendance_pkey PRIMARY KEY (student_id, section_id, class_date);


--
-- Name: audit_log audit_log_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.audit_log
    ADD CONSTRAINT audit_log_pkey PRIMARY KEY (operation_id);


--
-- Name: courses courses_code_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.courses
    ADD CONSTRAINT courses_code_key UNIQUE (code);


--
-- Name: courses courses_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.courses
    ADD CONSTRAINT courses_pkey PRIMARY KEY (course_id);


--
-- Name: department_summary department_summary_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.department_summary
    ADD CONSTRAINT department_summary_pkey PRIMARY KEY (department_id, term_id);


--
-- Name: departments departments_head_unique; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.departments
    ADD CONSTRAINT departments_head_unique UNIQUE (head_id);


--
-- Name: departments departments_name_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.departments
    ADD CONSTRAINT departments_name_key UNIQUE (name);


--
-- Name: departments departments_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.departments
    ADD CONSTRAINT departments_pkey PRIMARY KEY (department_id);


--
-- Name: enrollments enrollments_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.enrollments
    ADD CONSTRAINT enrollments_pkey PRIMARY KEY (student_id, section_id);


--
-- Name: faculties faculties_name_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.faculties
    ADD CONSTRAINT faculties_name_key UNIQUE (name);


--
-- Name: faculties faculties_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.faculties
    ADD CONSTRAINT faculties_pkey PRIMARY KEY (faculty_id);


--
-- Name: instructors instructors_email_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.instructors
    ADD CONSTRAINT instructors_email_key UNIQUE (email);


--
-- Name: instructors instructors_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.instructors
    ADD CONSTRAINT instructors_pkey PRIMARY KEY (instructor_id);


--
-- Name: payments payments_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.payments
    ADD CONSTRAINT payments_pkey PRIMARY KEY (payment_id);


--
-- Name: prerequisites prerequisites_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.prerequisites
    ADD CONSTRAINT prerequisites_pkey PRIMARY KEY (course_id, required_course_id);


--
-- Name: program_courses program_courses_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.program_courses
    ADD CONSTRAINT program_courses_pkey PRIMARY KEY (program_id, course_id);


--
-- Name: programs programs_name_degree_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.programs
    ADD CONSTRAINT programs_name_degree_key UNIQUE (name, degree);


--
-- Name: programs programs_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.programs
    ADD CONSTRAINT programs_pkey PRIMARY KEY (program_id);


--
-- Name: rooms rooms_building_room_no_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.rooms
    ADD CONSTRAINT rooms_building_room_no_key UNIQUE (building, room_no);


--
-- Name: rooms rooms_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.rooms
    ADD CONSTRAINT rooms_pkey PRIMARY KEY (room_id);


--
-- Name: schedule schedule_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.schedule
    ADD CONSTRAINT schedule_pkey PRIMARY KEY (schedule_id);


--
-- Name: schedule schedule_section_id_weekday_pair_no_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.schedule
    ADD CONSTRAINT schedule_section_id_weekday_pair_no_key UNIQUE (section_id, weekday, pair_no);


--
-- Name: sections sections_course_id_term_id_section_no_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.sections
    ADD CONSTRAINT sections_course_id_term_id_section_no_key UNIQUE (course_id, term_id, section_no);


--
-- Name: sections sections_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.sections
    ADD CONSTRAINT sections_pkey PRIMARY KEY (section_id);


--
-- Name: student_groups student_groups_name_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.student_groups
    ADD CONSTRAINT student_groups_name_key UNIQUE (name);


--
-- Name: student_groups student_groups_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.student_groups
    ADD CONSTRAINT student_groups_pkey PRIMARY KEY (group_id);


--
-- Name: student_profiles student_profiles_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.student_profiles
    ADD CONSTRAINT student_profiles_pkey PRIMARY KEY (student_id);


--
-- Name: students students_email_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.students
    ADD CONSTRAINT students_email_key UNIQUE (email);


--
-- Name: students students_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.students
    ADD CONSTRAINT students_pkey PRIMARY KEY (student_id);


--
-- Name: terms terms_name_key; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.terms
    ADD CONSTRAINT terms_name_key UNIQUE (name);


--
-- Name: terms terms_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.terms
    ADD CONSTRAINT terms_pkey PRIMARY KEY (term_id);


--
-- Name: tuition_accounts tuition_accounts_pkey; Type: CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.tuition_accounts
    ADD CONSTRAINT tuition_accounts_pkey PRIMARY KEY (student_id, term_id);


--
-- Name: idx_test_date; Type: INDEX; Schema: perf; Owner: postgres
--

CREATE INDEX idx_test_date ON perf.enrollments_test USING btree (enrolled_at);


--
-- Name: idx_test_email; Type: INDEX; Schema: perf; Owner: postgres
--

CREATE INDEX idx_test_email ON perf.enrollments_test USING btree (lower(email));


--
-- Name: idx_test_section_grade; Type: INDEX; Schema: perf; Owner: postgres
--

CREATE INDEX idx_test_section_grade ON perf.enrollments_test USING btree (section_id, grade DESC);


--
-- Name: idx_test_student_section; Type: INDEX; Schema: perf; Owner: postgres
--

CREATE UNIQUE INDEX idx_test_student_section ON perf.enrollments_test USING btree (student_id, section_id);


--
-- Name: idx_test_ticket; Type: INDEX; Schema: perf; Owner: postgres
--

CREATE INDEX idx_test_ticket ON perf.enrollments_test USING hash (ticket_code);


--
-- Name: idx_test_waiting; Type: INDEX; Schema: perf; Owner: postgres
--

CREATE INDEX idx_test_waiting ON perf.enrollments_test USING btree (enrolled_at) WHERE (status = 'waiting'::text);


--
-- Name: idx_enrollments_section; Type: INDEX; Schema: uni; Owner: uni_admin
--

CREATE INDEX idx_enrollments_section ON uni.enrollments USING btree (section_id);


--
-- Name: idx_payments_account; Type: INDEX; Schema: uni; Owner: uni_admin
--

CREATE INDEX idx_payments_account ON uni.payments USING btree (student_id, term_id);


--
-- Name: idx_sections_term_course; Type: INDEX; Schema: uni; Owner: uni_admin
--

CREATE INDEX idx_sections_term_course ON uni.sections USING btree (term_id, course_id);


--
-- Name: v_department_statistics _RETURN; Type: RULE; Schema: uni; Owner: uni_admin
--

CREATE OR REPLACE VIEW uni.v_department_statistics AS
 SELECT d.department_id,
    d.name AS department,
    f.name AS faculty,
    ( SELECT count(*) AS count
           FROM uni.instructors i
          WHERE (i.department_id = d.department_id)) AS instructors,
    count(DISTINCT c.course_id) AS courses,
    count(DISTINCT s.section_id) AS sections,
    count(e.student_id) AS enrollments,
    round(avg(e.grade), 2) AS average_grade
   FROM ((((uni.departments d
     JOIN uni.faculties f ON ((f.faculty_id = d.faculty_id)))
     LEFT JOIN uni.courses c ON ((c.department_id = d.department_id)))
     LEFT JOIN uni.sections s ON ((s.course_id = c.course_id)))
     LEFT JOIN uni.enrollments e ON ((e.section_id = s.section_id)))
  GROUP BY d.department_id, f.faculty_id;


--
-- Name: v_section_info _RETURN; Type: RULE; Schema: uni; Owner: uni_admin
--

CREATE OR REPLACE VIEW uni.v_section_info AS
 SELECT s.section_id,
    t.name AS term,
    c.code,
    c.title,
    s.section_no,
    d.name AS department,
    i.full_name AS instructor,
    s.status,
    s.capacity,
    count(e.student_id) AS enrolled,
    (s.capacity - count(e.student_id)) AS free_seats
   FROM (((((uni.sections s
     JOIN uni.courses c ON ((c.course_id = s.course_id)))
     JOIN uni.departments d ON ((d.department_id = c.department_id)))
     JOIN uni.terms t ON ((t.term_id = s.term_id)))
     JOIN uni.instructors i ON ((i.instructor_id = s.instructor_id)))
     LEFT JOIN uni.enrollments e ON ((e.section_id = s.section_id)))
  GROUP BY s.section_id, t.term_id, c.course_id, d.department_id, i.instructor_id;


--
-- Name: v_tuition_report _RETURN; Type: RULE; Schema: uni; Owner: uni_admin
--

CREATE OR REPLACE VIEW uni.v_tuition_report AS
 SELECT t.term_id,
    t.name AS term,
    p.name AS program,
    count(*) AS students,
    sum(a.charged) AS charged,
    sum(a.paid) AS paid,
    sum(GREATEST((a.charged - a.paid), (0)::numeric)) AS debt
   FROM ((((uni.tuition_accounts a
     JOIN uni.terms t ON ((t.term_id = a.term_id)))
     JOIN uni.students st ON ((st.student_id = a.student_id)))
     JOIN uni.student_groups g ON ((g.group_id = st.group_id)))
     JOIN uni.programs p ON ((p.program_id = g.program_id)))
  GROUP BY t.term_id, p.program_id;


--
-- Name: enrollments trg_audit_enrollments; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_audit_enrollments AFTER INSERT OR DELETE OR UPDATE ON uni.enrollments FOR EACH ROW EXECUTE FUNCTION uni.tf_audit();


--
-- Name: payments trg_audit_payments; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_audit_payments AFTER INSERT OR DELETE OR UPDATE ON uni.payments FOR EACH ROW EXECUTE FUNCTION uni.tf_audit();


--
-- Name: students trg_audit_students; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_audit_students AFTER INSERT OR DELETE OR UPDATE ON uni.students FOR EACH ROW EXECUTE FUNCTION uni.tf_audit();


--
-- Name: sections trg_capacity_check; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_capacity_check BEFORE UPDATE OF capacity ON uni.sections FOR EACH ROW EXECUTE FUNCTION uni.tf_capacity_check();


--
-- Name: enrollments trg_enrollment_check; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_enrollment_check BEFORE INSERT ON uni.enrollments FOR EACH ROW EXECUTE FUNCTION uni.tf_enrollment_check();


--
-- Name: enrollments trg_grade_protect; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_grade_protect BEFORE DELETE OR UPDATE ON uni.enrollments FOR EACH ROW EXECUTE FUNCTION uni.tf_grade_protect();


--
-- Name: payments trg_payment_total; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_payment_total AFTER INSERT OR DELETE OR UPDATE ON uni.payments FOR EACH ROW EXECUTE FUNCTION uni.tf_payment_total();


--
-- Name: prerequisites trg_prerequisite_cycle; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_prerequisite_cycle BEFORE INSERT OR UPDATE ON uni.prerequisites FOR EACH ROW EXECUTE FUNCTION uni.tf_prerequisite_cycle();


--
-- Name: enrollments trg_tuition_charge; Type: TRIGGER; Schema: uni; Owner: uni_admin
--

CREATE TRIGGER trg_tuition_charge AFTER INSERT OR DELETE ON uni.enrollments FOR EACH ROW EXECUTE FUNCTION uni.tf_tuition_charge();


--
-- Name: measurements measurements_no_fkey; Type: FK CONSTRAINT; Schema: perf; Owner: postgres
--

ALTER TABLE ONLY perf.measurements
    ADD CONSTRAINT measurements_no_fkey FOREIGN KEY (no) REFERENCES perf.test_queries(no);


--
-- Name: attendance attendance_student_id_section_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.attendance
    ADD CONSTRAINT attendance_student_id_section_id_fkey FOREIGN KEY (student_id, section_id) REFERENCES uni.enrollments(student_id, section_id) ON DELETE CASCADE;


--
-- Name: courses courses_department_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.courses
    ADD CONSTRAINT courses_department_id_fkey FOREIGN KEY (department_id) REFERENCES uni.departments(department_id) ON DELETE RESTRICT;


--
-- Name: department_summary department_summary_department_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.department_summary
    ADD CONSTRAINT department_summary_department_id_fkey FOREIGN KEY (department_id) REFERENCES uni.departments(department_id) ON DELETE CASCADE;


--
-- Name: department_summary department_summary_term_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.department_summary
    ADD CONSTRAINT department_summary_term_id_fkey FOREIGN KEY (term_id) REFERENCES uni.terms(term_id) ON DELETE CASCADE;


--
-- Name: departments departments_faculty_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.departments
    ADD CONSTRAINT departments_faculty_id_fkey FOREIGN KEY (faculty_id) REFERENCES uni.faculties(faculty_id) ON DELETE RESTRICT;


--
-- Name: departments departments_head_fk; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.departments
    ADD CONSTRAINT departments_head_fk FOREIGN KEY (head_id) REFERENCES uni.instructors(instructor_id) ON DELETE SET NULL;


--
-- Name: enrollments enrollments_section_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.enrollments
    ADD CONSTRAINT enrollments_section_id_fkey FOREIGN KEY (section_id) REFERENCES uni.sections(section_id) ON DELETE RESTRICT;


--
-- Name: enrollments enrollments_student_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.enrollments
    ADD CONSTRAINT enrollments_student_id_fkey FOREIGN KEY (student_id) REFERENCES uni.students(student_id) ON DELETE RESTRICT;


--
-- Name: instructors instructors_department_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.instructors
    ADD CONSTRAINT instructors_department_id_fkey FOREIGN KEY (department_id) REFERENCES uni.departments(department_id) ON DELETE RESTRICT;


--
-- Name: instructors instructors_supervisor_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.instructors
    ADD CONSTRAINT instructors_supervisor_id_fkey FOREIGN KEY (supervisor_id) REFERENCES uni.instructors(instructor_id) ON DELETE SET NULL;


--
-- Name: payments payments_student_id_term_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.payments
    ADD CONSTRAINT payments_student_id_term_id_fkey FOREIGN KEY (student_id, term_id) REFERENCES uni.tuition_accounts(student_id, term_id) ON DELETE RESTRICT;


--
-- Name: prerequisites prerequisites_course_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.prerequisites
    ADD CONSTRAINT prerequisites_course_id_fkey FOREIGN KEY (course_id) REFERENCES uni.courses(course_id) ON DELETE CASCADE;


--
-- Name: prerequisites prerequisites_required_course_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.prerequisites
    ADD CONSTRAINT prerequisites_required_course_id_fkey FOREIGN KEY (required_course_id) REFERENCES uni.courses(course_id) ON DELETE RESTRICT;


--
-- Name: program_courses program_courses_course_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.program_courses
    ADD CONSTRAINT program_courses_course_id_fkey FOREIGN KEY (course_id) REFERENCES uni.courses(course_id) ON DELETE RESTRICT;


--
-- Name: program_courses program_courses_program_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.program_courses
    ADD CONSTRAINT program_courses_program_id_fkey FOREIGN KEY (program_id) REFERENCES uni.programs(program_id) ON DELETE CASCADE;


--
-- Name: programs programs_department_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.programs
    ADD CONSTRAINT programs_department_id_fkey FOREIGN KEY (department_id) REFERENCES uni.departments(department_id) ON DELETE RESTRICT;


--
-- Name: schedule schedule_room_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.schedule
    ADD CONSTRAINT schedule_room_id_fkey FOREIGN KEY (room_id) REFERENCES uni.rooms(room_id) ON DELETE RESTRICT;


--
-- Name: schedule schedule_section_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.schedule
    ADD CONSTRAINT schedule_section_id_fkey FOREIGN KEY (section_id) REFERENCES uni.sections(section_id) ON DELETE CASCADE;


--
-- Name: sections sections_course_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.sections
    ADD CONSTRAINT sections_course_id_fkey FOREIGN KEY (course_id) REFERENCES uni.courses(course_id) ON DELETE RESTRICT;


--
-- Name: sections sections_instructor_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.sections
    ADD CONSTRAINT sections_instructor_id_fkey FOREIGN KEY (instructor_id) REFERENCES uni.instructors(instructor_id) ON DELETE RESTRICT;


--
-- Name: sections sections_term_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.sections
    ADD CONSTRAINT sections_term_id_fkey FOREIGN KEY (term_id) REFERENCES uni.terms(term_id) ON DELETE RESTRICT;


--
-- Name: student_groups student_groups_curator_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.student_groups
    ADD CONSTRAINT student_groups_curator_id_fkey FOREIGN KEY (curator_id) REFERENCES uni.instructors(instructor_id) ON DELETE SET NULL;


--
-- Name: student_groups student_groups_program_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.student_groups
    ADD CONSTRAINT student_groups_program_id_fkey FOREIGN KEY (program_id) REFERENCES uni.programs(program_id) ON DELETE RESTRICT;


--
-- Name: student_profiles student_profiles_student_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.student_profiles
    ADD CONSTRAINT student_profiles_student_id_fkey FOREIGN KEY (student_id) REFERENCES uni.students(student_id) ON DELETE CASCADE;


--
-- Name: students students_group_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.students
    ADD CONSTRAINT students_group_id_fkey FOREIGN KEY (group_id) REFERENCES uni.student_groups(group_id) ON DELETE RESTRICT;


--
-- Name: tuition_accounts tuition_accounts_student_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.tuition_accounts
    ADD CONSTRAINT tuition_accounts_student_id_fkey FOREIGN KEY (student_id) REFERENCES uni.students(student_id) ON DELETE RESTRICT;


--
-- Name: tuition_accounts tuition_accounts_term_id_fkey; Type: FK CONSTRAINT; Schema: uni; Owner: uni_admin
--

ALTER TABLE ONLY uni.tuition_accounts
    ADD CONSTRAINT tuition_accounts_term_id_fkey FOREIGN KEY (term_id) REFERENCES uni.terms(term_id) ON DELETE RESTRICT;


--
-- Name: SCHEMA uni; Type: ACL; Schema: -; Owner: uni_admin
--

GRANT USAGE ON SCHEMA uni TO uni_manager;
GRANT USAGE ON SCHEMA uni TO uni_operator;
GRANT USAGE ON SCHEMA uni TO uni_viewer;


--
-- Name: FUNCTION fn_enrollment_problem(p_student bigint, p_section bigint); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.fn_enrollment_problem(p_student bigint, p_section bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION uni.fn_enrollment_problem(p_student bigint, p_section bigint) TO uni_manager;
GRANT ALL ON FUNCTION uni.fn_enrollment_problem(p_student bigint, p_section bigint) TO uni_operator;


--
-- Name: FUNCTION fn_period_statistics(p_from date, p_to date); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.fn_period_statistics(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION uni.fn_period_statistics(p_from date, p_to date) TO uni_manager;


--
-- Name: FUNCTION fn_student_average(p_student bigint, p_term integer); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.fn_student_average(p_student bigint, p_term integer) FROM PUBLIC;
GRANT ALL ON FUNCTION uni.fn_student_average(p_student bigint, p_term integer) TO uni_manager;
GRANT ALL ON FUNCTION uni.fn_student_average(p_student bigint, p_term integer) TO uni_operator;


--
-- Name: PROCEDURE sp_enroll_student(IN p_student bigint, IN p_section bigint, IN p_first_payment numeric, INOUT p_message text); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON PROCEDURE uni.sp_enroll_student(IN p_student bigint, IN p_section bigint, IN p_first_payment numeric, INOUT p_message text) FROM PUBLIC;
GRANT ALL ON PROCEDURE uni.sp_enroll_student(IN p_student bigint, IN p_section bigint, IN p_first_payment numeric, INOUT p_message text) TO uni_manager;
GRANT ALL ON PROCEDURE uni.sp_enroll_student(IN p_student bigint, IN p_section bigint, IN p_first_payment numeric, INOUT p_message text) TO uni_operator;


--
-- Name: PROCEDURE sp_refresh_department_summary(IN p_term integer, INOUT p_rows integer); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON PROCEDURE uni.sp_refresh_department_summary(IN p_term integer, INOUT p_rows integer) FROM PUBLIC;
GRANT ALL ON PROCEDURE uni.sp_refresh_department_summary(IN p_term integer, INOUT p_rows integer) TO uni_manager;


--
-- Name: FUNCTION tf_audit(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_audit() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_audit() TO uni_manager;


--
-- Name: FUNCTION tf_capacity_check(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_capacity_check() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_capacity_check() TO uni_manager;


--
-- Name: FUNCTION tf_enrollment_check(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_enrollment_check() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_enrollment_check() TO uni_manager;


--
-- Name: FUNCTION tf_grade_protect(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_grade_protect() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_grade_protect() TO uni_manager;


--
-- Name: FUNCTION tf_payment_total(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_payment_total() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_payment_total() TO uni_manager;


--
-- Name: FUNCTION tf_prerequisite_cycle(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_prerequisite_cycle() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_prerequisite_cycle() TO uni_manager;


--
-- Name: FUNCTION tf_tuition_charge(); Type: ACL; Schema: uni; Owner: uni_admin
--

REVOKE ALL ON FUNCTION uni.tf_tuition_charge() FROM PUBLIC;
GRANT ALL ON FUNCTION uni.tf_tuition_charge() TO uni_manager;


--
-- Name: TABLE attendance; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE uni.attendance TO uni_manager;
GRANT SELECT,INSERT ON TABLE uni.attendance TO uni_operator;


--
-- Name: COLUMN attendance.mark; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT UPDATE(mark) ON TABLE uni.attendance TO uni_operator;


--
-- Name: TABLE audit_log; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT ON TABLE uni.audit_log TO uni_manager;


--
-- Name: TABLE courses; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.courses TO uni_manager;
GRANT SELECT ON TABLE uni.courses TO uni_operator;
GRANT SELECT ON TABLE uni.courses TO uni_viewer;


--
-- Name: TABLE department_summary; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.department_summary TO uni_manager;
GRANT SELECT ON TABLE uni.department_summary TO uni_operator;


--
-- Name: TABLE departments; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.departments TO uni_manager;
GRANT SELECT ON TABLE uni.departments TO uni_operator;
GRANT SELECT ON TABLE uni.departments TO uni_viewer;


--
-- Name: TABLE enrollments; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE uni.enrollments TO uni_manager;
GRANT SELECT ON TABLE uni.enrollments TO uni_operator;


--
-- Name: COLUMN enrollments.grade; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT UPDATE(grade) ON TABLE uni.enrollments TO uni_operator;


--
-- Name: TABLE faculties; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.faculties TO uni_manager;
GRANT SELECT ON TABLE uni.faculties TO uni_operator;
GRANT SELECT ON TABLE uni.faculties TO uni_viewer;


--
-- Name: TABLE instructors; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.instructors TO uni_manager;


--
-- Name: COLUMN instructors.instructor_id; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT(instructor_id) ON TABLE uni.instructors TO uni_operator;


--
-- Name: COLUMN instructors.department_id; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT(department_id) ON TABLE uni.instructors TO uni_operator;


--
-- Name: COLUMN instructors.full_name; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT(full_name) ON TABLE uni.instructors TO uni_operator;


--
-- Name: COLUMN instructors.email; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT(email) ON TABLE uni.instructors TO uni_operator;


--
-- Name: COLUMN instructors."position"; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT("position") ON TABLE uni.instructors TO uni_operator;


--
-- Name: TABLE payments; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.payments TO uni_manager;
GRANT SELECT,INSERT ON TABLE uni.payments TO uni_operator;


--
-- Name: TABLE prerequisites; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.prerequisites TO uni_manager;
GRANT SELECT ON TABLE uni.prerequisites TO uni_operator;
GRANT SELECT ON TABLE uni.prerequisites TO uni_viewer;


--
-- Name: TABLE program_courses; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.program_courses TO uni_manager;
GRANT SELECT ON TABLE uni.program_courses TO uni_operator;
GRANT SELECT ON TABLE uni.program_courses TO uni_viewer;


--
-- Name: TABLE programs; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.programs TO uni_manager;
GRANT SELECT ON TABLE uni.programs TO uni_operator;
GRANT SELECT ON TABLE uni.programs TO uni_viewer;


--
-- Name: TABLE rooms; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.rooms TO uni_manager;
GRANT SELECT ON TABLE uni.rooms TO uni_operator;
GRANT SELECT ON TABLE uni.rooms TO uni_viewer;


--
-- Name: TABLE schedule; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE uni.schedule TO uni_manager;
GRANT SELECT ON TABLE uni.schedule TO uni_operator;
GRANT SELECT ON TABLE uni.schedule TO uni_viewer;


--
-- Name: TABLE sections; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.sections TO uni_manager;
GRANT SELECT ON TABLE uni.sections TO uni_operator;
GRANT SELECT ON TABLE uni.sections TO uni_viewer;


--
-- Name: TABLE student_groups; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.student_groups TO uni_manager;
GRANT SELECT ON TABLE uni.student_groups TO uni_operator;


--
-- Name: TABLE student_profiles; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.student_profiles TO uni_manager;
GRANT SELECT,INSERT ON TABLE uni.student_profiles TO uni_operator;


--
-- Name: COLUMN student_profiles.phone; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT UPDATE(phone) ON TABLE uni.student_profiles TO uni_operator;


--
-- Name: COLUMN student_profiles.city; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT UPDATE(city) ON TABLE uni.student_profiles TO uni_operator;


--
-- Name: COLUMN student_profiles.address; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT UPDATE(address) ON TABLE uni.student_profiles TO uni_operator;


--
-- Name: TABLE students; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.students TO uni_manager;
GRANT SELECT,INSERT ON TABLE uni.students TO uni_operator;


--
-- Name: TABLE terms; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.terms TO uni_manager;
GRANT SELECT ON TABLE uni.terms TO uni_operator;
GRANT SELECT ON TABLE uni.terms TO uni_viewer;


--
-- Name: TABLE tuition_accounts; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.tuition_accounts TO uni_manager;
GRANT SELECT ON TABLE uni.tuition_accounts TO uni_operator;


--
-- Name: TABLE v_department_statistics; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.v_department_statistics TO uni_manager;
GRANT SELECT ON TABLE uni.v_department_statistics TO uni_operator;
GRANT SELECT ON TABLE uni.v_department_statistics TO uni_viewer;


--
-- Name: TABLE v_section_info; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.v_section_info TO uni_manager;
GRANT SELECT ON TABLE uni.v_section_info TO uni_operator;
GRANT SELECT ON TABLE uni.v_section_info TO uni_viewer;


--
-- Name: TABLE v_student_directory; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.v_student_directory TO uni_manager;
GRANT SELECT ON TABLE uni.v_student_directory TO uni_operator;
GRANT SELECT ON TABLE uni.v_student_directory TO uni_viewer;


--
-- Name: TABLE v_term_activity; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.v_term_activity TO uni_manager;
GRANT SELECT ON TABLE uni.v_term_activity TO uni_operator;
GRANT SELECT ON TABLE uni.v_term_activity TO uni_viewer;


--
-- Name: TABLE v_tuition_report; Type: ACL; Schema: uni; Owner: uni_admin
--

GRANT SELECT,INSERT,UPDATE ON TABLE uni.v_tuition_report TO uni_manager;
GRANT SELECT ON TABLE uni.v_tuition_report TO uni_operator;


--
-- PostgreSQL database dump complete
--

\unrestrict IpFTiw5CcHOcVR6NIGEyIjwJDjRD8R6yjdib2tYAEquVDhctCjcdwTB9bRI3G4h

