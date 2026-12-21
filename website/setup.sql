-- Accounts and rights of the portal. The site runs this file at the first start.
-- The tables of the project (schema uni) are not changed.
DO $$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['uni_student', 'uni_instructor', 'uni_portal'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r);
        END IF;
    END LOOP;
END $$;

-- The site connects as uni_portal. By itself it sees only the accounts,
-- for every request it takes the role of the person who is logged in.
ALTER ROLE uni_portal LOGIN NOINHERIT;
GRANT CONNECT ON DATABASE university TO uni_portal;
GRANT uni_student, uni_instructor, uni_manager TO uni_portal;

CREATE SCHEMA IF NOT EXISTS portal;
CREATE TABLE IF NOT EXISTS portal.accounts (
    account_id    integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    username      text NOT NULL UNIQUE,
    password_hash text NOT NULL,                       -- salt and scrypt hash, not the password
    role          text NOT NULL CHECK (role IN ('student', 'instructor', 'administrator')),
    student_id    bigint UNIQUE,
    instructor_id integer UNIQUE,
    CHECK ((role = 'student') = (student_id IS NOT NULL)),
    CHECK ((role = 'instructor') = (instructor_id IS NOT NULL))
);

-- the keys are created again, because they disappear if the schema uni is created again
DELETE FROM portal.accounts a
WHERE (a.student_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM uni.students s WHERE s.student_id = a.student_id))
   OR (a.instructor_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM uni.instructors i WHERE i.instructor_id = a.instructor_id));
ALTER TABLE portal.accounts DROP CONSTRAINT IF EXISTS accounts_student_fk, DROP CONSTRAINT IF EXISTS accounts_instructor_fk;
ALTER TABLE portal.accounts
    ADD CONSTRAINT accounts_student_fk FOREIGN KEY (student_id) REFERENCES uni.students ON DELETE CASCADE,
    ADD CONSTRAINT accounts_instructor_fk FOREIGN KEY (instructor_id) REFERENCES uni.instructors ON DELETE CASCADE;

REVOKE ALL ON SCHEMA portal FROM PUBLIC;
GRANT USAGE ON SCHEMA portal TO uni_portal;
GRANT SELECT, INSERT, UPDATE (password_hash) ON portal.accounts TO uni_portal;

-- Student: only reads. Enrollment is possible only with the procedure
GRANT USAGE ON SCHEMA uni TO uni_student, uni_instructor;
GRANT SELECT ON uni.faculties, uni.departments, uni.programs, uni.student_groups, uni.courses, uni.prerequisites, uni.terms,
                uni.rooms, uni.sections, uni.schedule, uni.v_section_info, uni.students, uni.enrollments, uni.attendance
      TO uni_student, uni_instructor;
GRANT SELECT (instructor_id, department_id, full_name, email, position) ON uni.instructors TO uni_student, uni_instructor;
GRANT SELECT ON uni.student_profiles, uni.tuition_accounts, uni.payments TO uni_student;
GRANT EXECUTE ON FUNCTION uni.fn_enrollment_problem(bigint, bigint), uni.fn_student_average(bigint, integer) TO uni_student;
GRANT EXECUTE ON PROCEDURE uni.sp_enroll_student(bigint, bigint, numeric, text) TO uni_student;

-- Instructor: also saves grades and attendance, cannot see payments and personal data
GRANT UPDATE (grade) ON uni.enrollments TO uni_instructor;
GRANT INSERT, UPDATE (mark) ON uni.attendance TO uni_instructor;
