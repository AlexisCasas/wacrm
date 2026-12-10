-- Reverses 20270120000000. Refuses to run if anyone has already recorded history (nothing is ever silently lost).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.logistics_history_batches) OR EXISTS (SELECT 1 FROM public.logistics_history_incidents)
     OR EXISTS (SELECT 1 FROM public.logistics_incident_dispositions) OR EXISTS (SELECT 1 FROM public.logistics_history_settings) THEN
    RAISE EXCEPTION 'history tables hold rows: keep the migration and roll back only the image';
  END IF;
END $$;
DROP VIEW public.logistics_incident_board CASCADE;
DROP FUNCTION public.logistics_incident_overview(UUID, TEXT, TEXT, TEXT, UUID, BOOLEAN, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, UUID, UUID);
DROP FUNCTION public.dismiss_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, TIMESTAMPTZ);
DROP FUNCTION public.run_logistics_history_followup(UUID, TIMESTAMPTZ);
DROP FUNCTION public.incorporate_logistics_history(UUID, UUID, JSONB, TEXT, TEXT, INTEGER, TIMESTAMPTZ);
DROP FUNCTION public.logistics_history_manifest_sha256(JSONB);
DROP FUNCTION public.logistics_history_lock(UUID);
DROP FUNCTION public.logistics_history_register(UUID, UUID, TEXT, JSONB, UUID, TEXT, TEXT, TIMESTAMPTZ);
DROP FUNCTION public.logistics_history_registered(UUID, TEXT, TEXT, UUID, TEXT);
DROP FUNCTION public.logistics_history_findings(UUID, TIMESTAMPTZ);
DROP TABLE public.logistics_history_settings, public.logistics_incident_dispositions, public.logistics_history_incidents, public.logistics_history_batches;
