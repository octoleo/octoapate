# Read inventory as data. No line is evaluated as a shell command.
declare -a servers=() lines=() parsed=() targets=()
declare -A listed=() selected=() parent=()

valid_path() {
    local LC_ALL=C
    [[ $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*(/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)*$ ]]
}

load_config() {
    local line item bad=0
    [[ -e $config ]] || return 0
    [[ -f $config && -r $config ]] || die "Cannot read $config"
    mapfile -t lines < "$config" || die "Cannot read $config"
    for line in "${lines[@]}"; do
        item=${line%%#*}
        item=${item#"${item%%[![:space:]]*}"}
        item=${item%"${item##*[![:space:]]}"}
        parsed+=("$item")
        [[ -n $item ]] || continue
        if ! valid_path "$item"; then
            printf '%s:%d: invalid SSH path %q\n' "$config" "${#parsed[@]}" "$item" >&2
            bad=1
        elif [[ ! ${listed[$item]+x} ]]; then
            servers+=("$item")
            listed[$item]=1
        fi
    done
    (( ! bad )) || die 'Correct the invalid entries before continuing'
}

edit_config() {
    local item idx line
    local -A remove=()
    (( ${#args[@]} )) || die "$action requires at least one path"
    mkdir -p -- "$config_dir" || die "Cannot create $config_dir"
    exec {edit_fd}>"$config_dir/edit.lock" || die 'Cannot open configuration lock'
    flock "$edit_fd" || die 'Cannot lock configuration'
    [[ ! -L $config ]] || die "Edit the symlink target manually to preserve $config"
    load_config
    for item in "${args[@]}"; do
        if [[ $action == add ]]; then
            [[ ! ${listed[$item]+x} ]] || continue
            listed[$item]=1
            lines+=("$item")
        else
            [[ ${listed[$item]+x} ]] || die "Not configured: $item"
            remove[$item]=1
        fi
    done
    tmp=$(mktemp "$config_dir/.servers.XXXXXXXX") || die 'Cannot create configuration'
    trap 'rm -f -- "$tmp"' EXIT
    {
        for idx in "${!lines[@]}"; do
            line=${lines[idx]}
            item=${parsed[idx]:-}
            if [[ -n $item && ${remove[$item]+x} ]]; then
                # Preserve inline notes as comments at their original indentation.
                [[ $line == *'#'* ]] || continue
                line="${line%%"$item"*}#${line#*#}"
            fi
            printf '%s\n' "$line" || die 'Cannot write configuration'
        done
    } > "$tmp" || die 'Cannot write configuration'
    mv -fT -- "$tmp" "$config" || die "Cannot replace $config"
    trap - EXIT
    printf 'Saved %s\n' "$config"
}

select_targets() {
    local item root_path ancestor
    (( ${#servers[@]} )) || die "No active servers in $config. Use octoapate add ALIAS."
    for item in "${args[@]}"; do
        [[ ${listed[$item]+x} ]] || die "Not configured: $item"
        selected[$item]=1
    done
    for item in "${servers[@]}"; do
        if (( ! ${#args[@]} )); then
            selected[$item]=1
        elif (( recursive )); then
            for root_path in "${args[@]}"; do
                if [[ $item == "$root_path/"* ]]; then selected[$item]=1; break; fi
            done
        fi
    done
    # Only selected ancestors are dependencies. Transit through a gateway
    # alone never adds that gateway to the maintenance set.
    for item in "${servers[@]}"; do
        [[ ${selected[$item]+x} ]] || continue
        targets+=("$item")
        ancestor=$item
        while [[ $ancestor == */* ]]; do
            ancestor=${ancestor%/*}
            if [[ ${selected[$ancestor]+x} ]]; then parent[$item]=$ancestor; break; fi
        done
    done
    operation='sudo apt update && sudo NEEDRESTART_MODE=a apt upgrade -y'
    if [[ $action == test ]]; then operation=true; fi
}
