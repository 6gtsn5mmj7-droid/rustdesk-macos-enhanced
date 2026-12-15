#!/bin/bash
# Install the BetterDisplay agent for the currently logged-in Mac user.
set -euo pipefail
umask 077
here="$(cd "$(dirname "$0")" && pwd -P)"
agent_bin="$here/../Helpers/rustdesk-display-agent"
if [[ ! -x "$agent_bin" ]]; then agent_bin="$here/rustdesk-display-agent"; fi
if [[ ! -x "$agent_bin" ]]; then agent_bin="$here/RustDesk.app/Contents/Helpers/rustdesk-display-agent"; fi
build_tmp=""
tmp=""
rollback=0
was_loaded=0
bootstrap_agent() {
    local i error
    for ((i=0; i<25; ++i)); do
        if error=$(launchctl bootstrap "$domain" "$plist" 2>&1); then return 0; fi
        sleep 0.2
    done
    echo "$error" >&2
    return 1
}
cleanup() {
    if [[ $rollback == 1 ]]; then
        echo "Installation failed. Restoring the previous display agent." >&2
        launchctl bootout "$domain/$label" 2>/dev/null || true
        if [[ -f "$tmp/old-bin" ]]; then mv -f "$tmp/old-bin" "$data_dir/display-agent"; else rm -f "$data_dir/display-agent"; fi
        if [[ -f "$tmp/old-plist" ]]; then mv -f "$tmp/old-plist" "$plist"; else rm -f "$plist"; fi
        if [[ $was_loaded == 1 && -x "$data_dir/display-agent" && -f "$plist" ]]; then bootstrap_agent; fi
    fi
    if [[ -n "$build_tmp" ]]; then rm -rf "$build_tmp"; fi
    if [[ -n "${tmp:-}" ]]; then rm -rf "$tmp"; fi
}
trap cleanup EXIT
if [[ ! -x "$agent_bin" && -x "$here/build-agent.sh" ]]; then
    build_tmp="$(mktemp -d)"
    agent_bin="$build_tmp/display-agent"
    "$here/build-agent.sh" "$agent_bin"
fi
if [[ ! -x "$agent_bin" ]]; then echo "Place this installer beside rustdesk-display-agent or the extracted enhanced RustDesk.app."; exit 1; fi
if [[ "$(id -u)" == 0 ]]; then echo "Run this installer as the logged-in user."; exit 1; fi
codesign --verify --strict "$agent_bin"
bd=/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay
data_dir="$HOME/.rustdesk-betterdisplay"
mkdir -p "$data_dir"
exec 9>>"$data_dir/install.lock"
/usr/bin/lockf -s -t 0 9 || { echo "显示助手正在安装，请稍后重试。" >&2; exit 1; }
if [[ -e "$data_dir/recovery.json" || -e "$data_dir/dynamic-recovery.json" ]]; then echo "Finish active display recovery before reinstalling."; exit 1; fi
if [[ $# -gt 0 ]]; then
    controller="${1:-}"
    virtual_tag="${2:-}"
    # Accepted for compatibility with older command lines only.
    physical_tag="${3:-0}"
    if [[ -z "$controller" ]]; then read -r -p "Controller RustDesk ID: " controller; fi
    if [[ -z "$virtual_tag" ]]; then
        "$bd" get -type=VirtualScreen -objectType=virtualScreen -identifiers
        read -r -p "Virtual screen definition tagID: " virtual_tag
    fi
    "$agent_bin" --configure "${controller// /}" "$virtual_tag" "$physical_tag" "${@:4}"
fi
label=org.rustdesk.enhanced.betterdisplay
domain="gui/$(id -u)"
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$HOME/Library/LaunchAgents"
tmp="$(mktemp -d "$data_dir/install.XXXXXX")"
install -m 700 "$agent_bin" "$tmp/display-agent"
codesign --verify --strict "$tmp/display-agent"
new="$tmp/$label.plist"
plutil -create xml1 "$new"
plutil -insert Label -string "$label" "$new"
plutil -insert ProgramArguments -array "$new"
plutil -insert ProgramArguments.0 -string "$data_dir/display-agent" "$new"
plutil -insert ProgramArguments.1 -string "--managed" "$new"
plutil -insert LimitLoadToSessionType -string Aqua "$new"
plutil -insert RunAtLoad -bool true "$new"
plutil -insert KeepAlive -dictionary "$new"
plutil -insert KeepAlive.SuccessfulExit -bool false "$new"
plutil -insert ThrottleInterval -integer 2 "$new"
plutil -insert ExitTimeOut -integer 35 "$new"
# Older receivers do not kickstart the job. Their main IPC pid changes at
# startup. The helper independently verifies the actual user service in launchd.
plutil -insert WatchPaths -array "$new"
plutil -insert WatchPaths.0 -string "/private/tmp/RustDesk-$(id -u)/ipc.pid" "$new"
plutil -insert StandardErrorPath -string "$data_dir/agent.log" "$new"
plutil -lint "$new"
if [[ -f "$data_dir/display-agent" ]]; then cp -p "$data_dir/display-agent" "$tmp/old-bin"; fi
if [[ -f "$plist" ]]; then cp -p "$plist" "$tmp/old-plist"; fi
if [[ -e "$data_dir/recovery.json" || -e "$data_dir/dynamic-recovery.json" ]]; then
    echo "Finish active display recovery before reinstalling." >&2
    exit 1
fi
if registration=$(launchctl print "$domain/$label" 2>/dev/null); then
    was_loaded=1
    if [[ "$(sed -n 's/^[[:space:]]*program = //p' <<< "$registration")" != "$data_dir/display-agent" ]]; then
        echo "The registered display agent uses a different path." >&2; exit 1
    fi
    case "$("$agent_bin" --quit)" in
        stopped|waiting|upgrade|repair|missing) ;;
        *) echo "Wait for display recovery and retry." >&2; exit 1 ;;
    esac
    launchctl bootout "$domain/$label"
fi
rollback=1
mv -f "$tmp/display-agent" "$data_dir/display-agent"
mv -f "$new" "$plist"
bootstrap_agent
deadline=$((SECONDS + 7))
while (( SECONDS < deadline )); do
    state=$("$agent_bin" --status 2>/dev/null || true)
    case "$state" in
        waiting)
            rollback=0
            echo "显示助手已安装。启动 RustDesk 后台服务后会自动运行。"; exit 0 ;;
        running|disabled|active|recovering|invalid)
            rollback=0
            echo "显示助手已安装。可在菜单栏或 RustDesk 设置中管理。"; exit 0 ;;
    esac
    sleep 0.1
done
echo "Agent did not become ready. See $data_dir/agent.log" >&2
exit 1
