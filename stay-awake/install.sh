#!/bin/zsh
set -euo pipefail

project_directory="${0:A:h}"
application_bundle="${HOME}/Applications/StayAwake.app"
executable="${application_bundle}/Contents/MacOS/StayAwake"
command_link="${HOME}/.local/bin/stayawake"

if /usr/bin/pgrep -x StayAwake >/dev/null 2>&1; then
    print "Quit StayAwake before installing this update."
    exit 1
fi

/bin/mkdir -p "${executable:h}" "${command_link:h}"
/usr/bin/xcrun swiftc "${project_directory}/main.swift" -O -o "${executable}"
/bin/cp "${project_directory}/Info.plist" "${application_bundle}/Contents/Info.plist"
/usr/bin/codesign --force --sign - "${application_bundle}"
/bin/ln -sf "${executable}" "${command_link}"
/usr/bin/open "${application_bundle}"

print "Installed ${application_bundle}"
print "Installed the command ${command_link}"
