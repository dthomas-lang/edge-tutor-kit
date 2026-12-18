-- ============================================================
-- EDGE Education Group — Student Success System, Phase 0
-- Migration 04: scholar-side tables + signal views
--
-- Target:  Supabase project "EDGE SSS" (nfvohtxvwzuntqwnrpef)
-- Depends: 01_schema_extensions.sql (courses, course_units,
--          standards, learning_objectives) — not referenced by FK
--          here, because the pilot is middle-school math and no
--          MS standards are seeded yet.
--
-- ADDITIVE ONLY. Nothing is dropped, renamed, or altered on an
-- existing table. Every CREATE is IF NOT EXISTS or CREATE OR REPLACE
-- (views/functions that this file introduces), so a partial re-run
-- is safe.
--
-- Pilot scope: middle school math, grades 6–8.
-- Prerequisite chain: fractions → ratio → linear relationships & slope.
--
-- Privacy:
--   * Scholars are pseudonymous. scholar_id is an opaque code
--     (e.g. SCH-3F9A21C0). No names, emails, or DOB in this database.
--     The id ↔ person mapping lives outside SSS.
--   * RLS is enabled on every table with NO policies: anon and
--     authenticated get nothing. Server code uses the service-role key
--     (bypasses RLS). Add narrower policies when staff auth exists.
--   * Views are security_invoker, so they inherit table RLS.
--   * Signal views only include scholars with consent_status='granted'.
--
-- Rules encoded in the views (see each view for detail):
--   Mastery    ≥ 85% on the scholar's most recent 10 practice/probe
--              responses in a chain node, minimum 5 responses.
--   Mastered*  mastered, but a foundational misconception in that node
--              has been chosen 2+ times and is not cleared.
--   Stuck      after the code was first targeted (assignment), the
--              scholar chose that same code on 2+ different items with
--              at least 7 days between two of those responses.
--   Cleared    after the last time the code was chosen, correct on
--              2 previously unseen items that carry the code as a
--              distractor, first attempts at least 3 days apart.
--   Hold-out   Pre/post diagnostic items (released Georgia Milestones,
--              NAEP) can only be answered in their diagnostic context
--              and never count toward mastery/stuck/cleared.
--
-- No runtime Claude calls. No n8n workflows.
-- ============================================================

BEGIN;

-- ------------------------------------------------------------
-- 0. chain_nodes — the prerequisite chain, as data
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS chain_nodes (
  node            text PRIMARY KEY,                -- 'fractions'
  display_name    text NOT NULL,
  chain_order     int2 NOT NULL UNIQUE,            -- 1 = most foundational
  prerequisite    text REFERENCES chain_nodes(node),
  grade_band      text NOT NULL DEFAULT '6-8',
  created_at      timestamptz NOT NULL DEFAULT now()
);

INSERT INTO chain_nodes (node, display_name, chain_order, prerequisite) VALUES
  ('fractions',    'Fractions',                          1, NULL),
  ('ratio',        'Ratios & Proportional Relationships', 2, 'fractions'),
  ('linear_slope', 'Linear Relationships & Slope',        3, 'ratio')
ON CONFLICT (node) DO NOTHING;

