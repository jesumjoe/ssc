-- SSC ASSIGNMENT SYSTEM V2 (GOLDEN SCRIPT)
-- This script contains the final, optimized version with all fixes included.
-- Running this will perform a clean install.

-- ==========================================
-- 1. CLEANUP (RESET OLD LOGIC)
-- ==========================================

-- Drop Triggers
DROP TRIGGER IF EXISTS trigger_auto_assign_ssc ON concerns;
DROP TRIGGER IF EXISTS trigger_auto_assign_ssc_v2 ON concerns;
DROP TRIGGER IF EXISTS trigger_auto_assign_admins ON concerns;
DROP TRIGGER IF EXISTS trigger_handle_ssc_unpairing ON concerns;
DROP TRIGGER IF EXISTS trigger_handle_resolution_v2 ON concerns;

-- Drop Functions
DROP FUNCTION IF EXISTS assign_ssc_concern_v2();
DROP FUNCTION IF EXISTS handle_concern_resolution_v2();
DROP FUNCTION IF EXISTS get_ssc_pair_score(UUID, UUID, TEXT, TEXT);
DROP FUNCTION IF EXISTS auto_assign_ssc_concern();
DROP FUNCTION IF EXISTS handle_ssc_unpairing();

-- Drop Tables (Note: Order matters for foreign keys)
DROP TABLE IF EXISTS active_partnerships;
DROP TABLE IF EXISTS partnership_history;

-- Clear old assignments to start fresh
TRUNCATE TABLE concern_assignments CASCADE;
UPDATE admin_users SET current_concerns_count = 0;
UPDATE concerns SET status = 'pending' WHERE status != 'resolved';

-- ==========================================
-- 2. SCHEMA SETUP
-- ==========================================

-- Ensure columns exist in admin_users
ALTER TABLE admin_users 
ADD COLUMN IF NOT EXISTS department TEXT,
ADD COLUMN IF NOT EXISTS total_resolved INTEGER DEFAULT 0,
ADD COLUMN IF NOT EXISTS avg_rating NUMERIC(3,2) DEFAULT 0.00,
ADD COLUMN IF NOT EXISTS last_assigned_at TIMESTAMP WITH TIME ZONE,
ADD COLUMN IF NOT EXISTS current_concerns_count INTEGER DEFAULT 0,
ADD COLUMN IF NOT EXISTS is_online BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS photo_url TEXT,
ADD COLUMN IF NOT EXISTS parent_id UUID REFERENCES admin_users(id); -- Hierarchical linking (SSC -> USC -> Faculty)

-- Ensure columns exist in concerns
ALTER TABLE concerns
ADD COLUMN IF NOT EXISTS priority BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS student_rating INTEGER CHECK (student_rating >= 1 AND student_rating <= 5),
ADD COLUMN IF NOT EXISTS resolution_notes TEXT,
ADD COLUMN IF NOT EXISTS resolved_at TIMESTAMP WITH TIME ZONE,
ADD COLUMN IF NOT EXISTS is_flagship BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS is_open_forum BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS faculty_response TEXT,
ADD COLUMN IF NOT EXISTS final_response TEXT;

-- Table for tracking cumulative partnership stats
CREATE TABLE partnership_history (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    ssc1_id UUID NOT NULL REFERENCES admin_users(id) ON DELETE CASCADE,
    ssc2_id UUID NOT NULL REFERENCES admin_users(id) ON DELETE CASCADE,
    total_concerns_handled INTEGER DEFAULT 0,
    avg_resolution_time_hours NUMERIC DEFAULT 0,
    avg_student_rating NUMERIC(3,2) DEFAULT 0.00,
    fastest_resolution_hours NUMERIC,
    slowest_resolution_hours NUMERIC,
    last_partnered_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    concern_records JSONB DEFAULT '[]'::jsonb,
    UNIQUE(ssc1_id, ssc2_id),
    CHECK (ssc1_id < ssc2_id) -- Ensure deterministic ID ordering
);

CREATE TABLE active_partnerships (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    concern_id UUID NOT NULL REFERENCES concerns(id) ON DELETE CASCADE,
    ssc1_id UUID NOT NULL REFERENCES admin_users(id) ON DELETE CASCADE,
    ssc2_id UUID NOT NULL REFERENCES admin_users(id) ON DELETE CASCADE,
    assigned_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    status TEXT DEFAULT 'active' CHECK (status IN ('active', 'resolved', 'escalated')),
    UNIQUE(concern_id),
    CHECK (ssc1_id < ssc2_id) -- Ensure deterministic ID ordering
);

-- ==========================================
-- 2.5 RLS POLICIES FOR NEW TABLES
-- ==========================================

ALTER TABLE partnership_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE active_partnerships ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Admins can read partnership_history" ON partnership_history FOR SELECT TO authenticated USING (TRUE);
CREATE POLICY "Admins can read active_partnerships" ON active_partnerships FOR SELECT TO authenticated USING (TRUE);

