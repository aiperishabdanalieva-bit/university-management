-- 02. Tables, keys and constraints
-- Run in the database "university". The script can be run again:
-- it removes only the schemas of this project and creates them anew.

DROP SCHEMA IF EXISTS uni CASCADE;
CREATE SCHEMA uni;
SET search_path = uni, public;

-- 1. Faculties
CREATE TABLE faculties (
    faculty_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL UNIQUE,
    dean_name   text NOT NULL
);

-- 2. Departments (1:M from faculties)
CREATE TABLE departments (
    department_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    faculty_id    integer NOT NULL REFERENCES faculties ON DELETE RESTRICT,
    name          text NOT NULL UNIQUE,
    phone         text
);

-- 3. Instructors. supervisor_id is a link to the same table (hierarchy)
CREATE TABLE instructors (
    instructor_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    department_id integer NOT NULL REFERENCES departments ON DELETE RESTRICT,
    supervisor_id integer REFERENCES instructors ON DELETE SET NULL,
    full_name     text NOT NULL,
    email         text NOT NULL UNIQUE,
    position      text NOT NULL DEFAULT 'Lecturer'
                  CHECK (position IN ('Professor', 'Associate Professor', 'Senior Lecturer', 'Lecturer')),
    salary        numeric(10,2) NOT NULL CHECK (salary > 0),
    hired_on      date NOT NULL,
    CHECK (supervisor_id <> instructor_id)
);

-- 4. Study programs
CREATE TABLE programs (
    program_id       integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    department_id    integer NOT NULL REFERENCES departments ON DELETE RESTRICT,
    name             text NOT NULL,
    degree           text NOT NULL DEFAULT 'Bachelor' CHECK (degree IN ('Bachelor', 'Master')),
    price_per_credit numeric(10,2) NOT NULL CHECK (price_per_credit > 0),
    UNIQUE (name, degree)
);

-- 5. Student groups. The group stays if the curator leaves (SET NULL)
CREATE TABLE student_groups (
    group_id    integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    program_id  integer NOT NULL REFERENCES programs ON DELETE RESTRICT,
    curator_id  integer REFERENCES instructors ON DELETE SET NULL,
    name        text NOT NULL UNIQUE,
    start_year  integer NOT NULL CHECK (start_year BETWEEN 2000 AND 2100)
);

-- 6. Students
CREATE TABLE students (
    student_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    group_id    integer NOT NULL REFERENCES student_groups ON DELETE RESTRICT,
    full_name   text NOT NULL,
    email       text NOT NULL UNIQUE,
    status      text NOT NULL DEFAULT 'active'
                CHECK (status IN ('active', 'academic leave', 'expelled', 'graduated')),
    funding     text NOT NULL DEFAULT 'contract' CHECK (funding IN ('contract', 'budget')),
    admitted_on date NOT NULL
);

-- 7. Personal data, 1:1 with students (the primary key is also the foreign key)
CREATE TABLE student_profiles (
    student_id bigint PRIMARY KEY REFERENCES students ON DELETE CASCADE,
    birth_date date NOT NULL,
    phone      text NOT NULL,
    city       text NOT NULL,
    address    text
);

-- 8. Courses (the catalog)
CREATE TABLE courses (
    course_id     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    department_id integer NOT NULL REFERENCES departments ON DELETE RESTRICT,
    code          text NOT NULL UNIQUE,
    title         text NOT NULL,
    credits       integer NOT NULL CHECK (credits BETWEEN 1 AND 10)
);

-- 9. Prerequisites, M:N between courses and courses
CREATE TABLE prerequisites (
    course_id          integer REFERENCES courses ON DELETE CASCADE,
    required_course_id integer REFERENCES courses ON DELETE RESTRICT,
    PRIMARY KEY (course_id, required_course_id),
    CHECK (course_id <> required_course_id)
);

-- 10. Curriculum, M:N between programs and courses
CREATE TABLE program_courses (
    program_id  integer REFERENCES programs ON DELETE CASCADE,
    course_id   integer REFERENCES courses ON DELETE RESTRICT,
    semester_no integer NOT NULL CHECK (semester_no BETWEEN 1 AND 8),
    is_required boolean NOT NULL DEFAULT true,
    PRIMARY KEY (program_id, course_id)
);

-- 11. Terms
CREATE TABLE terms (
    term_id   integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name      text NOT NULL UNIQUE,
    starts_on date NOT NULL,
    ends_on   date NOT NULL,
    CHECK (ends_on > starts_on)
);

-- 12. Rooms
CREATE TABLE rooms (
    room_id   integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    building  text NOT NULL,
    room_no   text NOT NULL,
    seats     integer NOT NULL CHECK (seats > 0),
    room_type text NOT NULL DEFAULT 'lecture' CHECK (room_type IN ('lecture', 'laboratory', 'seminar')),
    UNIQUE (building, room_no)
);

