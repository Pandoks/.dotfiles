#!/bin/sh
set -eu

host=$1
shift
PATH="/opt/homebrew/bin:$PATH"

# Tailscale SSH can't connect to the machine it runs on.
hostname=$(ssh -TG "$host" | awk '$1 == "hostname" { print $2 }')
local_ip=$(tailscale ip -4)
if [ -n "$local_ip" ] && [ "$(tailscale ip -4 "$hostname")" = "$local_ip" ]; then
  exec "$HOME/.local/bin/ardia" "$@"
fi
exec ssh -T -o BatchMode=yes -o ConnectTimeout=5 "$host" .local/bin/ardia "$@"
