#!/usr/bin/env sh

set -eu

if ! command -v pwsh >/dev/null 2>&1; then
  echo 'PowerShell 7.6+ (pwsh) is required to run the Azure Automation provisioning hooks on POSIX systems.' >&2
  exit 1
fi

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
case "${1:-postprovision}" in
  preprovision|postprovision) exec pwsh -NoProfile -NonInteractive -File "$SCRIPT_DIR/${1:-postprovision}.ps1" ;;
  *) exit 2 ;;
esac
