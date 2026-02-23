-- ==========================================
-- 🛠️ DATABASE FIX: REMOVE DUPLICATE ADMINS
-- ==========================================
-- This script identifies and removes duplicate records in the admin_users table.
-- Duplicates usually happen when an email exists with an old/dummy ID 
-- and a new record is created or updated with the real Auth ID.

-- 1. IDENTIFY DUPLICATES (Run this first to see what will be deleted)
-- SELECT email, count(*) 
-- FROM admin_users 
-- GROUP BY email 
-- HAVING count(*) > 1;

-- 2. CLEANUP SCRIPT
DO $$
DECLARE
    v_record RECORD;
BEGIN
    -- We want to keep the record that matches the actual auth.users ID if it exists.
    -- For any email that has multiple entries, we delete the one that IS NOT in auth.users.
    
    FOR v_record IN 
        SELECT email FROM admin_users GROUP BY email HAVING count(*) > 1
    LOOP
        -- Delete records for this email that DON'T exist in auth.users
        DELETE FROM public.admin_users 
        WHERE email = v_record.email 
        AND id NOT IN (SELECT id FROM auth.users);
        
        -- If we still have duplicates (multiple auth users for same email - rare),
        -- keep only the most recently created one.
        DELETE FROM public.admin_users
        WHERE email = v_record.email
        AND id NOT IN (
            SELECT id FROM public.admin_users 
            WHERE email = v_record.email 
            ORDER BY created_at DESC 
            LIMIT 1
        );
    END LOOP;
END $$;

-- 3. ENFORCE UNIQUENESS
-- Add a unique constraint to email so this NEVER happens again.
ALTER TABLE public.admin_users DROP CONSTRAINT IF EXISTS admin_users_email_key;
ALTER TABLE public.admin_users ADD CONSTRAINT admin_users_email_key UNIQUE (email);

-- 4. VERIFY
SELECT 'Cleanup Complete! Unique constraint added to email.' as status;
SELECT * FROM admin_users ORDER BY email;
