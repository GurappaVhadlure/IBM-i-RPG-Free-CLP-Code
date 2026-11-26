#!/usr/bin/env python3
"""Quick connectivity test for PUB400 SSH access."""
import os
import sys
from dotenv import load_dotenv
import paramiko

load_dotenv()

HOST = os.environ.get("PUB400_HOST", "pub400.com")
PORT = int(os.environ.get("PUB400_PORT", "2222"))
USER = os.environ.get("PUB400_USER")
PASSWORD = os.environ.get("PUB400_PASSWORD")

if not USER or not PASSWORD or USER == "yourusername":
    print("ERROR: .env not filled in. Copy .env.example to .env and fill in your real PUB400 creds.")
    sys.exit(1)

client = paramiko.SSHClient()
client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
client.connect(HOST, port=PORT, username=USER, password=PASSWORD, timeout=20, look_for_keys=False, allow_agent=False)
print(f"Connected to {HOST}:{PORT} as {USER}")

stdin, stdout, stderr = client.exec_command('system "DSPLIBL"')
out = stdout.read().decode(errors="replace")
err = stderr.read().decode(errors="replace")
print("--- DSPLIBL stdout ---")
print(out)
print("--- DSPLIBL stderr ---")
print(err)

stdin, stdout, stderr = client.exec_command("pwd")
print("--- home dir (pwd) ---")
print(stdout.read().decode(errors="replace"))

client.close()
