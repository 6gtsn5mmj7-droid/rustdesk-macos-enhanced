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
cleanup() {
    if [[ -n "$build_tmp" ]]; then rm -rf "$build_tmp"; fi
    if [[ -n "${tmp:-}" ]]; then rm -f "$tmp"; fi
}
trap cleanup EXIT
if [[ ! -x "$agent_bin" && -x "$here/build-agent.sh" ]]; then
    build_tmp="$(mktemp -d)"
    agent_bin="$build_tmp/display-agent"
    "$here/build-agent.sh" "$agent_bin"
fi
if [[ ! -x "$agent_bin" ]]; then echo "Place this installer beside rustdesk-display-agent or the extracted enhanced RustDesk.app."; exit 1; fi
if [[ "$(id -u)" == 0 ]]; then echo "Run this installer as the logged-in user."; exit 1; fi
bd=/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay
data_dir="$HOME/.rustdesk-betterdisplay"
if [[ -e "$data_dir/recovery.json" || -e "$data_dir/dynamic-recovery.json" ]]; then echo "Finish active display recovery before reinstalling."; exit 1; fi
if [[ $# -gt 0 ]]; then
    controller="${1:-}"
    virtual_tag="${2:-}"
    physical_tag="${3:-}"
    if [[ -z "$controller" ]]; then read -r -p "Controller RustDesk ID: " controller; fi
    if [[ -z "$virtual_tag" ]]; then
        "$bd" get -type=VirtualScreen -objectType=virtualScreen -identifiers
        read -r -p "Virtual screen definition tagID: " virtual_tag
    fi
    if [[ -z "$physical_tag" ]]; then
        "$bd" get -type=Display -objectType=display -identifiers
        read -r -p "Physical display tagID to disconnect during control: " physical_tag
    fi
    "$agent_bin" --configure "${controller// /}" "$virtual_tag" "$physical_tag" "${@:4}"
fi
label=org.rustdesk.enhanced.betterdisplay
domain="gui/$(id -u)"
plist="$HOME/Library/LaunchAgents/$label.plist"
if launchctl print "$domain/$label" >/dev/null 2>&1; then launchctl bootout "$domain/$label"; fi
mkdir -p "$data_dir"
install -m 700 "$agent_bin" "$data_dir/display-agent"
mkdir -p "$HOME/Library/LaunchAgents"
tmp="$(mktemp "$HOME/Library/LaunchAgents/BetterDisplay.XXXXXX")"
plutil -create xml1 "$tmp"
plutil -insert Label -string "$label" "$tmp"
plutil -insert ProgramArguments -array "$tmp"
plutil -insert ProgramArguments.0 -string "$data_dir/display-agent" "$tmp"
plutil -insert LimitLoadToSessionType -string Aqua "$tmp"
plutil -insert KeepAlive -bool true "$tmp"
plutil -insert StandardErrorPath -string "$data_dir/agent.log" "$tmp"
plutil -lint "$tmp"
mv "$tmp" "$plist"
# bootout can return before launchd releases the old registration.
for ((i=0; i<20; ++i)); do
    if bootstrap_error=$(launchctl bootstrap "$domain" "$plist" 2>&1); then break; fi
    if (( i == 19 )); then echo "$bootstrap_error" >&2; exit 1; fi
    sleep 0.2
done
for ((i=0; i<50; ++i)); do
    if [[ -S "$data_dir/control.sock" ]] && launchctl print "$domain/$label" | grep -q 'state = running'; then
        echo "BetterDisplay agent ready. Open the display icon in the menu bar to configure it."; exit 0
    fi
    sleep 0.1
done
echo "Agent did not become ready. See $data_dir/agent.log"
exit 1
