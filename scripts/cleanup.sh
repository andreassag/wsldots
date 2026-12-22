#!/usr/bin/env bash
# shellcheck shell=bash
#
# cleanup.sh - Safe, idempotent cleanup script for Ubuntu-based WSL2 distributions.
#
# Lives in wsldots/scripts/cleanup.sh and is symlinked to ~/cleanup.sh by
# scripts/install.sh.
#
# What is NEVER deleted:
#   - Credentials, keys, and auth state (~/.ssh, ~/.gnupg, ~/.aws, ~/.azure,
#     ~/.copilot, ~/.gemini, ~/.config/gh, ~/.gitconfig*)
#   - Installed tools/binaries (~/.local/bin, ~/.cargo/bin, ~/.rustup,
#     ~/miniforge3/envs, ~/.local/share/uv/tools)
#   - Git repositories (~/repo), shell history (~/.bash_history), or editor
#     extensions/settings/undo/shada state
#   - Currently active/latest editor server versions in ~/.vscode-server and
#     ~/.antigravity-server
#   - Active runtime sockets/directories in /tmp and /var/tmp
#
# ------------------------------------------------------------------------------
# Reclaiming WSL2 Disk Space on Windows (.vhdx compaction)
# ------------------------------------------------------------------------------
# Deleting files inside Linux frees space in the ext4 filesystem, but Windows
# may not immediately shrink the underlying virtual disk (ext4.vhdx).
#
# Option A (Recommended, Windows 11 / Hyper-V PowerShell as Administrator):
#   1. Shut down all WSL instances:
#        wsl --shutdown
#   2. Find your distro's ext4.vhdx path (commonly under):
#        %LOCALAPPDATA%\Packages\<DistroPackage>\LocalState\ext4.vhdx
#      or (newer WSL installations):
#        %LOCALAPPDATA%\wsl\<GUID>\ext4.vhdx
#   3. Compact the virtual disk:
#        Optimize-VHD -Path "<path-to-ext4.vhdx>" -Mode Full
#
# Option B (Fallback using diskpart, Administrator CMD/PowerShell):
#   1. wsl --shutdown
#   2. diskpart
#        select vdisk file="<path-to-ext4.vhdx>"
#        attach vdisk readonly
#        compact vdisk
#        detach vdisk
#        exit
#
# Optional: enable automatic sparse VHD shrinking (WSL 2.0+):
#   In Windows %USERPROFILE%\.wslconfig:
#     [experimental]
#     sparseVhd=true
#   Or per distro:
#     wsl --manage <DistroName> --set-sparse true
# ------------------------------------------------------------------------------

set -euo pipefail
IFS=$'\n\t'

DRY_RUN=false
ASSUME_YES=false
CLEAN_ALL=false
USE_SUDO=true
QUIET=false
TMP_DAYS=7
STALE_ATIME_DAYS=30
STALE_MTIME_DAYS=90
JOURNAL_TIME="7d"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Safely remove temporary files, stale caches, old editor server builds, and
(when sudo is available) APT/journal/snap leftovers in WSL2.

Options:
  -n, --dry-run             Preview actions and sizes without deleting anything
  -y, --yes                 Run without interactive confirmation prompt
  -a, --all                 Aggressively clean heavy/re-downloadable caches
                            regardless of age (never deletes credentials/volumes)
      --no-sudo             Skip system-level tasks requiring sudo
      --tmp-days N          Min age in days for /tmp, /var/tmp, ~/tmp (default: $TMP_DAYS)
      --stale-atime-days N  Min last-access age for heavy caches (default: $STALE_ATIME_DAYS)
      --stale-mtime-days N  Fallback min modified age if noatime (default: $STALE_MTIME_DAYS)
      --journal-time T      Retention for journalctl --vacuum-time (default: $JOURNAL_TIME)
  -q, --quiet               Suppress per-item skipped messages
  -h, --help                Show this help message and exit

Examples:
  $(basename "$0") --dry-run          # Preview everything that would be removed
  $(basename "$0")                    # Interactive safe cleanup
  $(basename "$0") --yes --no-sudo    # Non-interactive user-level cleanup
  $(basename "$0") --all --dry-run    # Preview aggressive heavy-cache cleanup
EOF
}

