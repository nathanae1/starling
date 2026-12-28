#!/usr/bin/env bash
# Exercise the Proxmox staging flow without running pct or a real installer.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export MOCK_CT="$WORK/container"
mkdir -p "$WORK/bin" "$MOCK_CT/root"
printf 'relay binary fixture\n' > "$WORK/relay"

cat > "$WORK/bin/pct" <<'PCT'
#!/usr/bin/env bash
set -euo pipefail

case "$1" in
  create|start) ;;
  push)
    if [[ "$3" == */install-debian.sh ]]; then
      # Check the real installer's relative paths without making system changes.
      cat > "$MOCK_CT$4" <<'INSTALLER'
#!/usr/bin/env bash
set -euo pipefail
[[ -f "$1" ]]
[[ -f "$(dirname "$0")/../config.example.toml" ]] || {
  echo "missing configuration relative to installer" >&2
  exit 1
}
[[ -f "$(dirname "$0")/../systemd/starling-relay.service" ]] || {
  echo "missing systemd unit relative to installer" >&2
  exit 1
}
echo "installer paths verified"
INSTALLER
    else
      cp "$3" "$MOCK_CT$4"
    fi
    ;;
  exec)
    # The local-binary scenario only executes the package-staging command.
    [[ "$#" == 6 && "$3" == -- && "$4" == bash && "$5" == -lc ]]
    [[ "$6" == "mkdir -p /root/pkg/"* ]]
    staging="$(printf '%s' "$6" | sed "s|/root/|$MOCK_CT/root/|g")"
    unmapped="${staging//"$MOCK_CT/root/"/}"
    [[ "$unmapped" != *"/root/"* ]]
    bash -c "$staging"
    ;;
  *) echo "unexpected pct command: $*" >&2; exit 1 ;;
esac
PCT

cat > "$WORK/bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
exit 0
SLEEP
chmod +x "$WORK/bin/pct" "$WORK/bin/sleep"

OUTPUT="$(PATH="$WORK/bin:$PATH" bash "$SCRIPTS/proxmox-install.sh" 200 "$WORK/relay")"
grep -Fx 'installer paths verified' <<< "$OUTPUT"
grep -Fx 'Pair a phone:  pct exec 200 -- sudo -u starling starling-relay pair --config /etc/starling-relay/config.toml --label my-phone' <<< "$OUTPUT"
