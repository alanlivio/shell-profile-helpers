_dotfiles_detect_os() {
    if [[ -n "${WSL_DISTRO_NAME:-}" ]] || grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
        printf '%s\n' "wsl"
    else
        printf '%s\n' "ubu"
    fi
}

_dotfiles_var_lookup() {
    local var_name="$1" home_dir="$2"
    if [[ "$var_name" == "XDG_CONFIG_HOME" && -z "${XDG_CONFIG_HOME:-}" ]]; then
        printf '%s\n' "${home_dir}/.config"
        return 0
    fi
    if [[ -n "${!var_name:-}" ]]; then
        printf '%s\n' "${!var_name}"
        return 0
    fi
    if [[ ( "$var_name" == "WINHOME" || "$var_name" == "ONEDRIVE" ) && -x /mnt/c/Windows/system32/cmd.exe ]] && command -v wslpath >/dev/null 2>&1; then
        local dos_var="USERPROFILE"
        [[ "$var_name" == "ONEDRIVE" ]] && dos_var="ONEDRIVE"
        local dos_val
        dos_val="$(/mnt/c/Windows/system32/cmd.exe /C "echo %${dos_var}%" 2>/dev/null | tr -d '\r')"
        if [[ -n "$dos_val" && "$dos_val" != "%${dos_var}%" ]]; then
            wslpath "$dos_val"
            return 0
        fi
    fi
    printf '%s\n' ""
}

_dotfiles_expand_target() {
    local p="$1"
    local home_dir="${HOME:-$(cd ~ && pwd -P)}"
    local tilde='~'
    if [[ "$p" == "$tilde" ]]; then
        p="$home_dir"
    elif [[ "$p" == "${tilde}/"* ]]; then
        p="${home_dir}/${p:2}"
    fi
    local var_name var_val
    while [[ "$p" =~ \$\{([A-Za-z_][A-Za-z0-9_]*)\} ]]; do
        var_name="${BASH_REMATCH[1]}"
        var_val="$(_dotfiles_var_lookup "$var_name" "$home_dir")"
        p="${p//\$\{$var_name\}/$var_val}"
    done
    while [[ "$p" =~ \$([A-Za-z_][A-Za-z0-9_]*) ]]; do
        var_name="${BASH_REMATCH[1]}"
        var_val="$(_dotfiles_var_lookup "$var_name" "$home_dir")"
        p="${p//\$$var_name/$var_val}"
    done
    if [[ "$p" != "/" ]]; then
        p="${p%/}"
    fi
    printf '%s\n' "$p"
}

_dotfiles_find_manifest() {
    local arg="${1:-}"
    local candidate=""
    if [[ -n "$arg" ]]; then
        candidate="$(_dotfiles_expand_target "$arg")"
        if [[ -d "$candidate" ]]; then
            candidate="${candidate%/}/dotfiles.json"
        fi
    elif [[ -n "${DOTFILES:-}" ]]; then
        candidate="$(_dotfiles_expand_target "$DOTFILES")/dotfiles.json"
    else
        candidate="${HOME}/src/dotfiles/dotfiles.json"
    fi
    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$candidate"
    else
        printf '%s\n' "$candidate"
    fi
}

_dotfiles_require_jq() {
    if ! command -v jq >/dev/null 2>&1; then
        log_error "jq is not installed (run: sudo apt install -y jq)" >&2
        return 1
    fi
}

