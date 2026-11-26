#!/bin/zsh
# Builds the built-in SSH client sources against a local SwiftNIO SSH test
# server. Test keys are generated per run; the package build is cached.
set -euo pipefail
cd "${0:A:h}/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
key_dir=$(mktemp -d /tmp/ornithopter-builtin-ssh-keys.XXXXXX)
trap 'rm -rf "$key_dir"' EXIT
scratch_dir="${TMPDIR:-/tmp}/ornithopter-builtin-ssh-build"

make_key() { /usr/bin/ssh-keygen -q -N "$2" -C test -f "$key_dir/$1" "${@:3}"; }
make_key id_ed25519 "" -t ed25519
make_key id_ed25519_enc "pass phrase" -t ed25519
make_key id_rsa "" -t rsa -b 2048
make_key id_ecdsa "" -t ecdsa
make_key id_ecdsa384 "" -t ecdsa -b 384
make_key id_ecdsa521 "" -t ecdsa -b 521
make_key id_ecdsa_enc "pass phrase" -t ecdsa
make_key id_ecdsa_pem "" -t ecdsa -m PEM

xcrun swift build --package-path Tests/BuiltinSSH --scratch-path "$scratch_dir" -q
"$scratch_dir/debug/BuiltinSSHTests" "$key_dir" | tee "$key_dir/result.txt"
/usr/bin/grep -q '^PASS: [0-9][0-9]* built-in SSH checks$' "$key_dir/result.txt"
