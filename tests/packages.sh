#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -IB - <<'PY'
import runpy
candidate = runpy.run_path("lib/packages.py")["candidate"]
text = 'pkg:\n  Candidate: 1.2\n  Version table:\n     1.2 500\n        500 https://deb.debian.org/debian bookworm/main amd64 Packages\n'
assert candidate("pkg",text) == "pkg=1.2"
for invalid in [text.replace('https://deb.debian.org/debian','/var/lib/dpkg/status'), text.replace('Candidate: 1.2','Candidate: (none)'),text.replace('Candidate: 1.2','Candidate: 1.3')]:
    try: candidate("pkg",invalid)
    except ValueError: pass
    else: raise AssertionError(invalid)
PY
source hard/crowdsec.sh
systemctl() { [[ $* != "$fail" ]]; }
cscli() { [[ $* == 'lapi status' && $fail != lapi ]]; }
for fail in lapi 'start crowdsec' 'is-active --quiet crowdsec-firewall-bouncer'; do
    if verify_crowdsec; then exit 1; fi
done
fail=''
verify_crowdsec
echo 'package transaction fixtures: PASS'
