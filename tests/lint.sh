#!/usr/bin/env bash
# Formatting, TFLint, ShellCheck of the scripts and of the rendered startup script. Needs terraform (or TF=tofu), tflint and shellcheck.
set -euo pipefail
cd "$(dirname "$0")/.."
tf=${TF:-terraform}

"$tf" fmt -check -recursive
tflint --recursive
shellcheck scripts/*.sh tests/*.sh tests/check-gateway/*.sh tests/check-gateway/stubs/*

# Render the startup script as the module does it. "console" prints it between <<EOT and EOT. It runs in an empty directory,
# where it needs no provider and no init.
empty=$(mktemp -d)
rendered=$empty/startup.sh
trap 'rm -rf "$empty"' EXIT
echo "templatefile(\"$PWD/templates/startup.sh.tftpl\", { vm_revision = \"1\", extra_startup_script = \"echo extra\" })" |
  "$tf" -chdir="$empty" console | sed '1{/^<<EOT$/d;};${/^EOT$/d;}' >"$rendered"
shellcheck "$rendered"
grep -q '^echo extra$' "$rendered"
# The script inside the startup script
sed -n "/<<'NAT_GATEWAY'$/,/^NAT_GATEWAY$/p" "$rendered" | sed '1d;/^NAT_GATEWAY$/,$d' | shellcheck -
echo "lint: OK"
