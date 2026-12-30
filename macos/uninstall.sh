#!/bin/bash
# PostureFlow for macOS - Automated Uninstallation Script
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

echo -e "${CYAN}==========================================${NC}"
echo -e "${CYAN}   Uninstalling PostureFlow from macOS    ${NC}"
echo -e "${CYAN}==========================================${NC}"

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}Error: Please run as root (sudo ./uninstall.sh)${NC}"
    exit 1
fi

REAL_USER="${SUDO_USER:-$USER}"
USER_HOME=""
if [ -n "$REAL_USER" ] && [[ "$REAL_USER" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    USER_HOME=$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)
fi

# 1. Terminate running app and unregister background helper service
echo -e "${YELLOW}[1/4] Stopping PostureFlow app and background helper...${NC}"
pkill -x PostureFlowApp 2>/dev/null || true
launchctl bootout system /Library/LaunchDaemons/com.postureflow.helper.plist 2>/dev/null || true
launchctl bootout system /Library/LaunchDaemons/io.github.mzia.postureflow.helper.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.postureflow.helper.plist /Library/LaunchDaemons/io.github.mzia.postureflow.helper.plist
rm -f /Library/PrivilegedHelperTools/com.postureflow.helper /Library/PrivilegedHelperTools/io.github.mzia.postureflow.helper

# 2. Flush PostureFlow packet filter anchors
echo -e "${YELLOW}[2/4] Resetting pfctl firewall rules...${NC}"
pfctl -a "com.postureflow" -F all 2>/dev/null || true
pfctl -a "com.postureflow/*" -F all 2>/dev/null || true
pfctl -a "postureflow/*" -F all 2>/dev/null || true
rm -f /etc/pf.anchors/com.postureflow 2>/dev/null || true

# 3. Remove CLI binaries and Applications (both system-wide and user-level)
echo -e "${YELLOW}[3/4] Removing binaries and Application...${NC}"
rm -f /usr/local/bin/postureflow
rm -rf /Applications/PostureFlow.app
if [ -n "$USER_HOME" ] && [ -d "$USER_HOME" ]; then
    rm -f "$USER_HOME/.local/bin/postureflow"
    rm -rf "$USER_HOME/Applications/PostureFlow.app"
fi

# 4. Clean Application Support & Logs
echo -e "${YELLOW}[4/4] Removing system state and logs...${NC}"
rm -rf "/Library/Application Support/PostureFlow"
rm -f /var/log/postureflow.log

echo -e "${GREEN}==========================================================${NC}"
echo -e "${GREEN} PostureFlow has been completely removed from macOS.      ${NC}"
echo -e "${GREEN}==========================================================${NC}"
