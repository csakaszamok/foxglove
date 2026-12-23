#!/bin/bash
# Runs a test on GitHub Actions and puts what failed (or, when all is well, its MEASURE lines and result) in an
# annotation: those can be read without signing in, the job's log cannot.   bash tests/ci.sh <name> <command...>
name=$1; shift
log=$(mktemp)
"$@" 2>&1 | tee "$log"
rc=${PIPESTATUS[0]}
if [ "$rc" = 0 ]; then
    kind=notice; text=$(grep -E '^(MEASURE|Results|[0-9]+ passed|passed )' "$log" | tail -c 3000)
else
    kind=error; text=$(grep '^FAIL' "$log" | cut -c1-600; grep -iE 'toomanyrequests|failed to resolve|unable to find|i/o timeout' "$log" | sort -u | head -4 | cut -c1-300; echo "--- the last lines"; tail -45 "$log" | cut -c1-220)
    text=$(printf %s "$text" | head -c 3800)
fi
text=${text//'%'/'%25'}; text=${text//$'\r'/}; text=${text//$'\n'/'%0A'}
echo "::$kind title=$name::$text"
rm -f "$log"
exit "$rc"
