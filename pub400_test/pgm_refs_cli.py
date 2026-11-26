#!/usr/bin/env python3
"""
pgm_refs_cli.py - Get the full recursive call chain of an IBM i program
(or *SRVPGM/*MODULE/*QRYDFN/*SQLPKG) via the PGM_REFS SQL procedure
(../PGM_REFS/pgm_refs.sql), which drives DSPPGMREF under the hood.

USAGE
    python pgm_refs_cli.py --pgm TESTA
    python pgm_refs_cli.py --pgm TESTA --lib VHADLG1
    python pgm_refs_cli.py --pgm MYSRVPGM --type *SRVPGM --maxdepth 20

Credentials and defaults come from .env (copy .env.example -> .env and fill in):
    PUB400_HOST, PUB400_PORT, PUB400_USER, PUB400_PASSWORD, PUB400_TESTLIB

What it does, each run:
    1. Connects over SSH.
    2. Uploads PGM_REFS/pgm_refs.sql (patched with the real library/program)
       and runs it with RUNSQLSTM - this (re)creates the PGM_REFS_INIT and
       PGM_REFS procedures (CREATE OR REPLACE, so safe to re-run) and then
       calls them for your program, which resets and rebuilds the REFS /
       PGM_REFS_VISITED tables in that library.
    3. Exports both tables to CSV via CPYTOIMPF and downloads them.
    4. Prints a call tree, a flat table, the visited-object list, and any
       *ERROR rows (DSPPGMREF failures - usually a missing library in your
       library list).
"""
import argparse
import csv
import os
import sys
from pathlib import Path
from dotenv import load_dotenv
import paramiko

load_dotenv()

HERE = Path(__file__).parent
REPO_ROOT = HERE.parent
PGM_REFS_SQL = REPO_ROOT / "PGM_REFS" / "pgm_refs.sql"

# Short (<=10 char) system name pinned in pgm_refs.sql's FOR SYSTEM NAME clause.
VISITED_SYSTEM_NAME = "PGMREFV"


def run(client, cmd, label=None, quiet=False):
    label = label or cmd
    stdin, stdout, stderr = client.exec_command(cmd)
    out = stdout.read().decode(errors="replace")
    err = stderr.read().decode(errors="replace")
    rc = stdout.channel.recv_exit_status()
    if not quiet:
        print(f"$ {label}  (rc={rc})")
        if rc != 0 and err.strip():
            print("  " + "\n  ".join(err.strip().splitlines()))
    return out, err, rc


def read_csv_rows(path):
    if not path.exists():
        return []
    with open(path, newline="", encoding="cp1252", errors="replace") as f:
        return list(csv.reader(f))


def print_tree(refs_rows, root_lib, root_pgm):
    # refs_rows: DEPTH, CALLER_LIBRARY, CALLER_NAME, CALLER_TYPE, CALLER_TEXT,
    #            USES_LIBRARY, USES_NAME, USES_TYPE
    #
    # NOTE: DSPPGMREF reports USES_LIBRARY as the symbolic library the
    # reference was coded with (often '*LIBL'), but once that object is
    # itself expanded as a caller its CALLER_LIBRARY is the *resolved*
    # real library name. So the two won't textually match - key the tree
    # purely on object NAME (+ type) for display purposes; good enough
    # since names are effectively unique within one run's scope.
    children = {}
    for row in refs_rows:
        if len(row) < 8:
            continue
        depth, clib, cname, ctype, ctext, ulib, uname, utype = row[:8]
        key = cname.strip()
        children.setdefault(key, []).append((ulib.strip(), uname.strip(), utype.strip()))

    seen_in_tree = set()

    def walk(lib, name, indent):
        label = f"{lib}/{name}"
        if name in seen_in_tree:
            print(f"{indent}{label}  (already shown above - diamond/cycle)")
            return
        seen_in_tree.add(name)
        print(f"{indent}{label}")
        for ulib, uname, utype in children.get(name, []):
            if utype == "*ERROR":
                print(f"{indent}    !! ERROR expanding: {uname} ({ulib})")
                continue
            walk(ulib, uname, indent + "    ")

    walk(root_lib, root_pgm, "")


