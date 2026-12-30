#!/bin/bash
#
# Deploys SysPeek to another Mac over SSH.
#
# Usage:
#   scripts/deploy-remote.sh <user@host> [--install] [--no-build]
#
#   --install    target /Applications and make sure a login item exists
#   --no-build   reuse whatever is already in dist/ instead of rebuilding
#
# Re-running without flags updates whatever copy is already installed, so a
# plain redeploy never leaves a second stale copy behind.
#
# Why tar instead of rsync:
#   * macOS 15+ ships openrsync, whose flag handling differs from rsync(1), so
#     rsync-based scripts are not portable between Macs.
#   * tar reproduces file contents and modes exactly, which is what preserves
#     the embedded code signature.
#
# Why the remote install is stage-then-move:
#   * The kernel caches code-signing state per vnode. Writing a new binary on
#     top of an existing path leaves a stale signature behind and the next
#     launch dies with "SIGKILL (Code Signature Invalid)". Moving a freshly
#     created file into place allocates a new inode and sidesteps that.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TARGET=""
INSTALL=0
DO_BUILD=1

for argument in "$@"; do
    case "$argument" in
        --install) INSTALL=1 ;;
        --no-build) DO_BUILD=0 ;;
        -*) echo "unknown option: $argument" >&2; exit 2 ;;
        *)
            if [ -n "$TARGET" ]; then
                echo "only one target may be given" >&2; exit 2
            fi
            TARGET="$argument"
            ;;
    esac
done

if [ -z "$TARGET" ]; then
    echo "usage: scripts/deploy-remote.sh <user@host> [--install] [--no-build]" >&2
    exit 2
fi

SSH_OPTS=(-o ConnectTimeout=10)
# Multiplexing means the password is only typed once for the whole run.
CONTROL_PATH="$HOME/.ssh/syspeek-deploy-%r@%h:%p"
SSH_OPTS+=(-o ControlMaster=auto -o "ControlPath=$CONTROL_PATH" -o ControlPersist=120)

ssh_do() { ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }
# Shell-quote a value for the remote shell; ssh concatenates arguments with
# spaces, so unquoted paths with spaces or quotes would be split or injected.
quote_remote() { printf '%q' "$1"; }

echo "==> 目标: $TARGET"

# ---------------------------------------------------------------- 1. preflight
echo "==> 检查远端环境"
REMOTE_INFO="$(ssh_do 'printf "os=%s\narch=%s\nhost=%s\nhome=%s\n" "$(sw_vers -productVersion)" "$(uname -m)" "$(hostname)" "$HOME"')"
echo "$REMOTE_INFO" | sed 's/^/    /'

REMOTE_OS="$(echo "$REMOTE_INFO" | sed -n 's/^os=//p')"
REMOTE_ARCH="$(echo "$REMOTE_INFO" | sed -n 's/^arch=//p')"
REMOTE_HOME="$(echo "$REMOTE_INFO" | sed -n 's/^home=//p')"

REMOTE_MAJOR="${REMOTE_OS%%.*}"
if [ "${REMOTE_MAJOR:-0}" -lt 14 ]; then
    echo "!! 远端 macOS $REMOTE_OS 低于最低要求 14.0" >&2
    echo "   SysPeek 以 macOS 14 SDK 构建（AppKit 菜单栏 App，无 SwiftUI）。" >&2
    exit 1
fi

case "$REMOTE_ARCH" in
    arm64|x86_64) ;;
    *) echo "!! 未识别的远端架构: $REMOTE_ARCH" >&2; exit 1 ;;
esac
echo "    ✓ macOS $REMOTE_OS / $REMOTE_ARCH 满足要求"

# Decide the destination before building, so the plan is visible up front.
# Re-running must update the copy that is already there rather than scattering
# a second one into a different directory.
if [ "$INSTALL" = "1" ]; then
    APP_DEST="/Applications/SysPeek.app"
elif ssh_do 'test -d /Applications/SysPeek.app'; then
    APP_DEST="/Applications/SysPeek.app"
else
    APP_DEST="$REMOTE_HOME/Applications/SysPeek.app"
fi
echo "==> 安装位置: $APP_DEST"

# ------------------------------------------------------------------ 2. build
if [ "$DO_BUILD" = "1" ]; then
    "$ROOT/scripts/build-app.sh" --universal >/dev/null
    echo "==> 构建完成 (universal)"
else
    echo "==> 跳过构建，使用现有 dist/"
fi

# A universal build means we do not have to care which architecture the remote
# is; verify that claim rather than assuming it.
ARCHS="$(lipo -archs "$ROOT/dist/syspeek" 2>/dev/null || echo unknown)"
echo "==> 本地产物架构: $ARCHS"
case "$ARCHS" in
    *"$REMOTE_ARCH"*) ;;
    *) echo "!! dist/ 里没有 $REMOTE_ARCH 切片，远端会无法执行" >&2; exit 1 ;;
