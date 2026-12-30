#!/bin/bash
# Scratch, never merged.
program() {
  zig build test-browser -j2 "-Dtest-filter=$1" --summary all > build.log 2>&1; grep "Build Summary" build.log
  for x in $(find .zig-cache/o -name test -type f); do strings - "$x" | grep -qF "$1" && cp "$x" "$2"; done; ls -la "$2"
}
git show origin/main:src/runner.zig > src/runner.zig; git show origin/main:src/browser.zig > src/browser.zig
rm -rf .zig-cache; program "requests are answered" ./load
rm -rf .zig-cache; program "a signal in the middle" ./with; mv .zig-cache cache-with
printf '\npub const std_options: std.Options = .{ .allow_stack_tracing = false };\n' >> src/main.zig
program "a signal in the middle" ./without; mv .zig-cache cache-without
now() { python3 -c 'import time; print(int(time.time()*1000))'; }
( while :; do ./load > /dev/null 2>&1; done ) & L=$!
for i in $(seq 40); do for w in with without; do
  rm -f .zig-cache; ln -s cache-$w .zig-cache
  s=$(now); ./$w > one.log 2>&1; echo "$w $i exit $? $(($(now)-s)) ms $(grep -aE '[0-9]+ ms$|TERM|INT|HUP' one.log | tr '\n' ' ')"
done; done
kill $L; exit 0
