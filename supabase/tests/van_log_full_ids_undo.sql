-- Undo of 20270270: the default as 20260521 made it.
SET LOCAL lock_timeout = '10s';
ALTER TABLE public.vehicle_stock_movements
  ALTER COLUMN id SET DEFAULT 'VSM-' || floor(extract(epoch FROM now())) || '-' || substr(md5(random()::text), 1, 6);
