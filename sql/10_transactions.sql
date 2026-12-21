-- 10. Transactions
-- The scenarios are run step by step. Every block between the lines is selected and run separately.
SET search_path = uni, public;

-- ------------------------------------------------------------------
-- Scenario 1. Several related operations and COMMIT
-- A new student is admitted: the student, the profile and two enrollments appear together
-- ------------------------------------------------------------------
BEGIN;
INSERT INTO students (group_id, full_name, email, admitted_on)
VALUES (21, 'Ermek Asanov', 'ermek.asanov@student.example.edu', '2026-08-25');
INSERT INTO student_profiles (student_id, birth_date, phone, city)
SELECT student_id, '2008-03-14', '+996 555 700700', 'Naryn'
FROM students WHERE email = 'ermek.asanov@student.example.edu';
INSERT INTO tuition_accounts (student_id, term_id)
SELECT student_id, 6 FROM students WHERE email = 'ermek.asanov@student.example.edu';
INSERT INTO payments (student_id, term_id, amount, pay_method)
SELECT student_id, 6, 5000, 'bank' FROM students WHERE email = 'ermek.asanov@student.example.edu';
COMMIT;

SELECT st.student_id, st.full_name, sp.city, a.term_id, a.paid
FROM students st
JOIN student_profiles sp ON sp.student_id = st.student_id
JOIN tuition_accounts a ON a.student_id = st.student_id
WHERE st.email = 'ermek.asanov@student.example.edu';

-- ------------------------------------------------------------------
-- Scenario 2. An error and ROLLBACK
-- Two payments are entered together, but the second amount is wrong
-- ------------------------------------------------------------------
-- step 1: the balance before
SELECT * FROM tuition_accounts WHERE student_id = 1 AND term_id = 5;
-- step 2: the first INSERT is correct, the second one breaks the CHECK constraint
BEGIN;
INSERT INTO payments (student_id, term_id, amount) VALUES (1, 5, 2500);
INSERT INTO payments (student_id, term_id, amount) VALUES (1, 5, -2500);
-- step 3: the transaction is cancelled
ROLLBACK;
-- step 4: the balance did not change
SELECT * FROM tuition_accounts WHERE student_id = 1 AND term_id = 5;

-- ------------------------------------------------------------------
-- Scenario 3. SAVEPOINT and ROLLBACK TO SAVEPOINT
-- ------------------------------------------------------------------
BEGIN;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('New', '101', 50);
SAVEPOINT after_first;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('New', '102', 5000);  -- a mistake in the number
ROLLBACK TO SAVEPOINT after_first;
INSERT INTO rooms (building, room_no, seat_count) VALUES ('New', '103', 40);
COMMIT;

SELECT room_id, building, room_no, seat_count FROM rooms WHERE building = 'New' ORDER BY room_no;

-- ------------------------------------------------------------------
-- Scenario 4. Two connections and one free seat
-- Section 181 has capacity 1. Open two Query Tool tabs, A and B
-- ------------------------------------------------------------------
-- A, step 1
BEGIN;
CALL sp_enroll_student(6, 181);
-- B, step 2: this command waits, because A has locked the section
CALL sp_enroll_student(9, 181);
-- A, step 3: after COMMIT the command in B continues and gets the error "The section is full"
COMMIT;
-- A, step 4: only one student is enrolled
SELECT section_id, capacity, enrolled, free_seats FROM v_section_info WHERE section_id = 181;

-- ------------------------------------------------------------------
-- Isolation levels. A reads twice, B adds a payment between the two reads
-- ------------------------------------------------------------------
-- READ COMMITTED: the second read shows the new payment
-- A, step 1
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT COUNT(*) AS payments, SUM(amount) AS total FROM payments WHERE term_id = 6;
-- B, step 2
INSERT INTO payments (student_id, term_id, amount) VALUES (5, 6, 1000);
-- A, step 3
SELECT COUNT(*) AS payments, SUM(amount) AS total FROM payments WHERE term_id = 6;
-- A, step 4
COMMIT;

-- REPEATABLE READ: the second read shows the same data as the first one
-- A, step 1
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT COUNT(*) AS payments, SUM(amount) AS total FROM payments WHERE term_id = 6;
-- B, step 2
INSERT INTO payments (student_id, term_id, amount) VALUES (5, 6, 1000);
-- A, step 3
SELECT COUNT(*) AS payments, SUM(amount) AS total FROM payments WHERE term_id = 6;
-- A, step 4
COMMIT;

-- SERIALIZABLE: at least one of the reserve sections 184 and 185 must stay open.
-- Both sessions see two open sections and each of them closes one.
-- A, step 1
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT COUNT(*) AS open_sections FROM sections WHERE section_id IN (184, 185) AND status = 'open';
-- B, step 2
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT COUNT(*) AS open_sections FROM sections WHERE section_id IN (184, 185) AND status = 'open';
-- A, step 3
UPDATE sections SET status = 'closed' WHERE section_id = 184;
COMMIT;
-- B, step 4: PostgreSQL finds the conflict, error 40001. The transaction must be repeated
UPDATE sections SET status = 'closed' WHERE section_id = 185;
COMMIT;
-- B, step 5
ROLLBACK;
SELECT section_id, status FROM sections WHERE section_id IN (184, 185) ORDER BY section_id;
