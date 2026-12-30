#!/bin/bash
# Scratch, never merged.
program() {
  zig build test-browser -j2 "-Dtest-filter=$1" --summary all > build.log 2>&1; grep "Build Summary" build.log
  for x in $(find .zig-cache/o -name test -type f); do strings - "$x" | grep -qF "$1" && cp "$x" "$2"; done; ls -la "$2"
}
git show origin/main:src/runner.zig > src/runner.zig; git show origin/main:src/browser.zig > src/browser.zig
rm -rf .zig-cache; touch mark; program "requests are answered" ./load
touch mark; program "a signal in the middle" ./before
now() { python3 -c 'import time; print(int(time.time()*1000))'; }
( while :; do ./load > /dev/null 2>&1; done ) & L=$!
found=0
for i in $(seq 60); do
  s=$(now); ./before > one.log 2>&1 & T=$!
  # A good run takes 13 s at most, all three signals together.
  for k in $(seq 19); do sleep 1; kill -0 $T 2> /dev/null || break; done
  if kill -0 $T 2> /dev/null; then
    found=$((found+1)); echo "#### HANG in $i after $(($(now)-s)) ms"
    for round in 1 2; do
      p=$(pgrep -P $T | head -1); echo "#### loupe $p round $round at $(($(now)-s))"; ps -axo pid,ppid,stat,pcpu,etime,command | grep -E "loupe test|Chrome" | grep -v crashpad | cut -c1-330
      sample $p 1 -file s1 > /dev/null 2>&1; sed -n '/Call graph/,/Total number/p' s1 | grep -vE "Threaded\.|libsystem" | cut -c1-150 | head -220
      lsof -p $p | grep -iE "pipe|unix|tcp"
      for c in $(pgrep -P $p); do echo "#### browser $c"; sample $c 1 -file s2 > /dev/null 2>&1; sed -n '/Call graph/,/Total number/p' s2 | cut -c1-200 | grep -vE "ChromeMain|\?\?\?" | head -160; done
      sleep 6
    done
  fi
  wait $T; echo "before $i exit $? $(($(now)-s)) ms $(grep -aE '[0-9]+ ms$|TERM|INT|HUP' one.log | tr '\n' ' ')"
  [ $found = 3 ] && break
done
kill $L; exit 0
