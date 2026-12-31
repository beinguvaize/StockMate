-- Undo 20270215 and 20270214 (new functions only; nothing else changed).
SET lock_timeout = '10s';
DROP FUNCTION IF EXISTS public.login_access_check(text, text);
DROP FUNCTION IF EXISTS public.login_access_list();
DROP FUNCTION IF EXISTS public.my_login_state();
SELECT count(*) AS left_over FROM pg_proc
 WHERE pronamespace = 'public'::regnamespace AND proname IN ('my_login_state', 'login_access_check');
