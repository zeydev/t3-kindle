#!/bin/bash
set -eu
cd "$(dirname "$0")" || exit 1
umask 077
if [ "$(uname -s)" != Darwin ]; then
    echo "This installer is for macOS only."
    exit 1
fi
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
for py in python3 python3.14 python3.13 python3.12 python3.11; do
    if command -v "$py" >/dev/null && "$py" -I -c 'import sys; sys.exit(sys.version_info < (3,11))' 2>/dev/null; then
        echo "T3 Kindle for Mac"
        echo "1) Install   2) Update   3) Check setup   4) Renew session   5) Uninstall"
        read -r -p "Choose 1-5, or press Return to cancel: " choice
        case "$choice" in
            1) action=install ;;
            2) action=update ;;
            3) action=check ;;
            4) action=renew ;;
            5) action=uninstall ;;
            *) exit 0 ;;
        esac
        exec "$py" -E -s installer.py "$action"
    fi
done
echo "Install Python 3.11 or newer from python.org, then reopen this file."
exit 1
