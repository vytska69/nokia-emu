#!/bin/bash
# In GitHub Actions: show the end of a log as annotations of the job. They can be read without a login (check-runs API), logs cannot.
#   ios/scripts/ci-log.sh NAME FILE [notice|error]
[ -f "$2" ] || exit 0
python3 - "$1" "$2" "${3:-error}" <<'P'
import sys
name, path, level = sys.argv[1:]
text = open(path, errors='replace').read()[-24000:]
parts = [text[i:i + 4000] for i in range(0, len(text), 4000)]
for n, part in enumerate(parts, 1):
    part = part.replace('%', '%25').replace('\r', '').replace('\n', '%0A')
    print(f'::{level} title={name} {n}/{len(parts)}::{part}')
P
