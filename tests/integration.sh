#!/usr/bin/env bash
# Run a real client and an unprivileged sshd over pipes, never on a TCP port.
# Use the installed CLI by default or set OCTOAPATE to the checkout executable.
set -euo pipefail
umask 077
(( EUID != 0 )) || { echo 'Run integration.sh as an ordinary user.' >&2; exit 1; }
cli=${OCTOAPATE:-octoapate}
base=$(mktemp -d /tmp/octoapate-ssh.XXXXXXXX)
cleanup() {
    local status=$?
    if (( status )); then
        for file in "$base"/{sshd.log,events,output}; do
            if [[ -f $file ]]; then cat "$file" >&2; fi
        done
    fi
    rm -rf -- "$base"
}
trap cleanup EXIT
export XDG_CONFIG_HOME=$base/config XDG_STATE_HOME=$base/state HOME=$base
export PATH=$base/bin:$PATH
unset SITE SSH_AUTH_SOCK SSH_AGENT_PID
mkdir -p "$base/bin" "$XDG_CONFIG_HOME/octoapate"
printf '%s\n' gateway gateway/internal01 > "$XDG_CONFIG_HOME/octoapate/servers.conf"

# The child accepts only the gateway's key. Each client knows only its own
# next hop. No listener, agent, system host keys or real client config.
for key in host desktop gateway; do
    ssh-keygen -q -t ed25519 -N '' -f "$base/$key"
done
echo "127.0.0.1 $(cat "$base/host.pub")" > "$base/known"
for pair in desktop:gateway gateway:internal01; do
    from=${pair%:*} to=${pair#*:}
    cat > "$base/$to.server" <<EOF
HostKey $base/host
AuthorizedKeysFile $base/$from.pub
StrictModes no
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitUserRC no
DisableForwarding yes
ForceCommand $base/dispatch $to
EOF
    cat > "$base/$from.client" <<EOF
Host $to
    HostName 127.0.0.1
    IdentityFile $base/$from
    IdentitiesOnly yes
    IdentityAgent none
    UserKnownHostsFile $base/known
    GlobalKnownHostsFile none
    StrictHostKeyChecking yes
    ProxyCommand /usr/sbin/sshd -i -f $base/$to.server -E $base/sshd.log
Host *
    ProxyCommand /bin/false
EOF
done

# Unprivileged sshd cannot chown remote PTYs on every runner. Strip -t at
# the test boundary only. The local session helper still runs a real PTY.
cat > "$base/bin/ssh" <<'EOF'
#!/bin/bash
set -eu
args=() check_agent=yes
for arg in "$@"; do
    case "$arg" in
        -t|-tt) continue ;;
        -a|-G) check_agent=no ;;
    esac
    args+=("$arg")
done
if [[ $check_agent == yes ]]; then
    echo "Agent forwarding must be disabled" >&2
    exit 99
fi
exec /usr/bin/ssh -T -F "${0%/bin/ssh}/${SITE:-desktop}.client" "${args[@]}"
EOF
cat > "$base/dispatch" <<'EOF'
#!/bin/bash
set -eu
export SITE=$1 HOME=${0%/*}
export PATH=$HOME/bin
unset SSH_AUTH_SOCK SSH_AGENT_PID
# Never let a regression select the machine's real package tools.
case "$SSH_ORIGINAL_COMMAND" in *'/sudo '*|*'/apt '*) exit 97 ;; esac
exec /bin/bash --norc --noprofile -c "$SSH_ORIGINAL_COMMAND"
EOF
cat > "$base/bin/sudo" <<'EOF'
#!/bin/bash
set -eu
printf '%s %s\n' "$SITE" "$*" >> "$HOME/events"
case "$*" in
    'apt update')
        if [[ $SITE == internal01 && -f $HOME/fail ]]; then
            echo 'fixture update refused' >&2
            exit 100
        fi ;;
    'NEEDRESTART_MODE=a apt upgrade -y') ;;
    *) exit 96 ;;
esac
echo "fixture reply from $SITE"
EOF
chmod 700 "$base"/{dispatch,bin/{ssh,sudo}}
# Restrict the forced command's PATH to the SSH wrapper, the test double
# and read-only text tools used to check a gateway's alias configuration.
for tool in grep sed awk; do
    ln -s "/usr/bin/$tool" "$base/bin/$tool"
done

check() {
    timeout 45 "$cli" "$@" > "$base/output" 2>&1
}
check test gateway/internal01
[[ ! -e $base/events ]]
check run --verbose
grep -Fq 'fixture reply from internal01' "$base/output"
diff -u - "$base/events" <<'EOF'
gateway apt update
gateway NEEDRESTART_MODE=a apt upgrade -y
internal01 apt update
internal01 NEEDRESTART_MODE=a apt upgrade -y
EOF

# Failure of the child's update must reach the desktop and stop the upgrade.
touch "$base/fail"
: > "$base/events"
status=0
check run gateway/internal01 || status=$?
[[ $status == 1 && $(<"$base/events") == 'internal01 apt update' ]]
grep -Fq 'fixture update refused' "$base/output"
grep -Fq 'Exit 100' "$base/output"
grep -RFq 'fixture update refused' "$XDG_STATE_HOME/octoapate/errors/"

# A real ssh -G falls back to the argument when the parent has no alias.
# This must be diagnosed at the gateway, before launching the child.
printf '%s\n' 'gateway/missing' >> "$XDG_CONFIG_HOME/octoapate/servers.conf"
: > "$base/events"
status=0
check run gateway/missing || status=$?
[[ $status == 1 && ! -s $base/events ]]
grep -Fq "SSH alias 'missing' not configured on gateway" "$base/output"
echo 'Direct and nested OpenSSH checks passed'
