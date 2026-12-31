# loupe-mcp

A headless Chromium for agents, over the [Model Context Protocol](https://modelcontextprotocol.io) on stdin and stdout. It
puts [loupe](../README.md) behind the script engine [turret](https://github.com/BnCStudios/turret), so that a client
sees three tools only: `discover` finds capabilities, `exec` runs a script that calls them, and `resume` goes on with a
script that had to wait.

```js
let p = session.open().page
page.goto({ page: p, url: "https://example.com/login" })
let s = page.snapshot({ page: p })
let ref = (role, name) => s.nodes.find(n => n.role == role && n.name == name).ref
page.act({ page: p, revision: s.revision, actions: [
  { action: "fill", ref: ref("textbox", "Email"), value: "ada@example.com" },
  { action: "click", ref: ref("button", "Sign in") }
] })
page.wait({ page: p, role: "heading", name: "Welcome" })
return page.changes({ page: p, base: s.revision })
```

## Start

Needs Zig 0.17.1 and a Chromium or Chrome.

    cd mcp
    zig build -Doptimize=ReleaseSafe      # zig-out/bin/loupe-mcp

```json
{ "mcpServers": { "loupe": { "command": "/path/to/loupe-mcp" } } }
```

How the browser is started is for the command line, and not for scripts:

| Option | |
|---|---|
| `--chrome PATH` | the Chromium to start; else `CHROME`, or the first one found |
| `--no-sandbox` | as root and in containers, and only for pages that you trust |
| `--profile-dir DIR` | where profiles are made and removed again; else the temporary directory |
| `--max-snapshot-tokens N` | most tokens of each `page.snapshot` and `page.changes`, see [Limits of an answer](#limits-of-an-answer) |
| `--pipe` | does nothing any more: Chromium is always talked to over pipes, so that no port is open |
| `--warm` | start Chromium at once, so that the first `session.open` is fast |

Chromium starts with the first session. It is gone, with its profile, when stdin ends or on `SIGTERM`, `SIGINT` and
`SIGHUP`. A script that runs when stdin ends has ten more seconds. When the server itself is killed, Chromium ends as well, and
the next server with the same `--profile-dir` removes the profile. It leaves those alone that another server uses.

With `--warm` Chromium starts with the server, in the background, together with one empty session that the first
`session.open` gets. The server answers meanwhile, and a `session.open` that comes too early waits for that same start. Only
the first session is made ahead, later ones when they are asked for. It takes the memory of a browser also when no script
ever opens a session. If the start fails, `session.open` tries again and says why.

## Capabilities

| | |
|---|---|
| `session.open`, `list`, `close` | sessions with cookies and storage of their own, at most 8 |
| `page.open`, `close` | more pages of a session, at most 16 in all |
| `page.goto` | goes to an `http`, `https`, `data` or `about` address |
| `page.snapshot`, `changes` | what the page shows, and what changed since a revision |
| `page.act` | clicks, fills, presses keys, checks, unchecks and selects |
| `page.wait` | waits for an element, an address or an expression |
| `page.eval`, `errors`, `screenshot` | a JavaScript value, what went wrong, and a PNG |
| `storage.read`, `write`, `clear_cookies` | cookies and `localStorage` |

`discover` shows the signatures. An error has a `code` that stays the same, such as `StaleRef`, `ElementNotFound` or
`Timeout`, and a `message` with the words of loupe.

## Refs and revisions

A snapshot lists nodes of the accessibility tree of Chromium, joined with a few attributes: `ref`, `parent`, `after` (the
sibling before it), `role`, `name`, `value`, `states` and `attributes`. Nodes that say nothing are left out, and what is in
them belongs to the node above.

**A ref is one node.** It is made of the page, the document and the number that Chromium gave the node. The same node has
the same ref in every snapshot, and no other node ever gets it, not even from the next server. Take it as it is, its form
may change.

**A revision is what you saw.** Each page counts its own, and the number only grows. A snapshot of a page that did not
change has the same number again. The last 16 are kept.

`page.act` takes refs together with the revision. The live page is asked about the node
again and again while the action waits for the element to be ready, and a last time right before the press, when the mouse is
over it already. It is refused with `StaleRef`, and nothing is done, when

- the page shows another document,
- the node is gone or hidden,
- the revision is too old, or there was none of that number, or it did not have the node,
- the node means something else: another role or name, `href` or `type`, or it is disabled now and was not, or the other way
  round. For a click also when it was checked, pressed or expanded and is not now, or the other way round, because the same
  click would do the opposite.

As the press arrives, the page itself compares the attributes once more, before any code of its own runs: `href`, `type`,
`role`, `aria-label`, whether it is disabled, and for the mouse whether it is checked, pressed or expanded. If one is not as
in the last look, nothing is pressed.

Two cases are not that simple, and their messages say that the element may have been clicked or pressed already. Then look
before you try again:

- `PressInterrupted`: the press had begun, and the element was replaced, or got another `href`, `type`, `role` or check
  mark, before its end. The rest of the press was kept from the page. Also actions without a ref can end like this.
- `StaleRef` of `check` and `uncheck`, which look at the element after their click as well.

Values, focus and places do not count, and neither does what happens to other nodes. Nothing similar is looked for instead.
The roles `text` and `document` are not elements. They are there to be read, and an action on one is `WrongElement`.
Actions can also name an element by `role` and `name`, `text`, `label`, `test_id` or `css`, without a revision.

**Several actions** in one call share the revision. Each ref is judged when its turn comes, and by the same rule: it has to
be the same node, with the meaning that it had at the revision. So actions may change the page, but not what a later one is
aimed at. The first that fails ends it, and the error says which it was, how many were done and how many were not tried.

**Changes.** `page.changes({ page, base })` gives `upsert`, the nodes that are new or not as they were, and `removed`. Drop
the one, put the other over what you have, and you have exactly the snapshot of `revision`. Its order follows from `parent`
and `after`: children come after their parent, the first has no `after`, and each other one names the sibling before it.
When there is nothing to compare with, `full` is true, `why` says the reason, and `upsert` is the whole snapshot.

## Limits of an answer

`page.snapshot` and `page.changes` take `max_tokens` and `max_bytes`. With both, the smaller one holds, and none is above
`--max-snapshot-tokens`, which also holds for scripts that ask for nothing. What counts is the JSON of the whole answer, and it is
never longer than that.

**A token is counted for every 2 bytes of JSON.** That is an estimate on the safe side, because refs have few bytes in a token.
What a model counts is mostly less.

When there is no room for all nodes, those that matter most are kept, and in the order of the page as always:

1. the focused element, a modal dialog and the controls in it, and then the rest of the dialog,
2. the controls in the window, as far as the page is scrolled,
3. the headings, texts and other nodes in the window,
4. the controls outside of it,
5. the rest.

Within each of these the first ones of the page are kept. The same page gives the same nodes. What is inside a scrolled box
counts as in the window by where it is, also when the box hides it.

`truncated` is null if nothing is missing. Else it has the number of `nodes` that are missing, how many of them are
`interactive`, the limit, and a `hint`. `cut` is the same number of nodes. `parent` and `after` name nodes that are there: one
whose parent is missing belongs to the nearest one above.

A node that is missing was not seen, so that its ref is refused at that revision. `page.changes` without a limit takes that of
`base`, also when that revision is not kept any more. The nodes that come or go with another limit are in `upsert` and `removed`, so that what you put together is still
exactly the snapshot of `revision`. If the changes have no room, the answer is `full`. A limit that has no room for even an empty
answer is `InvalidArguments`, and the message says the least that has, or that `--max-snapshot-tokens` is too small for it.

`url` and `title` end with `…` when they are cut: `url` after 2000 bytes, `title` after 300, and each after an eighth of the
limit. All of the `url` is compared, so that another one is another revision. `page.eval` with `location.href` gives all of it.

Without any limit nothing is left out before 2000 nodes or 256 KiB of text, and the JSON of that can be longer still. A script
that returns more than 256 KiB of JSON gets `ResultTooLarge` instead of a result. So up to that much, which is about 131000
tokens by the rule above, can reach the model at once.

## Waiting

`page.goto` and `page.wait` wait for five seconds themselves. After that the script is suspended, and `exec` answers with a
snapshot of the script and a wait key. `resume` with both goes on waiting, for up to twenty seconds each time, and then runs
the rest of the script. `timeout_ms` counts from the call of the tool, for all of it, and also while nobody resumes. When it is
over, the script gets `Timeout`, and can catch it. What came only after that does not count. With 0 it looks once.

`page.goto` waits for the page that it went to, and for those that this one moves on to by itself. If something else takes
the page to another address meanwhile, such as another script, a click or `page.eval`, it is `NavigationSuperseded`. An
expression that plainly only reads, such as `document.title` or `document.querySelectorAll("a").length`, does not count.
One with an assignment, or with a call of anything but well-known methods that read, always counts.

Requests are answered one after the other. So one that comes while a script runs has to wait, also a cancellation, which
stops nothing.

## Limits

- A snapshot has at most 2000 nodes and 256 KiB of text. `cut` says how many nodes are missing, which without a limit of the
  answer are those at the end. A text is cut after 300 bytes, but compared as a whole. A page of more than 30000 elements is
  `PageTooLarge`; those in shadow roots are not counted.
- A page of plain HTML is read several times faster than one with anything special in it, such as frames, shadow roots, SVG,
  most ARIA attributes or text that styles add. What a snapshot says is the same either way.
- What is in frames is not listed, only the frame itself. New windows are not seen.
- Values of password fields are left out. That is by `type` or `autocomplete`; a page that turns such a field into a plain
  one, without saying so, shows it.
- Between the last look at a node and the press there are a few milliseconds. When the node leaves in them, or one of the
  attributes above changes, nothing is pressed. When only its text changes in them, it is.
- Scripts can read and write the cookies of their sessions, and run JavaScript in pages. Use turret's guards in a program of
  your own if that is too much.
- What pages say is not to be trusted. The server only bounds its size and tells the model that it is data.

## Benchmark

    zig build bench-rival -Doptimize=ReleaseFast -- --browser /path/to/chrome --runs 7 --json results.json

It gives the same work to several MCP servers, on the same pages and with the same browser: a small table (`dashboard`), a
shop with a checkout (`store`), a table of 500 rows (`enterprise-500`), and all three in one session (`warm-loop`). The work and
the way to measure follow `benchmarks/rival-comparison.mjs` of [Bloodwright](https://github.com/raihankhan-rk/bloodwright)
0.5.0. The pages are others, so compare only numbers of one run, and not with those that it publishes. Needs Linux or macOS;
macOS does not tell PSS.

- `loupe` and `loupe-warm` make one call of `exec` for each step, as an agent does that looks after each one. `loupe-script`
  does all steps in one call.
- `--bloodwright PATH/cli.js --node PATH` adds that server, `--baseline PATH` an older `loupe-mcp`.
- `--loupe PATH` adds `runner-40`: 40 tests with 4 workers in `loupe test`, and in `bloodwright test` if that is given.
- `--no-sandbox` is for hosts without user namespaces, and is the same for all arms.

What is not the same for all arms:

- `loupe-script` makes fewer calls, and what it reads does not go back over stdio.
- A snapshot of loupe ends after 2000 nodes. That is about 330 of the 500 rows, and Bloodwright sends all of them.
- Of each node the arms of loupe send `ref`, `role`, `name` and `value`, without `parent`, `after`, `states` and `attributes`.
  Bloodwright sends its snapshot as its tool gives it. This favors loupe on large pages.
- loupe types a text with one press after the other, each of which looks for the element again. Bloodwright has a tool for it.
- A script that reads a text gets it from `innerText`, and Bloodwright has a tool for it.
- The specs of `runner-40` do the same steps, but count the entries of a list in a JavaScript expression with `loupe test`.
- A `ReleaseSafe` build takes about 9 ms more for each `exec` than a `ReleaseFast` one, because the script engine then fills its
  memory first. The report says how the server was built.

## Develop

- `zig build test` - unit tests, without a browser
- `zig build test-browser` - the tools, and the program over stdio, with a real Chromium

Both take `-Dtest-filter=TEXT`.
