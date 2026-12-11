#!/bin/bash
set -euo pipefail
resources=$(cd -- "$(dirname -- "$0")/Contents" && pwd)
exec /bin/bash "$resources/install-shibuki.sh" /Applications
