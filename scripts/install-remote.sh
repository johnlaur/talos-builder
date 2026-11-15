#!/usr/bin/env bash
#
# Push a Talos image and the installer script to a node and run it.
# Assumes passwordless ssh to root@<node> lands in the privileged pod
# where /host is the node's rootfs.
#
# Usage:  install-remote.sh <image.raw.xz> <node>

set -euo pipefail

DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case $1 in
        -d|--dry-run) DRY_RUN=1; shift ;;
        -h|--help)
            echo "usage: $0 [-d|--dry-run] <image.raw.xz> <node>"
            exit 0 ;;
        --) shift; break ;;
        -*) echo "error: unknown flag: $1" >&2; exit 2 ;;
        *)  break ;;
    esac
done

if [[ $# -ne 2 ]]; then
    echo "usage: $0 [-d|--dry-run] <image.raw.xz> <node>" >&2
    exit 2
fi

IMAGE=$1
NODE=$2

[[ -f $IMAGE ]]         || { echo "error: $IMAGE not found" >&2; exit 1; }
[[ $IMAGE == *.raw.xz ]] || { echo "error: expected a .raw.xz file, got $IMAGE" >&2; exit 1; }

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALLER=$HERE/install-image.sh
[[ -f $INSTALLER ]] || { echo "error: $INSTALLER not found next to this script" >&2; exit 1; }

STAMP=$(date +%Y%m%d-%H%M%S)
REMOTE_DIR=/host/var/tmp
REMOTE_IMG=$REMOTE_DIR/talos-install-$STAMP.raw.xz
REMOTE_SCRIPT=$REMOTE_DIR/install-image.sh
TARGET=root@$NODE

echo ">>> ensuring $REMOTE_DIR exists on $NODE"
ssh "$TARGET" "mkdir -p '$REMOTE_DIR'"

echo ">>> copying installer -> $TARGET:$REMOTE_SCRIPT"
scp "$INSTALLER" "$TARGET:$REMOTE_SCRIPT"

echo ">>> copying image -> $TARGET:$REMOTE_IMG"
scp "$IMAGE" "$TARGET:$REMOTE_IMG"

REMOTE_FLAGS=""
[[ $DRY_RUN -eq 1 ]] && REMOTE_FLAGS="-d"

echo ">>> running installer on $NODE${REMOTE_FLAGS:+ (dry run)}"
ssh -t "$TARGET" "bash '$REMOTE_SCRIPT' $REMOTE_FLAGS '$REMOTE_IMG'"

echo
if [[ $DRY_RUN -eq 1 ]]; then
    echo ">>> dry run finished on $NODE. no changes made."
else
    echo ">>> installer finished on $NODE. reboot the node when ready."
fi
