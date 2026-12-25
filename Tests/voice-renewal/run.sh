#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bash -n ../../Scripts/Renew-Voice.command
python3 -I -B test_renewal.py
