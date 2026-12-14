if [[ "${OSTYPE:-}" == linux* ]]; then
    my_declutter() {
        user_as_sudoer_no_password
        ubu_snap_disable_dir_at_home
        ubu_pro_disable
        ubu_keyring_disable_password
    }

    my_software() {
        sudo apt update
        sudo apt install -y git curl wget build-essential python3 python3-venv jq net-tools
        apt_upgrade
        sudo apt -y autoremove
    }

    my_dotfiles() {
        local dotfiles_dir="${DOTFILES:-$HOME/src/dotfiles}"
        if [[ -d "$dotfiles_dir/.git" ]]; then
            if declare -F git_pull_recursive >/dev/null; then
                git_pull_recursive "$dotfiles_dir"
            elif type -p git >/dev/null; then
                git -C "$dotfiles_dir" pull
            fi
        fi
        if [[ -f "$dotfiles_dir/dotfiles.json" ]] && declare -F dotfiles_apply >/dev/null; then
            dotfiles_apply "$dotfiles_dir/dotfiles.json"
        fi
    }

    if [[ $- == *i* ]]; then
        alias du_folder_count_files='find . -maxdepth 1 -type f | wc -l'
        alias du_folder_count_files_recusive='find . -maxdepth 1 -type f | wc -l'
        alias du_folder_list_sorted_by_size='du -ahd 1 | sort -h'
        alias du_folder_find_file_with_crlf='find . -not -type d -exec file "{}" ";" | grep CRLF'
        alias df_root='df -h /'
        alias ubu_processes_from_user='ps -u "$USER" | grep -v "ps -u"'
        alias ubu_gpu_list="lspci -nn | grep -E 'VGA|Display'"
    fi

    os_info() {
        local os_name="" kernel_ver=""
        if [[ -r /etc/os-release ]]; then
            os_name="$(awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release)"
        fi
        [[ -z "$os_name" ]] && os_name="$(uname -s)"
        kernel_ver="$(uname -r)"
        if [[ -n "${WSL_DISTRO_NAME:-}" ]] || grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
            os_name="${os_name} (WSL, ${kernel_ver})"
        else
            os_name="${os_name} (${kernel_ver})"
        fi

        local cpu_name=""
        cpu_name="$(awk -F': ' '/^model name/{gsub(/[[:space:]]+/," ",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)"
        if [[ -z "$cpu_name" ]] && command -v lscpu >/dev/null 2>&1; then
            cpu_name="$(lscpu | awk -F': +' '/^Model name:/{print $2; exit}')"
        fi
        [[ -z "$cpu_name" ]] && cpu_name="$(uname -m)"

        local ram_str="N/A"
        if [[ -r /proc/meminfo ]]; then
            ram_str="$(awk '
                /^MemTotal:/ { tot = $2 }
                END {
                    if (tot > 0) printf "%.1f GB", tot / 1048576.0
                    else printf "N/A"
                }
            ' /proc/meminfo)"
        fi

        printf '%-11s%s\n' "OS:" "$os_name"
        printf '%-11s%s\n' "CPU:" "$cpu_name"
        printf '%-11s%s\n' "RAM:" "$ram_str"

        local gpu_names=() gpu_mems=()
        local nv_bin=""
        if command -v nvidia-smi >/dev/null 2>&1; then
            nv_bin="nvidia-smi"
        elif [[ -x /usr/lib/wsl/lib/nvidia-smi ]]; then
            nv_bin="/usr/lib/wsl/lib/nvidia-smi"
        fi

        if [[ -n "$nv_bin" ]]; then
            local gname gtot gmem
            while IFS=',' read -r gname gtot; do
                gname="$(printf '%s' "$gname" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
                gtot="$(printf '%s' "$gtot" | tr -d '[:space:]')"
                [[ -z "$gname" ]] && continue
                gmem="$(awk -v t="$gtot" 'BEGIN {
                    if (t + 0 > 0) printf "%.1f GB", (t + 0) / 1024.0
                    else printf "Shared"
                }')"
                gpu_names+=("$gname")
                gpu_mems+=("$gmem")
            done < <("$nv_bin" --query-gpu=name,memory.total --format=csv,noheader,nounits 2>/dev/null)
        fi

        if [[ ${#gpu_names[@]} -eq 0 ]]; then
            local card vram_file vram_bytes slot pci_desc
            for vram_file in /sys/class/drm/card[0-9]*/device/mem_info_vram_total; do
                [[ -r "$vram_file" ]] || continue
                card="${vram_file%/mem_info_vram_total}"
                vram_bytes="$(cat "$vram_file" 2>/dev/null || echo 0)"
                [[ "$vram_bytes" =~ ^[0-9]+$ && "$vram_bytes" -gt 0 ]] || continue
                pci_desc="DRM GPU"
                if [[ -L "$card" ]] && command -v lspci >/dev/null 2>&1; then
                    slot="$(basename "$(readlink -f "$card")")"
                    slot="${slot#0000:}"
                    pci_desc="$(lspci -s "$slot" 2>/dev/null | sed 's/^[^ ]* [^:]*: //')"
                fi
                gpu_names+=("${pci_desc:-DRM GPU}")
                gpu_mems+=("$(awk -v t="$vram_bytes" 'BEGIN {
                    if (t + 0 > 0) printf "%.1f GB", (t + 0) / 1073741824.0
                    else printf "Shared"
                }')")
            done
        fi

        if [[ ${#gpu_names[@]} -eq 0 ]] && command -v lspci >/dev/null 2>&1; then
            local lspci_line
            while IFS= read -r lspci_line; do
                [[ -z "$lspci_line" ]] && continue
                gpu_names+=("$(printf '%s' "$lspci_line" | sed 's/^[^ ]* [^:]*: //')")
                gpu_mems+=("Shared")
            done < <(lspci 2>/dev/null | grep -E 'VGA compatible controller|3D controller|Display controller')
        fi

        if [[ ${#gpu_names[@]} -eq 0 && -x /mnt/c/Windows/System32/reg.exe ]]; then
            local reg_exe="/mnt/c/Windows/System32/reg.exe"
            local seen_keys="|" reg_line vpath hk_path sub_out ddesc qw_hex qw_bytes
            local ded_names=() ded_mems=() shr_names=() shr_mems=()
            while IFS= read -r reg_line; do
                reg_line="${reg_line%$'\r'}"
                [[ "$reg_line" == *"\\Device\\Video"*"REG_SZ"* ]] || continue
                vpath="${reg_line##*REG_SZ}"
                vpath="$(printf '%s' "$vpath" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
                [[ "${vpath,,}" == *"\\control\\video\\"* ]] || continue
                local vpath_rel="${vpath#*[Mm][Aa][Cc][Hh][Ii][Nn][Ee]\\}"
                hk_path="HKLM\\${vpath_rel%\\*}"
                [[ "$seen_keys" == *"|${hk_path,,}|"* ]] && continue
                seen_keys="${seen_keys}${hk_path,,}|"

                sub_out="$("$reg_exe" query "${hk_path}\\0000" 2>/dev/null | tr -d '\r' || true)"
                [[ -n "$sub_out" ]] || continue
                ddesc="$(printf '%s\n' "$sub_out" | awk '/^[[:space:]]+DriverDesc[[:space:]]+REG_SZ[[:space:]]+/{sub(/^[[:space:]]+DriverDesc[[:space:]]+REG_SZ[[:space:]]+/,""); print; exit}')"
                [[ -n "$ddesc" ]] || continue
                qw_hex="$(printf '%s\n' "$sub_out" | awk '/^[[:space:]]+HardwareInformation\.qwMemorySize[[:space:]]+REG_QWORD[[:space:]]+/{print $NF; exit}')"
                qw_bytes=0
                if [[ "$qw_hex" =~ ^0x[0-9a-fA-F]+$ ]]; then
                    qw_bytes=$((qw_hex))
                fi
                if [[ "$qw_bytes" -gt 0 ]]; then
                    ded_names+=("$ddesc")
                    ded_mems+=("$(awk -v b="$qw_bytes" 'BEGIN { printf "%.1f GB", (b + 0) / 1073741824.0 }')")
                else
                    shr_names+=("$ddesc")
                    shr_mems+=("Shared")
                fi
            done < <("$reg_exe" query 'HKLM\HARDWARE\DEVICEMAP\VIDEO' 2>/dev/null)

            if [[ ${#ded_names[@]} -gt 0 ]]; then
                gpu_names=("${ded_names[@]}")
                gpu_mems=("${ded_mems[@]}")
            elif [[ ${#shr_names[@]} -gt 0 ]]; then
                gpu_names=("${shr_names[@]}")
                gpu_mems=("${shr_mems[@]}")
            fi
        fi

        if [[ ${#gpu_names[@]} -eq 0 ]]; then
            printf '%-11s%s\n' "GPU:" "N/A"
            printf '%-11s%s\n' "GPU MEM:" "N/A"
            return 0
        fi

        local i total_gpus=${#gpu_names[@]} idx_label=""
        for ((i = 0; i < total_gpus; i++)); do
            if [[ $total_gpus -gt 1 ]]; then
                idx_label=" $((i + 1))"
            else
                idx_label=""
            fi
            printf '%-11s%s\n' "GPU${idx_label}:" "${gpu_names[$i]}"
            printf '%-11s%s\n' "GPU${idx_label} MEM:" "${gpu_mems[$i]}"
        done
    }

    apt_upgrade() {
        log_msg "apt update and upgrade"
        sudo apt update
        sudo apt -y upgrade
    }

    apt_fixes() {
        log_msg "apt_fixes"
        sudo dpkg --configure -a
        sudo apt install -f --fix-broken
        sudo apt-get update --fix-missing
        sudo apt -y dist-upgrade
        sudo apt -y autoremove
    }

    apt_file_search() {
        if [[ -z "${1:-}" ]]; then
            log_error "Usage: ${FUNCNAME[0]} <file>"
            return 1
        fi
        type -p apt-file >/dev/null || sudo apt install -y apt-file
        apt-file search "$1"
    }

    deb_install_file_from_url() {
        if [[ -z "${1:-}" ]]; then
            log_error "Usage: ${FUNCNAME[0]} <debfile>"
            return 1
        fi
        local deb_name
        deb_name="$(basename "$1")"
        if [[ ! -f "/tmp/$deb_name" ]]; then
            if ! curl -O "$1" --create-dirs --output-dir /tmp/; then
                log_error "curl failed."
                return 1
            fi
        fi
        sudo dpkg -i "/tmp/$deb_name"
    }

    kill_from_search() {
        if [[ -z "${1:-}" ]]; then
            log_error "Usage: ${FUNCNAME[0]} <search> [signal]"
            return 1
        fi
        local search="$1"
        local sig="${2:-}"
        local pids=()
        mapfile -t pids < <(pgrep -f "$search")
        if [[ ${#pids[@]} -gt 0 ]]; then
            if [[ -n "$sig" ]]; then
                kill "$sig" "${pids[@]}"
            else
                kill "${pids[@]}"
            fi
        fi
    }

    ubu_pro_disable() {
        if [[ -f /etc/apt/apt.conf.d/20apt-esm-hook.conf ]]; then
            sudo systemctl mask apt-news.service
            sudo systemctl mask esm-cache.service
            sudo mv /etc/apt/apt.conf.d/20apt-esm-hook.conf /etc/apt/apt.conf.d/20apt-esm-hook.conf.disabled
        fi
    }

    ubu_snap_disable_dir_at_home() {
        sudo snap set system experimental.hidden-snap-folder=true
    }

    ubu_keyring_disable_password() {
        local keyring_dir="$HOME/.local/share/keyrings"
        if [[ -f "$keyring_dir/Default_keyring.keyring" ]]; then
            return 0
        fi
        mkdir -p "$keyring_dir"
        chmod 700 "$keyring_dir"
        printf 'Default_keyring\n' >"$keyring_dir/default"
        printf '[keyring]\ndisplay-name=Default keyring\nctime=0\nmtime=0\nlock-on-idle=false\nlock-after=false\n' >"$keyring_dir/Default_keyring.keyring"
        chmod 600 "$keyring_dir/default" "$keyring_dir/Default_keyring.keyring"
    }

    ubu_increase_swap() {
        sudo fallocate -l 1G /swapfile
        sudo chmod 600 /swapfile
        sudo mkswap /swapfile
        sudo swapon /swapfile
        sudo cp /etc/fstab /etc/fstab.bak
        echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
    }

    ubu_set_linger_background_user() {
        local target_user="${1:-$USER}"
        if ! id "$target_user" >/dev/null 2>&1; then
            sudo useradd -m -s /bin/bash "$target_user"
        fi
        if [[ "$(loginctl show-user "$target_user" -p Linger --value 2>/dev/null)" != "yes" ]]; then
            sudo loginctl enable-linger "$target_user"
        fi
    }

    ubu_cron_list() {
        local found=0
        local user_cron
        user_cron="$(crontab -l 2>/dev/null || true)"
        if [[ -n "${user_cron//[[:space:]]/}" ]]; then
            echo "Crontab for $USER:"
            echo "$user_cron"
            found=1
        fi
        if sudo -n true 2>/dev/null; then
            local root_cron
            root_cron="$(sudo crontab -l 2>/dev/null || true)"
            if [[ -n "${root_cron//[[:space:]]/}" ]]; then
                [[ $found -eq 1 ]] && echo ""
                echo "Crontab for root:"
                echo "$root_cron"
                found=1
            fi
        fi
        if [[ $found -eq 0 ]]; then
            echo "No crontab entries found."
        fi
    }

    ssh_fix_permisisons() {
        chmod 700 "$HOME/.ssh/"
        chmod 600 "$HOME/.ssh/id_rsa"
        chmod 600 "$HOME/.ssh/id_rsa.pub"
    }

    user_as_sudoer_no_password() {
        sudo grep -q "^$USER\\b" /etc/sudoers || echo "$USER ALL=(ALL) NOPASSWD:ALL" | sudo tee -a /etc/sudoers
    }

    ubu_install_latex() {
        sudo apt install -y latexmk texlive-latex-extra texlive-fonts-extra texlive-extra-utils texlive-xetex
    }

    ubu_install_gh() {
        type -p curl >/dev/null || (sudo apt update && sudo apt install curl -y)
        curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | sudo dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg &&
            sudo chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg &&
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null &&
            sudo apt update &&
            sudo apt install -y gh
    }

    if [[ -n "${WSL_DISTRO_NAME:-}" ]]; then
        wsl_install_docker_gpu() {
            if ! type -p docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
                local codename
                codename="$(awk -F= '/^(UBUNTU_CODENAME|VERSION_CODENAME)=/{gsub(/"/,"",$2); if ($2 != "") { print $2; exit }}' /etc/os-release)"
                sudo apt remove -y docker.io docker-compose docker-compose-v2 2>/dev/null
                sudo install -m 0755 -d /etc/apt/keyrings
                curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo tee /etc/apt/keyrings/docker.asc >/dev/null
                sudo chmod a+r /etc/apt/keyrings/docker.asc
                echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable" |
                    sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
                sudo apt update && sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
                sudo usermod -aG docker "$USER"
            fi
            if ! type -p nvidia-ctk >/dev/null; then
                sudo install -m 0755 -d /usr/share/keyrings
                curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
                curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list |
                    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' |
                    sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
                sudo apt update && sudo apt install -y nvidia-container-toolkit
                sudo nvidia-ctk runtime configure --runtime=docker
            fi
            sudo systemctl enable --now docker 2>/dev/null || sudo service docker restart
        }

        wsl_fix_libcuda_so_slink() {
            (
                cd /usr/lib/wsl/lib || return 1
                sudo rm -f libcuda.so libcuda.so.1
                sudo ln -s libcuda.so.1.1 libcuda.so
                sudo ln -s libcuda.so.1.1 libcuda.so.1
            )
        }

        wsl_set_cmd_start_as_xdg_open() {
            local target_path="/usr/local/bin/xdg-open"
            if [[ -x "$target_path" ]]; then
                return 0
            fi
            sudo tee "$target_path" >/dev/null <<'EOF'
#!/usr/bin/env bash
target="$1"
[ -z "$target" ] && exit 0
if [[ "$target" =~ ^[a-zA-Z][a-zA-Z0-9+.-]*:// ]]; then
    if [ -x /mnt/c/Windows/System32/rundll32.exe ]; then
        /mnt/c/Windows/System32/rundll32.exe url.dll,FileProtocolHandler "$target" >/dev/null 2>&1
        exit 0
    elif [ -x /mnt/c/Windows/explorer.exe ]; then
        /mnt/c/Windows/explorer.exe "$target" >/dev/null 2>&1
        exit 0
    fi
fi
if [ -e "$target" ]; then
    win_path="$(wslpath -w "$target" 2>/dev/null || echo "$target")"
    if [ -x /mnt/c/Windows/System32/rundll32.exe ]; then
        /mnt/c/Windows/System32/rundll32.exe url.dll,FileProtocolHandler "$win_path" >/dev/null 2>&1
        exit 0
    elif [ -x /mnt/c/Windows/explorer.exe ]; then
        /mnt/c/Windows/explorer.exe "$win_path" >/dev/null 2>&1
        exit 0
    fi
fi
if [ -x /mnt/c/Windows/System32/rundll32.exe ]; then
    /mnt/c/Windows/System32/rundll32.exe url.dll,FileProtocolHandler "$target" >/dev/null 2>&1
    exit 0
fi
exit 1
EOF
            sudo chmod +x "$target_path"
        }

        wsl_fix_path_and_metadata() {
            if ! grep -qs 'metadata,umask=0022,fmask=11' /etc/wsl.conf; then
                {
                    echo "[automount]"
                    echo 'options="metadata,umask=0022,fmask=11"'
                } >>/etc/wsl.conf
            fi
        }

        _wsl_alias_exe() {
            local name="$1" found="$2" quoted=""
            [[ -x "$found" ]] || found="$(command -v "${name}.exe" 2>/dev/null || true)"
            [[ -x "$found" ]] || found="$(find /mnt/c/Windows -maxdepth 3 -iname "${name}.exe" -type f 2>/dev/null | head -n 1)"
            [[ -x "$found" ]] || return 1
            printf -v quoted '%q' "$found"
            eval "alias ${name}=$quoted ${name}.exe=$quoted"
        }

        wsl_alias_powershell() { _wsl_alias_exe powershell "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"; }
        wsl_alias_explorer() { _wsl_alias_exe explorer "/mnt/c/Windows/explorer.exe"; }
    fi
fi
