#!/bin/zsh
# Runs the libssh2 client against a real OpenSSH server: /usr/sbin/sshd as
# the current user on a local port, with throwaway keys and its own
# authorized_keys. X11 is checked against a fake X server, and sshd's xauth
# is a stand-in that writes nothing, so ~/.Xauthority is not touched.
set -euo pipefail
cd "${0:A:h}/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
dir=$(mktemp -d /tmp/ornithopter-builtin-ssh.XXXXXX)
port=$(( 20000 + RANDOM % 20000 ))
cleanup() {
    [[ -f "$dir/sshd.pid" ]] && kill "$(cat "$dir/sshd.pid")" 2>/dev/null || true
    [[ -n "${SSH_AGENT_PID:-}" ]] && kill "$SSH_AGENT_PID" 2>/dev/null || true
    rm -rf "$dir"
}
trap cleanup EXIT

make_key() { /usr/bin/ssh-keygen -q -N "$2" -C test -f "$dir/$1" "${@:3}"; }
make_key hostkey "" -t ed25519
make_key id_ed25519 "" -t ed25519
make_key id_ed25519_enc "pass phrase" -t ed25519
make_key id_rsa "" -t rsa -b 3072
make_key id_ecdsa "" -t ecdsa
make_key id_ecdsa_pem "" -t ecdsa -m PEM
make_key id_unknown "" -t ed25519
make_key id_agent "" -t ed25519
cat "$dir"/id_{ed25519,ed25519_enc,rsa,ecdsa,ecdsa_pem,agent}.pub > "$dir/authorized_keys"

# sshd refuses X11 without an xauth program. The stand-in ignores its input;
# with ORNITHOPTER_TEST_XQUARTZ=1 the real xauth writes to a temporary file.
xquartz=${ORNITHOPTER_TEST_XQUARTZ:-0}
if [[ $xquartz == 1 ]]; then
    xauth=/opt/X11/bin/xauth
else
    xauth="$dir/xauth"
    printf '#!/bin/sh\ncat >/dev/null\n' > "$xauth"
    chmod +x "$xauth"
fi

cat > "$dir/sshd_config" <<CONFIG
Port $port
ListenAddress 127.0.0.1
HostKey $dir/hostkey
PidFile $dir/sshd.pid
AuthorizedKeysFile $dir/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
X11Forwarding yes
XAuthLocation $xauth
SetEnv XAUTHORITY=$dir/xauthority
X11DisplayOffset 30
LogLevel ERROR
CONFIG
/usr/sbin/sshd -f "$dir/sshd_config" -E "$dir/sshd.log"
for _ in {1..50}; do [[ -f "$dir/sshd.pid" ]] && break; sleep 0.1; done

eval "$(/usr/bin/ssh-agent -s -a "$dir/agent.sock")" >/dev/null
/usr/bin/ssh-add -q "$dir/id_agent"

headers=Vendor/CLibssh2/CLibssh2.xcframework/macos-arm64_x86_64
xcrun swiftc -swift-version 5 -default-isolation MainActor -parse-as-library \
    -I "$headers/Headers" -L "$headers" -lCLibssh2 \
    -module-cache-path "$dir/module-cache" \
    Ornithopter/Services/BuiltinSSH/SSHKnownHosts.swift \
    Ornithopter/Services/BuiltinSSH/SSHPrivateKeyLoader.swift \
    Ornithopter/Services/BuiltinSSH/BuiltinSSHConnection.swift \
    Ornithopter/Services/LocalNetworkAccess.swift \
    Ornithopter/Services/BuiltinSSH/BuiltinSSHX11.swift \
    Tests/BuiltinSSHRegressionTests.swift -o "$dir/regressions"

"$dir/regressions" "$dir" "$port" $([[ $xquartz == 1 ]] && echo xquartz) | tee "$dir/result.txt"
/usr/bin/grep -q '^PASS: [0-9][0-9]* built-in SSH checks$' "$dir/result.txt"
