#!/usr/bin/env bash
set -euo pipefail

gh auth status
./create-build.sh
[ -e build.log ] && /bin/rm build.log
$OUT_SCRIPT 2>&1 | tee build.log

./release-kernel.sh