-- ==========================================
-- 3. OPTIMIZED ASSIGNMENT LOGIC
-- ==========================================

CREATE OR REPLACE FUNCTION assign_ssc_concern_v2()
RETURNS TRIGGER AS $$
DECLARE
    target_ssc1 UUID;
    target_ssc2 UUID;
    found_pair BOOLEAN := FALSE;
    best_score INTEGER := -999999;
    current_score INTEGER;
    rec_s1 RECORD;
    rec_s2 RECORD;
    rec_hist RECORD;
    days_since INTEGER;
BEGIN
    -- Only auto-assign if it's currently pending
    IF NEW.status != 'pending' THEN
        RETURN NEW;
    END IF;

    -- MODE 2: Best Performers (High Priority)
    IF NEW.priority = TRUE THEN
        SELECT ph.ssc1_id, ph.ssc2_id INTO target_ssc1, target_ssc2
        FROM partnership_history ph
        JOIN admin_users a1 ON ph.ssc1_id = a1.id
        JOIN admin_users a2 ON ph.ssc2_id = a2.id
        WHERE a1.current_concerns_count < 2 AND a2.current_concerns_count < 2
        ORDER BY ph.avg_student_rating DESC, ph.avg_resolution_time_hours ASC
        LIMIT 1;
        
        IF target_ssc1 IS NOT NULL THEN
            found_pair := TRUE;
        END IF;
    END IF;

    -- MODE 1: Rotation (Normal Priority fallback)
    IF found_pair = FALSE THEN
        -- Create temp tables for high performance
        CREATE TEMP TABLE IF NOT EXISTS candidate_sscs ON COMMIT DROP AS
        SELECT * FROM admin_users WHERE role = 'ssc' AND current_concerns_count < 2;

        CREATE TEMP TABLE IF NOT EXISTS candidate_history ON COMMIT DROP AS
        SELECT * FROM partnership_history
        WHERE ssc1_id IN (SELECT id FROM candidate_sscs)
        AND ssc2_id IN (SELECT id FROM candidate_sscs);

        FOR rec_s1 IN SELECT * FROM candidate_sscs LOOP
            FOR rec_s2 IN SELECT * FROM candidate_sscs WHERE id > rec_s1.id LOOP
                current_score := 0;
                
                -- Scoring SSC 1
                IF rec_s1.department = NEW.department THEN current_score := current_score + 50; END IF;
                current_score := current_score + (rec_s1.avg_rating * 10)::INTEGER;
                current_score := current_score - (rec_s1.current_concerns_count * 20);
                IF rec_s1.is_online THEN current_score := current_score + 30; END IF;

                -- Scoring SSC 2
                IF rec_s2.department = NEW.department THEN current_score := current_score + 50; END IF;
                current_score := current_score + (rec_s2.avg_rating * 10)::INTEGER;
                current_score := current_score - (rec_s2.current_concerns_count * 20);
                IF rec_s2.is_online THEN current_score := current_score + 30; END IF;

                -- Pair Bonuses
                IF rec_s1.department != rec_s2.department THEN current_score := current_score + 30; END IF;

                -- History Checks
                SELECT * INTO rec_hist FROM candidate_history 
                WHERE ssc1_id = rec_s1.id AND ssc2_id = rec_s2.id;

                IF rec_hist IS NULL THEN
                    current_score := current_score + 40;
                ELSE
                    days_since := EXTRACT(DAY FROM (NOW() - rec_hist.last_partnered_at))::INTEGER;
                    IF days_since < 7 THEN current_score := current_score - 100;
                    ELSIF days_since < 30 THEN current_score := current_score - 50;
                    ELSIF days_since < 90 THEN current_score := current_score - 20;
                    END IF;
                    current_score := current_score - (rec_hist.total_concerns_handled * 20);
                END IF;

                IF current_score > best_score THEN
                    best_score := current_score;
                    target_ssc1 := rec_s1.id;
                    target_ssc2 := rec_s2.id;
                    found_pair := TRUE;
                END IF;
            END LOOP;
        END LOOP;
    END IF;

    -- Apply Assignments
    IF found_pair THEN
        -- Link SSCs
        INSERT INTO concern_assignments (concern_id, admin_id) VALUES (NEW.id, target_ssc1);
        INSERT INTO concern_assignments (concern_id, admin_id) VALUES (NEW.id, target_ssc2);
        
        -- Track partnership
        INSERT INTO active_partnerships (concern_id, ssc1_id, ssc2_id) 
        VALUES (NEW.id, LEAST(target_ssc1, target_ssc2), GREATEST(target_ssc1, target_ssc2));
        
        -- Increment workloads
        UPDATE admin_users SET 
            current_concerns_count = current_concerns_count + 1,
            last_assigned_at = NOW()
        WHERE id IN (target_ssc1, target_ssc2);
        
        -- Change status to indicate assignment done
        UPDATE concerns SET status = 'reviewing' WHERE id = NEW.id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- ==========================================
