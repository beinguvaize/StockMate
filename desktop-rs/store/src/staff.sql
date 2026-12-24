-- Who may use this PC, and their PINs (`staff.rs`). Rows are never removed: old bills name them.
CREATE TABLE staff (
  -- the number bills and shifts keep as cashier_id
  id          INTEGER PRIMARY KEY,
  user_id     TEXT NOT NULL UNIQUE,
  name        TEXT NOT NULL,
  roles       TEXT NOT NULL,
  permissions TEXT,
  -- 0 = switched off or removed by the shop
  is_on       INTEGER NOT NULL,
  -- the owner lets this person approve; an owner always may
  approver    INTEGER NOT NULL DEFAULT 0,
  -- scrambled; NULL = none set
  pin         TEXT,
  fails       INTEGER NOT NULL DEFAULT 0,
  wait_from   INTEGER,
  wait_until  INTEGER
);
-- Wrong tries where only a PIN is typed, so nobody knows whose it was meant to be.
CREATE TABLE staff_approvals (
  one        INTEGER PRIMARY KEY CHECK (one = 1),
  fails      INTEGER NOT NULL DEFAULT 0,
  wait_from  INTEGER,
  wait_until INTEGER
);
INSERT INTO staff_approvals (one) VALUES (1);
CREATE TABLE staff_log (
  id       INTEGER PRIMARY KEY,
  at_unix  INTEGER NOT NULL,
  what     TEXT NOT NULL,
  -- NULL = not known
  staff_id INTEGER,
  by_id    INTEGER
);
