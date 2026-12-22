#!/bin/bash
# When nativelink-unjam restarts NativeLink, and above all when it does not.
# Fakes curl, docker and the hints saver; needs bash and jq.
#   ansible/roles/nativelink/tests/nativelink-unjam.test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../files/nativelink-unjam"
t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
mkdir "$t/bin"
export PATH="$t/bin:$PATH" T

# The Nth look reads workers.N if there is one, else workers.
cat > "$t/bin/curl" <<'F'
#!/bin/bash
name="${!#}"; name="${name##*/}"
n=$(( $(cat "$T/n.$name" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/n.$name"
[ -e "$T/$name.$n" ] && exec cat "$T/$name.$n"
exec cat "$T/$name"
F
cat > "$t/bin/docker" <<'F'
#!/bin/bash
case "$1" in
  inspect) cat "$T/started" ;;
  restart) echo "$2" >> "$T/restarts" ;;
esac
F
# shellcheck disable=SC2016
printf '#!/bin/bash\necho saved >> "$T/saves"\n' > "$t/bin/save-hints"
chmod +x "$t/bin/curl" "$t/bin/docker" "$t/bin/save-hints"

workers() { # running, available KiB (of 15728640)
  echo "[{\"running_actions\":$1,\"platform_properties\":{\"memory_kb\":\"15728640\"},\"available_platform_properties\":{\"memory_kb\":\"$2\"}}]"
}
demand() { # seconds queued
  echo "[{\"queued_since_ms\":$(( ($(date +%s) - $1) * 1000 )),\"platform_properties\":{\"memory_kb\":\"14680064\"}}]"
}
started() { # seconds ago, as docker prints it
  jq -nr --argjson s "$1" 'now - $s | floor | todate | sub("Z"; ".123456789Z")' > "$T/started"
}
fail=0 cases=0
jam() { # a fresh case: 2026-12-22 21:49Z, nine 512 MiB reservations lost, a 14 GiB action queued
  cases=$((cases + 1)); T="$t/case$cases"; mkdir "$T"
  : > "$T/restarts"
  workers 0 11010048 > "$T/workers"; demand 1100 > "$T/demand"
  started 7200
}
check() { # name, restarts wanted, exit status wanted (0)
  local got rc=0
  SAMPLE_GAP=0 SAVE_HINTS="$t/bin/save-hints" bash "$script" > "$T/out" 2>&1 || rc=$?
  got="$(grep -c . "$T/restarts" || true)"
  if [ "$got" -eq "$2" ] && [ "$rc" -eq 0 ]; then echo "ok   $1"; else
    echo "FAIL $1: $got restarts, wanted $2; exit $rc"; cat "$T/out"; fail=1; fi
}

jam;                                             check "a leaked, idle worker and an old queue" 1
[ -e "$T/saves" ] || { echo "FAIL the learned sizes were not saved first"; fail=1; }
jam; workers 1 10485760 > "$T/workers";          check "an action is running" 0
jam; workers 1 10485760 > "$T/workers.3";        check "an action starts between the looks" 0
jam; workers 0 15728640 > "$T/workers";          check "nothing leaked: another kind of jam" 0
jam; demand 60 > "$T/demand";                    check "the queue is young" 0
jam; echo '[]' > "$T/demand";                    check "the queue is empty" 0
jam; echo '[]' > "$T/workers";                   check "no worker is connected" 0
jam; mv "$T/workers" "$T/gone";                  check "the admin API does not answer" 0
jam; echo 'oops' > "$T/demand";                  check "the admin API answers nonsense" 0
jam; started 5; check "it was restarted moments ago" 0

# The cause itself: the scheduler must wait for the worker's own answer, and the
# worker gives up an upload after 600 s (NativeLink's max_upload_timeout_s default).
wait_s="$(sed -n 's/^nativelink_worker_timeout_s: *//p' "$here/../defaults/main.yml")"
if [ "${wait_s:-0}" -gt 600 ] && grep -q 'worker_timeout_s: {{ nativelink_worker_timeout_s | int }}' "$here/../templates/nativelink.json5.j2"
then echo "ok   the scheduler outwaits the worker's upload ($wait_s s)"
else echo "FAIL worker_timeout_s must be over 600 and in nativelink.json5"; fail=1; fi
exit "$fail"
