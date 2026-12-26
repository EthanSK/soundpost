#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
sips -s format png docs/card.svg --out docs/card.png >/dev/null
