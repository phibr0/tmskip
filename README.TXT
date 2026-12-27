tmskip keeps folders listed in .tmskip out of Time Machine backups.
In git repos, only skips what git ignores too, never committed files.

rules    .tmskip next to the program, .gitignore syntax relative to ~
         e.g. Developer/**/node_modules/
build    swiftc -O tmskip.swift -o tmskip
preview  ./tmskip -v
apply    ./tmskip --apply
hourly   ~/Library/LaunchAgents/local.tmskip.plist
undo     empty .tmskip, then ./tmskip --apply
