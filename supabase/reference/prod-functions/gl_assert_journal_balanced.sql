CREATE OR REPLACE FUNCTION public.gl_assert_journal_balanced()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_journal_id uuid;
  v_debit numeric;
  v_credit numeric;
BEGIN
  v_journal_id := COALESCE(NEW.journal_id, OLD.journal_id);
  IF v_journal_id IS NULL THEN RETURN NULL; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.gl_journals WHERE id = v_journal_id) THEN
    RETURN NULL;
  END IF;
  SELECT COALESCE(SUM(debit),0), COALESCE(SUM(credit),0)
    INTO v_debit, v_credit
    FROM public.gl_lines WHERE journal_id = v_journal_id;
  IF v_debit IS DISTINCT FROM v_credit THEN
    RAISE EXCEPTION 'GL-01 balance violation: journal % debit=% credit=%',
      v_journal_id, v_debit, v_credit;
  END IF;
  RETURN NULL;
END;
$function$
