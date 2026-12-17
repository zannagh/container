#!/usr/bin/env bash
# Run the bundled socktainer (Docker API on top of container) as a launchd agent.
#
# Usage: socktainer-service install | uninstall | status | plist
#
# install   writes ~/Library/LaunchAgents/me.zannagh.socktainer.plist, loads it and
#           points the Docker context "socktainer" at its socket
# uninstall unloads and removes the agent (the Docker context stays)
# status    shows the agent, the socket and whether the API answers
# plist     prints the agent definition without installing it
#
# socktainer keeps its socket at $HOME/.socktainer/container.sock, so the agent sets
# HOME to a state folder: <prefix>/var/run/socktainer when the install prefix is
# writable (the layout Homebrew uses), otherwise ~/.local/state/zannagh-container/socktainer.
# SOCKTAINER_STATE_DIR overrides it.
set -euo pipefail

LABEL=me.zannagh.socktainer
PREFIX="$(cd "$(dirname "$0")/.." && pwd -P)"
BINARY="$PREFIX/bin/socktainer"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

state_dir() {
    if [ -n "${SOCKTAINER_STATE_DIR:-}" ]; then
        echo "$SOCKTAINER_STATE_DIR"
    elif [ -w "$PREFIX" ] || [ -w "$PREFIX/var/run" ]; then
        echo "$PREFIX/var/run/socktainer"
    else
        echo "$HOME/.local/state/zannagh-container/socktainer"
    fi
}

STATE="$(state_dir)"
SOCKET="$STATE/.socktainer/container.sock"
LOG_DIR="$(dirname "$(dirname "$STATE")")/log"
case "$STATE" in "$PREFIX"/*) ;; *) LOG_DIR="$HOME/Library/Logs/zannagh-container" ;; esac

xml_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<< "$1"
}

print_plist() {
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$(xml_escape "$BINARY")</string>
        <string>--no-docker-context</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$(xml_escape "$STATE")</string>
        <key>PATH</key>
        <string>$(xml_escape "$PREFIX/bin"):/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>$(xml_escape "$LOG_DIR/socktainer.log")</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "$LOG_DIR/socktainer-error.log")</string>
</dict>
</plist>
EOF
}

# A second socktainer would manage the same containers' restart policies.
check_no_other_socktainer() {
    local other
    for other in sh.brew.socktainer homebrew.mxcl.socktainer; do
        if launchctl print "$DOMAIN/$other" > /dev/null 2>&1; then
            echo "Homebrew's socktainer is running ($other). Stop it first: brew services stop socktainer" >&2
            return 1
        fi
    done
}

set_docker_context() {
    if ! command -v docker > /dev/null 2>&1; then
        echo "docker CLI not found; point a client at unix://$SOCKET"
        return 0
    fi
    if docker context inspect socktainer > /dev/null 2>&1; then
        docker context update socktainer --docker "host=unix://$SOCKET" > /dev/null
    else
        docker context create socktainer --description "socktainer on zannagh/container" \
            --docker "host=unix://$SOCKET" > /dev/null
    fi
    echo "Docker context socktainer -> unix://$SOCKET (use: docker --context socktainer ...)"
}

install_agent() {
    [ -x "$BINARY" ] || { echo "No socktainer at $BINARY" >&2; return 1; }
    check_no_other_socktainer
    mkdir -p "$STATE" "$LOG_DIR" "$(dirname "$AGENT")"
    print_plist > "$AGENT.tmp"
    plutil -lint -s "$AGENT.tmp"
    mv "$AGENT.tmp" "$AGENT"
    launchctl bootout "$DOMAIN/$LABEL" 2> /dev/null || true
    launchctl bootstrap "$DOMAIN" "$AGENT"
    echo "Loaded $LABEL ($AGENT)"
    set_docker_context
}

uninstall_agent() {
    launchctl bootout "$DOMAIN/$LABEL" 2> /dev/null || true
    if [ -f "$AGENT" ]; then
        rm "$AGENT"
    fi
    echo "Removed $LABEL. The Docker context socktainer still points at unix://$SOCKET."
}

show_status() {
    if launchctl print "$DOMAIN/$LABEL" > /dev/null 2>&1; then
        launchctl print "$DOMAIN/$LABEL" | grep -E '^\s*(state|pid|last exit code) ='
    else
        echo "$LABEL is not loaded"
    fi
    echo "socket: $SOCKET"
    if [ -S "$SOCKET" ] && curl -fsS --max-time 5 --unix-socket "$SOCKET" http://localhost/_ping > /dev/null; then
        echo "API: answers"
    else
        echo "API: not answering"
        return 1
    fi
}

case "${1:-}" in
    install) install_agent ;;
    uninstall) uninstall_agent ;;
    status) show_status ;;
    plist) print_plist ;;
    *)
        sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
        exit 64
        ;;
esac
