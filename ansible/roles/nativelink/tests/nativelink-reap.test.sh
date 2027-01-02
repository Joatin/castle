#!/bin/bash
# What nativelink-reap ends, and above all that it never ends NativeLink.
# Fakes docker; the processes are real sleeps. Needs bash.
#   ansible/roles/nativelink/tests/nativelink-reap.test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
# The template's own values, as Ansible would fill them in.
sed -e 's/{{ nativelink_max_action_timeout_s }}/3600/g' -e "s/{{ '{{' }}/{{/; s/{{ '}}' }}/}}/" \
  "$here/../templates/nativelink-reap.j2" > "$t/reap"
bash -n "$t/reap"
mkdir "$t/bin"; export T="$t" PATH="$t/bin:$PATH"
cat > "$t/bin/docker" <<'F'
#!/bin/bash
case "$1" in inspect) cat "$T/main" ;; top) echo "PID PPID ELAPSED COMMAND"; cat "$T/top" ;; esac
F
chmod +x "$t/bin/docker"
p=()
for _ in 1 2 3 4 5; do sleep 60 & p+=($!); disown; done
echo "${p[0]}" > "$t/main"
cat > "$t/top" <<F
${p[0]} 1 90000 tini
${p[1]} ${p[0]} 90000 nativelink
${p[2]} ${p[1]} 1800 rustc
${p[3]} ${p[0]} 9000 postgres
${p[4]} ${p[3]} 9000 nativelink
F
GRACE=0 bash "$t/reap" > "$t/out"
sleep 0.3
fail=0
check() { # name, index, alive|gone
  local is=gone; kill -0 "${p[$2]}" 2> /dev/null && is=alive
  if [ "$is" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $is, wanted $3"; fail=1; fi
}
check "tini, the container's first process" 0 alive
check "NativeLink itself, as old as the container" 1 alive
check "an action still within its time" 2 alive
check "a Postgres left by a killed test" 3 gone
check "something else by NativeLink's name" 4 gone
kill "${p[@]}" 2> /dev/null || true
exit "$fail"
