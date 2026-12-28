# `loupe bench`

Runs the same pages in several browsers, checks that each of them gets the right result, and only then compares times.

    loupe bench --browser chrome=/usr/bin/google-chrome \
                --browser blood=/opt/blood-browser/blood-browser \
                --browser lightpanda=/opt/lightpanda,serve,--host,127.0.0.1,--port,{port} \
                --samples 30 --json report.json

## Browsers

The name is free. The first browser is the one that the others are compared with. What comes after the `=` is one of these:

| | |
|---|---|
| `/path/to/chrome[,arg...]` | started as `Browser.launch` does, with your arguments after its own |
| `/path/to/other,arg,{port}[,arg...]` | started with just these arguments. `{port}` becomes a free port, and the bench tries until it can connect there, for at most `--timeout`. For browsers that do not know the arguments of Chromium. |
| `http://127.0.0.1:9222` | runs already, and is left running. `--pid NAME=PID` names the process to measure. |

A comma that belongs to an argument is written as `\,`, as in `--window-size=800\,600`. `--no-sandbox` and
`--transport pipe` apply to browsers of the first kind. One that does not start is not tried again.

All browsers stay open for the whole run. What an idle one does in the background slows down the others and counts as
its own CPU time.

## Four browsers

`browser2dot0`, Chrome 158, `blood-browser` and Lightpanda in one run. Linux is the best place for it, because only there
all three numbers about the processes are known. Build with optimizations, since the time of the client is part of every number:

    zig build -Doptimize=ReleaseFast
    LOUPE=zig-out/bin/loupe
    CHROME158=/path/to/chrome-158/chrome
    B2=/path/to/browser2dot0
    BLOOD=/path/to/blood-browser
    LIGHTPANDA=/path/to/lightpanda

First see what each of them can do. This also shows whether it takes the arguments of Chromium, which the first form needs:

    $LOUPE probe --executable $CHROME158
    $LOUPE probe --executable $B2
    $LOUPE probe --executable $BLOOD
    $LIGHTPANDA serve --host 127.0.0.1 --port 9222 &
    $LOUPE probe --connect http://127.0.0.1:9222; kill $!

Then, if both forks start like Chromium:

    $LOUPE bench \
        --browser chrome158=$CHROME158 \
        --browser browser2dot0=$B2 \
        --browser blood=$BLOOD \
        --browser "lightpanda=$LIGHTPANDA,serve,--host,127.0.0.1,--port,{port}" \
        --warmups 3 --samples 40 --seed 1 --json four.json

One that does not is started by its own command line, with `{port}` where its port goes, or by hand:

        --browser "browser2dot0=$B2,<its arguments>,{port}"
        --browser browser2dot0=http://127.0.0.1:9333 --pid browser2dot0=<its process>

- 40 samples are a multiple of 8, so every browser has every place equally often, and p95 is reliable.
- `--no-sandbox` is for all browsers of the first form or for none. Without the sandbox they start fewer processes and are not
  the browsers that people use, so only take it where the sandbox cannot work.
- `--scenario navigate --samples 2` is a quick look at whether all four start.
- Run it a second time with another `--seed`. A difference that does not come back is noise.
- Lightpanda draws nothing, so expect no `ok` for `screenshot`. Compare the memory of browsers by `pss`, not by `rss`.

## Scenarios

| | Timed | Checked |
|---|---|---|
| `navigate` | from `Page.navigate` until the page is loaded | title, number of elements, that the script ran, requests at the server |
| `script` | arithmetic and a sort | the numbers, which loupe works out by itself |
| `dom` | adding, removing, moving and finding 4000 elements | what is left |
| `fetch` | ten fetches, one `XMLHttpRequest`, one POST | the values, and all twelve requests at the server |
| `form` | filling a field by its label, clicking a button by its role | what the page made of it |
| `screenshot` | `Page.captureScreenshot` of 800 x 600 pixels | size and color of the picture |

Each sample has a page and a context of its own. Opening and closing it is not timed, and neither is loading the page, except
in `navigate`. The server is part of loupe, listens on this machine, and forbids caching.

