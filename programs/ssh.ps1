function ssh_send_to_pub_key_to_remote {
    param([string]$server)
    if ($PSBoundParameters.Keys.Count -lt 1) { log_error "Usage: $($MyInvocation.MyCommand.Name) user@host"; return }
    $publicKeyPath = Join-Path $env:userprofile ".ssh\id_rsa.pub"
    (Get-Content $publicKeyPath -Raw) -replace "`r`n", "`n"  | ssh "$server" "sh -c 'cat - >> ~/.ssh/authorized_keys'"
}

function ssh_send_priv_key_to_remote {
    param([string]$server)
    if ($PSBoundParameters.Keys.Count -lt 1) { log_error "Usage: $($MyInvocation.MyCommand.Name) user@host"; return }
    $privateKeyPath = Join-Path $env:userprofile ".ssh\id_rsa"
    (Get-Content $privateKeyPath -Raw) -replace "`r`n", "`n" | ssh "$server" "sh -c 'cat - > ~/.ssh/id_rsa;chmod 600 ~/.ssh/id_rsa'"
}

function ssh_fix_permissions {
    param([string[]]$extra_dirs = @())
    $user_sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $dirs = @("$env:USERPROFILE\.ssh") + $extra_dirs
    foreach ($dir in $dirs) {
        if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
        $norm_dir = ($dir -replace '/', '\').TrimEnd('\')
        icacls.exe $norm_dir /inheritance:r /grant:r "*${user_sid}:(OI)(CI)(F)" "*S-1-5-18:(OI)(CI)(F)" "*S-1-5-32-544:(OI)(CI)(F)" > $null 2>&1
        Get-ChildItem -LiteralPath $norm_dir -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
            icacls.exe $_.FullName /inheritance:r /grant:r "*${user_sid}:(F)" "*S-1-5-18:(F)" "*S-1-5-32-544:(F)" > $null 2>&1
        }
    }
}
