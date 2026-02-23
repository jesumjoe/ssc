-- SSC Assignment System V2: Dual-Mode Rotation & Best Performers
-- This script updates the schema and implements the sophisticated assignment logic.

-- 1. SCHEMA UPDATES

-- Update admin_users with performance and rotation tracking
ALTER TABLE admin_users 
ADD COLUMN IF NOT EXISTS department TEXT,
ADD COLUMN IF NOT EXISTS total_resolved INTEGER DEFAULT 0,
ADD COLUMN IF NOT EXISTS avg_rating NUMERIC(3,2) DEFAULT 0.00,
ADD COLUMN IF NOT EXISTS last_assigned_at TIMESTAMP WITH TIME ZONE,
ADD COLUMN IF NOT EXISTS current_concerns_count INTEGER DEFAULT 0,
ADD COLUMN IF NOT EXISTS is_online BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS photo_url TEXT;

-- Update concerns with priority and resolution tracking
ALTER TABLE concerns
ADD COLUMN IF NOT EXISTS priority BOOLEAN DEFAULT FALSE, -- FALSE = Normal, TRUE = High
ADD COLUMN IF NOT EXISTS student_rating INTEGER CHECK (student_rating >= 1 AND student_rating <= 5),
ADD COLUMN IF NOT EXISTS resolution_notes TEXT,
ADD COLUMN IF NOT EXISTS resolved_at TIMESTAMP WITH TIME ZONE;

-- Table for tracking cumulative partnership stats
CREATE TABLE IF NOT EXISTS partnership_history (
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

-- Table for currently active concern pairings
CREATE TABLE IF NOT EXISTS active_partnerships (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    concern_id UUID NOT NULL REFERENCES concerns(id) ON DELETE CASCADE,
    ssc1_id UUID NOT NULL REFERENCES admin_users(id) ON DELETE CASCADE,
    ssc2_id UUID NOT NULL REFERENCES admin_users(id) ON DELETE CASCADE,
    assigned_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    status TEXT DEFAULT 'active' CHECK (status IN ('active', 'resolved', 'escalated')),
    UNIQUE(concern_id)
);

-- 2. DUAL-MODE ASSIGNMENT LOGIC

CREATE OR REPLACE FUNCTION get_ssc_pair_score(
    s1_id UUID, 
    s2_id UUID, 
    concern_category TEXT,
    concern_dept TEXT
)
RETURNS INTEGER AS $$
DECLARE
    score INTEGER := 0;
    s1 RECORD;
    s2 RECORD;
    history RECORD;
    days_since_last_partnered INTEGER;
BEGIN
    -- Get SSC individual data
    SELECT * INTO s1 FROM admin_users WHERE id = s1_id;
    SELECT * INTO s2 FROM admin_users WHERE id = s2_id;
    
    -- Scoring s1
    IF s1.department = concern_dept THEN score := score + 50; END IF;
    score := score + (s1.avg_rating * 10)::INTEGER; -- Max 50
    score := score - (s1.current_concerns_count * 20);
    IF s1.is_online THEN score := score + 30; END IF;
    
    -- Scoring s2
    IF s2.department = concern_dept THEN score := score + 50; END IF;
    score := score + (s2.avg_rating * 10)::INTEGER;
    score := score - (s2.current_concerns_count * 20);
    IF s2.is_online THEN score := score + 30; END IF;
    
    -- Pair Bonuses/Penalties
    IF s1.department != s2.department THEN score := score + 30; END IF;
    
    -- Check History
    SELECT * INTO history FROM partnership_history 
    WHERE ssc1_id = LEAST(s1_id, s2_id) AND ssc2_id = GREATEST(s1_id, s2_id);
    
    IF history IS NULL THEN
        score := score + 40; -- Never worked together
    ELSE
        days_since_last_partnered := EXTRACT(DAY FROM (NOW() - history.last_partnered_at))::INTEGER;
        
        IF days_since_last_partnered < 7 THEN score := score - 100;
        ELSIF days_since_last_partnered < 30 THEN score := score - 50;
        ELSIF days_since_last_partnered < 90 THEN score := score - 20;
        END IF;
        
        score := score - (history.total_concerns_handled * 20);
    END IF;
    
    RETURN score;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION assign_ssc_concern_v2()
RETURNS TRIGGER AS $$
DECLARE
    target_ssc1 UUID;
    target_ssc2 UUID;
    found_pair BOOLEAN := FALSE;
BEGIN
    -- Only auto-assign if it's currently pending
    IF NEW.status != 'pending' THEN
        RETURN NEW;
    END IF;

    -- MODE 2: Best Performers (High Priority)
    IF NEW.priority = TRUE THEN
        SELECT ssc1_id, ssc2_id INTO target_ssc1, target_ssc2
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

    -- MODE 1: Rotation (Normal Priority or Fallback)
    IF found_pair = FALSE THEN
        -- Get the highest scoring pair from available SSCs
        WITH candidates AS (
            SELECT id FROM admin_users 
            WHERE role = 'ssc' AND current_concerns_count < 2
        ),
        pairings AS (
            SELECT 
                c1.id as s1, 
                c2.id as s2,
                get_ssc_pair_score(c1.id, c2.id, NEW.category, NEW.department) as score
            FROM candidates c1, candidates c2
            WHERE c1.id < c2.id
        )
        SELECT s1, s2 INTO target_ssc1, target_ssc2
        FROM pairings
        ORDER BY score DESC
        LIMIT 1;
        
        IF target_ssc1 IS NOT NULL THEN
            found_pair := TRUE;
        END IF;
    END IF;

    -- Assign if pair found
    IF found_pair THEN
        -- Create assignment records
        INSERT INTO concern_assignments (concern_id, admin_id) VALUES (NEW.id, target_ssc1);
        INSERT INTO concern_assignments (concern_id, admin_id) VALUES (NEW.id, target_ssc2);
        
        -- Create active partnership record
        INSERT INTO active_partnerships (concern_id, ssc1_id, ssc2_id) 
        VALUES (NEW.id, target_ssc1, target_ssc2);
        
        -- Update workloads and last_assigned
        UPDATE admin_users SET 
            current_concerns_count = current_concerns_count + 1,
            last_assigned_at = NOW()
        WHERE id IN (target_ssc1, target_ssc2);
        
        -- Update concern status
        UPDATE concerns SET status = 'reviewing' WHERE id = NEW.id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 3. RESOLUTION LOGIC

CREATE OR REPLACE FUNCTION handle_concern_resolution_v2()
RETURNS TRIGGER AS $$
DECLARE
    res_time_hours NUMERIC;
    p_ssc1 UUID;
    p_ssc2 UUID;
BEGIN
    IF NEW.status = 'resolved' AND OLD.status != 'resolved' THEN
        -- Calculate resolution time
        res_time_hours := EXTRACT(EPOCH FROM (NEW.resolved_at - NEW.created_at)) / 3600;
        
        -- Get the pair assigned to this concern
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
$$ LANGUAGE plpgsql;

-- 4. TRIGGERS

DROP TRIGGER IF EXISTS trigger_auto_assign_ssc_v2 ON concerns;
CREATE TRIGGER trigger_auto_assign_ssc_v2
    AFTER INSERT ON concerns
    FOR EACH ROW EXECUTE FUNCTION assign_ssc_concern_v2();

DROP TRIGGER IF EXISTS trigger_handle_resolution_v2 ON concerns;
CREATE TRIGGER trigger_handle_resolution_v2
    AFTER UPDATE ON concerns
    FOR EACH ROW EXECUTE FUNCTION handle_concern_resolution_v2();
