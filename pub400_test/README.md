# PUB400 test harness for PGM_REFS

Tools used to actually test `../PGM_REFS/pgm_refs.sql` against a live IBM i
system (PUB400.COM), as its own README asked for. Found and fixed 3 real
bugs in the SQL (see "Bugs found" below) - the recursive/memoization logic
itself is now confirmed working on a real system.

## Setup

1. `cp .env.example .env` and fill in your PUB400 username/password and the
   library you want to use (your own current library, e.g. `VHADLG1` - you
   likely don't have authority to `CRTLIB` on PUB400).
2. `python3 -m venv .venv && source .venv/bin/activate && pip install paramiko python-dotenv`

## Files

- `connect_test.py` - sanity check: SSH in, run `DSPLIBL`.
- `setup_test_programs.py` + `sources/test[a-d].clle` - compiles 4 tiny CL
  programs with a deliberate "diamond" call graph (TESTA calls TESTC and
  TESTD; TESTD also calls TESTC) to exercise recursion *and* the
  memoization added in this fork (TESTC must only be expanded once).
- **`pgm_refs_cli.py`** - the actual reusable tool. Given any program/object
  already on PUB400, prints its full recursive call tree:
  ```
  python pgm_refs_cli.py --pgm TESTA
  python pgm_refs_cli.py --pgm MYSRVPGM --lib MYLIB --type *SRVPGM
  ```
  It deploys `../PGM_REFS/pgm_refs.sql` (patched with your real library/
  program names) via `RUNSQLSTM`, then exports the resulting `REFS` and
  `PGM_REFS_VISITED` tables via `CPYTOIMPF` and prints a tree, a visited-
  object list, and any `*ERROR` rows.
- `launch_tn5250j.sh`, `jdk/`, `tn5250j/` - a portable (no-sudo) Java +
  TN5250J so you can do PUB400's mandatory first-signon password change
  interactively. Gitignored (large binaries, just re-download if needed).

## Bugs found & fixed in pgm_refs.sql while testing on PUB400 (V7R5)

1. `PGM_REFS_VISITED` is 16 characters - Db2 for i auto-generates a short
   (<=10 char) system name for it, which CL commands like `CPYTOIMPF` need
   instead of the long SQL name. Fixed by pinning `FOR SYSTEM NAME PGMREFV`
   on that table.
2. `EXECUTE check_visited_stmt INTO AlreadyVisited USING ...` - a plain
   `EXECUTE` has no `INTO` clause for host variables in SQL PL (only
   `INTO SQL DESCRIPTOR ...` is valid there). Fixed by using a cursor
   (`OPEN ... USING` / `FETCH INTO` / `CLOSE`) for this singleton-row
   dynamic SELECT, same pattern as the existing `ref_cursor`.
3. `EXECUTE error_ins_stmt USING ..., '*ERROR', '*ERROR', '*ERROR'` - string
   literals aren't valid directly in an `EXECUTE ... USING` argument list;
   it needs variables. Fixed by introducing an `ErrMarker` variable.

None of these were recursion/memoization logic bugs - once fixed, the
procedure's actual call-graph walking and memoization were verified correct
on PUB400 (see `pgm_refs_cli.py --pgm TESTA` output: TESTC is reached via
both TESTA directly and via TESTD, but only expanded once).

(Not fixed here, just worth knowing: PUB400 users aren't authorized to
`CRTLIB`, and `RUNSQLSTM` run in batch rejects standalone `SELECT`
statements that return a result set - `pgm_refs_cli.py` works around the
latter by only running the CREATE PROCEDURE + CALL statements, not the
script's own example `SELECT`s, and fetching results via `CPYTOIMPF`
instead.)