-- 13. Sections: a course given in one term by one instructor
CREATE TABLE sections (
    section_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    course_id     integer NOT NULL REFERENCES courses ON DELETE RESTRICT,
    term_id       integer NOT NULL REFERENCES terms ON DELETE RESTRICT,
    instructor_id integer NOT NULL REFERENCES instructors ON DELETE RESTRICT,
    section_no    integer NOT NULL CHECK (section_no > 0),
    capacity      integer NOT NULL CHECK (capacity > 0),
    status        text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
    UNIQUE (course_id, term_id, section_no)
);

-- 14. Schedule of the sections
CREATE TABLE schedule (
    schedule_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    section_id  bigint NOT NULL REFERENCES sections ON DELETE CASCADE,
    room_id     integer NOT NULL REFERENCES rooms ON DELETE RESTRICT,
    weekday     integer NOT NULL CHECK (weekday BETWEEN 1 AND 6),
    pair_no     integer NOT NULL CHECK (pair_no BETWEEN 1 AND 6),
    UNIQUE (section_id, weekday, pair_no)
);

-- 15. Enrollments, M:N between students and sections. The main operational table
CREATE TABLE enrollments (
    student_id  bigint REFERENCES students ON DELETE RESTRICT,
    section_id  bigint REFERENCES sections ON DELETE RESTRICT,
    enrolled_at timestamptz NOT NULL DEFAULT now(),
    grade       numeric(5,2) CHECK (grade BETWEEN 0 AND 100),
    PRIMARY KEY (student_id, section_id)
);

-- 16. Attendance. It has no meaning without the enrollment (CASCADE)
CREATE TABLE attendance (
    student_id bigint,
    section_id bigint,
    class_date date,
    mark       text NOT NULL DEFAULT 'present' CHECK (mark IN ('present', 'absent', 'late')),
    PRIMARY KEY (student_id, section_id, class_date),
    FOREIGN KEY (student_id, section_id) REFERENCES enrollments ON DELETE CASCADE
);

-- 17. Tuition account of a student for a term
CREATE TABLE tuition_accounts (
    student_id bigint REFERENCES students ON DELETE RESTRICT,
    term_id    integer REFERENCES terms ON DELETE RESTRICT,
    charged    numeric(12,2) NOT NULL DEFAULT 0 CHECK (charged >= 0),
    paid       numeric(12,2) NOT NULL DEFAULT 0 CHECK (paid >= 0),
    PRIMARY KEY (student_id, term_id)
);

-- 18. Payments
CREATE TABLE payments (
    payment_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_id bigint NOT NULL,
    term_id    integer NOT NULL,
    amount     numeric(12,2) NOT NULL,
    paid_on    date NOT NULL DEFAULT CURRENT_DATE,
    pay_method text NOT NULL,
    FOREIGN KEY (student_id, term_id) REFERENCES tuition_accounts ON DELETE RESTRICT
);

-- 19. Summary by department and term, filled by a procedure
CREATE TABLE department_summary (
    department_id  integer REFERENCES departments ON DELETE CASCADE,
    term_id        integer REFERENCES terms ON DELETE CASCADE,
    sections_count integer NOT NULL,
    enrolled_count integer NOT NULL,
    average_grade  numeric(5,2),
    updated_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (department_id, term_id)
);

-- 20. Audit log. It has no foreign keys: the record must stay after the row is deleted
CREATE TABLE audit_log (
    operation_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name     text NOT NULL,
    operation_type text NOT NULL CHECK (operation_type IN ('INSERT', 'UPDATE', 'DELETE')),
    old_values     jsonb,
    new_values     jsonb,
    changed_by     text NOT NULL,
    changed_at     timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- ---------------------------------------------------------------
-- ALTER TABLE operations
-- ---------------------------------------------------------------
-- 1. add a column
ALTER TABLE courses ADD COLUMN description text;
-- 2. add a foreign key. Departments and instructors refer to each other,
--    so this key can be created only after both tables exist
ALTER TABLE departments ADD COLUMN head_id integer;
ALTER TABLE departments ADD CONSTRAINT departments_head_fk
    FOREIGN KEY (head_id) REFERENCES instructors ON DELETE SET NULL;
-- 3. add CHECK constraints
ALTER TABLE payments ADD CONSTRAINT payments_amount_positive CHECK (amount > 0);
ALTER TABLE payments ADD CONSTRAINT payments_method_check CHECK (pay_method IN ('card', 'bank', 'cash'));
-- 4. set a default value
ALTER TABLE payments ALTER COLUMN pay_method SET DEFAULT 'card';
-- 5. rename a column
ALTER TABLE rooms RENAME COLUMN seats TO seat_count;
-- 6. change a data type
ALTER TABLE departments ALTER COLUMN phone TYPE varchar(20);
-- 7. add a UNIQUE constraint: one person can be the head of only one department
ALTER TABLE departments ADD CONSTRAINT departments_head_unique UNIQUE (head_id);

-- The schema is found without a prefix in every new connection
ALTER DATABASE university SET search_path = uni, public;

SELECT table_name,
       (SELECT count(*) FROM information_schema.columns c
        WHERE c.table_schema = t.table_schema AND c.table_name = t.table_name) AS columns
FROM information_schema.tables t
WHERE table_schema = 'uni' AND table_type = 'BASE TABLE'
ORDER BY table_name;
