#!/usr/bin/env bash
# Inventory, planning and parallel execution against a local SSH double.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/src/octoapate
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'echo "Failed at line $LINENO" >&2; cat "$work/out" >&2' ERR
export HOME=$work XDG_CONFIG_HOME=$work/config XDG_STATE_HOME=$work/state
export PATH=$work/bin:$PATH
mkdir -p "$work/bin" "$HOME/.ssh/aliases" "$XDG_CONFIG_HOME/octoapate"
cfg=$XDG_CONFIG_HOME/octoapate/servers.conf
log=$XDG_STATE_HOME/octoapate/octoapate.log
check() {
    local expected=$1 status=0
    shift
    timeout 30 "$cli" "$@" > "$work/out" 2>&1 || status=$?
    [[ $expected == "$status" ]]
}
has() { grep -Fq -- "$1" "$work/out"; }

cat > "$work/bin/ssh" <<'SH'
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$HOME/attempts"
if [[ $1 == -G ]]; then
    echo "hostname $3"
    echo "debug1: config line 1: Applying options for *" >&2
    if [[ $3 != unknown* ]]; then
        echo "debug1: config line 2: Applying options for $3" >&2
    fi
    exit 0
fi
[[ $1 == -a && " $* " == *" StrictHostKeyChecking=yes "* ]]
shift 2
while [[ $1 == -o ]]; do shift 2; done
[[ $# == 2 ]]
export ROUTE=${ROUTE:+$ROUTE/}$1
case $2 in
    'LC_ALL=C ssh -G -v '*|'ssh -a '*)
        # Only dispatch our own SSH double for a hop, never a real sudo or apt.
        exec /bin/bash --noprofile --norc -c "$2" ;;
    true) echo "test $ROUTE" >> "$HOME/events"; exit 0 ;;
    'sudo apt update && sudo NEEDRESTART_MODE=a apt upgrade -y') ;;
    *) echo "unexpected command: $2"; exit 90 ;;
esac
echo "start $ROUTE" >> "$HOME/events"
case $ROUTE in
    slow|fast)
        if [[ -e $HOME/parallel ]]; then
            for ((i=0; i<100; ++i)); do
                [[ -f $HOME/slow && -f $HOME/fast ]] && break
                touch "$HOME/$ROUTE"
                sleep .03
            done
            [[ -f $HOME/slow && -f $HOME/fast ]] || exit 44
        fi
        if [[ $ROUTE == slow ]]; then sleep .2; fi ;;
    bad) echo 'E: release unavailable'; exit 100 ;;
    lost) echo 'Connection lost'; exit 255 ;;
esac
echo "done $ROUTE" >> "$HOME/events"
echo "raw $ROUTE"
SH
chmod +x "$work/bin/ssh"
check 0 --help
check 0 --version
has "$(cat VERSION)"
check 2
check 2 run --jobs 0
check 2 run --prompt absent
check 2 add 'foo;exit' bar
check 2 add --bad
check 2 add /abs
check 2 add foo//bar
check 2 add 'foo $(touch $HOME/pwned)'
cat > "$cfg" <<'DATA'
# inventory

    gw/app   # app note
  # disabled
gw
gw/app
  gw/db
other
DATA
check 0 list
diff -u <(printf '%s\n' gw/app gw gw/db other) "$work/out"
check 0 add other gw/app new
check 0 remove gw/app
diff -u - "$cfg" <<'DATA'
# inventory

    # app note
  # disabled
gw
  gw/db
other
new
DATA
check 2 remove gw absent
grep -qx 'gw' "$cfg"
check 2 run removed
echo 'untrusted; touch $HOME/pwned' >> "$cfg"
check 2
has 'servers.conf:9:'
[[ ! -e $HOME/pwned ]]
sed -i '$d' "$cfg"
check 0 run gw --recursive --dry-run
has 'gw/db'
has 'sudo apt update && sudo NEEDRESTART_MODE=a apt upgrade -y'
[[ $(grep -cF '[DRY RUN]' "$work/out") == 2 && ! -e $HOME/attempts && ! -e $log ]]
check 0 test gw/db
[[ $(<"$work/events") == 'test gw/db' ]]
cmp "$work/out" "$log"
check 0 add gw/app/db gw/app
check 0 run gw/app/db
[[ $(tail -n 2 "$work/events") == $'start gw/app/db\ndone gw/app/db' ]]
printf '%s\n' gw/app/db gw/app gw slow fast slow > "$cfg"
: > "$work/events"
touch "$HOME/parallel"
check 0 run --jobs 3 --verbose
has '5 successful'
has 'raw gw/app/db'
if grep -q 'raw ' "$log"; then exit 1; fi
grep ' gw' "$work/events" | diff -u - <(printf '%s\n' 'start gw' 'done gw' 'start gw/app' 'done gw/app' 'start gw/app/db' 'done gw/app/db')
rm "$HOME/parallel"
: > "$work/events"
check 0 run slow fast --jobs 1
diff -u "$work/events" <(printf '%s\n' 'start slow' 'done slow' 'start fast' 'done fast')
printf '%s\n' bad/app/db bad/app bad good lost unknown > "$cfg"
: > "$work/events"
check 1
has '1 successful | 3 failed | 2 skipped'
has "SSH alias 'unknown' not configured on localhost"
has 'E: release unavailable'
has 'UNKNOWN'
grep -RqF 'E: release unavailable' "$XDG_STATE_HOME/octoapate/errors"
if grep -q 'bad/' "$work/events"; then exit 1; fi
exec 9>"$XDG_STATE_HOME/octoapate/run.lock"
flock -n 9
check 2
has 'Another run is active'
exec 9>&-

printf 'Include aliases/*\nHost *\n' > "$HOME/.ssh/config"
printf 'Host office01 office02 !office03 office*\n' > "$HOME/.ssh/aliases/team"
source completions/octoapate
COMP_WORDS=(octoapate add off); COMP_CWORD=2; _octoapate
[[ ${COMPREPLY[*]} == 'office01 office02' ]]
COMP_WORDS=(octoapate run bad/); _octoapate
[[ ${COMPREPLY[*]} == 'bad/app/db bad/app' ]]
COMP_WORDS=(octoapate --prompt t); _octoapate
[[ ${COMPREPLY[*]} == terminal ]]
echo 'CLI, configuration, completion, locking, scheduling and logging passed'
python3 tests/session.py
