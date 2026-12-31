# Till support notes

What to do when the desktop till does not open its data. The till shows a screen with a
red box and writes nothing (it only takes `till.lock`). Code: `desktop-rs/store/src/secure.rs`.

**Before anything else:** close the till and copy the whole data folder to another disk.
Work on the copy. Never delete, rename or "repair" the original.

- Data folder: `%LOCALAPPDATA%\bookledger\till` (macOS: `~/Library/Application Support/bookledger/till`).
- Key: Windows Credential Manager, Windows Credentials, name containing `bookledger-till` and
  `database-key`. It belongs to one Windows user on one PC. Do not remove it, and never ask
  for its value by phone, chat or mail.
- `bookledger-till.exe --status` says in words what is wrong. It shows no key. The till for shops has no
  console window, so a command window does not wait for it and shows the answer after the next prompt.
  In `cmd` this waits for it: `start /wait /b bookledger-till.exe --status`. To send the answer:
  `bookledger-till.exe --status > status.txt`.

## Files in the folder

| File | Meaning |
|---|---|
| `till.db` | All bills, encrypted. Also the list of bills waiting to be sent. |
| `till.db-wal` | Newest bills after a crash. It belongs to `till.db`: always copy both. |
| `last-bill` | The last bill and return number given out, kept outside `till.db`. No amounts, no names. Never delete it, and never copy it from another folder. |
| `till.db-shm`, `till.lock`, `till.closing` | Hold no data. |
| `till.db-journal` | SQLite's undo file. Normally not there. |
| `first-setup` | A first setup has started and not finished. |
| `setup-done` | The till has opened well at least once. The word `last-bill` in it means that file was there too. |
| `till.db.torn-<time>`, `till.db-journal.torn-<time>` | Put aside by the till: a first setup that a power cut damaged. There may be several. No bills in them. Leave them there. |
| `backup-state` | When each backup place last got a copy, and until when (`pause`) no more old copies are given up to make room there. No shop data. If it is lost, the till makes one backup more. |
| `till-config.txt` | Server settings, if set. |
| `till.log`, `till.old.log` | What went wrong on this till and when, in words. No names, amounts, PINs or keys. Ask the shop for both. |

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

## "Data is missing on this till"

The till writes every number it gives out into `last-bill`, outside `till.db`. The data ends before
that number, or its numbers cannot be read. If the till went on, two customers would get bills with
the same number, so it stops. The screen shows both numbers. The shop owner has to know: at least
one bill is missing in this data.

Two ways to get here:

- **An older copy of `till.db` was put back.** Usually many numbers are missing.
- **A power cut lost the last bill.** Then exactly one number is missing. That bill may have been
  printed. This should not happen on a healthy disk.

1. Look for the newer `till.db`: the files that were moved away, the recycle bin, a newer backup.
   Put that one back in the way described below. The till then opens by itself.
2. There is no newer one: pass the folder to the developers. The bills in between may be on the
   server, and the numbers must go on after the last one.

**Never delete, rename or edit `last-bill` to get past this screen.** It does work: the till makes the
file again from the data and sells. But then it gives out numbers that may already be on a printed
bill. There is no safe way to unblock the till by hand yet.

## "Check the last printed bill"

`last-bill` was missing or damaged, and the till made it again from the data. Nothing is wrong if
only that file was lost. But if `till.db` is an older copy, the till cannot tell any more. Compare the
number on the screen with the last bill that was printed:

- The paper shows no higher number: press F10. The till starts.
- "Your answer was not saved on this PC": the reason is in the same line. Press F10 again. If it
  stays, look at the reason first (disk full, folder read-only, another program using the file).
- The paper shows a higher number: do not press F10. Close the till and go on as above.

The question comes back at every start until F10 is pressed.

## "The till's data files do not belong together, or they are damaged"

`till.db` and `till.db-wal` are from different moments, or from different tills, or one of them is
damaged. Opened together they could become one damaged file. The till changed nothing.

1. Do not delete either file. The `-wal` can hold the newest bills.
2. Find the partner of each: `till.db` and `till.db-wal` that were in one folder at the same time.
   Put both of them back together.
