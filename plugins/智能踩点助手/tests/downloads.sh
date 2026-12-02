#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
download_dir="$fixture/partial"
mkdir -p "$download_dir"
printf 'sound-data' > "$fixture/reference"
digest="$(shasum -a 256 "$fixture/reference" | awk '{print $1}')"
cat > "$fixture/curl" <<'CURL'
#!/bin/bash
set -e
target="${!#}"
printf 'called\n' >> "$DAFENQI_DOWNLOAD_FIXTURE/calls"
if [ -s "$target" ]; then
    cat "$DAFENQI_DOWNLOAD_FIXTURE/reference" > "$target"
else
    printf 'sound' > "$target"
    exit 28
fi
CURL
chmod +x "$fixture/curl"
export DAFENQI_DOWNLOAD_FIXTURE="$fixture"
sed "s|/usr/bin/curl|$fixture/curl|" "$repo/shared/shell/downloads.sh" > "$fixture/downloads.sh"
source "$fixture/downloads.sh"
printf 'old model' > "$fixture/model"
download https://test.invalid "$digest" "$fixture/model" 1 https://backup.invalid
cmp "$fixture/model" "$fixture/reference"
test "$(wc -l < "$fixture/calls" | tr -d ' ')" = 2
download https://test.invalid "$digest" "$fixture/model" 1
test "$(wc -l < "$fixture/calls" | tr -d ' ')" = 2
echo 'PASS resume, verified replacement, and zero network activity on an intact model'