is_non_negative_int() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -n|--dry-run)
                DRY_RUN=true
                ;;
            -y|--yes)
                ASSUME_YES=true
                ;;
            -a|--all)
                CLEAN_ALL=true
                ;;
            --no-sudo)
                USE_SUDO=false
                ;;
            --tmp-days)
                if [ "$#" -lt 2 ] || ! is_non_negative_int "$2"; then
                    echo "ERROR: --tmp-days requires a non-negative integer." >&2
                    exit 1
                fi
                TMP_DAYS="$2"
                shift
                ;;
            --stale-atime-days)
                if [ "$#" -lt 2 ] || ! is_non_negative_int "$2"; then
                    echo "ERROR: --stale-atime-days requires a non-negative integer." >&2
                    exit 1
                fi
                STALE_ATIME_DAYS="$2"
                shift
                ;;
            --stale-mtime-days)
                if [ "$#" -lt 2 ] || ! is_non_negative_int "$2"; then
                    echo "ERROR: --stale-mtime-days requires a non-negative integer." >&2
                    exit 1
                fi
                STALE_MTIME_DAYS="$2"
                shift
                ;;
            --journal-time)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                    echo "ERROR: --journal-time requires a value (e.g., 7d, 14d)." >&2
                    exit 1
                fi
                JOURNAL_TIME="$2"
                shift
                ;;
            -q|--quiet)
                QUIET=true
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                usage >&2
                exit 1
                ;;
        esac
        shift
    done
}

log() {
    printf '%s\n' "$*"
}

log_skip() {
    if [ "$QUIET" = false ]; then
        printf '[skip] %s\n' "$*"
    fi
}

section() {
    printf '\n=== %s ===\n' "$*"
}

path_size() {
    local target="$1"
    du -sh -- "$target" 2>/dev/null | awk '{print $1}' || printf 'unknown'
}

has_entries() {
    local dir="$1"
    [ -d "$dir" ] || return 1
    local first
    first=$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)
    [ -n "$first" ]
}

# Detect whether atime tracking is usable on the filesystem hosting a path.
# Returns 0 when relatime/strictatime is active, 1 when noatime is active.
uses_atime() {
    local target="$1"
    local opts=""
    if command -v findmnt >/dev/null 2>&1; then
        opts=$(findmnt -no OPTIONS -T "$target" 2>/dev/null || true)
    fi
    if [ -z "$opts" ] && [ -r /proc/mounts ]; then
        opts=$(awk '$2 == "/" {print $4; exit}' /proc/mounts 2>/dev/null || true)
    fi
    case ",$opts," in
        *,noatime,*) return 1 ;;
        *) return 0 ;;
    esac
}

# Return 0 if a file or directory tree is older than the configured stale threshold.
# Uses last-access time (atime) when available (default 30 days) with an mtime
# safety floor so freshly modified items are kept; falls back to mtime (default
# 90 days) on filesystems mounted with noatime.
is_entry_stale() {
    local entry="$1"
    local atime_days="$2"
    local mtime_days="$3"
    local has_atime="${4:-}"

    if [ -z "$has_atime" ]; then
        if uses_atime "$entry"; then
            has_atime=1
        else
            has_atime=0
        fi
    fi

    if [ "$has_atime" -eq 1 ]; then
        # Entry is stale only if NO file inside was accessed or modified recently.
        # Restrict atime checks to regular files so directory scans (du/find/ls)
        # under relatime do not falsely refresh directory atimes.
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            local has_files recent
            has_files=$(find "$entry" -type f -print -quit 2>/dev/null || true)
            if [ -n "$has_files" ]; then
                recent=$(find "$entry" -type f \( -atime "-$((atime_days + 1))" -o -mtime "-$((atime_days + 1))" \) -print -quit 2>/dev/null || true)
            else
                recent=$(find "$entry" -maxdepth 0 -mtime "-$((atime_days + 1))" -print -quit 2>/dev/null || true)
            fi
            [ -z "$recent" ]
        else
            local stale_a stale_m
            stale_a=$(find "$entry" -maxdepth 0 -atime "+$atime_days" -print -quit 2>/dev/null || true)
            stale_m=$(find "$entry" -maxdepth 0 -mtime "+$atime_days" -print -quit 2>/dev/null || true)
            [ -n "$stale_a" ] && [ -n "$stale_m" ]
        fi
    else
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            local recent
            recent=$(find "$entry" -mtime "-$((mtime_days + 1))" -print -quit 2>/dev/null || true)
            [ -z "$recent" ]
        else
            local stale_m
            stale_m=$(find "$entry" -maxdepth 0 -mtime "+$mtime_days" -print -quit 2>/dev/null || true)
            [ -n "$stale_m" ]
        fi
    fi
}

