-- VERIFICATION SCRIPT FOR SSC ASSIGNMENT V2

-- 1. Setup Test SSC Users
-- Note: These IDs are for testing. In reality, they must exist in auth.users too if using RLS.
-- We'll assume we can insert directly for this verification if RLS is bypassed or we are in SQL editor.

INSERT INTO admin_users (id, full_name, role, email, department, is_online)
VALUES 
    ('00000000-0000-0000-0000-000000000001', 'Test SSC A', 'ssc', 'ssc_a@test.com', 'Academics', TRUE),
    ('00000000-0000-0000-0000-000000000002', 'Test SSC B', 'ssc', 'ssc_b@test.com', 'Facilities', TRUE),
    ('00000000-0000-0000-0000-000000000003', 'Test SSC C', 'ssc', 'ssc_c@test.com', 'Academics', TRUE),
    ('00000000-0000-0000-0000-000000000004', 'Test SSC D', 'ssc', 'ssc_d@test.com', 'Sports', TRUE)
ON CONFLICT (id) DO UPDATE SET is_online = TRUE, current_concerns_count = 0;

-- 2. Test Normal Priority (Rotation)
INSERT INTO concerns (concern_number, student_name, category, subject, description, department, priority)
VALUES ('TEST-001', 'Student One', 'Academic Issue', 'Math Exam Error', 'Error in grading', 'Academics', FALSE);

-- Check assignment
SELECT c.concern_number, a.full_name, a.department, ca.assigned_at
FROM concerns c
JOIN concern_assignments ca ON c.id = ca.concern_id
JOIN admin_users a ON ca.admin_id = a.id
WHERE c.concern_number = 'TEST-001';

-- 3. Test High Priority (Best Performers Fallback)
-- Since no history exists, it should fallback to rotation
INSERT INTO concerns (concern_number, student_name, category, subject, description, department, priority)
VALUES ('TEST-HIGH-001', 'Student Two', 'Security', 'Lost Phone', 'Lost near library', 'Facilities', TRUE);

-- Check assignment
SELECT c.concern_number, a.full_name, ph.status
FROM concerns c
JOIN active_partnerships ph ON c.id = ph.concern_id
JOIN admin_users a ON (ph.ssc1_id = a.id OR ph.ssc2_id = a.id)
WHERE c.concern_number = 'TEST-HIGH-001';

-- 4. Test Resolution Logic
UPDATE concerns 
SET status = 'resolved', student_rating = 5, resolved_at = NOW() + INTERVAL '2 hours'
WHERE concern_number = 'TEST-001';

-- Check workload decrement and stats
SELECT full_name, current_concerns_count, total_resolved, avg_rating 
FROM admin_users 
WHERE id IN ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-000000000004');

-- Check partnership history
SELECT * FROM partnership_history;

-- 5. Final Check on Scoring Algorithm (Dry run for another normal concern)
-- Now that SSC A and SSC C have worked together recently (if they were paired), they should have a penalty.
INSERT INTO concerns (concern_number, student_name, category, subject, description, department, priority)
VALUES ('TEST-002', 'Student Three', 'Academics', 'Library Access', 'Cannot access library late', 'Facilities', FALSE);

-- Verify that a different pair is chosen if possible
SELECT c.concern_number, string_agg(a.full_name, ', ') as assigned_pair
FROM concerns c
JOIN concern_assignments ca ON c.id = ca.concern_id
JOIN admin_users a ON ca.admin_id = a.id
WHERE c.concern_number = 'TEST-002'
GROUP BY c.concern_number;
