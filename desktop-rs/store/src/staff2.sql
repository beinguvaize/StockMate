-- Wrong PINs for an approval count for the person who is signed in, no longer for the whole PC
-- (`staff::approver`).
ALTER TABLE staff ADD COLUMN ask_fails INTEGER NOT NULL DEFAULT 0;
ALTER TABLE staff ADD COLUMN ask_from INTEGER;
ALTER TABLE staff ADD COLUMN ask_until INTEGER;
DROP TABLE staff_approvals;
-- Who took the return. NULL = as the shift: from before one PC had more than one person in a shift.
ALTER TABLE returns ADD COLUMN cashier_id INTEGER;
