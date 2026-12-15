# The only payloads are constant commands and validated SSH aliases.
# OpenSSH passes a command string to the next shell. Quote it at every hop.
shell_quote() {
    quoted="'${1//\'/\'\\\'\'}'"
}

build_command() {
    local path=$1 payload=$2 mode=$3 index quoted
    local -a chain flags=(-a -t)
    if [[ $mode == check ]]; then flags=(-a -T -o BatchMode=yes); fi
    flags+=(-o StrictHostKeyChecking=yes -o EscapeChar=none -o ConnectTimeout=15)
    IFS=/ read -ra chain <<< "$path"
    for ((index=${#chain[@]}-1; index>=0; index--)); do
        command_argv=(ssh "${flags[@]}" "${chain[index]}" "$payload")
        shell_quote "$payload"
        payload="ssh ${flags[*]} ${chain[index]} $quoted"
        (( ${#payload} < 120000 )) || return 1
    done
    display_command=$payload
}

# Write each line under an independent lock so concurrent sessions cannot
# interleave fields. Verbose output is for the terminal only.
report() {
    local level=$1 name=$2 message=${3:-} stamp color='' reset=''
    printf -v stamp '%(%Y-%m-%d %H:%M:%S)T' -1
    if [[ -t 1 && ! -v NO_COLOR ]]; then
        case $level in
            SUCCESS) color=$'\e[32m' ;;
            ERROR|UNKNOWN) color=$'\e[31m' ;;
            SKIP|AUTH) color=$'\e[33m' ;;
            *) color=$'\e[36m' ;;
        esac
        reset=$'\e[0m'
    fi
    {
        flock 8 || die 'Cannot lock the log'
        if [[ $level != OUTPUT ]]; then
            printf '%s  %-8s %s%s\n' "$stamp" "$level" "$name" "${message:+  $message}" >> "$log" ||
                die "Cannot append to $log"
        fi
        printf '%s  %s%-8s%s %s%s\n' "$stamp" "$color" "$level" "$reset" "$name" "${message:+  $message}"
    } 8>"$session_dir/output.lock"
}

record_error() {
    local target=$1 line=$2
    printf '%s\n' "$line" >> "$error_file" || die "Cannot write $error_file"
    report ERROR "$target" "$line"
}

# ssh -G succeeds even for invented names. Require an explicit Host match
# or a HostName mapping. Ask the SSH client on the machine that owns the
# next alias, so Include directives are handled by OpenSSH on that machine.
check_route() {
    local target=$1 alias location='' output line found host mapped reason
    local -a hops
    IFS=/ read -ra hops <<< "$target"
    for alias in "${hops[@]}"; do
        if [[ -z $location ]]; then
            command_argv=(ssh -G -v "$alias")
        else
            build_command "$location" "LC_ALL=C ssh -G -v $alias" check || return 1
        fi
        if ! output=$(LC_ALL=C "${command_argv[@]}" </dev/null 2>&1); then
            reason=$(printf '%s\n' "$output" | LC_ALL=C tr -d '\000-\010\013-\037\177' | tail -n 1)
            record_error "$target" "SSH check failed on ${location:-localhost} for $alias: ${reason:-connection failed}"
            return 1
        fi
        found=0
        while IFS= read -r line; do
            line=${line%$'\r'}
            case $line in
                debug1:*'Applying options for '*)
                    host=${line##*Applying options for }
                    if [[ ${host,,} == "${alias,,}" ]]; then found=1; break; fi ;;
                'hostname '*)
                    mapped=${line#hostname }
                    if [[ -n $mapped && ${mapped,,} != "${alias,,}" ]]; then found=1; break; fi ;;
            esac
        done <<< "$output"
        if (( ! found )); then
            record_error "$target" "SSH alias '$alias' not configured on ${location:-localhost}"
            return 1
        fi
        location=${location:+$location/}$alias
    done
}

run_host() {
    local target=$1 seq=$2 started=$SECONDS status kind message session_pid='' stream
    local error_file="$error_dir/$run_id-$seq.log" detail=0
    trap 'if [[ -n $session_pid ]]; then kill -TERM "$session_pid" 2>/dev/null; wait "$session_pid"; fi; exit 130' INT TERM HUP
    report START "$target" "$action"
    check_route "$target" || return 1
    build_command "$target" "$operation" live || return 1
    # Give each worker its own PTY. The helper coordinates input across all
    # workers and emits only sanitized events, never a transcript of answers.
    exec {stream}< <(exec "$python" "$lib/session.py" "$session_dir" "$target" "$prompt" "$verbose" -- "${command_argv[@]}")
    session_pid=$!
    while IFS=' ' read -r kind message <&"$stream"; do
        case $kind in
            AUTH|OUTPUT) report "$kind" "$target" "$message" ;;
            DETAIL|ERROR)
                detail=1
                record_error "$target" "$message" ;;
        esac
    done
    exec {stream}<&-
    wait "$session_pid"; status=$?
    session_pid=''
    case $status in
        0) report SUCCESS "$target" "$((SECONDS-started))s" ;;
        255)
            report UNKNOWN "$target" "SSH connection failed or lost. Verify before retrying. $error_file"
            printf '%s\n' 'SSH exited 255. Remote outcome unconfirmed.' >> "$error_file" ;;
        *)
            if (( ! detail )); then record_error "$target" "Command exited $status"; fi
            report ERROR "$target" "Exit $status. Details in $error_file" ;;
    esac
    return "$status"
}