# Return 0 if no file inside a directory tree was modified within days threshold.
is_entry_older_mtime() {
    local entry="$1"
    local days="$2"
    if [ -d "$entry" ] && [ ! -L "$entry" ]; then
        local recent
        recent=$(find "$entry" -mtime "-$((days + 1))" -print -quit 2>/dev/null || true)
        [ -z "$recent" ]
    else
        local stale
        stale=$(find "$entry" -maxdepth 0 -mtime "+$days" -print -quit 2>/dev/null || true)
        [ -n "$stale" ]
    fi
}

remove_entry() {
    local target="$1"
    local label="$2"
    local size
    size=$(path_size "$target")
    if [ "$DRY_RUN" = true ]; then
        log "[dry-run] Would remove $label: $target ($size)"
        return 0
    fi
    log "Removing $label: $target ($size)"
    rm -rf -- "$target"
}

clean_dir_contents() {
    local dir="$1"
    local label="$2"
    if ! has_entries "$dir"; then
        log_skip "$label ($dir not present or empty)"
        return 0
    fi
    local size
    size=$(path_size "$dir")
    if [ "$DRY_RUN" = true ]; then
        log "[dry-run] Would clear $label: $dir ($size)"
        return 0
    fi
    log "Clearing $label: $dir ($size)"
    find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

clean_stale_subdirs() {
    local dir="$1"
    local label="$2"
    local atime_days="${3:-$STALE_ATIME_DAYS}"
    local mtime_days="${4:-$STALE_MTIME_DAYS}"
    local skip_name="${5:-}"

    [ -d "$dir" ] || {
        log_skip "$label ($dir not present)"
        return 0
    }

    local has_atime=0
    local mode_desc
    if [ "$CLEAN_ALL" = true ]; then
        mode_desc="all entries"
    elif uses_atime "$dir"; then
        has_atime=1
        mode_desc="unused >${atime_days}d (atime)"
    else
        mode_desc="older than >${mtime_days}d (mtime; noatime fs)"
    fi

    local found=0
    local entry base
    while IFS= read -r -d '' entry; do
        base=$(basename -- "$entry")
        if [ -n "$skip_name" ] && [ "$base" = "$skip_name" ]; then
            continue
        fi
        if [ "$CLEAN_ALL" = true ] || is_entry_stale "$entry" "$atime_days" "$mtime_days" "$has_atime"; then
            remove_entry "$entry" "$label [$mode_desc]"
            found=1
        fi
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)

    if [ "$found" -eq 0 ]; then
        log_skip "$label (no entries matching $mode_desc)"
    fi
}

clean_tmp_dir() {
    local dir="$1"
    local label="$2"
    local days="$3"
    [ -d "$dir" ] || {
        log_skip "$label ($dir not present)"
        return 0
    }

    local uid
    uid=$(id -u)
    local found=0
    local entry base
    while IFS= read -r -d '' entry; do
        base=$(basename -- "$entry")
        # Protect active runtime directories, sockets, and WSL/editor IPC files.
        case "$base" in
            systemd-private-*|snap-private-tmp|.X11-unix|.ICE-unix|.font-unix|.Test-unix|\
            vscode-*|antigravity*|tmux-*|ssh-*|wsl*|remote-wsl-loc.txt|pulse-*|dbus-*)
                continue
                ;;
        esac
        # Never delete sockets or FIFOs.
        if [ -S "$entry" ] || [ -p "$entry" ]; then
            continue
        fi
        if is_entry_older_mtime "$entry" "$days"; then
            remove_entry "$entry" "$label (>${days}d)"
            found=1
        fi
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -user "$uid" -print0 2>/dev/null)

    if [ "$found" -eq 0 ]; then
        log_skip "$label (no user-owned entries older than ${days}d)"
    fi
}

