_wsl_auto_open() {
    local executable="$1"
    if [[ -z "$executable" ]]; then
        return 1
    fi
    if [[ ! -x "$executable" ]] && ! type -P "$executable" >/dev/null 2>&1; then
        if [[ "$executable" == "antigravity-ide" ]] && declare -F _antigravity_ide_client_executable >/dev/null; then
            executable="$(_antigravity_ide_client_executable)" || return 1
        elif [[ "$executable" == "code" ]] && declare -F _code_client_executable >/dev/null; then
            executable="$(_code_client_executable)" || return 1
        fi
    fi
    shift
    if [[ "${1:-}" == -* ]]; then
        "$executable" "$@"
        return $?
    fi
    if [[ -z "${WSL_INTEROP:-}" && -d /run/WSL ]]; then
        local interop
        interop="$(find /run/WSL -maxdepth 1 -name '*_interop' -type s 2>/dev/null | head -n 1)"
        [[ -n "$interop" ]] && export WSL_INTEROP="$interop"
    fi
    local folder_path="${1:-.}"
    if [[ "$folder_path" == "~"* ]]; then
        folder_path="${folder_path/#\~/$HOME}"
    fi
    if [[ -d "$folder_path" ]]; then
        local base_name ws_file=""
        base_name="$(basename "$(cd -- "$folder_path" >/dev/null 2>&1 && pwd -P)")"
        if [[ -f "$folder_path/$base_name.code-workspace" ]]; then
            ws_file="$folder_path/$base_name.code-workspace"
        else
            ws_file="$(find "$folder_path" -maxdepth 1 -type f -name '*.code-workspace' 2>/dev/null | sort | head -n 1)"
        fi
        [[ -n "$ws_file" ]] && folder_path="$ws_file"
    fi
    local is_file=false
    if [[ -f "$folder_path" ]]; then
        is_file=true
    fi
    if type wslpath >/dev/null 2>&1 && [[ "$folder_path" != \\\\* && "$folder_path" != //* && ! "$folder_path" =~ ^[a-zA-Z]: ]]; then
        folder_path="$(wslpath -a -w "$folder_path" 2>/dev/null || echo "$folder_path")"
    fi
    if [[ "$folder_path" == //wsl* ]]; then
        folder_path="\\\\${folder_path#//}"
        folder_path="${folder_path//\//\\}"
    fi
    local re_root='^\\\\wsl(\.localhost|\$)\\[^\\]+$'
    if [[ "$folder_path" =~ $re_root ]]; then
        folder_path="${folder_path}\\"
    fi
    local re='^\\\\wsl(\.localhost|\$)\\([^\\]+)\\(.*)$'
    if [[ "$folder_path" =~ $re ]]; then
        local distro_name="${BASH_REMATCH[2]}"
        local linux_path="/${BASH_REMATCH[3]//\\//}"
        if [[ "$is_file" == true ]]; then
            "$executable" --file-uri "vscode-remote://wsl+$distro_name$linux_path" "${@:2}" </dev/null
        else
            "$executable" --folder-uri "vscode-remote://wsl+$distro_name$linux_path" "${@:2}" </dev/null
        fi
    else
        "$executable" "$folder_path" "${@:2}" </dev/null
    fi
}

_code_server_executable() {
    find "$HOME/.vscode-server/bin" -name code-server -type f 2>/dev/null | head -n 1
}

code_install_extensions() {
    local executable
    executable="$(_code_server_executable)"
    if [[ -z "$executable" || ! -x "$executable" ]]; then
        return 1
    fi
    local installed
    installed="$("$executable" --list-extensions 2>/dev/null)"
    local ext
    for ext in "$@"; do
        if ! echo "$installed" | grep -qiFx "$ext"; then
            "$executable" --install-extension "$ext" 2>/dev/null || true
        fi
    done
}

code_install_extensions_from_txt() {
    local path="$1"
    if [[ -z "$path" || ! -f "$path" ]]; then
        return 1
    fi
    local extensions=()
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="$(echo "$line" | xargs)"
        [[ -n "$line" ]] && extensions+=("$line")
    done <"$path"
    code_install_extensions "${extensions[@]}"
}

_code_client_executable() {
    local candidates=(
        "/usr/bin/code"
        "/usr/local/bin/code"
        "/snap/bin/code"
        "/usr/share/code/bin/code"
    )
    local found
    for found in "${candidates[@]}"; do
        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
    done
    if [[ -n "${WSL_DISTRO_NAME:-}" || -n "${WSL_INTEROP:-}" ]]; then
        if [[ -n "${LOCALAPPDATA:-}" && -x "$LOCALAPPDATA/Programs/Microsoft VS Code/bin/code" ]]; then
            echo "$LOCALAPPDATA/Programs/Microsoft VS Code/bin/code"
            return 0
        fi
        found=$(find "/mnt/c/Program Files/Microsoft VS Code/bin" "/mnt/c/Program Files (x86)/Microsoft VS Code/bin" -maxdepth 1 -name "code" -type f 2>/dev/null | head -n 1)
        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
        found=$(find /mnt/c/Users/*/AppData/Local/Programs/Microsoft\ VS\ Code/bin -maxdepth 1 -name "code" -type f 2>/dev/null | head -n 1)
        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
    fi
    return 1
}

code_wsl_auto() {
    local executable
    executable="$(_code_client_executable)" || return 1
    _wsl_auto_open "$executable" "$@"
}

code_alias_to_auto_open_wsl() {
    [[ $- == *i* ]] || return 0
    local executable
    executable="$(_code_client_executable)" || return 0
    if [[ -n "$executable" ]]; then
        alias code="code_wsl_auto"
    fi
}

_antigravity_ide_client_executable() {
    local candidates=(
        "/usr/bin/antigravity-ide"
        "/usr/local/bin/antigravity-ide"
        "/snap/bin/antigravity-ide"
        "/usr/share/antigravity-ide/bin/antigravity-ide"
    )
    local found
    for found in "${candidates[@]}"; do
        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
    done
    if [[ -n "${WSL_DISTRO_NAME:-}" || -n "${WSL_INTEROP:-}" ]]; then
        if [[ -n "${LOCALAPPDATA:-}" && -x "$LOCALAPPDATA/Programs/Antigravity IDE/bin/antigravity-ide" ]]; then
            echo "$LOCALAPPDATA/Programs/Antigravity IDE/bin/antigravity-ide"
            return 0
        fi
        found=$(find "/mnt/c/Program Files/Antigravity IDE/bin" "/mnt/c/Program Files (x86)/Antigravity IDE/bin" -maxdepth 1 -name "antigravity-ide" -type f 2>/dev/null | head -n 1)
        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
        found=$(find /mnt/c/Users/*/AppData/Local/Programs/Antigravity\ IDE/bin -maxdepth 1 -name "antigravity-ide" -type f 2>/dev/null | head -n 1)
        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
    fi
    return 1
}

_antigravity_ide_server_executable() {
    find "$HOME/.antigravity-ide-server/bin" -name antigravity-ide-server -type f 2>/dev/null | head -n 1
}

antigravity_ide_install_extensions() {
    local executable
    executable="$(_antigravity_ide_server_executable)"
    if [[ -z "$executable" || ! -x "$executable" ]]; then
        return 1
    fi
    local installed
    installed="$("$executable" --list-extensions 2>/dev/null)"
    local ext
    for ext in "$@"; do
        if ! echo "$installed" | grep -qiFx "$ext"; then
            "$executable" --install-extension "$ext" 2>/dev/null || true
        fi
    done
}

antigravity_ide_install_extensions_from_txt() {
    local path="$1"
    if [[ -z "$path" || ! -f "$path" ]]; then
        return 1
    fi
    local extensions=()
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="$(echo "$line" | xargs)"
        [[ -n "$line" ]] && extensions+=("$line")
    done <"$path"
    antigravity_ide_install_extensions "${extensions[@]}"
}

antigravity_ide_uninstall_extension_all() {
    local executable
    executable="$(_antigravity_ide_server_executable)"
    if [[ -z "$executable" || ! -x "$executable" ]]; then
        return 1
    fi
    local prev_count=-1
    while true; do
        local installed=()
        local ext
        while IFS= read -r ext; do
            [[ "$ext" =~ ^[^[:space:]]+\.[^[:space:]]+$ ]] && installed+=("$ext")
        done < <("$executable" --list-extensions 2>/dev/null)
        if (( ${#installed[@]} == 0 || ${#installed[@]} == prev_count )); then
            break
        fi
        prev_count=${#installed[@]}
        local cli_args=()
        for ext in "${installed[@]}"; do
            cli_args+=(--uninstall-extension "$ext")
        done
        "$executable" "${cli_args[@]}" 2>/dev/null || true
    done
}

antigravity_ide_open_wsl_auto() {
    local executable
    executable="$(_antigravity_ide_client_executable)" || return 1
    _wsl_auto_open "$executable" "$@"
}

antigravity_ide_alias_to_open_wsl_auto() {
    [[ $- == *i* ]] || return 0
    local executable
    executable="$(_antigravity_ide_client_executable)" || return 0
    if [[ -n "$executable" ]]; then
        alias antigravity-ide="antigravity_ide_open_wsl_auto"
    fi
}