-- ------------------------------------------------------------
-- 1. scholars — pseudonymous roster + consent
--    (EDGE SSS had no student table, so it is created here.)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS scholars (
  scholar_id               text PRIMARY KEY
                             DEFAULT ('SCH-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)))
                             CHECK (scholar_id ~ '^[A-Z0-9-]{4,32}$'),   -- blocks emails/names
  grade_level              int2 CHECK (grade_level BETWEEN 1 AND 12),
  cohort                   text,                   -- 'MS-Math-Pilot-2027S'
  active                   bool NOT NULL DEFAULT true,
  -- consent
  consent_status           text NOT NULL DEFAULT 'pending'
                             CHECK (consent_status IN ('pending','granted','declined','withdrawn')),
  consent_version          text,                   -- version of the consent form signed
  guardian_consent_at      timestamptz,
  scholar_assent_at        timestamptz,
  consent_scope            text[] NOT NULL DEFAULT '{}',  -- e.g. {practice,checkins,school_records}
  consent_withdrawn_at     timestamptz,
  created_at               timestamptz NOT NULL DEFAULT now(),
  CHECK (consent_status <> 'granted' OR guardian_consent_at IS NOT NULL),
  CHECK (consent_status <> 'withdrawn' OR consent_withdrawn_at IS NOT NULL)
);

-- ------------------------------------------------------------
-- 2. misconceptions — the code library
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS misconceptions (
  code             text PRIMARY KEY CHECK (code ~ '^[A-Z0-9_.-]{2,40}$'),  -- 'FRAC-ADD-DENOMS'
  chain_node       text NOT NULL REFERENCES chain_nodes(node),
  title            text NOT NULL,
  description      text NOT NULL,
  is_foundational  bool NOT NULL DEFAULT false,     -- drives Mastered*
  standard_code    text,                            -- GA standard, e.g. '6.NR.3.2'
  reteach_note     text,                            -- tutor-facing
  active           bool NOT NULL DEFAULT true,
  created_at       timestamptz NOT NULL DEFAULT now()
);

-- ------------------------------------------------------------
-- 3. items + item_choices
--    pool separates practice items from held-out diagnostics.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS items (
  item_id         text PRIMARY KEY,                 -- 'FRAC-0001', 'GAM-2019-G6-14'
  chain_node      text NOT NULL REFERENCES chain_nodes(node),
  grade_level     int2 CHECK (grade_level BETWEEN 1 AND 12),
  standard_code   text,
  stem            text NOT NULL,
  pool            text NOT NULL DEFAULT 'practice'
                    CHECK (pool IN ('practice','diagnostic_pre','diagnostic_post')),
  source          text NOT NULL DEFAULT 'edge'
                    CHECK (source IN ('edge','ga_milestones_released','naep_released')),
  source_ref      text,                             -- year/form/item number of released item
  calculator_ok   bool NOT NULL DEFAULT false,
  active          bool NOT NULL DEFAULT true,
  created_at      timestamptz NOT NULL DEFAULT now(),
  -- released state/NAEP items are diagnostic-only
  CHECK (source = 'edge' OR pool <> 'practice')
);

CREATE TABLE IF NOT EXISTS item_choices (
  item_id             text NOT NULL REFERENCES items(item_id) ON DELETE CASCADE,
  choice_label        text NOT NULL CHECK (choice_label ~ '^[A-Z]$'),
  choice_text         text NOT NULL,
  is_correct          bool NOT NULL DEFAULT false,
  misconception_code  text REFERENCES misconceptions(code),
  rationale           text,                         -- why a scholar picks this
  PRIMARY KEY (item_id, choice_label),
  CHECK (NOT (is_correct AND misconception_code IS NOT NULL))
);

-- at most one correct choice per item
CREATE UNIQUE INDEX IF NOT EXISTS uq_item_choices_one_correct
  ON item_choices(item_id) WHERE is_correct;

-- ------------------------------------------------------------
-- 4. assignments — what was assigned, and what it targeted
--    "targeted" for Stuck = an assignment row with misconception_code.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS assignments (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scholar_id          text NOT NULL REFERENCES scholars(scholar_id),
  kind                text NOT NULL DEFAULT 'practice'
                        CHECK (kind IN ('practice','reteach','probe','diagnostic_pre','diagnostic_post','homework')),
  chain_node          text REFERENCES chain_nodes(node),
  misconception_code  text REFERENCES misconceptions(code),
  assigned_at         timestamptz NOT NULL DEFAULT now(),
  due_at              timestamptz,
  status              text NOT NULL DEFAULT 'assigned'
                        CHECK (status IN ('assigned','in_progress','completed','skipped','cancelled')),
  completed_at        timestamptz,
  assigned_by         text,                         -- tutor code, not a name
  source              text NOT NULL DEFAULT 'tutor_kit'
                        CHECK (source IN ('tutor_kit','learnworlds','manual')),
  external_ref        text,                         -- LearnWorlds activity id, etc.
  notes               text,
  created_at          timestamptz NOT NULL DEFAULT now(),
  CHECK (status <> 'completed' OR completed_at IS NOT NULL)
);

-- ------------------------------------------------------------
-- 5. scholar_responses — one row per item attempt
--    Correctness and misconception come from item_choices (joined in
--    the views) so they cannot drift from the answer key.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS scholar_responses (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  scholar_id      text NOT NULL REFERENCES scholars(scholar_id),
  item_id         text NOT NULL,
  choice_label    text NOT NULL,
  responded_at    timestamptz NOT NULL DEFAULT now(),
  context         text NOT NULL DEFAULT 'practice'
                    CHECK (context IN ('practice','probe','session','diagnostic_pre','diagnostic_post')),
  confidence      int2 CHECK (confidence BETWEEN 1 AND 5),  -- scholar self-rating, optional
  assignment_id   uuid REFERENCES assignments(id),
  source          text NOT NULL DEFAULT 'learnworlds'
                    CHECK (source IN ('learnworlds','tutor_kit','manual')),
  external_ref    text,                                     -- for idempotent sync
  created_at      timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (item_id, choice_label) REFERENCES item_choices(item_id, choice_label)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_scholar_responses_source_ref
  ON scholar_responses(source, external_ref) WHERE external_ref IS NOT NULL;

-- Hold-out guard: diagnostic items only in their own diagnostic
-- context, and diagnostic contexts only use diagnostic items.
CREATE OR REPLACE FUNCTION sss_enforce_item_holdout()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_pool text;
BEGIN
  SELECT pool INTO v_pool FROM items WHERE item_id = NEW.item_id;
  IF v_pool IN ('diagnostic_pre','diagnostic_post') AND NEW.context <> v_pool THEN
    RAISE EXCEPTION 'Item % is held out for %; cannot record it as %',
      NEW.item_id, v_pool, NEW.context;
  END IF;
  IF NEW.context IN ('diagnostic_pre','diagnostic_post') AND v_pool <> NEW.context THEN
    RAISE EXCEPTION 'Context % requires a % item; % is %',
      NEW.context, NEW.context, NEW.item_id, v_pool;
  END IF;
  RETURN NEW;
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_scholar_responses_holdout') THEN
    CREATE TRIGGER trg_scholar_responses_holdout
      BEFORE INSERT OR UPDATE OF item_id, context ON scholar_responses
      FOR EACH ROW EXECUTE FUNCTION sss_enforce_item_holdout();
  END IF;
END $$;

-- ------------------------------------------------------------
-- 6. weekly_checkins + per-subject rows
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS weekly_checkins (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scholar_id        text NOT NULL REFERENCES scholars(scholar_id),
  week_of           date NOT NULL CHECK (extract(isodow FROM week_of) = 1),  -- Monday
  submitted_at      timestamptz NOT NULL DEFAULT now(),
  used_planner      bool,
  hours_homework    numeric(4,1) CHECK (hours_homework >= 0),
  stress_level      int2 CHECK (stress_level BETWEEN 1 AND 5),
  wins              text,
  blockers          text,
  source            text NOT NULL DEFAULT 'learnworlds'
                      CHECK (source IN ('learnworlds','tutor_kit','manual')),
  created_at        timestamptz NOT NULL DEFAULT now(),
  UNIQUE (scholar_id, week_of)
);

CREATE TABLE IF NOT EXISTS weekly_checkin_subjects (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  checkin_id            uuid NOT NULL REFERENCES weekly_checkins(id) ON DELETE CASCADE,
  subject               text NOT NULL
                          CHECK (subject IN ('math','ela','science','social_studies','other')),
  reported_grade        numeric(5,2) CHECK (reported_grade BETWEEN 0 AND 110),
  predicted_grade       numeric(5,2) CHECK (predicted_grade BETWEEN 0 AND 110),
  missing_assignments   int2 CHECK (missing_assignments >= 0),
  upcoming_test         bool,
  confidence            int2 CHECK (confidence BETWEEN 1 AND 5),
  note                  text,
  UNIQUE (checkin_id, subject)
);

-- ------------------------------------------------------------
-- 7. attendance — EDGE sessions (TutorBird CSV later)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS attendance (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scholar_id      text NOT NULL REFERENCES scholars(scholar_id),
  session_date    date NOT NULL,
  status          text NOT NULL
                    CHECK (status IN ('present','late','absent','excused','cancelled')),
  minutes         int2 CHECK (minutes >= 0),
  source          text NOT NULL DEFAULT 'manual'
                    CHECK (source IN ('tutorbird_csv','tutor_kit','manual')),
  external_ref    text,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_attendance_source_ref
  ON attendance(source, external_ref) WHERE external_ref IS NOT NULL;

-- ------------------------------------------------------------
-- 8. school_records — anything from the school, kept as received
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS school_records (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scholar_id    text NOT NULL REFERENCES scholars(scholar_id),
  record_type   text NOT NULL
                  CHECK (record_type IN ('grades','attendance','assessment','report_card','other')),
  source        text NOT NULL,                       -- 'Infinite Campus export', 'parent upload'
  as_of_date    date NOT NULL,                       -- date the data describes
  received_at   timestamptz NOT NULL DEFAULT now(),  -- date EDGE got it
  confidence    text NOT NULL DEFAULT 'medium'
                  CHECK (confidence IN ('high','medium','low')),
  payload       jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at    timestamptz NOT NULL DEFAULT now()
);

-- ------------------------------------------------------------
-- 9. Indexes
-- ------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_items_node_pool          ON items(chain_node, pool);
CREATE INDEX IF NOT EXISTS idx_item_choices_misc        ON item_choices(misconception_code) WHERE misconception_code IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_misconceptions_node      ON misconceptions(chain_node);
CREATE INDEX IF NOT EXISTS idx_responses_scholar_time   ON scholar_responses(scholar_id, responded_at);
CREATE INDEX IF NOT EXISTS idx_responses_scholar_item   ON scholar_responses(scholar_id, item_id, responded_at);
CREATE INDEX IF NOT EXISTS idx_assignments_scholar      ON assignments(scholar_id, assigned_at);
CREATE INDEX IF NOT EXISTS idx_assignments_misc         ON assignments(scholar_id, misconception_code) WHERE misconception_code IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_checkins_scholar_week    ON weekly_checkins(scholar_id, week_of);
CREATE INDEX IF NOT EXISTS idx_attendance_scholar_date  ON attendance(scholar_id, session_date);
CREATE INDEX IF NOT EXISTS idx_school_records_scholar   ON school_records(scholar_id, as_of_date);

-- ------------------------------------------------------------
-- 10. Row Level Security — on for every new table, no policies
--     (deny-all to anon/authenticated; service role bypasses).
-- ------------------------------------------------------------
ALTER TABLE chain_nodes              ENABLE ROW LEVEL SECURITY;
ALTER TABLE scholars                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE misconceptions           ENABLE ROW LEVEL SECURITY;
ALTER TABLE items                    ENABLE ROW LEVEL SECURITY;
ALTER TABLE item_choices             ENABLE ROW LEVEL SECURITY;
ALTER TABLE assignments              ENABLE ROW LEVEL SECURITY;
ALTER TABLE scholar_responses        ENABLE ROW LEVEL SECURITY;
ALTER TABLE weekly_checkins          ENABLE ROW LEVEL SECURITY;
ALTER TABLE weekly_checkin_subjects  ENABLE ROW LEVEL SECURITY;
ALTER TABLE attendance               ENABLE ROW LEVEL SECURITY;
ALTER TABLE school_records           ENABLE ROW LEVEL SECURITY;

-- ============================================================
-- VIEWS  (security_invoker → table RLS applies to the caller)
-- ============================================================

-- Helper: consented, active scholars only.
CREATE OR REPLACE VIEW v_consented_scholars
WITH (security_invoker = true) AS
SELECT scholar_id, grade_level, cohort
FROM scholars
WHERE active AND consent_status = 'granted';

-- Helper: practice/probe/session responses with answer-key fields.
-- Diagnostics are excluded from every signal below.
CREATE OR REPLACE VIEW v_scored_responses
WITH (security_invoker = true) AS
SELECT r.id,
       r.scholar_id,
       r.item_id,
       i.chain_node,
       r.choice_label,
       c.is_correct,
       c.misconception_code,
       r.confidence,
       r.context,
       r.responded_at,
       -- first time this scholar ever saw this item?
       (r.responded_at = min(r.responded_at) OVER (PARTITION BY r.scholar_id, r.item_id)) AS is_first_attempt
FROM scholar_responses r
JOIN v_consented_scholars s ON s.scholar_id = r.scholar_id
JOIN items i         ON i.item_id = r.item_id
JOIN item_choices c  ON c.item_id = r.item_id AND c.choice_label = r.choice_label
WHERE r.context IN ('practice','probe','session')
  AND i.pool = 'practice';

-- ------------------------------------------------------------
-- v_misconception_status — one row per scholar × code observed
-- status: cleared > stuck > targeted > observed
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_misconception_status
WITH (security_invoker = true) AS
WITH chosen AS (
  SELECT scholar_id, misconception_code AS code,
         count(*)                AS times_chosen,
         count(DISTINCT item_id) AS items_chosen_on,
         min(responded_at)       AS first_chosen_at,
         max(responded_at)       AS last_chosen_at
  FROM v_scored_responses
  WHERE misconception_code IS NOT NULL
  GROUP BY 1, 2
),
targeted AS (
  SELECT a.scholar_id, a.misconception_code AS code, min(a.assigned_at) AS targeted_at
  FROM assignments a
  WHERE a.misconception_code IS NOT NULL AND a.status <> 'cancelled'
  GROUP BY 1, 2
),
stuck AS (
  -- same code on 2 different items, ≥7 days apart, both after targeting
  SELECT DISTINCT r1.scholar_id, r1.misconception_code AS code
  FROM v_scored_responses r1
  JOIN v_scored_responses r2
    ON  r2.scholar_id = r1.scholar_id
    AND r2.misconception_code = r1.misconception_code
    AND r2.item_id <> r1.item_id
    AND r2.responded_at >= r1.responded_at + interval '7 days'
  JOIN targeted t
    ON  t.scholar_id = r1.scholar_id
    AND t.code = r1.misconception_code
    AND r1.responded_at >= t.targeted_at
),
cleared AS (
  -- after last choice: correct on 2 unseen items that carry the code,
  -- first attempts ≥3 days apart
  SELECT ch.scholar_id, ch.code,
         count(*)          AS unseen_correct,
         max(r.responded_at) AS cleared_at
  FROM chosen ch
  JOIN v_scored_responses r
    ON  r.scholar_id = ch.scholar_id
    AND r.responded_at > ch.last_chosen_at
    AND r.is_first_attempt
    AND r.is_correct
    AND EXISTS (SELECT 1 FROM item_choices ic
                WHERE ic.item_id = r.item_id AND ic.misconception_code = ch.code)
  GROUP BY ch.scholar_id, ch.code
  HAVING count(*) >= 2
     AND max(r.responded_at) - min(r.responded_at) >= interval '3 days'
)
SELECT ch.scholar_id,
       ch.code                     AS misconception_code,
       m.chain_node,
       m.title,
       m.is_foundational,
       ch.times_chosen,
       ch.items_chosen_on,
       ch.first_chosen_at,
       ch.last_chosen_at,
       t.targeted_at,
       cl.cleared_at,
       CASE
         WHEN cl.code IS NOT NULL THEN 'cleared'
         WHEN st.code IS NOT NULL THEN 'stuck'
         WHEN t.code  IS NOT NULL THEN 'targeted'
         ELSE 'observed'
       END AS status
FROM chosen ch
JOIN misconceptions m ON m.code = ch.code
LEFT JOIN targeted t  ON t.scholar_id  = ch.scholar_id AND t.code  = ch.code
LEFT JOIN stuck st    ON st.scholar_id = ch.scholar_id AND st.code = ch.code
LEFT JOIN cleared cl  ON cl.scholar_id = ch.scholar_id AND cl.code = ch.code;

-- ------------------------------------------------------------
-- v_stuck
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_stuck
WITH (security_invoker = true) AS
SELECT scholar_id, misconception_code, chain_node, title, is_foundational,
       targeted_at, times_chosen, items_chosen_on, last_chosen_at
FROM v_misconception_status
WHERE status = 'stuck';

-- ------------------------------------------------------------
-- v_chain_mastery — one row per consented scholar × chain node
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_chain_mastery
WITH (security_invoker = true) AS
WITH ranked AS (
  SELECT scholar_id, chain_node, is_correct,
         row_number() OVER (PARTITION BY scholar_id, chain_node ORDER BY responded_at DESC, id DESC) AS rn
  FROM v_scored_responses
),
windowed AS (
  SELECT scholar_id, chain_node,
         count(*)                                   AS window_n,
         avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END) AS window_accuracy
  FROM ranked
  WHERE rn <= 10
  GROUP BY 1, 2
),
totals AS (
  SELECT scholar_id, chain_node, count(*) AS total_responses, max(responded_at) AS last_response_at
  FROM v_scored_responses GROUP BY 1, 2
),
star AS (
  SELECT DISTINCT scholar_id, chain_node
  FROM v_misconception_status
  WHERE is_foundational AND times_chosen >= 2 AND status <> 'cleared'
),
base AS (
  SELECT s.scholar_id, n.node AS chain_node, n.chain_order, n.prerequisite,
         coalesce(t.total_responses, 0) AS total_responses,
         t.last_response_at,
         coalesce(w.window_n, 0)        AS window_n,
         round(w.window_accuracy, 3)    AS window_accuracy,
         (coalesce(w.window_n, 0) >= 5 AND w.window_accuracy >= 0.85) AS mastered,
         (st.scholar_id IS NOT NULL)    AS foundational_flag
  FROM v_consented_scholars s
  CROSS JOIN chain_nodes n
  LEFT JOIN totals t   ON t.scholar_id = s.scholar_id AND t.chain_node = n.node
  LEFT JOIN windowed w ON w.scholar_id = s.scholar_id AND w.chain_node = n.node
  LEFT JOIN star st    ON st.scholar_id = s.scholar_id AND st.chain_node = n.node
)
SELECT b.scholar_id, b.chain_node, b.chain_order, b.prerequisite,
       b.total_responses, b.last_response_at, b.window_n, b.window_accuracy,
       b.mastered,
       (b.mastered AND b.foundational_flag) AS mastered_star,
       CASE
         WHEN b.mastered AND b.foundational_flag THEN 'Mastered*'
         WHEN b.mastered                         THEN 'Mastered'
         WHEN b.total_responses = 0              THEN 'Not started'
         ELSE 'Developing'
       END AS mastery_label,
       coalesce(p.mastered, true) AS prerequisite_mastered
FROM base b
LEFT JOIN base p ON p.scholar_id = b.scholar_id AND p.chain_node = b.prerequisite;

-- ------------------------------------------------------------
-- v_ef_signals — executive-function signals, last 28 days
-- Thresholds (flag if any): <3 of last 4 check-ins, ≥3 missing
-- assignments on latest check-in, ≥2 unexcused absences,
-- ≥2 overdue EDGE assignments.
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_ef_signals
WITH (security_invoker = true) AS
WITH ck AS (
  SELECT w.scholar_id,
         count(*) FILTER (WHERE w.week_of >= (date_trunc('week', now())::date - 28)) AS checkins_last_4wk,
         max(w.week_of) AS last_checkin_week
  FROM weekly_checkins w GROUP BY 1
),
latest AS (
  SELECT DISTINCT ON (w.scholar_id) w.scholar_id, w.id AS checkin_id, w.week_of, w.used_planner
  FROM weekly_checkins w ORDER BY w.scholar_id, w.week_of DESC
),
prev AS (
  SELECT scholar_id, id AS checkin_id FROM (
    SELECT w.scholar_id, w.id, row_number() OVER (PARTITION BY w.scholar_id ORDER BY w.week_of DESC) AS rn
    FROM weekly_checkins w) x
  WHERE rn = 2
),
missing AS (
  SELECT checkin_id, sum(coalesce(missing_assignments, 0)) AS missing
  FROM weekly_checkin_subjects GROUP BY 1
),
att AS (
  SELECT scholar_id,
         count(*) FILTER (WHERE status = 'absent') AS absences_28d,
         count(*) FILTER (WHERE status = 'late')   AS lates_28d,
         count(*) FILTER (WHERE status IN ('present','late','absent')) AS sessions_28d
  FROM attendance
  WHERE session_date >= current_date - 28
  GROUP BY 1
),
asg AS (
  SELECT scholar_id,
         count(*) FILTER (WHERE status IN ('assigned','in_progress') AND due_at < now()) AS overdue_now,
         count(*) FILTER (WHERE due_at >= now() - interval '28 days' AND due_at < now()) AS due_28d,
         count(*) FILTER (WHERE due_at >= now() - interval '28 days' AND due_at < now()
                            AND status = 'completed' AND completed_at <= due_at)        AS on_time_28d
  FROM assignments
  WHERE status <> 'cancelled'
  GROUP BY 1
)
SELECT s.scholar_id,
       coalesce(ck.checkins_last_4wk, 0)   AS checkins_last_4wk,
       ck.last_checkin_week,
       l.used_planner                      AS used_planner_last_week,
       ml.missing                          AS missing_assignments_latest,
       mp.missing                          AS missing_assignments_prior,
       coalesce(att.absences_28d, 0)       AS absences_28d,
       coalesce(att.lates_28d, 0)          AS lates_28d,
       coalesce(asg.overdue_now, 0)        AS overdue_assignments,
       CASE WHEN coalesce(asg.due_28d, 0) = 0 THEN NULL
            ELSE round(asg.on_time_28d::numeric / asg.due_28d, 2) END AS on_time_rate_28d,
       array_remove(ARRAY[
         CASE WHEN coalesce(ck.checkins_last_4wk, 0) < 3        THEN 'missed_checkins' END,
         CASE WHEN coalesce(ml.missing, 0) >= 3                 THEN 'missing_school_work' END,
         CASE WHEN ml.missing > coalesce(mp.missing, ml.missing) THEN 'missing_work_rising' END,
         CASE WHEN coalesce(att.absences_28d, 0) >= 2           THEN 'absences' END,
         CASE WHEN coalesce(asg.overdue_now, 0) >= 2            THEN 'overdue_edge_work' END
       ], NULL) AS signals,
       (coalesce(ck.checkins_last_4wk, 0) < 3
        OR coalesce(ml.missing, 0) >= 3
        OR coalesce(att.absences_28d, 0) >= 2
        OR coalesce(asg.overdue_now, 0) >= 2) AS ef_flag
FROM v_consented_scholars s
LEFT JOIN ck          ON ck.scholar_id = s.scholar_id
LEFT JOIN latest l    ON l.scholar_id  = s.scholar_id
LEFT JOIN missing ml  ON ml.checkin_id = l.checkin_id
LEFT JOIN prev p      ON p.scholar_id  = s.scholar_id
LEFT JOIN missing mp  ON mp.checkin_id = p.checkin_id
LEFT JOIN att         ON att.scholar_id = s.scholar_id
LEFT JOIN asg         ON asg.scholar_id = s.scholar_id;

-- ------------------------------------------------------------
-- v_calibration_gap — self-rated confidence vs accuracy,
-- last 20 rated responses per scholar × node (min 5).
-- gap = mean((confidence-1)/4) − accuracy; +ve = overconfident.
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_calibration_gap
WITH (security_invoker = true) AS
WITH rated AS (
  SELECT scholar_id, chain_node, is_correct, confidence,
         row_number() OVER (PARTITION BY scholar_id, chain_node ORDER BY responded_at DESC, id DESC) AS rn
  FROM v_scored_responses
  WHERE confidence IS NOT NULL
)
SELECT scholar_id, chain_node,
       count(*)                                                AS rated_n,
       round(avg((confidence - 1) / 4.0), 3)                   AS mean_confidence,
       round(avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END), 3) AS accuracy,
       round(avg((confidence - 1) / 4.0) - avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END), 3) AS gap,
       CASE
         WHEN avg((confidence - 1) / 4.0) - avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END) >=  0.25 THEN 'overconfident'
         WHEN avg((confidence - 1) / 4.0) - avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END) <= -0.25 THEN 'underconfident'
         ELSE 'calibrated'
       END AS calibration
