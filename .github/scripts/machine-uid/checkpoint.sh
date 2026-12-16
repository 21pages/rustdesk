set -euo pipefail
target=$1
while true; do
  if ((target == REBOOTS)); then
    if grep -q '^RD COMPLETE' progress.log; then
      test "$(grep -c '^RD boot=' progress.log)" = "$((REBOOTS+1))"
      break
    fi
  elif grep '^RD ' progress.log | grep -A2 "^RD boot=$target " | grep -q '^RD endingOK='; then
    break
  fi
  if grep -q '^RD FAIL' progress.log || ! kill -0 "$(cat test.pid)" 2>/dev/null; then
    echo 'VM test stopped before the checkpoint'
    exit 1
  fi
  sleep 5
done
grep '^RD ' progress.log | grep -A2 "^RD boot=$target "