_dotfiles_parse_manifest() {
    local manifest="$1"
    local target_os="${2:-$(_dotfiles_detect_os)}"
    _dotfiles_require_jq || return 1
    jq -r --arg tos "$target_os" '
        to_entries[] |
        .key as $os |
        if (["win","wsl","ubu"] | index($os)) == null then
            error("Unsupported OS section: \($os)")
        else . end |
        select($tos == "all" or $os == $tos) |
        .value | to_entries[] |
        .key as $method |
        if (["hlink","junction","symlink","copy"] | index($method)) == null then
            error("Unsupported method: \($os).\($method)")
        else . end |
        .value | to_entries[] |
        .key as $target |
        .value as $spec |
        (if ($spec | type) == "string" then
            { src: $spec, sudo: false, mode: "" }
         elif ($spec | type) == "object" and (($spec.src // "") != "") then
            { src: $spec.src, sudo: ($spec.sudo // false), mode: ($spec.mode // "") }
         else
            error("Invalid spec for \($target) in \($os).\($method)")
         end) |
        [$os, $method, $target, .src, (.sudo | tostring), (.mode | tostring)] | join("\u001f")
    ' "$manifest"
}

_dotfiles_upsert_json() {
    local manifest="$1" os_name="$2" method="$3" target_key="$4" src_rel="$5" sudo_flag="${6:-false}" mode_val="${7:-}"
    _dotfiles_require_jq || return 1
    local parent tmp_file
    parent="$(dirname "$manifest")"
    [[ -n "$parent" && ! -d "$parent" ]] && mkdir -p "$parent"
    [[ ! -f "$manifest" || ! -s "$manifest" ]] && printf '{}\n' > "$manifest"

    tmp_file="$(mktemp)"
    if jq --indent 2 \
        --arg o "$os_name" \
        --arg m "$method" \
        --arg k "$target_key" \
        --arg s "$src_rel" \
        --arg sf "$sudo_flag" \
        --arg mv "$mode_val" '
        .[$o][$m][$k] = (
            if ($sf == "true" or $mv != "") then
                ({ src: $s }
                 + (if $mv != "" then { mode: $mv } else {} end)
                 + (if $sf == "true" then { sudo: true } else {} end))
            else
                $s
            end
        )
    ' "$manifest" > "$tmp_file"; then
        mv "$tmp_file" "$manifest"
    else
        rm -f "$tmp_file"
        return 1
    fi
}

_dotfiles_norm_posix() {
    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$1"
    else
        printf '%s\n' "${1%/}"
    fi
}

_dotfiles_resolve_source() {
    local dotfiles_dir="$1" src_spec="$2"
    local tilde='~'
    if [[ "$src_spec" == \$* || "$src_spec" == /* || "$src_spec" == "$tilde" || "$src_spec" == "${tilde}/"* ]]; then
        _dotfiles_norm_posix "$(_dotfiles_expand_target "$src_spec")"
    else
        _dotfiles_norm_posix "${dotfiles_dir}/${src_spec}"
    fi
}

_dotfiles_inspect_entry() {
    local method="$1" src="$2" dst="$3" mode="${4:-}"
    if [[ ! -e "$src" && ! -L "$src" ]]; then
        printf 'MISSING-SRC\tsource missing\n'
        return 0
    fi

    case "$method" in
        symlink)
            if [[ -L "$dst" ]]; then
                local raw_link resolved_link norm_src
                raw_link="$(readlink "$dst")"
                if [[ "$raw_link" != /* ]]; then
                    raw_link="$(dirname "$dst")/$raw_link"
                fi
                resolved_link="$(_dotfiles_norm_posix "$raw_link")"
                norm_src="$(_dotfiles_norm_posix "$src")"
                if [[ "$resolved_link" == "$norm_src" ]]; then
                    printf 'OK\tsymlink\n'
                else
                    printf 'WRONG-TARGET\tpoints to %s\n' "$raw_link"
                fi
            elif [[ ! -e "$dst" ]]; then
                printf 'MISSING\ttarget missing\n'
            else
                printf 'NOT-LINKED\tunlinked path exists\n'
            fi
            ;;
        hlink)
            if [[ -L "$dst" ]]; then
                printf 'WRONG-TYPE\ttarget is a symlink instead of hardlink\n'
            elif [[ ! -e "$dst" ]]; then
                printf 'MISSING\ttarget missing\n'
            elif [[ -d "$dst" ]]; then
                printf 'WRONG-TYPE\ttarget is a directory\n'
            elif [[ "$dst" -ef "$src" ]]; then
                printf 'OK\thardlink\n'
            elif [[ -f "$src" ]] && cmp -s "$dst" "$src"; then
                printf 'BROKEN-HLINK\tidentical content\n'
            else
                printf 'BROKEN-HLINK\tmodified content\n'
            fi
            ;;
        copy)
            if [[ -L "$dst" ]]; then
                printf 'WRONG-TYPE\ttarget is a symlink instead of copied file\n'
            elif [[ ! -e "$dst" ]]; then
                printf 'MISSING\ttarget missing\n'
            elif [[ -d "$dst" ]]; then
                printf 'WRONG-TYPE\ttarget is a directory\n'
            elif [[ ! -f "$src" ]] || ! cmp -s "$dst" "$src"; then
                printf 'DRIFTED\tcontent differs\n'
            else
                if [[ -n "$mode" ]]; then
                    local expected_oct actual_oct
                    expected_oct="${mode#0}"
                    actual_oct="$(stat -c '%a' "$dst" 2>/dev/null || true)"
                    if [[ -n "$actual_oct" && "$actual_oct" != "$expected_oct" && "0$actual_oct" != "$mode" ]]; then
                        printf 'DRIFTED\tmode %s != %s\n' "$actual_oct" "$mode"
                        return 0
                    fi
                fi
                printf 'OK\tcopy\n'
            fi
            ;;
        junction)
            printf 'INVALID\tjunction is Windows-only\n'
            ;;
        *)
            printf 'INVALID\tunknown method %s\n' "$method"
            ;;
    esac
}

_dotfiles_unique_backup() {
    local dst="$1"
    local candidate="${dst}.bak"
    local idx=1
    while [[ -e "$candidate" || -L "$candidate" ]]; do
        candidate="${dst}.bak.${idx}"
        idx=$((idx + 1))
    done
    printf '%s\n' "$candidate"
}

_dotfiles_apply_entry() {
    local method="$1" src="$2" dst="$3" sudo_flag="${4:-false}" mode="${5:-}" dry_run="${6:-false}"
    local inspected status detail
    inspected="$(_dotfiles_inspect_entry "$method" "$src" "$dst" "$mode")"
    status="${inspected%%$'\t'*}"
    detail="${inspected#*$'\t'}"

    if [[ "$status" == "OK" ]]; then
        printf 'OK\n'
        return 0
    fi
    if [[ "$status" == "MISSING-SRC" || "$status" == "INVALID" ]]; then
        printf '%s\n' "$detail"
        return 1
    fi
    if [[ "$dry_run" == "true" ]]; then
        printf 'WOULD-APPLY (%s)\n' "$status"
        return 0
    fi

    local parent backup=""
    parent="$(dirname "$dst")"

    if [[ "$sudo_flag" == "true" ]]; then
        if [[ -n "$parent" && ! -d "$parent" ]]; then
            sudo mkdir -p "$parent" || return 1
        fi
    else
        if [[ -n "$parent" && ! -d "$parent" ]]; then
            mkdir -p "$parent" || return 1
        fi
        if [[ -L "$dst" ]]; then
            rm -f "$dst" || return 1
        elif [[ -e "$dst" ]]; then
            if [[ "$method" == "copy" && -f "$dst" ]]; then
                :
            elif [[ -f "$dst" && -f "$src" ]] && cmp -s "$dst" "$src"; then
                rm -f "$dst" || return 1
            else
                backup="$(_dotfiles_unique_backup "$dst")"
                mv "$dst" "$backup" || return 1
            fi
        fi
    fi

    case "$method" in
        symlink)
            ln -s "$src" "$dst" || return 1
            ;;
        hlink)
            ln "$src" "$dst" || return 1
            if [[ -n "$mode" ]]; then
                chmod "$mode" "$dst" || return 1
            fi
            ;;
        copy)
            if [[ "$sudo_flag" == "true" ]]; then
                sudo cp -f --remove-destination "$src" "$dst" || return 1
                if [[ -n "$mode" ]]; then
                    sudo chmod "$mode" "$dst" || return 1
                fi
            else
                cp -f "$src" "$dst" || return 1
                if [[ -n "$mode" ]]; then
                    chmod "$mode" "$dst" || return 1
                fi
            fi
            ;;
        *)
            printf 'unsupported method: %s\n' "$method"
            return 1
            ;;
    esac

    if [[ -n "$backup" ]]; then
        printf 'APPLIED (backup: %s)\n' "$backup"
    else
        printf 'APPLIED\n'
    fi
    return 0
}

dotfiles_apply() {
    local manifest_arg="" target_os="" dry_run="false" verbose_ok="false"
    target_os="$(_dotfiles_detect_os)"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --os) shift; target_os="${1:-}" ;;
            --dry-run) dry_run="true" ;;
            --verbose|-v) verbose_ok="true" ;;
            *) [[ -z "$manifest_arg" ]] && manifest_arg="$1" ;;
        esac
        shift
    done

    local manifest
    manifest="$(_dotfiles_find_manifest "$manifest_arg")"
    if [[ ! -f "$manifest" ]]; then
        log_error "Manifest not found: $manifest"
        return 1
    fi

    local parsed dotfiles_dir
    if ! parsed="$(_dotfiles_parse_manifest "$manifest" "$target_os")"; then
        return 1
    fi
    dotfiles_dir="$(cd -- "$(dirname -- "$manifest")" && pwd -P)"

    local failures=0 os_name method raw_target src_rel sudo_flag mode_val src dst msg
    local sep=$'\x1f'
    while IFS="$sep" read -r os_name method raw_target src_rel sudo_flag mode_val; do
        [[ -z "$os_name" ]] && continue
        src="$(_dotfiles_resolve_source "$dotfiles_dir" "$src_rel")"
        dst="$(_dotfiles_expand_target "$raw_target")"
        if msg="$(_dotfiles_apply_entry "$method" "$src" "$dst" "$sudo_flag" "$mode_val" "$dry_run")"; then
            if [[ "$msg" != "OK" || "$verbose_ok" == "true" ]]; then
                if [[ "$msg" == *" ("*")" ]]; then
                    local tag="${msg%% (*}"
                    local extra="(${msg#* (}"
                    printf '[%s] %-13s %s -> %s %s\n' "$tag" "${os_name}.${method}" "$raw_target" "$src_rel" "$extra"
                else
                    printf '[%s] %-13s %s -> %s\n' "$msg" "${os_name}.${method}" "$raw_target" "$src_rel"
                fi
            fi
        else
            failures=$((failures + 1))
            log_error "$(printf '[ERROR] %-13s %s -> %s (%s)' "${os_name}.${method}" "$raw_target" "$src_rel" "$msg")"
        fi
    done <<< "$parsed"

    [[ $failures -eq 0 ]]
}

dotfiles_status() {
    local manifest_arg="" target_os=""
    target_os="$(_dotfiles_detect_os)"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --os) shift; target_os="${1:-}" ;;
            *) [[ -z "$manifest_arg" ]] && manifest_arg="$1" ;;
        esac
        shift
    done

    local manifest
    manifest="$(_dotfiles_find_manifest "$manifest_arg")"
    if [[ ! -f "$manifest" ]]; then
        log_error "Manifest not found: $manifest"
        return 1
    fi

    local parsed dotfiles_dir
    if ! parsed="$(_dotfiles_parse_manifest "$manifest" "$target_os")"; then
        return 1
    fi
    if [[ -z "$parsed" ]]; then
        printf "No entries configured for '%s' in %s\n" "$target_os" "$manifest"
        return 0
    fi
    dotfiles_dir="$(cd -- "$(dirname -- "$manifest")" && pwd -P)"

    local unhealthy=0 os_name method raw_target src_rel sudo_flag mode_val src dst inspected code detail suffix
    local sep=$'\x1f'
    while IFS="$sep" read -r os_name method raw_target src_rel sudo_flag mode_val; do
        [[ -z "$os_name" ]] && continue
        src="$(_dotfiles_resolve_source "$dotfiles_dir" "$src_rel")"
        dst="$(_dotfiles_expand_target "$raw_target")"
        inspected="$(_dotfiles_inspect_entry "$method" "$src" "$dst" "$mode_val")"
        code="${inspected%%$'\t'*}"
        detail="${inspected#*$'\t'}"
        suffix=""
        if [[ "$code" != "OK" ]]; then
            unhealthy=$((unhealthy + 1))
            suffix=" (${detail})"
        fi
        printf '[%s] %-13s %s -> %s%s\n' "$code" "${os_name}.${method}" "$raw_target" "$src_rel" "$suffix"
    done <<< "$parsed"

    [[ $unhealthy -eq 0 ]]
}

dotfiles_save() {
    local target_arg="" src_rel="" method="" target_os="" mode_val="" sudo_flag="false" manifest_arg=""
    target_os="$(_dotfiles_detect_os)"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --to) shift; src_rel="${1:-}" ;;
            --method) shift; method="${1:-}" ;;
            --os) shift; target_os="${1:-}" ;;
            --mode) shift; mode_val="${1:-}" ;;
            --sudo) sudo_flag="true" ;;
            --manifest) shift; manifest_arg="${1:-}" ;;
            *) [[ -z "$target_arg" ]] && target_arg="$1" ;;
        esac
        shift
    done

    if [[ -z "$target_arg" ]]; then
        log_error "Usage: dotfiles_save <target> [--to <rel_path>] [--method hlink|junction|symlink|copy]"
        return 1
    fi

    local manifest target_abs
    manifest="$(_dotfiles_find_manifest "$manifest_arg")"
    target_abs="$(_dotfiles_norm_posix "$(_dotfiles_expand_target "$target_arg")")"
    if [[ ! -e "$target_abs" && ! -L "$target_abs" ]]; then
        log_error "Target path does not exist: $target_abs"
        return 1
    fi

    local is_dir="false"
    [[ -d "$target_abs" && ! -L "$target_abs" ]] && is_dir="true"
    if [[ -z "$method" ]]; then
        if [[ "$sudo_flag" == "true" ]]; then
            method="copy"
        else
            method="symlink"
        fi
    fi

    local home_dir="${HOME%/}" portable_key="$target_abs" tilde='~'
    if [[ "$target_abs" == "${home_dir}/"* ]]; then
        portable_key="${tilde}/${target_abs#"${home_dir}"/}"
    fi

    if [[ -z "$src_rel" ]]; then
        local cleaned="$portable_key"
        cleaned="${cleaned#"${tilde}"/}"
        cleaned="${cleaned#/}"
        if [[ "$cleaned" == .*/* ]]; then
            cleaned="${cleaned#.}"
        fi
        if [[ "$target_os" == "wsl" && "$portable_key" == /etc/* ]]; then
            cleaned="wsl/etc_${portable_key##*/}"
        fi
        src_rel="$cleaned"
    fi
    src_rel="${src_rel#/}"

    local dotfiles_dir source_abs
    dotfiles_dir="$(_dotfiles_norm_posix "$(dirname "$manifest")")"
    source_abs="${dotfiles_dir}/${src_rel}"

    if [[ ! -e "$source_abs" && ! -L "$source_abs" ]]; then
        mkdir -p "$(dirname "$source_abs")" || return 1
        cp -a "$target_abs" "$source_abs" || return 1
    fi

    _dotfiles_upsert_json "$manifest" "$target_os" "$method" "$portable_key" "$src_rel" "$sudo_flag" "$mode_val" || return 1

    if [[ "$is_dir" == "true" && "$method" == "symlink" ]]; then
        rm -rf "$target_abs" || return 1
    fi

    local msg
    if ! msg="$(_dotfiles_apply_entry "$method" "$source_abs" "$target_abs" "$sudo_flag" "$mode_val" "false")"; then
        log_error "Failed to link saved dotfile ${portable_key}: ${msg}"
        return 1
    fi
    printf '[SAVED] %-13s %s -> %s\n' "${target_os}.${method}" "$portable_key" "$src_rel"
    return 0
}