# Workers report completion individually. Do not introduce a fleet-wide
# barrier when a gateway finishes before the other independent servers.
schedule() {
    local -A running=() result=()
    local target depends pid status finished=0 good=0 failed=0 skipped=0
    local count=${#targets[@]} index=0
    trap 'stop_workers' INT HUP TERM
    report BEGIN "$action" "$count targets, up to $jobs concurrent"
    while (( finished < count )); do
        for target in "${targets[@]}"; do
            [[ ! ${result[$target]+x} ]] || continue
            depends=${parent[$target]:-}
            if [[ -n $depends ]]; then
                case ${result[$depends]:-} in
                    success) ;;
                    failed|skipped)
                        report SKIP "$target" "Dependency $depends did not succeed"
                        result[$target]=skipped
                        ((++finished, ++skipped))
                        continue ;;
                    *) continue ;;
                esac
            fi
            (( ${#running[@]} < jobs )) || break
            result[$target]=running
            ((++index))
            run_host "$target" "$index" &
            running[$!]=$target
        done
        if (( ${#running[@]} )); then
            wait -n -p pid "${!running[@]}"; status=$?
            [[ -n ${pid:-} ]] || die 'Lost track of an SSH session'
            target=${running[$pid]}
            unset 'running[$pid]'
            if (( status == 0 )); then
                result[$target]=success
                ((++good))
            else
                result[$target]=failed
                ((++failed))
            fi
            ((++finished))
        fi
    done
    trap - INT HUP TERM
    report SUMMARY "$action" "$count total | $good successful | $failed failed | $skipped skipped"
    (( failed == 0 && skipped == 0 ))
}

stop_workers() {
    trap '' INT HUP TERM
    if (( ${#running[@]} )); then
        kill -TERM "${!running[@]}" 2>/dev/null
        wait
    fi
    report UNKNOWN "$action" 'Interrupted. Check active servers before retrying.'
    exit 130
}

start_run() {
    local log=$state/octoapate.log run_id error_dir target
    local python=python3
    if [[ $lib == /usr/lib/octoapate ]]; then python=/usr/bin/python3; fi
    command -v ssh >/dev/null || die 'OpenSSH client is required'
    "$python" -c 'import pexpect' 2>/dev/null || die 'Install python3-pexpect to run SSH sessions'
    for target in "${targets[@]}"; do
        build_command "$target" "$operation" live || die "SSH path too long: $target"
    done
    mkdir -p -- "$state" || die "Cannot create $state"
    exec {run_fd}>"$state/run.lock" || die 'Cannot open run lock'
    flock -n "$run_fd" || die 'Another run is active'
    : >> "$log" || die "Cannot write $log"
    printf -v error_dir '%s/errors/%(%Y-%m-%d)T' "$state" -1
    mkdir -p -- "$error_dir" || die "Cannot create $error_dir"
    session_dir=$(mktemp -d "$state/.run.XXXXXXXX") || die 'Cannot create session directory'
    run_id=${session_dir##*.}
    trap 'rm -rf -- "$session_dir"' EXIT
    schedule
}
