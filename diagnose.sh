#!/bin/bash
# Scratch, never merged.
sysctl -n hw.ncpu hw.memsize
program() { # filter to: builds and copies the test program that has the test, and loupe
  zig build test-browser -j2 "-Dtest-filter=$1" --summary all > build.log 2>&1; grep "Build Summary" build.log
  for x in $(find .zig-cache/o -name test -type f -newer mark); do strings - "$x" | grep -qF "$1" && cp "$x" "$2"; done; ls -la "$2"
}
touch mark; program "requests are answered" ./load
now() { python3 -c 'import time; print(int(time.time()*1000))'; }
load() { while :; do ./load > /dev/null 2>&1; done; }
repeat() { # program count
  for i in $(seq $2); do s=$(now); ./$1 > one.log 2>&1; r=$?; echo "$1 $i exit $r $(($(now)-s)) ms $(grep -aE '^[0-9]+ ms|[0-9]+ ms$|TERM|INT|HUP|passed,' one.log | tr '\n' ' ' | cut -c1-300)"; done
}
if [ "$1" = hang ]; then
  touch mark; program "forty specs" ./forty
  load & L=$!
  ( while :; do sleep 5; for p in $(ps -axo pid=,etime=,command= | awk '/loupe test/ && !/awk/ {split($2,t,":"); if (t[1]*60+t[2] > 45) print $1}'); do
      [ -e seen-$p ] && continue; touch seen-$p; echo "#### HANG $p"; ps -axo pid,ppid,stat,pcpu,etime,command | grep -E "loupe test|Chrome" | cut -c1-200
      sample $p 2 -file s-$p > /dev/null 2>&1; echo "#### loupe"; sed -n '/Call graph/,/Total number/p' s-$p | cut -c1-170 | head -150
      lsof -p $p | grep -iE "pipe|unix" 
      for c in $(pgrep -P $p); do echo "#### browser $c"; lsof -p $c | grep -E " +[0-9]+u? +PIPE"; sample $c 2 -file s-$c > /dev/null 2>&1; sed -n '/Call graph/,/Total number/p' s-$c | cut -c1-190 | head -260; done
  done; done ) & W=$!
  repeat forty 40 | tee out.txt & R=$!
  ( sleep 2100; kill $R ) & wait $R; kill $L $W; pkill -f './load'; exit 0
fi
touch mark; program "a signal in the middle" ./after
git show origin/main:src/runner.zig > src/runner.zig; git show origin/main:src/browser.zig > src/browser.zig
touch mark; program "a signal in the middle" ./before
load & L=$!
repeat before 25; repeat after 25; repeat before 15; repeat after 15
kill $L; exit 0