def main():
    ap = argparse.ArgumentParser(description="Get the recursive call chain of an IBM i program via PGM_REFS/DSPPGMREF.")
    ap.add_argument("--pgm", required=True, help="Program/object name to start from")
    ap.add_argument("--lib", default=os.environ.get("PUB400_TESTLIB"),
                     help="Library the program lives in (default: PUB400_TESTLIB from .env)")
    ap.add_argument("--type", default="*PGM", help="Object type (default *PGM)")
    ap.add_argument("--refslib", default=None, help="Library to hold REFS/PGM_REFS_VISITED tables (default: same as --lib)")
    ap.add_argument("--maxdepth", type=int, default=999, help="Recursion depth safety cap (default 999)")
    args = ap.parse_args()

    host = os.environ.get("PUB400_HOST", "pub400.com")
    port = int(os.environ.get("PUB400_PORT", "2222"))
    user = os.environ.get("PUB400_USER")
    password = os.environ.get("PUB400_PASSWORD")
    refslib = args.refslib or args.lib

    if not user or not password or not args.lib:
        print("ERROR: fill in PUB400_USER / PUB400_PASSWORD / PUB400_TESTLIB in .env, "
              "or pass --lib explicitly.")
        sys.exit(1)

    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    print(f"Connecting to {host}:{port} as {user} ...")
    client.connect(host, port=port, username=user, password=password,
                    timeout=20, look_for_keys=False, allow_agent=False)

    _, _, _ = run(client, "pwd", quiet=True)
    stdin, stdout, stderr = client.exec_command("pwd")
    home = stdout.read().decode().strip()

    sftp = client.open_sftp()

    # 1. Build the real-value script: setup procedures + run for this program.
    sql_text = PGM_REFS_SQL.read_text()
    sql_text = sql_text.replace("YOURLIB", refslib)
    # Only the first CALL (pgm_refs_init) just needs the lib; the second
    # (pgm_refs) needs the actual program name substituted too.
    sql_text = sql_text.replace("YOURPGM", args.pgm)
    if args.type != "*PGM":
        sql_text = sql_text.replace(
            f"call pgm_refs('{refslib}', '{args.pgm}', '*PGM', 0, '{refslib}');",
            f"call pgm_refs('{args.lib}', '{args.pgm}', '{args.type}', 0, '{refslib}', {args.maxdepth});"
        )
    # RUNSQLSTM (batch) rejects standalone SELECT statements that return a
    # result set - the script's own "CHECK FOR ERRORS" / "SEE THE RESULTS"
    # example SELECTs are meant for interactive STRSQL/ACS use. We fetch
    # results ourselves via CPYTOIMPF below, so just drop everything from
    # that point on (the two CREATE PROCEDUREs + two CALLs above it are all
    # we need RUNSQLSTM to execute).
    cut_marker = "-- 4. CHECK FOR ERRORS"
    cut_at = sql_text.find(cut_marker)
    if cut_at != -1:
        sql_text = sql_text[:cut_at]
    remote_sql = f"{home}/pgm_refs_run.sql"
    local_sql = HERE / "_pgm_refs_run.sql"
    local_sql.write_text(sql_text)
    sftp.put(str(local_sql), remote_sql)

    # 2. Run it.
    print(f"\nRunning PGM_REFS against {args.lib}/{args.pgm} ({args.type}), results in {refslib} ...")
    run(client, f'system "RUNSQLSTM SRCSTMF(\'{remote_sql}\') COMMIT(*NONE)"', "RUNSQLSTM")

    # 3. Export results.
    refs_csv = HERE / "_refs_out.csv"
    visited_csv = HERE / "_visited_out.csv"
    run(client,
        f'system "CPYTOIMPF FROMFILE({refslib}/REFS) TOSTMF(\'{home}/refs_out.csv\') '
        f'MBROPT(*REPLACE) STMFCODPAG(*PCASCII) RCDDLM(*CRLF) DTAFMT(*DLM)"',
        "export REFS")
    run(client,
        f'system "CPYTOIMPF FROMFILE({refslib}/{VISITED_SYSTEM_NAME}) TOSTMF(\'{home}/visited_out.csv\') '
        f'MBROPT(*REPLACE) STMFCODPAG(*PCASCII) RCDDLM(*CRLF) DTAFMT(*DLM)"',
        "export PGM_REFS_VISITED")
    try:
        sftp.get(f"{home}/refs_out.csv", str(refs_csv))
    except FileNotFoundError:
        refs_csv = None
    try:
        sftp.get(f"{home}/visited_out.csv", str(visited_csv))
    except FileNotFoundError:
        visited_csv = None

    sftp.close()
    client.close()

    # 4. Report.
    refs_rows = read_csv_rows(refs_csv) if refs_csv else []
    visited_rows = read_csv_rows(visited_csv) if visited_csv else []

    errors = [r for r in refs_rows if len(r) >= 8 and r[5].strip() == "*ERROR"]

    print("\n" + "=" * 60)
    print(f"CALL TREE for {args.lib}/{args.pgm} ({args.type})")
    print("=" * 60)
    if refs_rows:
        print_tree(refs_rows, args.lib, args.pgm)
    else:
        print("(no rows in REFS - program may have no external refs, or the run failed)")

    print("\n" + "-" * 60)
    print(f"Objects visited/expanded ({len(visited_rows)}):")
    for row in visited_rows:
        if len(row) >= 3:
            print(f"  {row[0].strip()}/{row[1].strip()} ({row[2].strip()})")

    if errors:
        print("\n" + "!" * 60)
        print(f"DSPPGMREF ERRORS ({len(errors)}) - check your library list:")
        for row in errors:
            print(f"  depth {row[0]} {row[1].strip()}/{row[2].strip()}: {row[4].strip()}")

    print(f"\nRaw CSVs: {refs_csv}, {visited_csv}")


if __name__ == "__main__":
    main()