esac

# --------------------------------------------------------------- 3. transfer
echo "==> 传输"
ssh_do 'rm -rf "$HOME/.syspeek-staging" && mkdir -p "$HOME/.syspeek-staging"'
tar czf - -C "$ROOT/dist" SysPeek.app syspeek \
    | ssh "${SSH_OPTS[@]}" "$TARGET" 'tar xzf - -C "$HOME/.syspeek-staging"'

# -------------------------------------------------------- 4. atomic install
echo "==> 安装（原子替换）"
ssh_do "bash -s -- $(quote_remote "$APP_DEST") $(quote_remote "$INSTALL")" <<'REMOTE'
set -euo pipefail
APP_DEST="$1"
INSTALL="$2"

STAGE="$HOME/.syspeek-staging"
BIN_DIR="$HOME/bin"

# Stop any running copy so the bundle is not in use during the swap.
pkill -x SysPeekApp 2>/dev/null || true
sleep 1

mkdir -p "$(dirname "$APP_DEST")"
rm -rf "$APP_DEST.new"
cp -R "$STAGE/SysPeek.app" "$APP_DEST.new"
# A fresh inode for the bundle root; `rm -rf` + move, never an in-place write.
rm -rf "$APP_DEST"
mv "$APP_DEST.new" "$APP_DEST"

mkdir -p "$BIN_DIR"
rm -f "$BIN_DIR/syspeek"
cp "$STAGE/syspeek" "$BIN_DIR/syspeek"
chmod +x "$BIN_DIR/syspeek"

# tar does not carry extended attributes, but strip quarantine anyway in case
# the bundle arrived by some other route earlier.
xattr -dr com.apple.quarantine "$APP_DEST" 2>/dev/null || true
xattr -d com.apple.quarantine "$BIN_DIR/syspeek" 2>/dev/null || true

rm -rf "$STAGE"

echo "    app -> $APP_DEST"
echo "    cli -> $BIN_DIR/syspeek"

if [ "$INSTALL" = "1" ]; then
    # Idempotent: adding the same path twice would create duplicate entries.
    # The path travels through the environment so AppleScript never has to
    # parse it as source text.
    SYSPEEK_APP_DEST="$APP_DEST" osascript <<'APPLESCRIPT' 2>/dev/null || true
tell application "System Events"
    set targetPath to system attribute "SYSPEEK_APP_DEST"
    repeat with existing in login items
        if path of existing is targetPath then return "already"
    end repeat
    make login item at end with properties {path:targetPath, hidden:true}
    return "added"
end tell
APPLESCRIPT
fi
REMOTE

# --------------------------------------------------------------- 5. verify
echo "==> 校验"
if ! ssh_do "bash -s -- $(quote_remote "$APP_DEST")" <<'REMOTE'
set -euo pipefail
APP_DEST="$1"

fail=0
if codesign --verify --strict "$APP_DEST" 2>/dev/null; then
    echo "    ✓ $APP_DEST 签名有效"
else
    echo "    ✗ $APP_DEST 签名校验失败" >&2
    fail=1
fi

if codesign --verify --strict "$HOME/bin/syspeek" 2>/dev/null; then
    echo "    ✓ syspeek 签名有效"
else
    echo "    ✗ syspeek 签名校验失败" >&2
    fail=1
fi

echo "    架构: $(lipo -archs "$HOME/bin/syspeek" 2>/dev/null || echo '?')"
if ! "$HOME/bin/syspeek" -o -C -p; then
    echo "    ✗ syspeek 无法在远端运行" >&2
    fail=1
fi
exit "$fail"
REMOTE
then
    echo "!! 远端校验失败，部署中止" >&2
    exit 1
fi

# -------------------------------------------------------------- 6. launch
echo "==> 启动菜单栏 App"
ssh_do "open $(quote_remote "$APP_DEST")" 2>/dev/null || echo "    (无法在远端启动 GUI，请在本机手动打开)"
sleep 3
if ! ssh_do 'pgrep -x SysPeekApp >/dev/null'; then
    echo "    ✗ 未在远端发现运行中的 SysPeekApp（可能没有图形会话）" >&2
fi

cat <<EOF

==> 完成

远端使用：
    菜单栏右上角应已出现 SysPeek 图标（仪表盘 + 两个百分数）

    CLI 不在默认 PATH 里，两种用法：
        ~/bin/syspeek
        echo 'export PATH="\$HOME/bin:\$PATH"' >> ~/.zshrc

    排查传感器/风扇：
        ~/bin/syspeek --sensors
        ~/bin/syspeek --smc

    想看全部系统进程（含 WindowServer、kernel_task）需要 root：
        sudo ~/bin/syspeek -o
EOF
