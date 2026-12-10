#!/usr/bin/env bash
set -euo pipefail

# Usage: ./repair.sh [hostname] [flake-path]
# Example: ./repair.sh modulosaurus /etc/nixos
# See https://github.com/NixOS/nix/issues/9285

HOST="${1:-$(hostname -s)}"
FLAKE="${2:-/etc/nixos}"
SYSTEM="$FLAKE#nixosConfigurations.\"$HOST\".config.system.build.toplevel"

if [[ ! -f "$FLAKE/flake.nix" || ! -f "$FLAKE/flake.lock" ]]; then
    echo "ERROR: flake.nix or flake.lock missing in $FLAKE" >&2
    exit 1
fi

sudo -v
NIX=(sudo nix --extra-experimental-features 'nix-command flakes')

step() {
    printf '\n=== [%s/5] %s ===\n' "$1" "$2"
}

printf 'Repairing Nix store for %s (%s)\n' "$HOST" "$FLAKE"

step 1 "Inspect kernel logs (last 24 hours)"
logs=$(sudo journalctl --since '24 hours ago' _TRANSPORT=kernel --no-pager)
printf '%s\n' "$logs" | grep -Ei 'I/O error|btrfs|ext4|nvme|corrupt|xfs|hardware error|mce' || true

# Do not repair on potentially failing hardware without reviewing the logs.
read -r -p 'Continue with store repair? [y/N] ' answer
if [[ "$answer" != [yY] ]]; then
    echo 'Repair cancelled.'
    exit 1
fi

step 2 "Check store and database consistency"
# This check can fail with missing .drv files / SQLite foreign key errors.
# It may also remove invalid registrations from the database.
if ! sudo nix-store --verify; then
    echo 'WARNING: Initial verification failed; continuing with evaluation repair.' >&2
fi

step 3 "Recreate missing or corrupted derivations"
drv=$("${NIX[@]}" eval --repair --option eval-cache false \
    --no-update-lock-file --raw "$SYSTEM.drvPath")
printf 'System derivation: %s\n' "$drv"
if [[ ! -f "$drv" ]]; then
    echo 'ERROR: System derivation still missing.' >&2
    exit 1
fi

step 4 "Build system in repair mode (without activation)"
"${NIX[@]}" build --repair --option eval-cache false \
    --no-update-lock-file --no-link --print-out-paths "$SYSTEM"

step 5 "Verify and repair all registered store paths"
if ! sudo nix-store --verify --check-contents --repair; then
    echo 'WARNING: System build succeeded, but full store verification failed.' >&2
    echo 'Older generations or paths without available substitutes may still be affected.' >&2
    exit 1
fi

printf '\nRepair completed. System built; store verification succeeded.\n'
echo 'No system activation or garbage collection was performed.'
echo 'You can now run your normal switch script.'
