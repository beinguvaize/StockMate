# Till support notes

What to do when the desktop till does not open its data. The till shows a screen with a
red box and writes nothing (it only takes `till.lock`). Code: `desktop-rs/store/src/secure.rs`.

**Before anything else:** close the till and copy the whole data folder to another disk.
Work on the copy. Never delete, rename or "repair" the original.

- Data folder: `%LOCALAPPDATA%\bookledger\till` (macOS: `~/Library/Application Support/bookledger/till`).
- Key: Windows Credential Manager, Windows Credentials, name containing `bookledger-till` and
  `database-key`. It belongs to one Windows user on one PC. Do not remove it, and never ask
  for its value by phone, chat or mail.
- `bookledger-till.exe --status` says in words what is wrong. It shows no key.

## Files in the folder

| File | Meaning |
|---|---|
| `till.db` | All bills, encrypted. Also the list of bills waiting to be sent. |
| `till.db-wal` | Newest bills after a crash. It belongs to `till.db`: always copy both. |
| `till.db-shm`, `till.lock` | Hold no data. |
| `till.db-journal` | SQLite's undo file. Normally not there. |
| `first-setup` | A first setup has started and not finished. |
| `setup-done` | The till has opened well at least once. |
| `till.db.torn-<time>`, `till.db-journal.torn-<time>` | Put aside by the till: a first setup that a power cut damaged. There may be several. No bills in them. Leave them there. |
| `till-config.txt` | Server settings, if set. |

## "The key ... does not open this till's data file, or the data file is damaged"

The till cannot tell these two apart. Check in this order:
(A new PC that never ran the till has no key at all and shows "its key is missing from this PC's
safe store" instead. Step 1 is the same.)

1. **Is it a new or reset PC, a new Windows user, or a folder copied from another PC?** Then the
   key is missing here and the file is probably fine. If the old PC still runs, use the till
   there. If not, the owner's spare key on the server is the way back, if the till was linked
   and signed in (`docs/till-key-escrow.md`). The till has no screen for that yet: pass it to
   the developers.
2. **Same PC and same Windows user?** The file is probably damaged at its start (disk fault, power
   cut, another program). Look at its size and date, and look for `till.db-wal`. Keep all of it
   and pass it to the developers. Check the disk before the PC is used again.
3. Bills already sent are on the server. Bills that were waiting are only in these files.

A first setup torn by a power cut does not show this screen: the till puts the torn file aside
and starts the setup again with the same key. It does so only with `first-setup` there, no
`setup-done`, no `-wal` with data, and a `till.db` of 4,096 bytes or less that the key does not open.

## "The data file is empty / missing but this till has been used before"

The key is on the PC and the data is not. Look for `till.db` in the recycle bin, in the antivirus
quarantine and in backups. If the screen says "may have been used before", ask if the till ever
made a bill: an older version may have been stopped during its very first start.

Only when the owner confirms that there is no data to save: move the folder away (do not delete
it) and remove the till's `database-key` entry from Credential Manager. The till then starts as new.

## "till.db-journal should not be there"

Opening the file with that undo file beside it could undo saved bills. Do not delete the undo file.
Copy the folder and pass it to the developers. The two undo files the till makes itself (first
setup, and the switch to WAL mode below) are dealt with by the till and never show this.

To check such an undo file the till makes a copy in the user's temp folder
(`bookledger-till-undo-<numbers>`: encrypted, no key in it) and removes it again. If the till is
stopped in that moment the copy stays; the next start after ten minutes removes it. It removes only
a folder that has the marker `.bookledger-undo-copy` and nothing but such copies in it. A data folder
must not have a name that starts with `bookledger-till-undo-`: the till refuses to start with it.

## Putting a copy of `till.db` back

- The till must be closed. Move the old `till.db`, `-wal`, `-shm` and `-journal` away together. Never
  put a copy beside a `-wal` or `-journal` that is not its own.
- The copy opens only with the key of the PC it came from.
- **The copy must be in WAL mode before it is put in place.** A file in SQLite's older mode is
  switched at the first open. That survives a till that is stopped halfway, but a power cut that
  tears the write still leads to the "key or damaged" screen.
- For the restore feature, when it is built: check the copy (`secure::check_backup`), switch it to
  WAL mode in its own folder, close it, and only then move it into place.
