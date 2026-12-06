#!/bin/zsh
# Ask the running NotchPlayer to render its views into ./shots
cd "$(dirname "$0")"; mkdir -p shots
swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("com.notchplayer.snapshot"), object: nil, userInfo: ["dir": CommandLine.arguments[1]], deliverImmediately: true); RunLoop.main.run(until: Date().addingTimeInterval(0.3))' "$PWD/shots" 2>/dev/null || true
sleep 1.5; ls -la shots
