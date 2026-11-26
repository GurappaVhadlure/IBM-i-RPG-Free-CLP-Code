#!/usr/bin/env python3
"""One-time setup: compile the 4 test CL programs used to validate PGM_REFS.
Call chain:  TESTA -> TESTB -> TESTC
             TESTA -> TESTD -> TESTC   (diamond: TESTC reached twice)
Deploys into the user's existing current library (no CRTLIB - PUB400
users aren't authorized to create new libraries).
"""
import os
import sys
from pathlib import Path
from dotenv import load_dotenv
import paramiko

load_dotenv()
HOST = os.environ.get("PUB400_HOST", "pub400.com")
PORT = int(os.environ.get("PUB400_PORT", "2222"))
USER = os.environ.get("PUB400_USER")
PASSWORD = os.environ.get("PUB400_PASSWORD")
LIB = os.environ.get("PUB400_TESTLIB")  # must be an existing library you own

HERE = Path(__file__).parent
SOURCES = HERE / "sources"


def run(client, cmd, label=None):
    label = label or cmd
    stdin, stdout, stderr = client.exec_command(cmd)
    out = stdout.read().decode(errors="replace")
    err = stderr.read().decode(errors="replace")
    rc = stdout.channel.recv_exit_status()
    print(f"\n$ {label}  (rc={rc})")
    if out.strip():
        print(out)
    if err.strip():
        print("STDERR:", err)
    return rc


def main():
    if not USER or not PASSWORD or not LIB:
        print("ERROR: fill in PUB400_USER / PUB400_PASSWORD / PUB400_TESTLIB in .env "
              "(PUB400_TESTLIB must be a library you already have, e.g. your current library)")
        sys.exit(1)

    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    client.connect(HOST, port=PORT, username=USER, password=PASSWORD,
                    timeout=20, look_for_keys=False, allow_agent=False)
    print(f"Connected to {HOST}:{PORT} as {USER}, using library {LIB}")

    home_out, _, _ = "", "", ""
    stdin, stdout, stderr = client.exec_command("pwd")
    home = stdout.read().decode().strip()

    sftp = client.open_sftp()
    for name in ["testa", "testb", "testc", "testd"]:
        sftp.put(str(SOURCES / f"{name}.clle"), f"{home}/{name}.clle")

    for name in ["testc", "testd", "testb", "testa"]:
        pgm = name.upper()
        run(client, f'system "CRTBNDCL PGM({LIB}/{pgm}) SRCSTMF(\'{home}/{name}.clle\')"',
            f"CRTBNDCL {pgm}")

    sftp.close()
    client.close()
    print("\nSetup done.")


if __name__ == "__main__":
    main()
