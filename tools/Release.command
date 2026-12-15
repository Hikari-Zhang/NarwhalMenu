#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./tools/release.sh
open "$PWD/dist"
