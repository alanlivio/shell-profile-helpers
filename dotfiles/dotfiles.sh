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

_dotfiles_require_gpg() {
    if ! command -v gpg >/dev/null 2>&1; then
        log_error "gpg is not installed (run: sudo apt install -y gnupg)" >&2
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
        if (["hlink","junction","symlink","copy","gpg"] | index($method)) == null then
            error("Unsupported method: \($os).\($method)")
        else . end |
        .value | to_entries[] |
        .key as $target |
        .value as $spec |
        (if ($spec | type) == "string" then
            { src: $spec, sudo: false, mode: "", files: (if ($method == "gpg" and ($target | test("(^|/)\\.ssh$"))) then "id_rsa,id_rsa.pub" else "" end) }
         elif ($spec | type) == "object" and (($spec.src // "") != "") then
            {
              src: $spec.src,
              sudo: ($spec.sudo // false),
              mode: ($spec.mode // ""),
              files: (
                if ($spec.files // null) != null then ($spec.files | join(","))
                elif ($method == "gpg" and ($target | test("(^|/)\\.ssh$"))) then "id_rsa,id_rsa.pub"
                else "" end
              )
            }
         else
            error("Invalid spec for \($target) in \($os).\($method)")
         end) |
        [$os, $method, $target, .src, (.sudo | tostring), (.mode | tostring), .files] | join("\u001f")
    ' "$manifest"
}

_dotfiles_upsert_json() {
    local manifest="$1" os_name="$2" method="$3" target_key="$4" src_rel="$5" sudo_flag="${6:-false}" mode_val="${7:-}" files_csv="${8:-}"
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
        --arg mv "$mode_val" \
        --arg fc "$files_csv" '
        .[$o][$m][$k] = (
            if ($sf == "true" or $mv != "" or $fc != "") then
                ({ src: $s }
                 + (if $fc != "" then { files: ($fc | split(",")) } else {} end)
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
    local method="$1" src="$2" dst="$3" mode="${4:-}" files_csv="${5:-}"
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
        gpg)
            if [[ ! -d "$dst" ]]; then
                printf 'MISSING\ttarget directory missing\n'
                return 0
            fi
            local gpg_epoch file_epoch diff_sec rel_f fp
            gpg_epoch="$(stat -c '%Y' "$src" 2>/dev/null || echo 0)"
            local tracked_arr=()
            if [[ -n "$files_csv" ]]; then
                IFS=',' read -r -a tracked_arr <<< "$files_csv"
            else
                local found_f base_f
                for found_f in "$dst"/*; do
                    [[ -f "$found_f" ]] || continue
                    base_f="$(basename "$found_f")"
                    [[ "$base_f" == "config" || "$base_f" == known_hosts* || "$base_f" == "authorized_keys" ]] && continue
                    tracked_arr+=("$base_f")
                done
                if [[ ${#tracked_arr[@]} -eq 0 ]]; then
                    printf 'MISSING\tno extracted keys present\n'
                    return 0
                fi
            fi
            for rel_f in "${tracked_arr[@]}"; do
                [[ -z "$rel_f" ]] && continue
                fp="${dst}/${rel_f}"
                if [[ -L "$fp" ]]; then
                    printf 'DRIFTED\t%s is a symlink instead of extracted key\n' "$rel_f"
                    return 0
                fi
                if [[ ! -f "$fp" ]]; then
                    printf 'MISSING\tmissing %s\n' "$rel_f"
                    return 0
                fi
                file_epoch="$(stat -c '%Y' "$fp" 2>/dev/null || echo 0)"
                diff_sec=$((file_epoch - gpg_epoch))
                [[ $diff_sec -lt 0 ]] && diff_sec=$((-diff_sec))
                if [[ $diff_sec -gt 2 ]]; then
                    printf 'DRIFTED\tdate differs on %s\n' "$rel_f"
                    return 0
                fi
            done
            printf 'OK\tgpg\n'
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

_dotfiles_apply_gpg_entry() {
    local src="$1" dst="$2" raw_target="$3" src_rel="$4" files_csv="$5" detail="$6" auto_yes="$7" passphrase="$8"
    _dotfiles_require_gpg || return 1
    if ! command -v tar >/dev/null 2>&1; then
        printf 'tar is not installed\n'
        return 1
    fi

    if [[ "$auto_yes" != "true" ]]; then
        if [[ ! -t 0 ]]; then
            printf 'SKIPPED (non-interactive)\n'
            return 0
        fi
        local ans=""
        read -r -p "Extract '${src_rel}' into '${raw_target}' (${detail})? [y/N]: " ans
        if [[ ! "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]; then
            printf 'SKIPPED\n'
            return 0
        fi
    fi

    local pw="$passphrase"
    if [[ -z "$pw" ]]; then
        if [[ ! -t 0 ]]; then
            printf 'passphrase required in non-interactive mode\n'
            return 1
        fi
        read -r -s -p "GPG passphrase for ${src_rel}: " pw
        printf '\n' >&2
        if [[ -z "$pw" ]]; then
            printf 'empty GPG passphrase\n'
            return 1
        fi
    fi

    local tmp_dir tmp_tgz tmp_out tmp_err gpg_err=""
    tmp_dir="$(mktemp -d)"
    tmp_tgz="${tmp_dir}/archive.tar.gz"
    tmp_out="${tmp_dir}/extracted"
    tmp_err="${tmp_dir}/gpg.err"
    mkdir -p "$tmp_out"

    if ! printf '%s\n' "$pw" | gpg --batch --yes --pinentry-mode loopback --logger-file "$tmp_err" --passphrase-fd 0 --decrypt -o "$tmp_tgz" "$src" >/dev/null 2>&1; then
        [[ -f "$tmp_err" ]] && gpg_err="$(tail -n 1 "$tmp_err")"
        rm -rf "$tmp_dir"
        printf 'GPG decryption failed: %s\n' "${gpg_err:-decrypt error}"
        return 1
    fi

    if ! tar -xzf "$tmp_tgz" -C "$tmp_out" 2>/dev/null; then
        rm -rf "$tmp_dir"
        printf 'tar extraction failed\n'
        return 1
    fi

    mkdir -p "$dst"
    chmod 700 "$dst" 2>/dev/null || true

    local extracted_root="$tmp_out"
    if [[ -d "${tmp_out}/.ssh" ]]; then
        extracted_root="${tmp_out}/.ssh"
    elif [[ -d "${tmp_out}/ssh" ]]; then
        extracted_root="${tmp_out}/ssh"
    fi

    local tracked_arr=() copied_count=0 rel_f cand_f dest_f
    if [[ -n "$files_csv" ]]; then
        IFS=',' read -r -a tracked_arr <<< "$files_csv"
        for rel_f in "${tracked_arr[@]}"; do
            [[ -z "$rel_f" ]] && continue
            cand_f="${extracted_root}/${rel_f}"
            if [[ ! -f "$cand_f" ]]; then
                cand_f="$(find "$tmp_out" -type f -name "$(basename "$rel_f")" 2>/dev/null | head -n 1)"
            fi
            if [[ -z "$cand_f" || ! -f "$cand_f" ]]; then
                rm -rf "$tmp_dir"
                printf 'archive missing expected file: %s\n' "$rel_f"
                return 1
            fi
            dest_f="${dst}/${rel_f}"
            mkdir -p "$(dirname "$dest_f")"
            rm -f "$dest_f"
            cp -f "$cand_f" "$dest_f"
            if [[ "$dest_f" == *.pub ]]; then
                chmod 644 "$dest_f"
            else
                chmod 600 "$dest_f"
            fi
            touch -r "$src" "$dest_f"
            copied_count=$((copied_count + 1))
        done
    else
        for cand_f in "$extracted_root"/*; do
            [[ -f "$cand_f" ]] || continue
            rel_f="$(basename "$cand_f")"
            [[ "$rel_f" == "config" || "$rel_f" == known_hosts* ]] && continue
            dest_f="${dst}/${rel_f}"
            rm -f "$dest_f"
            cp -f "$cand_f" "$dest_f"
            if [[ "$dest_f" == *.pub ]]; then
                chmod 644 "$dest_f"
            else
                chmod 600 "$dest_f"
            fi
            touch -r "$src" "$dest_f"
            copied_count=$((copied_count + 1))
        done
    fi

    rm -rf "$tmp_dir"
    if [[ $copied_count -eq 0 ]]; then
        printf 'no files extracted from archive\n'
        return 1
    fi
    printf 'APPLIED\n'
    return 0
}

_dotfiles_apply_entry() {
    local method="$1" src="$2" dst="$3" sudo_flag="${4:-false}" mode="${5:-}" dry_run="${6:-false}" raw_target="${7:-}" src_rel="${8:-}" files_csv="${9:-}" auto_yes="${10:-false}" passphrase="${11:-}"
    local inspected status detail
    inspected="$(_dotfiles_inspect_entry "$method" "$src" "$dst" "$mode" "$files_csv")"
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
    if [[ "$method" == "gpg" ]]; then
        _dotfiles_apply_gpg_entry "$src" "$dst" "$raw_target" "$src_rel" "$files_csv" "$detail" "$auto_yes" "$passphrase"
        return $?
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
    local manifest_arg="" target_os="" dry_run="false" verbose_ok="false" auto_yes="false" passphrase=""
    target_os="$(_dotfiles_detect_os)"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --os) shift; target_os="${1:-}" ;;
            --dry-run) dry_run="true" ;;
            --verbose|-v) verbose_ok="true" ;;
            --yes|-y) auto_yes="true" ;;
            --passphrase) shift; passphrase="${1:-}" ;;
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

    local failures=0 os_name method raw_target src_rel sudo_flag mode_val files_csv src dst msg
    local sep=$'\x1f'
    while IFS="$sep" read -r -u 3 os_name method raw_target src_rel sudo_flag mode_val files_csv; do
        [[ -z "$os_name" ]] && continue
        src="$(_dotfiles_resolve_source "$dotfiles_dir" "$src_rel")"
        dst="$(_dotfiles_expand_target "$raw_target")"
        if msg="$(_dotfiles_apply_entry "$method" "$src" "$dst" "$sudo_flag" "$mode_val" "$dry_run" "$raw_target" "$src_rel" "$files_csv" "$auto_yes" "$passphrase")"; then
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
    done 3<<< "$parsed"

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

    local unhealthy=0 os_name method raw_target src_rel sudo_flag mode_val files_csv src dst inspected code detail suffix
    local sep=$'\x1f'
    while IFS="$sep" read -r -u 3 os_name method raw_target src_rel sudo_flag mode_val files_csv; do
        [[ -z "$os_name" ]] && continue
        src="$(_dotfiles_resolve_source "$dotfiles_dir" "$src_rel")"
        dst="$(_dotfiles_expand_target "$raw_target")"
        inspected="$(_dotfiles_inspect_entry "$method" "$src" "$dst" "$mode_val" "$files_csv")"
        code="${inspected%%$'\t'*}"
        detail="${inspected#*$'\t'}"
        suffix=""
        if [[ "$code" != "OK" ]]; then
            unhealthy=$((unhealthy + 1))
            suffix=" (${detail})"
        fi
        printf '[%s] %-13s %s -> %s%s\n' "$code" "${os_name}.${method}" "$raw_target" "$src_rel" "$suffix"
    done 3<<< "$parsed"

    [[ $unhealthy -eq 0 ]]
}

dotfiles_save() {
    local target_arg="" src_rel="" method="" target_os="" mode_val="" sudo_flag="false" manifest_arg="" passphrase="" files_csv=""
    target_os="$(_dotfiles_detect_os)"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --to) shift; src_rel="${1:-}" ;;
            --method) shift; method="${1:-}" ;;
            --os) shift; target_os="${1:-}" ;;
            --mode) shift; mode_val="${1:-}" ;;
            --sudo) sudo_flag="true" ;;
            --manifest) shift; manifest_arg="${1:-}" ;;
            --passphrase) shift; passphrase="${1:-}" ;;
            --files) shift; files_csv="${1:-}" ;;
            *) [[ -z "$target_arg" ]] && target_arg="$1" ;;
        esac
        shift
    done

    if [[ -z "$target_arg" ]]; then
        log_error "Usage: dotfiles_save <target> [--to <rel_path>] [--method hlink|junction|symlink|copy|gpg]"
        return 1
    fi

    local manifest target_abs
    manifest="$(_dotfiles_find_manifest "$manifest_arg")"
    target_abs="$(_dotfiles_norm_posix "$(_dotfiles_expand_target "$target_arg")")"
    if [[ ! -e "$target_abs" && ! -L "$target_abs" ]]; then
        log_error "Target path does not exist: $target_abs"
        return 1
    fi

    local home_dir="${HOME%/}" portable_key="$target_abs" tilde='~'
    if [[ "$target_abs" == "${home_dir}/"* ]]; then
        portable_key="${tilde}/${target_abs#"${home_dir}"/}"
    fi

    if [[ -f "$manifest" ]]; then
        local existing_parsed em ert esr efc
        if existing_parsed="$(_dotfiles_parse_manifest "$manifest" "$target_os" 2>/dev/null)"; then
            local sep=$'\x1f'
            while IFS="$sep" read -r _ em ert esr _ _ efc; do
                if [[ "$ert" == "$portable_key" ]]; then
                    [[ -z "$method" ]] && method="$em"
                    [[ -z "$src_rel" ]] && src_rel="$esr"
                    [[ -z "$files_csv" ]] && files_csv="$efc"
                    break
                fi
            done <<< "$existing_parsed"
        fi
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

    local dotfiles_dir source_abs
    dotfiles_dir="$(_dotfiles_norm_posix "$(dirname "$manifest")")"

    if [[ "$method" == "gpg" ]]; then
        _dotfiles_require_gpg || return 1
        [[ -z "$src_rel" ]] && src_rel="\$ONEDRIVE/dotfiles/ssh-backup.tar.gz.gpg"
        source_abs="$(_dotfiles_resolve_source "$dotfiles_dir" "$src_rel")"
        if [[ -z "$files_csv" && "$portable_key" == */.ssh ]]; then
            files_csv="id_rsa,id_rsa.pub"
        fi
        local pack_arr=() f_item
        if [[ -n "$files_csv" ]]; then
            IFS=',' read -r -a pack_arr <<< "$files_csv"
        else
            for f_item in "$target_abs"/*; do
                [[ -f "$f_item" ]] || continue
                local bn
                bn="$(basename "$f_item")"
                [[ "$bn" == "config" || "$bn" == known_hosts* || "$bn" == "authorized_keys" ]] && continue
                pack_arr+=("$bn")
            done
            files_csv="$(IFS=','; printf '%s' "${pack_arr[*]}")"
        fi
        for f_item in "${pack_arr[@]}"; do
            if [[ ! -f "${target_abs}/${f_item}" ]]; then
                log_error "Missing key file to archive: ${target_abs}/${f_item}"
                return 1
            fi
        done

        local pw="$passphrase" pw2=""
        if [[ -z "$pw" ]]; then
            read -r -s -p "GPG passphrase for ${src_rel}: " pw
            printf '\n' >&2
            read -r -s -p "Confirm GPG passphrase: " pw2
            printf '\n' >&2
            if [[ -z "$pw" ]]; then
                log_error "Empty GPG passphrase"
                return 1
            fi
            if [[ "$pw" != "$pw2" ]]; then
                log_error "Passphrases do not match"
                return 1
            fi
        fi

        local tmp_dir tmp_tgz
        tmp_dir="$(mktemp -d)"
        tmp_tgz="${tmp_dir}/archive.tar.gz"
        if ! tar -czf "$tmp_tgz" -C "$target_abs" "${pack_arr[@]}"; then
            rm -rf "$tmp_dir"
            log_error "tar archive creation failed"
            return 1
        fi
        mkdir -p "$(dirname "$source_abs")"
        if ! printf '%s\n' "$pw" | gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 --symmetric --cipher-algo AES256 -o "$source_abs" "$tmp_tgz"; then
            rm -rf "$tmp_dir"
            log_error "GPG encryption failed"
            return 1
        fi
        rm -rf "$tmp_dir"
        for f_item in "${pack_arr[@]}"; do
            touch -r "$source_abs" "${target_abs}/${f_item}"
        done
        _dotfiles_upsert_json "$manifest" "$target_os" "gpg" "$portable_key" "$src_rel" "false" "" "$files_csv" || return 1
        printf '[SAVED] %-13s %s -> %s\n' "${target_os}.gpg" "$portable_key" "$src_rel"
        return 0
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
    if [[ "$src_rel" != \$* && "$src_rel" != /* && "$src_rel" != "${tilde}"* ]]; then
        src_rel="${src_rel#/}"
    fi
    source_abs="$(_dotfiles_resolve_source "$dotfiles_dir" "$src_rel")"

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