# Remove old versioned editor server directories, always keeping:
#   1. The newest entry by modification time
#   2. Any entry whose name appears in a running process command line
prune_editor_servers() {
    local dir="$1"
    local label="$2"
    [ -d "$dir" ] || {
        log_skip "$label ($dir not present)"
        return 0
    }

    local entries=()
    local line path
    # Sort newest first using mtime epoch (%T@).
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        path="${line#* }"
        entries+=("$path")
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' 2>/dev/null | sort -rn)

    if [ "${#entries[@]}" -le 1 ]; then
        log_skip "$label (0 or 1 version installed; keeping latest)"
        return 0
    fi

    local proc_list=""
    if command -v ps >/dev/null 2>&1; then
        proc_list=$(ps -eo args= 2>/dev/null || true)
    fi

    local latest="${entries[0]}"
    log_skip "$label: keeping latest $(basename -- "$latest")"

    local i base removed=0
    for ((i = 1; i < ${#entries[@]}; i++)); do
        path="${entries[i]}"
        base=$(basename -- "$path")
        if [ -n "$proc_list" ] && printf '%s\n' "$proc_list" | grep -Fq -- "$base"; then
            log_skip "$label: keeping active $(basename -- "$path")"
            continue
        fi
        remove_entry "$path" "$label (old version)"
        removed=1
    done

    if [ "$removed" -eq 0 ]; then
        log_skip "$label (no inactive old versions to remove)"
    fi
}

run_cmd() {
    local label="$1"
    shift
    local cmd_str
    cmd_str=$(IFS=' '; printf '%s' "$*")
    if [ "$DRY_RUN" = true ]; then
        log "[dry-run] Would run ($label): $cmd_str"
        return 0
    fi
    log "Running ($label): $cmd_str"
    "$@" || log "WARNING: $label failed (continuing)"
}

can_sudo() {
    [ "$USE_SUDO" = true ] || return 1
    command -v sudo >/dev/null 2>&1 || return 1
    local check
    check=$(sudo -n true 2>&1 || true)
    if printf '%s' "$check" | grep -q "no new privileges"; then
        return 1
    fi
    # Avoid hanging in non-interactive shells without passwordless sudo.
    if [ ! -t 0 ] && ! sudo -n true >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

report_disk_usage() {
    local label="$1"
    if command -v df >/dev/null 2>&1; then
        log "$label:"
        df -h / 2>/dev/null || true
    fi
}

clean_user_basics() {
    section "Trash & Thumbnails"
    clean_dir_contents "$HOME/.local/share/Trash/files" "Trash files"
    clean_dir_contents "$HOME/.local/share/Trash/info" "Trash info"
    clean_dir_contents "$HOME/.cache/thumbnails" "Thumbnails"

    section "Temporary Directories (>${TMP_DAYS}d)"
    if [ "${CLEANUP_SKIP_SYSTEM_TMP:-0}" != "1" ]; then
        clean_tmp_dir "/tmp" "/tmp" "$TMP_DAYS"
        clean_tmp_dir "/var/tmp" "/var/tmp" "$TMP_DAYS"
    fi
    clean_tmp_dir "$HOME/tmp" "$HOME/tmp" "$TMP_DAYS"

    section "Editor Server Old Versions"
    prune_editor_servers "$HOME/.vscode-server/bin" "VS Code Server (bin)"
    prune_editor_servers "$HOME/.vscode-server/cli/servers" "VS Code Server (cli/servers)"
    prune_editor_servers "$HOME/.antigravity-server/bin" "Antigravity Server (bin)"
}

clean_dev_caches() {
    section "Language & Tool Caches"

    # Python: uv, pip, virtualenv
    if command -v uv >/dev/null 2>&1; then
        if [ "$CLEAN_ALL" = true ]; then
            run_cmd "uv cache clean" uv cache clean
        else
            run_cmd "uv cache prune" uv cache prune
        fi
    fi
    if command -v pip3 >/dev/null 2>&1; then
        run_cmd "pip3 cache purge" pip3 cache purge
    elif command -v pip >/dev/null 2>&1; then
        run_cmd "pip cache purge" pip cache purge
    else
        clean_dir_contents "$HOME/.cache/pip" "pip cache"
    fi
    clean_dir_contents "$HOME/.cache/virtualenv" "virtualenv cache"

    # Node / TypeScript
    if command -v npm >/dev/null 2>&1; then
        run_cmd "npm cache clean" npm cache clean --force
    fi
    clean_dir_contents "$HOME/.cache/typescript" "TypeScript cache"

    # Go
    if command -v go >/dev/null 2>&1; then
        run_cmd "go build cache" go clean -cache
    else
        clean_dir_contents "$HOME/.cache/go-build" "Go build cache"
    fi
    clean_dir_contents "$HOME/.cache/goimports" "goimports cache"
    clean_dir_contents "$HOME/.cache/gopls" "gopls cache"

    # Rust / Cargo (downloaded .crate archives only; never touches bin/ or .rustup)
    clean_dir_contents "$HOME/.cargo/registry/cache" "Cargo registry cache"

    # Pre-commit / prek
    if command -v pre-commit >/dev/null 2>&1; then
        run_cmd "pre-commit clean" pre-commit clean
    else
        clean_dir_contents "$HOME/.cache/pre-commit" "pre-commit cache"
    fi
    clean_dir_contents "$HOME/.cache/prek" "prek cache"

    # Nextflow temp
    clean_dir_contents "$HOME/.nextflow/tmp" "Nextflow temp"

    # Misc safe dev caches
    clean_dir_contents "$HOME/.cache/matplotlib" "matplotlib cache"
    clean_dir_contents "$HOME/.cache/pyright-python" "pyright cache"
    clean_dir_contents "$HOME/.cache/ty" "ty cache"
    clean_dir_contents "$HOME/.cache/chrome-devtools-mcp" "chrome-devtools-mcp cache"
    clean_dir_contents "$HOME/.cache/actcache" "actcache"
}

clean_heavy_caches() {
    local mode_label
    if [ "$CLEAN_ALL" = true ]; then
        mode_label="all"
    else
        mode_label="stale: >${STALE_ATIME_DAYS}d atime / >${STALE_MTIME_DAYS}d mtime"
    fi
    section "Heavy Re-downloadable Caches ($mode_label)"

    # Go module cache
    if command -v go >/dev/null 2>&1; then
        local gomodcache=""
        gomodcache=$(go env GOMODCACHE 2>/dev/null || true)
        if [ "$CLEAN_ALL" = true ]; then
            run_cmd "go modcache" go clean -modcache
        elif [ -n "$gomodcache" ] && [ -d "$gomodcache" ]; then
            if is_entry_stale "$gomodcache" "$STALE_ATIME_DAYS" "$STALE_MTIME_DAYS"; then
                run_cmd "go modcache (stale)" go clean -modcache
            else
                log_skip "Go module cache ($gomodcache used recently)"
            fi
        fi
    fi

    # Cargo unpacked sources & git checkouts
    local host_dir
    if [ -d "$HOME/.cargo/registry/src" ]; then
        while IFS= read -r -d '' host_dir; do
            clean_stale_subdirs "$host_dir" "Cargo registry src ($(basename -- "$host_dir"))"
        done < <(find "$HOME/.cargo/registry/src" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
    fi
    clean_stale_subdirs "$HOME/.cargo/git/checkouts" "Cargo git checkouts"

    # Conda / Mamba
    if [ "$CLEAN_ALL" = true ]; then
        if command -v mamba >/dev/null 2>&1; then
            run_cmd "mamba clean --all" mamba clean --all -y
        elif command -v conda >/dev/null 2>&1; then
            run_cmd "conda clean --all" conda clean --all -y
        else
            clean_dir_contents "$HOME/.cache/conda" "Conda cache"
        fi
    else
        if command -v mamba >/dev/null 2>&1; then
            run_cmd "mamba clean --tarballs --index-cache" mamba clean --tarballs --index-cache -y
        elif command -v conda >/dev/null 2>&1; then
            run_cmd "conda clean --tarballs --index-cache" conda clean --tarballs --index-cache -y
        else
            clean_stale_subdirs "$HOME/.cache/conda" "Conda cache"
        fi
    fi

    # Apptainer / Singularity
    if [ "$CLEAN_ALL" = true ] && command -v apptainer >/dev/null 2>&1; then
        run_cmd "apptainer cache clean" apptainer cache clean -f
    elif [ "$CLEAN_ALL" = true ] && command -v singularity >/dev/null 2>&1; then
        run_cmd "singularity cache clean" singularity cache clean -f
    else
        clean_tmp_dir "$HOME/.cache/apptainer/tmp" "Apptainer temp" "$TMP_DAYS"
        clean_stale_subdirs "$HOME/.cache/apptainer/cache" "Apptainer cache"
        clean_stale_subdirs "$HOME/.cache/apptainer/nxf" "Apptainer Nextflow images"
    fi

    # HuggingFace caches (preserve top-level metadata files unless --all)
    if [ "$CLEAN_ALL" = true ]; then
        clean_dir_contents "$HOME/.cache/huggingface" "HuggingFace cache"
    else
        clean_stale_subdirs "$HOME/.cache/huggingface/hub" "HuggingFace hub"
        clean_stale_subdirs "$HOME/.cache/huggingface/datasets" "HuggingFace datasets"
        clean_stale_subdirs "$HOME/.cache/huggingface/xet" "HuggingFace xet"
    fi

    # nf-core & act caches
    clean_stale_subdirs "$HOME/.cache/nfcore" "nf-core cache" "$STALE_ATIME_DAYS" "$STALE_MTIME_DAYS" "latest_version.json"
    clean_stale_subdirs "$HOME/.cache/act" "act cache" "$STALE_ATIME_DAYS" "$STALE_MTIME_DAYS" ".notices.etag"

    # Docker (never prunes volumes)
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        if [ "$CLEAN_ALL" = true ]; then
            run_cmd "docker builder prune" docker builder prune -f
            run_cmd "docker image prune" docker image prune -f
        else
            local hours=$((STALE_ATIME_DAYS * 24))
            run_cmd "docker builder prune (>${STALE_ATIME_DAYS}d)" docker builder prune -f --filter "until=${hours}h"
            run_cmd "docker image prune (>${STALE_ATIME_DAYS}d)" docker image prune -f --filter "until=${hours}h"
        fi
    else
        log_skip "Docker (not installed or daemon unreachable)"
    fi
}

clean_system() {
    section "System Cleanup (sudo)"
    if [ "$USE_SUDO" = false ]; then
        log_skip "System tasks disabled via --no-sudo"
        return 0
    fi
    if ! can_sudo; then
        log_skip "System tasks skipped (sudo unavailable, restricted, or non-interactive without NOPASSWD)"
        return 0
    fi

    # APT
    if command -v apt-get >/dev/null 2>&1; then
        run_cmd "apt-get autoremove" sudo apt-get autoremove --purge -y
        run_cmd "apt-get autoclean" sudo apt-get autoclean -y
        run_cmd "apt-get clean" sudo apt-get clean
    else
        log_skip "APT (apt-get not present)"
    fi

    # systemd journal
    if [ -d /run/systemd/system ] && command -v journalctl >/dev/null 2>&1; then
        run_cmd "journalctl vacuum" sudo journalctl --vacuum-time="$JOURNAL_TIME"
    else
        log_skip "systemd journal (systemd not running or journalctl missing)"
    fi

    # Disabled Snap revisions
    if [ -d /run/systemd/system ] && command -v snap >/dev/null 2>&1; then
        local disabled_snaps
        disabled_snaps=$(snap list --all 2>/dev/null | awk '/disabled/{print $1 ":" $3}' || true)
        if [ -n "$disabled_snaps" ]; then
            local entry name rev
            while IFS= read -r entry; do
                [ -n "$entry" ] || continue
                name="${entry%%:*}"
                rev="${entry##*:}"
                run_cmd "snap remove $name rev $rev" sudo snap remove "$name" --revision="$rev"
            done <<< "$disabled_snaps"
        else
            log_skip "Snap (no disabled revisions)"
        fi
    fi
}

confirm_run() {
    if [ "$DRY_RUN" = true ] || [ "$ASSUME_YES" = true ]; then
        return 0
    fi
    if [ ! -t 0 ]; then
        echo "ERROR: Refusing interactive prompt without a TTY. Pass --yes or --dry-run." >&2
        exit 1
    fi
    local mode="standard"
    [ "$CLEAN_ALL" = true ] && mode="aggressive (--all)"
    printf 'Proceed with %s WSL cleanup (sudo=%s, tmp-days=%s, stale=%sd atime / %sd mtime)? [y/N] ' \
        "$mode" "$USE_SUDO" "$TMP_DAYS" "$STALE_ATIME_DAYS" "$STALE_MTIME_DAYS"
    local reply
    read -r reply
    if [[ ! "$reply" =~ ^[Yy]$ ]]; then
        log "Aborted."
        exit 0
    fi
}

main() {
    parse_args "$@"
    confirm_run

    if [ "$DRY_RUN" = true ]; then
        log "DRY RUN MODE: no files or packages will be modified."
    fi

    report_disk_usage "Disk usage before"
    clean_user_basics
    clean_dev_caches
    clean_heavy_caches
    clean_system

    printf '\n'
    report_disk_usage "Disk usage after"
    if [ "$DRY_RUN" = false ]; then
        log "Tip: See comments at the top of $(readlink -f -- "$0" 2>/dev/null || echo "$0") for WSL2 .vhdx compaction instructions."
    fi
}

main "$@"
