#!/usr/bin/env bash
set -euo pipefail

# Installs a tightly scoped sudoers rule allowing Geyser.app to pause macOS
# AWDL (awdl0) Wi-Fi radio hopping ONLY while actively streaming, and restore
# it automatically when the stream ends or Geyser quits.

TARGET_USER="${SUDO_USER:-$USER}"
RULE_FILE="/etc/sudoers.d/geyser-awdl"
TMP_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE"' EXIT

cat > "$TMP_FILE" <<EOF
# Allow Geyser to pause/resume awdl0 during active streaming sessions without a password prompt.
$TARGET_USER ALL=(root) NOPASSWD: /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up
EOF

chmod 0440 "$TMP_FILE"
visudo -cf "$TMP_FILE"

echo "==> Installing scoped sudoers rule at $RULE_FILE for user '$TARGET_USER'..."
sudo install -o root -g wheel -m 0440 "$TMP_FILE" "$RULE_FILE"
sudo visudo -cf "$RULE_FILE"

echo "==> Done! Geyser.app will now automatically pause awdl0 while streaming and restore it when you stop."
echo "    To remove later: sudo rm -f $RULE_FILE"