FROM rated
WHERE rn <= 20
GROUP BY scholar_id, chain_node
HAVING count(*) >= 5;

-- ------------------------------------------------------------
-- v_stall_class — unmastered nodes that are not moving, and why.
-- Stalled: not mastered, ≥5 responses, and either
--   (a) last-14-day accuracy is not ≥5 pts above the prior 14 days
--       (with ≥3 responses in each window), or
--   (b) an open assignment on the node but no response in 14 days.
-- Class priority: prerequisite_gap > misconception_stuck >
--   executive_function > unclassified.
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_stall_class
WITH (security_invoker = true) AS
WITH trend AS (
  SELECT scholar_id, chain_node,
         count(*) FILTER (WHERE responded_at >= now() - interval '14 days') AS n_recent,
         avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END)
           FILTER (WHERE responded_at >= now() - interval '14 days')        AS acc_recent,
         count(*) FILTER (WHERE responded_at <  now() - interval '14 days'
                            AND responded_at >= now() - interval '28 days') AS n_prior,
         avg(CASE WHEN is_correct THEN 1.0 ELSE 0 END)
           FILTER (WHERE responded_at <  now() - interval '14 days'
                     AND responded_at >= now() - interval '28 days')        AS acc_prior
  FROM v_scored_responses
  GROUP BY 1, 2
),
open_asg AS (
  SELECT DISTINCT scholar_id, chain_node
  FROM assignments
  WHERE status IN ('assigned','in_progress') AND chain_node IS NOT NULL
),
stuck_nodes AS (
  SELECT DISTINCT scholar_id, chain_node FROM v_stuck
),
candidates AS (
  SELECT cm.scholar_id, cm.chain_node, cm.chain_order, cm.window_accuracy,
         cm.prerequisite_mastered, cm.last_response_at,
         t.acc_recent, t.acc_prior,
         CASE
           WHEN t.n_recent >= 3 AND t.n_prior >= 3 AND t.acc_recent < t.acc_prior + 0.05
             THEN 'no_gain_14d'
           WHEN oa.scholar_id IS NOT NULL
                AND (cm.last_response_at IS NULL OR cm.last_response_at < now() - interval '14 days')
             THEN 'no_activity_14d'
         END AS stall_reason
  FROM v_chain_mastery cm
  LEFT JOIN trend t     ON t.scholar_id  = cm.scholar_id AND t.chain_node  = cm.chain_node
  LEFT JOIN open_asg oa ON oa.scholar_id = cm.scholar_id AND oa.chain_node = cm.chain_node
  WHERE NOT cm.mastered AND cm.total_responses >= 5
)
SELECT c.scholar_id, c.chain_node, c.chain_order, c.stall_reason,
       c.window_accuracy, round(c.acc_recent, 3) AS acc_recent_14d,
       round(c.acc_prior, 3) AS acc_prior_14d, c.last_response_at,
       CASE
         WHEN NOT c.prerequisite_mastered THEN 'prerequisite_gap'
         WHEN sn.scholar_id IS NOT NULL   THEN 'misconception_stuck'
         WHEN ef.ef_flag                  THEN 'executive_function'
         ELSE 'unclassified'
       END AS stall_class
