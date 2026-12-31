CREATE OR REPLACE FUNCTION public.purchase_line_input_gst(p purchases)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_bill_total_with_gst (20270163). The GST on this line that the shop
-- claims back as input tax credit, else 0. Only a line saved by an app that
-- asked "Prices on the bill are" (its total holds the GST), whose saved
-- verdict says ITC is claimable (a REGULAR shop, a supplier with a valid
-- GSTIN: purchase_line_tax_verdict), with a positive total. Never more than
-- the total.
SELECT CASE
         WHEN COALESCE(p.total_amount, 0) > 0
          AND p.prices_include_gst IS NOT NULL
          AND p.itc_eligible IS TRUE
         THEN LEAST(p.total_amount, GREATEST(0, ROUND(COALESCE(p.cgst_amount, 0) + COALESCE(p.sgst_amount, 0)
                                                      + COALESCE(p.igst_amount, 0), 2)))
         ELSE 0
       END
$function$