3. If the partner is gone, or they did belong together, pass everything to the developers.

## Putting a copy of `till.db` back

What the till does, if someone puts files back by hand:

| What was put back | What the till does |
|---|---|
| An older `till.db`, with the newer `till.db-wal` still there | Stops: "do not belong together". |
| An older `till.db`, `last-bill` left alone | Stops: "Data is missing". |
| An older `till.db`, and `last-bill` deleted | Asks once to check the last printed bill. After F10 it sells, and **numbers repeat**. |
| The whole folder replaced by an older one | Sells without a word, and **numbers repeat**. The till cannot see it: `last-bill` is old too. |

So: never replace the whole folder, never delete `last-bill`, move the old `-wal` away first (keep it),
and always put back the newest copy there is.

The till cannot stop at these:

- `setup-done` deleted together with `last-bill`, and a `till.db` from before this version: no question.
- A till from before this version opens any two files, sells, and can be damaged by it.
- A `-wal` that such an older till wrote has no mark in it. The till then only checks that the two
  files together are not damaged.

- The till must be closed. Move the old `till.db`, `-wal`, `-shm` and `-journal` away together. Never
  put a copy beside a `-wal` or `-journal` that is not its own.
- The copy opens only with the key of the PC it came from.
- **The copy must be in WAL mode before it is put in place.** A file in SQLite's older mode is
  switched at the first open. That survives a till that is stopped halfway, but a power cut that
  tears the write still leads to the "key or damaged" screen.
- For the restore feature, when it is built: check the copy (`backup::check`), switch it to
  WAL mode in its own folder, close it, and only then move it into place.

## "Checking this till's data" at the start

Not an error. After a power cut or a sudden stop the whole data file is checked before it is opened:
under a second for 100 MB on a fast disk, longer on a slow one. Wait, and do not switch off the PC.
Closing the window is safe, but the check then goes on without a window until it ends, and the next
start may check again.

## "Not saved on this PC: the data was in use for too long"

The bill is still on screen and nothing was saved. Press Enter again. The till's own download and
sending let a bill go first, so this points to another program: a virus scanner, a sync or backup
tool on the data folder, or a second program that opened `till.db`.

## "The till is still closing"

The till's window was closed, but the program is still finishing: a check of the data that was running,
or a request to the server (up to 5 seconds). Close this message, wait a moment and start the till again.
If it stays for more than a few minutes, look in the Task Manager for `bookledger-till`, and restart the
PC rather than end it by hand. Do not delete anything in the data folder.

## The backup folder on a USB drive

(The daily backup has no screen yet, so no shop uses it.) The folder is `bookledger-backup` at the
top of the drive. Several tills can share one drive.

| File | Meaning |
|---|---|
| `drive-<id>.id` | Empty. The till knows the drive by this name, not by its letter. Without it the till says that the drive is not plugged in: choose the drive again. |
| `bookledger-till-<till>-<number>-<date>-<time>.db` | One copy, encrypted with that till's key. Up to 30 for each till, and any damaged ones, which do not count. |
| the same with `.part` | A copy that was cut off. It is not a backup. The next start of the till, or the next backup, removes it. |
| `bookledger-till-<till>.made` | The names of the copies made here. The till removes only files that are in it, and its own `.part` files. If it is lost or damaged, the next backup makes it again from the copies that pass the full check. |

- A drive that is too small for 30 copies keeps fewer: the oldest goes to make room for the new one, but
  never the newest good one. A copy that is known to be damaged goes before a good one. If the old copies together would not make enough room, none is removed and
  the till says that the disk is full: other files on the drive take the room. If something else
  takes the room that an old copy left, no other copy goes for a day, also if the till is started
  again. It still tries every half hour, so a copy is made as soon as there is room.
- More than 30 copies: the till was closed during the clean-up. It goes on with it at the next start.
- "Two drives look like the backup USB drive": one was copied from the other. Take one out, or choose
  the drive again.
- A copy opens only with the key of the till that made it. If that PC is gone, the key is gone from it
  too: see `docs/till-key-escrow.md`.