FROM candidates c
LEFT JOIN stuck_nodes sn ON sn.scholar_id = c.scholar_id AND sn.chain_node = c.chain_node
LEFT JOIN v_ef_signals ef ON ef.scholar_id = c.scholar_id
WHERE c.stall_reason IS NOT NULL;

-- ------------------------------------------------------------
-- v_flag_list — everything a tutor/coordinator should look at.
-- priority: 1 = act this week, 2 = watch.
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_flag_list
WITH (security_invoker = true) AS
SELECT scholar_id, 'stuck'::text AS flag_type, 1 AS priority,
       chain_node, misconception_code,
       format('Still choosing %s (%s) after targeting on %s; %s items',
              misconception_code, title, to_char(targeted_at, 'Mon DD'), items_chosen_on) AS detail,
       last_chosen_at AS as_of
FROM v_stuck
UNION ALL
SELECT scholar_id, 'stall', CASE WHEN stall_class = 'prerequisite_gap' THEN 1 ELSE 2 END,
       chain_node, NULL,
       format('%s stalled (%s): %s', chain_node, stall_reason, stall_class),
       last_response_at
FROM v_stall_class
UNION ALL
SELECT scholar_id, 'mastered_star', 2, chain_node, NULL,
       format('%s at %s%% but foundational misconception repeated', chain_node,
              round(window_accuracy * 100)),
       last_response_at
FROM v_chain_mastery
WHERE mastered_star
UNION ALL
SELECT scholar_id, 'executive_function', 2, NULL, NULL,
       'EF signals: ' || array_to_string(signals, ', '),
       now()
FROM v_ef_signals
WHERE ef_flag
UNION ALL
SELECT scholar_id, 'calibration', 2, chain_node, NULL,
       format('%s on %s: confidence %s vs accuracy %s', calibration, chain_node,
              mean_confidence, accuracy),
       now()
FROM v_calibration_gap
WHERE calibration <> 'calibrated';

COMMIT;
