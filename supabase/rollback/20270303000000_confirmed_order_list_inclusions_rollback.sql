-- Drops the exceptions list. Roll the application back first: the version that reads this table fails without it.
BEGIN;
SET LOCAL lock_timeout = '3s';

DROP TABLE IF EXISTS public.confirmed_order_list_inclusions;

COMMIT;
