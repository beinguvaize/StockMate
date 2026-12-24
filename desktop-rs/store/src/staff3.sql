-- Who closed the shift. NULL = not known: closed before this was kept.
ALTER TABLE shifts ADD COLUMN closed_by INTEGER;
