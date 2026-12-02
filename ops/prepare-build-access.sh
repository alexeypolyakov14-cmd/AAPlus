#!/usr/bin/env bash
set -euo pipefail
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || fail 'Run as root on the AA+ application server.'
host=${1:?Pass the public SSH hostname or IPv4 address as the first argument}
[[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || fail 'Invalid SSH hostname.'
[[ $# == 1 || ( $# == 2 && $2 == --rotate ) ]] || fail 'Usage: prepare-build-access.sh HOST [--rotate]'

account=aaplus-build-ssh
description='AA+ read-only build export'
account_home=/var/lib/aaplus-build-ssh
context=/opt/aa-plus-pilot-v8/gpu-starter/runpod-image
secrets=/root/aaplus-build-access
for file in Dockerfile nginx.conf.in start.sh; do
  [[ -f $context/$file ]] || fail "Missing $context/$file"
done
[[ -d $context/models ]] || fail "Missing $context/models"

install -d -m 0700 "$secrets"
exec 9>"$secrets/.setup.lock"
flock -x 9
stage=$(mktemp -d "$secrets/.setup.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

if ! getent passwd "$account" >/dev/null; then
  [[ ! -e $account_home ]] || fail "Existing directory $account_home needs review."
  useradd --system --user-group --no-create-home --home-dir "$account_home" \
    --shell /bin/sh --comment "$description" "$account"
fi
IFS=: read -r _ _ uid _ comment home shell < <(getent passwd "$account")
[[ $uid != 0 && $comment == "$description" && $home == "$account_home" && $shell == /bin/sh ]] ||
  fail "Existing account $account needs review."

runuser -u "$account" -- /bin/sh -ec '
  cd "$1"
  for file in Dockerfile nginx.conf.in start.sh; do test -r "$file"; done
  problem=$(find models \( -type f ! -readable -o -type d \( ! -readable -o ! -executable \) \) -print -quit)
  test -z "$problem"
' sh "$context" || fail "The build account cannot read the build context."

key=$secrets/AA_BUILD_SSH_KEY
if [[ ! -e $key ]]; then
  ssh-keygen -q -t ed25519 -N '' -C "$account" -f "$stage/key"
  mv "$stage/key" "$key"
fi
write_authorization() {
  local public
  public=$(ssh-keygen -y -P '' -f "$1") || return 1
  printf 'restrict,command="/usr/bin/tar -C %s -czf - Dockerfile start.sh nginx.conf.in models" %s\n' \
    "$context" "$public"
}
write_authorization "$key" > "$stage/authorized_keys"

printf '%s@%s\n' "$account" "$host" > "$stage/AA_BUILD_SSH_TARGET"
for pub in /etc/ssh/ssh_host_{ecdsa,ed25519,rsa}_key.pub; do
  [[ -f $pub ]] || continue
  read -r algorithm data _ < "$pub"
  printf '%s %s %s\n' "$host" "$algorithm" "$data"
done > "$stage/AA_BUILD_KNOWN_HOSTS"
[[ -s $stage/AA_BUILD_KNOWN_HOSTS ]] || fail 'No SSH host public keys found.'

install -d -o root -g root -m 0755 "$account_home" "$account_home/.ssh"
auth=$account_home/.ssh/authorized_keys
pending=$secrets/.AA_BUILD_SSH_KEY.next
if [[ ${2:-} == --rotate && ! -e $pending ]]; then
  cmp -s "$auth" "$stage/authorized_keys" || fail "Existing $auth differs; nothing replaced."
  ssh-keygen -q -t ed25519 -N '' -C "$account" -f "$stage/next"
  mv -T "$stage/next" "$pending"
fi
if [[ -e $pending ]]; then
  # Keep both files recoverable until sshd recognizes the replacement public key.
  write_authorization "$pending" > "$stage/replacement"
  if ! cmp -s "$auth" "$stage/replacement"; then
    cmp -s "$auth" "$stage/authorized_keys" || fail "Existing $auth differs; nothing replaced."
    install -o root -g root -m 0644 "$stage/replacement" "$auth.new"
    mv -T "$auth.new" "$auth"
  fi
  mv -T "$pending" "$key"
elif [[ ! -e $auth ]]; then
  install -o root -g root -m 0644 "$stage/authorized_keys" "$auth.new"
  mv -T "$auth.new" "$auth"
else
  cmp -s "$auth" "$stage/authorized_keys" || fail "Existing $auth differs; nothing replaced."
fi
for name in AA_BUILD_SSH_TARGET AA_BUILD_KNOWN_HOSTS; do
  mv "$stage/$name" "$secrets/$name"
done
printf 'AA+ BUILD ACCESS READY\n'
