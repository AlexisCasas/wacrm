\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE a jsonb; b jsonb; t uuid; s jsonb; stale uuid; n bigint := 1796310000000;
BEGIN
  IF has_table_privilege('anon','public.shalom_provider_circuit','SELECT') OR has_table_privilege('authenticated','public.shalom_provider_circuit','UPDATE') OR has_function_privilege('authenticated','public.acquire_shalom_provider_circuit(bigint,integer,integer,boolean)','EXECUTE') OR has_function_privilege('anon','public.save_shalom_provider_circuit(uuid,jsonb,boolean,boolean,integer,text,text)','EXECUTE') THEN RAISE EXCEPTION 'H2 permission leak'; END IF;
  a := public.acquire_shalom_provider_circuit(n,10,150,false);
  IF a->>'ok' <> 'true' OR (a->>'budget')::int<>10 THEN RAISE EXCEPTION 'H2 admission %',a; END IF;
  t := (a->>'token')::uuid; stale:=t;
  b := public.acquire_shalom_provider_circuit(n,10,150,true);
  IF b->>'reason'<>'busy' THEN RAISE EXCEPTION 'H2 overlap %',b; END IF;
  IF NOT public.reserve_shalom_provider_attempt(t,35000) THEN RAISE EXCEPTION 'H2 reserve'; END IF;
  s := '{"mode":"open","failures":1,"level":1,"recoveryStage":0,"reason":"rate"}'::jsonb || jsonb_build_object('nextProbeAt',n+1800000);
  IF NOT public.save_shalom_provider_circuit(t,s,true,true,503,'shalom_rate_limited','01M8VZRJR51HT8W2PET74FY106') THEN RAISE EXCEPTION 'H2 save'; END IF;
  IF public.reserve_shalom_provider_attempt(stale,35000) OR public.save_shalom_provider_circuit(stale,s,true,false,NULL,NULL,NULL) THEN RAISE EXCEPTION 'H2 stale owner accepted'; END IF;
  b := public.acquire_shalom_provider_circuit(n+1799999,10,150,false);
  IF b->>'reason'<>'circuit_paused' THEN RAISE EXCEPTION 'H2 Retry-After shortened'; END IF;
  b := public.acquire_shalom_provider_circuit(n+1800000,10,150,true);
  IF b->>'reason'<>'circuit_paused' THEN RAISE EXCEPTION 'H2 manual bypass'; END IF;
  b := public.acquire_shalom_provider_circuit(n+1800000,10,150,false);
  IF b->>'ok'<>'true' OR b->>'budget'<>'1' THEN RAISE EXCEPTION 'H2 probe %',b; END IF;
  t := (b->>'token')::uuid;
  IF NOT public.reserve_shalom_provider_attempt(t,35000) THEN RAISE EXCEPTION 'H2 reserve probe'; END IF;
  IF public.reserve_shalom_provider_attempt(t,35000) THEN RAISE EXCEPTION 'H2 double probe'; END IF;
  UPDATE public.shalom_provider_circuit SET lease_until=clock_timestamp()-interval '1 second' WHERE id=1;
  b := public.acquire_shalom_provider_circuit(n+1800000,10,150,false);
  IF b->>'reason'<>'circuit_paused' OR (SELECT next_probe_ms FROM public.shalom_provider_circuit WHERE id=1)<n+2100000 THEN RAISE EXCEPTION 'H2 expired lease not conservative'; END IF;
  IF public.save_shalom_provider_circuit(t,s,true,false,NULL,NULL,NULL) THEN RAISE EXCEPTION 'H2 expired write accepted'; END IF;
  RAISE NOTICE 'H2_SQL_PASS: permissions, lease contention, Retry-After, manual gate, single probe, stale and expired owner';
END $$;
ROLLBACK;