## Verdicts

| | |
|---|---|
| `ok` | every sample was right, and so was every warmup |
| `wrong` | the browser did something else than it should |
| `unsupported` | the browser says that it does not have what the scenario needs |
| `failed` | it did not start, crashed, took too long, or broke in another way |

A browser that is not `ok` in a scenario is not tried again there and gets no numbers in it, only the reason. Ratios are
only given for scenarios that both browsers pass. `form` uses the locators of loupe, which need more of the protocol than the
page itself: isolated worlds, bindings and real input events. `detail` says what was missing.

## Order

`--seed` shuffles the browsers once. Every second round goes backwards, and each pair of rounds starts one browser later, so
that two browsers go ABBA. After twice as many rounds as there are browsers, each one had each place twice. The same seed
gives the same order. Choose a number of samples that is a multiple of that to be entirely fair.

## Numbers

- **min, p50, p95** use the nearest rank: the smallest sample that is not exceeded by 50% or 95% of all. No value is made up
  between two samples. With fewer than 20 samples p95 is just the slowest one. It is marked with a `?`, and `isP95Reliable` is
  `false`.
- **cpu** is the CPU time of all processes of the browser from before the first sample of a scenario to after the last, for
  each sample. It includes opening the pages and what happened while other browsers had their turn. Linux counts it in steps
  of 10 ms.
- **rss** is the memory of all processes of the browser, at its largest after a sample. Memory that processes share is counted
  once for each of them, so this is more than the browser really takes, and more so the more processes it has.
- **pss** splits shared memory among the processes that have it, and is the fairer number. Only Linux has it.

What the system does not tell is `n/a` in the table and `null` in the JSON, and never 0:

| | cpu | rss | pss |
|---|---|---|---|
| Linux | yes | yes | yes |
| macOS | yes | yes | no |
| Windows | no | no | no |
| `http://...` without `--pid` | no | no | no |

Times are taken in the client, so they include the way through the protocol. Compare them only within one run, on a machine
that does nothing else.

## JSON

`--json FILE` has everything, with all samples in the order they were taken. `schemaVersion` is raised when a change breaks readers.

    {
      "schemaVersion": 1, "loupeVersion": "0.1.0",
      "host": {"name", "os", "release", "arch", "cpus"},
      "options": {"samples", "warmups", "seed", "timeoutMs", "transport"},
      "percentileMethod": "nearest-rank",
      "browsers": [{"name", "kind": "launch" | "template" | "attach", "product"}],
      "scenarios": [{"name", "description", "results": [{
        "browser", "verdict", "detail", "samples", "timesMs", "minMs", "p50Ms", "p95Ms", "isP95Reliable",
        "cpuMsPerSample", "peakRssBytes", "peakPssBytes"}]}],
      "comparisons": [{"scenario", "baseline", "browser", "p50Ratio"}]
    }

The program ends with 0 when the run is complete, whatever the verdicts are, and with 2 when it was called in a wrong way.

# `loupe probe`

    loupe probe [--json] [--timeout MS] (--connect URL | --executable PATH [--no-sandbox] [--transport websocket|pipe])

Tells which methods of the DevTools protocol a browser has, among those that loupe uses or a client that looks like Playwright
would need. Each one is called once with something harmless, in a context and a page of its own. Without a context of its own
the methods that change cookies are left out.

| | |
|---|---|
| `supported` | it answered as it should, or refused for a reason that shows that it knows the method |
| `unsupported` | the browser does not know the method: error -32601, or words that mean the same, such as `'DOM.focus' wasn't found` or `UnknownMethod`. That a node or a session is not found does not count. |
| `failed` | the browser knows it, but refused, took too long, or gave something else than it should |
| `not_run` | not tried, because something that it needs is missing, the connection was lost, or two minutes were over |

`detail` has the code and the words of the browser. A method may come twice when it is called in two ways. `connectionLost` says that the browser went away. The call that was made
then is `failed`, and the program ends with 1.
