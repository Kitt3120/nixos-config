#!/usr/bin/env bash
set -euo pipefail

# Usage: ./repair.sh [flake-path] [hostname]
# Recovery for missing/corrupted Nix store paths (including NixOS/nix#9285).
# Run only on stable hardware; stop other builds, GC and store optimisation first.

usage() {
    cat <<'EOF'
Usage: repair.sh [flake-path] [hostname]
  No path: search the working directory and its parents for flake.nix,
           then the script directory and its parents. Never assume /etc/nixos.
  No host: use the local short hostname.
  A flake.lock is required. No automatic system activation.
  Optional interactive GC and old generation deletion before full repair.
  Final checks include the running system and selected system profile.
EOF
}
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then usage; exit 0; fi
if (( $# > 2 )); then usage >&2; exit 2; fi

find_flake() {
    local dir=$1
    while :; do
        if [[ -f "$dir/flake.nix" ]]; then printf '%s\n' "$dir"; return 0; fi
        [[ "$dir" == / ]] && return 1
        dir=$(dirname -- "$dir")
    done
}

SCRIPT=$(realpath -- "${BASH_SOURCE[0]}")
if [[ -n "${1:-}" ]]; then
    if ! FLAKE=$(cd -- "$1" && pwd -P); then
        echo "ERROR: Not a directory: $1" >&2; exit 2
    fi
else
    if ! FLAKE=$(find_flake "$(pwd -P)") && \
       ! FLAKE=$(find_flake "$(dirname -- "$SCRIPT")"); then
        echo 'ERROR: No flake.nix found. Pass the flake directory explicitly.' >&2
        exit 2
    fi
fi
HOST=${2:-$(hostname -s)}
if [[ ! "$HOST" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]]; then
    echo "ERROR: Unsupported hostname: $HOST" >&2; exit 2
fi
if [[ ! -f "$FLAKE/flake.nix" || ! -f "$FLAKE/flake.lock" ]]; then
    echo "ERROR: flake.nix or flake.lock missing in $FLAKE" >&2
    exit 2
fi
if [[ "$FLAKE" == *'#'* ]]; then
    echo 'ERROR: Flake directory must not contain a # character.' >&2; exit 2
fi

# Elevate once so a long repair does not depend on the sudo timestamp.
# Pass absolute, already resolved arguments to preserve the caller's selection.
if (( EUID != 0 )); then
    exec sudo -- bash "$SCRIPT" "$FLAKE" "$HOST"
fi

BASE="$FLAKE#nixosConfigurations.\"$HOST\".config.system.build"
SYSTEM="$BASE.toplevel"
BATCH_SIZE=128
NIX=(nix --extra-experimental-features 'nix-command flakes' --store local)
STORE=(nix-store --store local)
EVAL_OPTIONS=(--repair --option eval-cache false --no-update-lock-file)
REPORT=$(mktemp -d "${TMPDIR:-/tmp}/nix-repair.XXXXXXXX")
exec > >(tee -a "$REPORT/repair.log") 2>&1
gc_roots=
cleanup_roots() {
    if [[ -n "$gc_roots" ]]; then
        rm -f -- "$gc_roots/running" "$gc_roots/selected"
        rmdir -- "$gc_roots" || true
    fi
}
trap cleanup_roots EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

step() { printf '\n=== [%s/10] %s ===\n' "$1" "$2"; }
exists() { [[ -e "$1" || -L "$1" ]]; }

# Snapshot the registered paths without running the legacy DB verifier,
# which can remove records or abort on a foreign-key constraint.
read_paths() {
    "${NIX[@]}" path-info --all > "$REPORT/paths.txt"
    mapfile -t paths < "$REPORT/paths.txt"
    if (( ${#paths[@]} == 0 )); then
        echo 'ERROR: No registered store paths found; refusing to continue.' >&2
        exit 1
    fi
    printf 'Registered paths: %s\n' "${#paths[@]}"
}

attempts=0
successes=0
failures=0
repair_path() {
    local path=$1
    attempts=$((attempts + 1))
    printf 'REPAIRING: %s\n' "$path"
    local rc=0
    "${STORE[@]}" --repair-path "$path" || rc=$?
    if (( rc >= 128 )); then exit "$rc"; fi
    if (( rc == 0 )) && exists "$path" && \
        "${STORE[@]}" --verify-path "$path"; then
        successes=$((successes + 1))
        printf 'REPAIRED AND VERIFIED: %s\n' "$path"
    else
        failures=$((failures + 1))
        printf 'REPAIR FAILED: %s\n' "$path"
        printf '%s\n' "$path" >> "$REPORT/failed-attempts.txt"
    fi
}

repair_missing() {
    local skip_drv=$1 path
    local -a missing=()
    for path in "${paths[@]}"; do
        [[ -n "$path" ]] || continue
        if [[ "$skip_drv" == yes && "$path" == *.drv ]]; then continue; fi
        if ! exists "$path"; then missing+=("$path"); fi
    done
    printf 'Missing paths in this pass: %s\n' "${#missing[@]}"
    for path in "${missing[@]}"; do
        # Repairing one path may also have restored others.
        if ! exists "$path"; then repair_path "$path"; fi
    done
}

# Verify chunks with the exact-path Nix command. Split failing chunks until we know
# the exact damaged/unreadable path, without parsing Nix diagnostic text.
# Do not retry unexpected exit codes (e.g. interrupted commands).
verify_batch() {
    local rc mid
    if (( $# == 0 )); then return 0; fi
    if "${STORE[@]}" --verify-path "$@" \
        > "$REPORT/batch.log" 2>&1; then
        return 0
    else
        rc=$?
    fi
    case "$rc" in
        1|4|5) ;;
        *) cat "$REPORT/batch.log"; echo "ERROR: Verification exited with $rc" >&2; exit "$rc" ;;
    esac
    if (( $# == 1 )); then
        printf 'UNVERIFIED: %s\n' "$1"
        cat "$REPORT/batch.log"
        printf '%s\n' "$1" >> "$REPORT/damaged-paths.txt"
        return 0
    fi
    mid=$(( $# / 2 ))
    verify_batch "${@:1:mid}"
    verify_batch "${@:mid+1}"
}

# Resolve each profile link explicitly. A missing link or an unresolvable
# store path is a failed check, never a successful empty verification.
verify_system_closure() {
    local link=$1 log=$2 target rc=0
    printf 'Checking system closure: %s\n' "$link"
    if ! target=$(realpath -e -- "$link") || [[ "$target" != /nix/store/* ]]; then
        printf 'ERROR: Cannot resolve %s to an existing store path.\n' "$link" | tee "$log" >&2
        return 4
    fi
    printf 'Store target: %s\n' "$target" | tee "$log"
    "${NIX[@]}" store verify --recursive --no-trust --log-format raw "$target" \
        2>&1 | tee -a "$log" || rc=$?
    if (( rc != 0 )); then
        printf 'WARNING: Closure verification failed (exit %s): %s\n' "$rc" "$link" >&2
    fi
    return "$rc"
}


# Re-evaluate after GC as unrooted derivations may have been collected.
repair_evaluation() {
    local target drv
    eval_ok=yes
    for target in "$BASE.nixos-rebuild" "$SYSTEM"; do
        if drv=$("${NIX[@]}" eval "${EVAL_OPTIONS[@]}" --raw "$target.drvPath") && [[ -f "$drv" ]]; then
            printf 'Derivation: %s\n' "$drv"
        else
            printf 'WARNING: Could not reconstruct %s\n' "$target" >&2
            eval_ok=no
        fi
    done
    [[ "$eval_ok" == yes ]]
}

confirm() {
    local answer
    read -r -p "$1 [y/N] " answer || return 1
    [[ "$answer" == [yY] ]]
}

# Only repair missing runtime dependencies of the two system roots during
# bootstrap; leave the rest for after optional garbage collection.
bootstrap_closures() {
    local link target path rc=0
    for link in /run/current-system /nix/var/nix/profiles/system; do
        if ! target=$(realpath -e -- "$link") || [[ "$target" != /nix/store/* ]]; then
            echo "WARNING: Cannot resolve $link; skipping early cleanup." >&2
            rc=1
            continue
        fi
        if ! "${STORE[@]}" --query --requisites "$target" > "$REPORT/bootstrap-closure.txt"; then
            echo "WARNING: Cannot enumerate $link; skipping early cleanup." >&2
            rc=1
            continue
        fi
        while IFS= read -r path; do
            [[ -n "$path" ]] || continue
            if ! exists "$path"; then repair_path "$path"; fi
        done < "$REPORT/bootstrap-closure.txt"
    done
    return "$rc"
}

# Explicit temporary GC roots for the running and selected system, even
# if the running generation is not the selected one. Never edit Nix's DB.
protect_systems() {
    local running selected
    running=$(realpath -e -- /run/current-system) || return 1
    selected=$(realpath -e -- /nix/var/nix/profiles/system) || return 1
    [[ "$running" == /nix/store/* && "$selected" == /nix/store/* ]] || return 1
    gc_roots=$(mktemp -d /nix/var/nix/gcroots/nix-repair.XXXXXXXX) || return 1
    ln -s -- "$running" "$gc_roots/running" || return 1
    ln -s -- "$selected" "$gc_roots/selected" || return 1
}

run_cleanup() {
    local log=$1 rc=0
    shift
    # Detailed output in report; console shows only tail and status.
    "$@" > "$log" 2>&1 || rc=$?
    tail -n 5 -- "$log"
    if (( rc >= 128 )); then exit "$rc"; fi
    return "$rc"
}

printf 'Repairing Nix store for %s (%s)\n' "$HOST" "$FLAKE"
printf 'Report directory (root-owned): %s\n' "$REPORT"

step 1 'Inspect kernel logs (last 24 hours)'
if logs=$(journalctl --since '24 hours ago' _TRANSPORT=kernel --no-pager); then
    printf '%s\n' "$logs" | grep -Ei 'I/O error|btrfs|ext4|nvme|corrupt|xfs|hardware error|mce' || true
else
    echo 'WARNING: Could not read kernel logs.' >&2
fi
printf '\nWARNING: Repair modifies store paths. Interrupted repair can break the running system.\n'
printf 'Ensure backups exist, hardware is stable, and no other Nix build/GC/optimisation is running.\n'
read -r -p 'Continue with store repair? [y/N] ' answer || exit 1
if [[ "$answer" != [yY] ]]; then echo 'Repair cancelled.'; exit 1; fi
: > "$REPORT/failed-attempts.txt"
: > "$REPORT/damaged-paths.txt"

step 2 'Bootstrap Nix store and reconstruct current derivations'
bootstrap_ok=no
read_paths
bootstrap_closures_ok=no
if bootstrap_closures; then bootstrap_closures_ok=yes; fi
if repair_evaluation && [[ "$bootstrap_closures_ok" == yes ]]; then
    bootstrap_ok=yes
else
    echo 'WARNING: Bootstrap incomplete. Full repair will still be attempted.' >&2
fi

step 3 'Optional cleanup before full store repair'
gc_status='Skipped (not requested)'
generations_status='Skipped (not requested)'
cleanup_ok=yes
gc_requested=no
generations_requested=no
printf '%s\n' 'This removes all unreachable store paths (not only derivations), without deleting generations.'
if confirm 'Delete unused derivations?'; then gc_requested=yes; fi
printf '%s\n' 'WARNING: This deletes old generations of profiles (including system and user profiles found by Nix).' \
    'You will lose their rollback history. This also runs garbage collection.'
if confirm 'Delete unused generations?'; then generations_requested=yes; fi
if [[ "$gc_requested" == yes || "$generations_requested" == yes ]]; then
    # Refuse optional destructive cleanup if core functionality or either
    # system closure cannot be verified. Continue with the full repair instead.
    preflight_ok=yes
    if [[ "$bootstrap_ok" != yes ]]; then
        preflight_ok=no
    else
        verify_system_closure /run/current-system "$REPORT/pre-gc-running.log" || preflight_ok=no
        verify_system_closure /nix/var/nix/profiles/system "$REPORT/pre-gc-selected.log" || preflight_ok=no
    fi
    if [[ "$preflight_ok" == yes ]]; then
        protect_systems || preflight_ok=no
    fi
    if [[ "$preflight_ok" == yes ]]; then
        "${STORE[@]}" --gc --print-dead > "$REPORT/pre-gc-dead.txt" 2> "$REPORT/pre-gc-dead.log" || preflight_ok=no
    fi
    if [[ "$preflight_ok" != yes ]]; then
        echo 'WARNING: Cleanup skipped because bootstrap or safety checks failed.' >&2
        [[ "$gc_requested" != yes ]] || gc_status='Skipped (safety check failed)'
        [[ "$generations_requested" != yes ]] || generations_status='Skipped (safety check failed)'
        cleanup_ok=no
    else
        printf 'Unreachable paths before cleanup: %s\n' "$(wc -l < "$REPORT/pre-gc-dead.txt")"
        if [[ "$gc_requested" == yes ]]; then
            echo 'Running store garbage collection...'
            if run_cleanup "$REPORT/gc.log" "${STORE[@]}" --gc; then
                gc_status='OK (exit 0)'
            else
                rc=$?
                gc_status="FAILED (exit $rc)"
                cleanup_ok=no
            fi
        fi
        if [[ "$generations_requested" == yes ]]; then
            if [[ "$cleanup_ok" != yes ]]; then
                generations_status='Skipped (previous GC failed)'
            else
                echo 'Deleting old generations and collecting unreachable store paths...'
                if run_cleanup "$REPORT/gc-generations.log" nix-collect-garbage --store local -d; then
                    generations_status='OK (exit 0)'
                else
                    rc=$?
                    generations_status="FAILED (exit $rc; generations may already have been deleted)"
                    cleanup_ok=no
                fi
            fi
        fi
    fi
fi

step 4 'Scan and repair missing non-derivation paths'
read_paths
repair_missing yes

step 5 'Reconstruct derivations from the locked flake after optional cleanup'
repair_evaluation || true

step 6 'Rescan all registered paths, including derivations'
read_paths
repair_missing no

step 7 'Verify store contents and repair damaged paths'
read_paths
present=()
for path in "${paths[@]}"; do
    if [[ -n "$path" ]] && exists "$path"; then present+=("$path"); fi
done
# Keep the batch size unchanged, but report progress only about every 10%.
# Print after verification so the counter reflects completed work.
total=${#present[@]}
next_progress=10
printf 'Checking contents of %s existing store paths...\n' "$total"
for ((offset=0; offset<total; offset+=BATCH_SIZE)); do
    verify_batch "${present[@]:offset:BATCH_SIZE}"
    checked=$((offset + BATCH_SIZE < total ? offset + BATCH_SIZE : total))
    percent=$((checked * 100 / total))
    if (( percent >= next_progress || checked == total )); then
        printf 'Verification progress: %3d%% (%d/%d paths checked)\n' "$percent" "$checked" "$total"
        next_progress=$(( (percent / 10 + 1) * 10 ))
    fi
done
while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    repair_path "$path"
done < "$REPORT/damaged-paths.txt"

step 8 'Build the system in repair mode (without activation)'
build_ok=no
if [[ "$eval_ok" == yes ]]; then
    if (( failures > 0 )); then
        echo 'WARNING: Some repairs failed; build may still work if those paths are unrelated.' >&2
    fi
    if "${NIX[@]}" build "${EVAL_OPTIONS[@]}" --no-link --print-out-paths "$SYSTEM"; then
        build_ok=yes
    else
        echo 'WARNING: System build failed; continuing to final verification.' >&2
    fi
else
    echo 'WARNING: Skipping build because repair evaluation failed.' >&2
fi

step 9 'Final verification of all registered paths'
read_paths
: > "$REPORT/still-missing.txt"
for path in "${paths[@]}"; do
    [[ -n "$path" ]] || continue
    if ! exists "$path"; then printf '%s\n' "$path" >> "$REPORT/still-missing.txt"; fi
done
verify_rc=0
"${NIX[@]}" store verify --all --no-trust --log-format raw \
    2>&1 | tee "$REPORT/final-verify.log" || verify_rc=$?

step 10 'Verify running system and selected system profile closures'


running_rc=0
profile_rc=0
verify_system_closure /run/current-system "$REPORT/running-system-verify.log" || running_rc=$?
verify_system_closure /nix/var/nix/profiles/system "$REPORT/system-profile-verify.log" || profile_rc=$?

closure_status() {
    if (( $1 == 0 )); then printf 'OK (exit 0)';
    else printf 'FAILED (exit %s)' "$1"; fi
}

printf '\n=== Repair summary ===\n'
printf 'Bootstrap successful:      %s\n' "$bootstrap_ok"
printf 'Delete unused derivations: %s\n' "$gc_status"
printf 'Delete old generations:    %s\n' "$generations_status"
printf 'Individual repair attempts: %s\n' "$attempts"
printf 'Repaired and verified:      %s\n' "$successes"
printf 'Failed repair attempts:    %s (may include paths later restored)\n' "$failures"
printf 'Still missing:             %s\n' "$(wc -l < "$REPORT/still-missing.txt")"
printf 'System build successful:   %s\n' "$build_ok"
printf 'Final verification status: %s\n' "$verify_rc"
printf 'Running system closure:    %s\n' "$(closure_status "$running_rc")"
printf 'Selected system profile:   %s\n' "$(closure_status "$profile_rc")"
printf 'Reports: %s\n' "$REPORT"
echo 'No system activation, manual DB edits or lock-file updates performed.'
if [[ -s "$REPORT/still-missing.txt" ]]; then
    echo 'Still missing paths:'
    cat "$REPORT/still-missing.txt"
fi
if (( running_rc != 0 || profile_rc != 0 )); then
    echo 'WARNING: System closure verification failed. Inspect the reports before rebooting.' >&2
    exit 1
fi
if [[ "$build_ok" != yes || "$verify_rc" != 0 || -s "$REPORT/still-missing.txt" ]]; then
    echo 'WARNING: Recovery incomplete. Both system closures passed, but build/store issues remain.' >&2
    echo 'Closure checks do not verify the bootloader, hardware or mutable system data.' >&2
    exit 1
fi
echo 'Repair completed. Build, store content and both system closure checks succeeded.'
echo 'You can now run your normal switch script.'
if [[ "$cleanup_ok" != yes ]]; then
    echo 'WARNING: Store recovery succeeded, but requested cleanup did not complete.' >&2
    exit 1
fi