-- 4. RESOLUTION LOGIC
-- ==========================================

CREATE OR REPLACE FUNCTION handle_concern_resolution_v2()
RETURNS TRIGGER AS $$
DECLARE
    res_time_hours NUMERIC;
    p_ssc1 UUID;
    p_ssc2 UUID;
BEGIN
    IF NEW.status = 'resolved' AND OLD.status != 'resolved' THEN
        res_time_hours := EXTRACT(EPOCH FROM (NEW.resolved_at - NEW.created_at)) / 3600;
        
        SELECT ssc1_id, ssc2_id INTO p_ssc1, p_ssc2
        FROM active_partnerships
        WHERE concern_id = NEW.id;
        
        IF p_ssc1 IS NOT NULL AND p_ssc2 IS NOT NULL THEN
            -- Update Individual Stats
            UPDATE admin_users SET 
                current_concerns_count = GREATEST(0, current_concerns_count - 1),
                total_resolved = total_resolved + 1,
                avg_rating = (avg_rating * total_resolved + NEW.student_rating) / (total_resolved + 1)
            WHERE id IN (p_ssc1, p_ssc2);
            
            -- Update Partnership History
            INSERT INTO partnership_history (ssc1_id, ssc2_id, total_concerns_handled, avg_resolution_time_hours, avg_student_rating, last_partnered_at, concern_records)
            VALUES (
                LEAST(p_ssc1, p_ssc2), 
                GREATEST(p_ssc1, p_ssc2), 
                1, 
                res_time_hours, 
                NEW.student_rating, 
                NOW(),
                jsonb_build_array(jsonb_build_object('id', NEW.id, 'rating', NEW.student_rating, 'time', res_time_hours))
            )
            ON CONFLICT (ssc1_id, ssc2_id) DO UPDATE SET
                avg_resolution_time_hours = (partnership_history.avg_resolution_time_hours * partnership_history.total_concerns_handled + res_time_hours) / (partnership_history.total_concerns_handled + 1),
                avg_student_rating = (partnership_history.avg_student_rating * partnership_history.total_concerns_handled + NEW.student_rating::NUMERIC) / (partnership_history.total_concerns_handled + 1),
                total_concerns_handled = partnership_history.total_concerns_handled + 1,
                last_partnered_at = NOW(),
                fastest_resolution_hours = LEAST(COALESCE(partnership_history.fastest_resolution_hours, res_time_hours), res_time_hours),
                slowest_resolution_hours = GREATEST(COALESCE(partnership_history.slowest_resolution_hours, res_time_hours), res_time_hours),
                concern_records = partnership_history.concern_records || jsonb_build_object('id', NEW.id, 'rating', NEW.student_rating, 'time', res_time_hours);
                
            -- Update partnership status
            UPDATE active_partnerships SET status = 'resolved' WHERE concern_id = NEW.id;
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- ==========================================
-- 5. FINAL TRIGGERS
-- ==========================================

DROP TRIGGER IF EXISTS trigger_auto_assign_ssc_v2 ON concerns;
CREATE TRIGGER trigger_auto_assign_ssc_v2
    AFTER INSERT ON concerns
    FOR EACH ROW EXECUTE FUNCTION assign_ssc_concern_v2();

DROP TRIGGER IF EXISTS trigger_handle_resolution_v2 ON concerns;
CREATE TRIGGER trigger_handle_resolution_v2
    AFTER UPDATE ON concerns
    FOR EACH ROW EXECUTE FUNCTION handle_concern_resolution_v2();

-- ==========================================
-- 6. UTILITY: FIX WORKLOAD & HIERARCHY
-- ==========================================

-- Function to perfectly sync workloads with reality
CREATE OR REPLACE FUNCTION fix_ssc_workloads()
RETURNS VOID AS $$
BEGIN
    -- Reset all counts to 0 first
    UPDATE admin_users SET current_concerns_count = 0;
    
    -- Recalculate based on active partnerships
    UPDATE admin_users
    SET current_concerns_count = sub.cnt
    FROM (
        SELECT ssc_id, count(*) as cnt 
        FROM (
            SELECT ssc1_id as ssc_id FROM active_partnerships WHERE status = 'active'
            UNION ALL
            SELECT ssc2_id as ssc_id FROM active_partnerships WHERE status = 'active'
        ) t
        GROUP BY ssc_id
    ) sub
    WHERE admin_users.id = sub.ssc_id;
END;
$$ LANGUAGE plpgsql;

-- auto-fix once upon script run
SELECT fix_ssc_workloads();

-- SNIPPET: Link all SSCs to a USC if they aren't linked
-- Run this if you want all SSCs to show up in the USC dashboard
-- UPDATE admin_users SET parent_id = (SELECT id FROM admin_users WHERE role = 'usc' LIMIT 1)
-- WHERE role = 'ssc' AND parent_id IS NULL;
