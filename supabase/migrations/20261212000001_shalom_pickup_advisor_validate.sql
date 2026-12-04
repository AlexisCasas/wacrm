-- ============================================================
-- 20261212000001_shalom_pickup_advisor_validate
--
-- Fase 3 · F3-02B: validates the two notifications constraints added NOT VALID by 20261212000000. VALIDATE CONSTRAINT scans the table but takes
-- SHARE UPDATE EXCLUSIVE, so reads and writes continue. It MUST run in a transaction of its own, separate from the DROP/ADD of the previous file
-- (inside the same transaction the ACCESS EXCLUSIVE lock of the ADD would be held for the whole scan). Existing rows can only be of the two
-- already allowed types, so validation is expected to succeed; if it does not, the offending rows are listed by the error and nothing is changed.
-- ============================================================
ALTER TABLE public.notifications VALIDATE CONSTRAINT notifications_type_check;
ALTER TABLE public.notifications VALIDATE CONSTRAINT notifications_pickup_advisor_unlinked;
