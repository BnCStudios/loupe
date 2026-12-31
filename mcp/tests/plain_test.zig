//! Holds the quick way of reading a page to the slow one. Both read the same pages, and
//! must see the same.

const std = @import("std");
const loupe = @import("loupe");
const loupe_mcp = @import("loupe_mcp");
const Allocator = std.mem.Allocator;
const observe = loupe_mcp.observe;
const snapshot = loupe_mcp.snapshot;
const testing = std.testing;

const Stand = struct {
    arena_state: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    browser: loupe.Browser,
    context: loupe.Context,
    page: loupe.Page,

    fn init(self: *Stand) !void {
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.environ = try testing.environ.createMap(testing.allocator);
        errdefer self.environ.deinit();
        self.browser = try .launch(testing.allocator, testing.io, &self.environ, .{ .has_no_sandbox = true, .profile_parent = ".zig-cache/loupe-mcp-plain" });
        errdefer self.browser.deinit();
        self.context = try self.browser.newContext();
        errdefer self.context.deinit();
        self.page = try self.context.newPage();
        try self.page.setViewport(1280, 720, 1);
    }

    fn deinit(self: *Stand) void {
        self.page.deinit();
        self.context.deinit();
        self.browser.deinit();
        self.environ.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *Stand) Allocator {
        return self.arena_state.allocator();
    }

    fn show(self: *Stand, html: []const u8) !void {
        // The document stays the same one, with what was set on it.
        try self.run("document.designMode = 'off'");
        const whole = try std.mem.concat(self.arena(), u8, &.{ "<!doctype html><title>a page</title>", html });
        _ = try self.page.call(self.arena(), "Page.setDocumentContent", .{ .frameId = self.page.main_frame, .html = whole });
    }

    fn run(self: *Stand, script: []const u8) !void {
        testing.allocator.free(try self.page.evalJson(try std.mem.concat(self.arena(), u8, &.{ script, "\n;0" })));
    }

    /// Reads the page both ways, and returns whether the quick one was taken.
    fn compare(self: *Stand) !bool {
        const quick = try observe.allBy(&self.page, self.arena(), .{});
        const slow = try observe.allBy(&self.page, self.arena(), .{ .way = .tree });
        try testing.expect(!slow.is_plain);
        errdefer std.debug.print("quick has {d} nodes, slow {d}\n", .{ quick.nodes.len, slow.nodes.len });
        for (0..@min(slow.nodes.len, quick.nodes.len)) |at| {
            errdefer for ([_]snapshot.Node{ quick.nodes[at], slow.nodes[at] }) |node| print(node);
            try testing.expect(quick.nodes[at].eql(slow.nodes[at]));
            try testing.expectEqualStrings(slow.nodes[at].name.shown, quick.nodes[at].name.shown);
        }
        try testing.expectEqual(slow.nodes.len, quick.nodes.len);
        try testing.expectEqual(slow.cut, quick.cut);
        try testing.expectEqualStrings(slow.title, quick.title);
        return quick.is_plain;
    }

    fn print(node: snapshot.Node) void {
        std.debug.print("{d} in {?d} after {?d}: {s} '{s}' = '{s}'", .{ node.id, node.parent, node.after, node.role, node.name.shown, if (node.value) |value| value.shown else "" });
        for (node.states) |state| std.debug.print(" {s}", .{state});
        for (node.attributes) |own| std.debug.print(" {s}='{s}'", .{ own.name, own.value.shown });
        std.debug.print("\n", .{});
    }
};

/// The page, and a script to run in it.
const Case = struct { []const u8, []const u8 };

/// Each is read the quick way.
const plain = [_]Case{
    .{ "", "" },
    .{ "<h1>One</h1><h2>Two <b>bold</b></h2><h3></h3><h4><span>a</span> <span>b</span></h4><h5><strong>a</strong>:b</h5><h6>a<br>b</h6>", "" },
    .{ "<p>one\n  two <b> three </b> four </p><p></p><p> </p><p><b></b></p><p>a <br> b</p><p>a<b> </b>c</p><p>c <b> </b></p><p>a&nbsp;&nbsp;b</p>", "" },
    .{ "<div>text\n <ul><li>One\n  <ul><li>two</ul>\n </li><li></li></ul>\n more </div><ol start=9><li>a<li><p>b</p></ol><ul style='list-style:none'><li>q</ul><ul style='display:flex'><li>x<li><a href=#>y</a></ul>", "" },
    .{ "<div style='width:60px'><p>aaaa <b>bbbb</b> <i>cccc </i>dddd <a href=#>eeee</a> ffff</p><p>aaaaaa <button>go</button> bbbbbb</p></div>", "" },
    .{ "<p>a <span hidden>q</span> b</p><p>a <!-- c --> b</p><div>a <span style='position:absolute'> x </span> b</div><div>a <span style='float:left'> x </span> b</div><p>a <span style='display:inline-block'> x </span> b</p>", "" },
    .{ "<a href=#>a <b>b</b></a><a href=''>e</a><a href=#><div>a</div><div>b</div></a><a href=# aria-label=Zed title=t>q</a><a href=# hidden>q</a><a href=#><img alt=pic src=x></a>", "" },
    .{ "<button>a<b>b</b></button><button disabled>x</button><button aria-expanded=false>m</button><button aria-expanded=true aria-pressed=false>m</button><button style='display:flex'><span>a</span><span>b</span>c</button><button></button><button title=t>q</button>", "" },
    .{ "<label>Mail <input type=email id=m value='ada@example.com' required></label><label for=q>Find</label><input id=q type=search placeholder=p value=' a  b '><input placeholder=ph><input aria-label=al readonly><input disabled value=x><label>Notes <textarea>first\nsecond</textarea></label><textarea placeholder=p required></textarea>", "" },
    .{ "<input type=password value=hunter2><input autocomplete=new-password value=hunter2><label>Password <input type=password value=hunter2></label>", "" },
    .{ "<input type=checkbox><input type=checkbox checked aria-label=on><input type=radio name=r><input type=radio name=r checked disabled><input type=submit value=Send><input type=button value='A  b'><input type=hidden value=9>", "" },
    .{ "<label>Size <select><option>S<option selected>M</select></label><select><option value=1>  one  two </select>", "" },
    .{ "<table><tr><th>Name</th><th>Age</th></tr><tr><td>Ada</td><td>36</td></tr><tr><td></td><td><a href=#>a</a><a href=#>b</a></td></tr></table>", "" },
    .{ "<table><thead><tr><th>a<th>b</tr></thead><tbody><tr><td>1<td>2</tr><tr><th>x<td><button>a</button><button>b</button></tr></tbody></table>", "" },
    .{ "<table><tr><th scope=row>svc</th><td>x<button>a</button>y</td><td><input type=checkbox aria-label='Sel x'></td><td><ul><li>a<li>b</ul></td><td><p>a</p><p>b</p></td></tr></table>", "" },
    .{ "<header><h1>t</h1></header><nav aria-label=n>a</nav><main><section>s</section><section aria-label=n>d</section><article>c</article></main><aside>e</aside><form><p>a</p><button>b</button></form><footer>g</footer><hr>", "" },
    .{ "<p id=a></p><p id=b class=c><!-- x --></p><h1 id=c></h1><div id=d></div><b id=e>x</b><button><b id=f>a</b><i id=g>b</i></button><ul id=h><li id=i>x</ul>", "a.onclick = () => 0" },
    .{ "<table id=a><thead id=b><tr id=c><th id=d>a<th>b</tr></thead><tbody id=e><tr><th>a<td id=f>b</tr></tbody></table><table><tbody id=g class=h><tr><th>a<td>b</table>", "e.addEventListener('focus', () => 0)" },
    .{ "<p role=status></p><div role=status>a</div><div role=alert>a</div><span role=status>s</span>", "" },
    .{ "<strong>s</strong><em> e </em><code>c</code><small>s</small><u>u</u><p>q<strong></strong></p>", "" },
    .{ "<ul style='visibility:hidden'><li>a</ul><h1>a<b style='visibility:hidden'>b</b></h1><button hidden>b</button><section hidden><p>no</p><input></section>", "" },
    .{ "<script>1</script><style>a{}</style><noscript><p>a</p></noscript><div>a<style>b{}</style>b</div>", "" },
    .{ "<p style='text-transform:uppercase'>abc <button style='text-transform:inherit'>go</button></p><div style='white-space:nowrap'> a  b\nc </div><div style='white-space:pre'>as is</div>", "" },
    .{ "<p>\u{4e2d}\u{6587}\n\u{4e2d} a</p><p>soft&shy;hyphen &#8207;rtl <b>abc</b></p>", "" },
    .{ "<div style='overflow:auto;height:20px'><p>a</p><p>b</p><p>c</p></div><p style='opacity:0'>a</p><p style='position:absolute;left:-9999px'>a</p>", "" },
    .{ "<p style='-webkit-text-security:disc'>abc</p><input style='-webkit-text-security:disc' value=abc>", "" },
    .{ "<table aria-label=n><tr><th>a<td>b</table><select aria-label=k><option>S</select><button><img src=x alt=pic></button>", "" },
    // What only the page itself knows.
    .{ "<p>x</p>", "document.title = ' a \\n b '" },
    .{ "<p>x</p>", "document.title = ''" },
    .{ "<p>x</p>", "document.head.remove()" },
    .{ "<button id=a>x</button><input id=b value=y>", "a.focus()" },
    .{ "<button id=a>x</button><input id=b value=y>", "b.focus(); b.value = 'typed'" },
    .{ "<textarea id=a>x</textarea><input id=b type=checkbox><input id=c type=radio>", "a.value = 'typed\\nmore'; b.checked = true; c.checked = true; b.checked = false" },
    .{ "<select id=a><option>S<option>M</select>", "a.selectedIndex = 1" },
    .{ "<input id=a required><input type=password required>", "a.focus(); a.value = 'x'; a.value = ''; a.blur()" },
    .{ "<div id=a>x</div><h1 id=b>y</h1>", "a.onclick = () => 0; b.addEventListener('mousedown', () => 0)" },
};

/// Each has something that only the tree is trusted with.
const special = [_]Case{
    .{ "<div id=a></div><p>x</p><script>a.attachShadow({ mode: 'open' }).innerHTML = '<button>s</button><slot></slot>'</script>", "" },
    .{ "<div id=a></div><p>x</p>", "a.attachShadow({ mode: 'closed' }).innerHTML = '<button>s</button>'" },
    .{ "<iframe srcdoc='<button>Inside</button>'></iframe>", "" },
    .{ "<style>p::before { content: '* ' }</style><p>a</p>", "" },
    .{ "<style>p::first-letter { color: red }</style><p>abc</p>", "" },
    .{ "<details><summary>a</summary>b</details>", "" },
    .{ "<p>a</p><p>b</p><section hidden aria-owns=x></section><b id=x>c</b>", "" },
    .{ "<select style='text-transform:uppercase'><option>s</select>", "" },
    .{ "<select><option value='' selected hidden>Choose</option><option>A</option></select>", "" },
    .{ "<select><option>A</option><option style='display:none'>B</option></select>", "" },
    .{ "<select><option>A</option><option style='visibility:hidden'>B</option></select>", "" },
    .{ "<style>.gone { display: none }</style><select><option>A</option><option class=gone>B</option></select>", "" },
    .{ "<p style='display:grid'>a</p><p title=t></p>", "" },
    .{ "<input placeholder=' '>", "" },
    .{ "<svg><title>x</title></svg><p>x</p>", "" },
    .{ "<x-one>a</x-one>", "" },
    .{ "<div tabindex=0>a</div>", "" },
    .{ "<div role=button>a</div>", "" },
    .{ "<p aria-hidden=true>a</p>", "" },
    .{ "<p inert>a</p>", "" },
    .{ "<p style='interactivity:inert'>a</p>", "" },
    .{ "<p style='content-visibility:hidden'>a</p>", "" },
    .{ "<p style='content:url(x)'>abc</p>", "" },
    .{ "<div style='display:flex;flex-direction:row-reverse;reading-flow:flex-visual'><p>1</p><p>2</p></div>", "" },
    .{ "<button style='display:contents'></button><p>x</p>", "" },
    .{ "<div style='display:contents'><p>k</p></div>", "" },
    .{ "<div contenteditable>a</div>", "" },
    .{ "<p>a</p>", "document.designMode = 'on'" },
    .{ "<input type=checkbox id=a>", "a.indeterminate = true" },
    .{ "<input id=a>", "a.setCustomValidity('no')" },
    .{ "<input type=email value=x>", "" },
    .{ "<input type=number value=5><input type=range>", "" },
    .{ "<label><input type=checkbox> Agree</label>", "" },
    .{ "<label><input type=checkbox> Agree <b>now</b></label>", "" },
    .{ "<label for=q style='display:none'>out</label><input id=q>", "" },
    .{ "<label for=q>A</label><label for=q>B</label><input id=q>", "" },
    .{ "<div style='white-space:pre'>a\n  b</div>", "" },
    .{ "<p style='visibility:hidden'>a<b style='visibility:visible'>b</b></p>", "" },
    .{ "<table><tr><td>a</td><td>b</td></tr></table>", "" },
    .{ "<table><tr><th>a</th></tr></table>", "" },
    .{ "<table><tr><td>a</td><th>b</th><td>c</td></tr></table>", "" },
    .{ "<table><caption>c</caption><tr><th>a<td>b</table>", "" },
    .{ "<select multiple><option>S</select>", "" },
    .{ "<select><optgroup label=g><option>S</optgroup></select>", "" },
    .{ "<img src=x><img src=x alt=''>", "" },
    .{ "<a>x</a>", "" },
    .{ "<main><header>f</header></main>", "" },
    .{ "<button title=t></button>", "" },
    .{ "<select id=a><option>S<option>M</select>", "a.focus()" },
    .{ "<table><tbody><tr><th>a<td>b</table>", "document.querySelector('tbody').onclick = () => 0" },
    .{ "<table><tbody><tr><th>a<td>b</table>", "document.querySelector('tbody').addEventListener('keydown', () => 0)" },
    .{ "<p></p>", "document.querySelector('p').addEventListener('focus', () => 0)" },
    .{ "<p id></p>", "" },
    .{ "<p role=status title=t>a</p>", "" },
    .{ "<p>a <br style='white-space:pre'> b</p>", "" },
    .{ "<ol dir=rtl><li>a</ol>", "" },
    .{ "<h3><div>a</div><em></em>b</h3>", "" },
};

test "a plain page is read the quick way, and any other one from its tree, with the same nodes" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    for ([_][]const Case{ &plain, &special }, [_]bool{ true, false }) |cases, is_plain| for (cases) |case| {
        errdefer std.debug.print("{s}\n{s}\n", .{ case[0], case[1] });
        // So that a case is not special because of the one before it.
        try stand.show("");
        try testing.expect(try stand.compare());
        try stand.show(case[0]);
        try stand.run(case[1]);
        try testing.expectEqual(is_plain, try stand.compare());
        // Nor does the one leave anything behind for the other.
        try testing.expectEqual(is_plain, try stand.compare());
    };
}

/// Makes a page at random, but the same for each seed.
const grower =
    \\window.grow = (seed) => {
    \\  let state = seed * 7919 + 1;
    \\  const next = (count) => { state = (Math.imul(state, 1103515245) + 12345) >>> 0; return (state >>> 8) % count; };
    \\  const pick = (list) => list[next(list.length)];
    \\  const words = ["a", " b", "c ", " d ", "\n", " ", "one two", " e\n  f ", "g", "", "h  i", "\u00a0", "\u4e2d\n", "x.", "\t"];
    \\  const styles = ["display:block", "display:inline", "display:inline-block", "display:flex", "display:inline-flex", "display:grid", "float:left", "position:absolute", "position:relative", "visibility:hidden", "display:none", "width:20px", "white-space:nowrap", "white-space:pre", "white-space:pre-wrap", "text-transform:uppercase", "overflow:hidden", "opacity:0", "font-size:0", "list-style:none", "display:contents", "height:0", "padding:3px", "direction:rtl", "column-count:2"];
    \\  const blocks = ["div", "div", "p", "h1", "h3", "ul", "ol", "table", "section", "article", "nav", "form", "hr", "main", "header"];
    \\  const inlines = ["span", "span", "b", "i", "strong", "em", "code", "small", "a", "button", "input", "label", "br", "img", "select", "textarea", "u"];
    \\  const strange = ["pre", "details", "svg", "q", "sup", "fieldset", "dl", "video"];
    \\  const make = (name) => {
    \\    const own = document.createElement(name);
    \\    if (next(40) === 0) own.style = pick(styles);
    \\    if (next(60) === 0) own.hidden = true;
    \\    if (next(60) === 0) own.title = pick(words);
    \\    if (next(12) === 0) own.id = "i" + next(99999);
    \\    if (next(20) === 0) own.setAttribute(...pick([["class", "c"], ["data-x", "1"], ["lang", "fr"], ["name", "n"], ["dir", "rtl"], ["style", ""], ["id", ""]]));
    \\    if (next(30) === 0) own.addEventListener(pick(["click", "mousedown", "pointerdown", "keydown", "focus", "touchstart"]), () => 0);
    \\    if (next(200) === 0) own.setAttribute("role", pick(["status", "alert", "button", "none"]));
    \\    if (next(300) === 0) own.tabIndex = 0;
    \\    if (["nav", "section", "table", "a", "select", "textarea"].includes(name) && next(15) === 0) own.setAttribute("aria-label", pick(["x", " y  z ", "b"]));
    \\    return own;
    \\  };
    \\  const text = (own) => own.append(document.createTextNode(pick(words)));
    \\  const cell = (row, name, depth) => { const own = make(name); row.append(own); next(3) ? text(own) : fill(own, depth + 1); };
    \\  const table = (own, depth) => {
    \\    const width = 1 + next(3), kind = next(4);
    \\    let body = own;
    \\    if (kind === 0) { const head = make("thead"), row = make("tr"); own.append(head); head.append(row); for (let at = 0; at < width; at++) cell(row, "th", depth); }
    \\    own.append(body = make("tbody"));
    \\    for (let rows = next(4); rows >= 0; rows--) {
    \\      const row = make("tr"); body.append(row);
    \\      for (let at = 0; at <= width; at++) cell(row, kind === 1 ? "td" : at === 0 ? "th" : next(30) ? "td" : "th", depth);
    \\    }
    \\  };
    \\  const fill = (own, depth) => {
    \\    for (let times = next(5); times >= 0; times--) {
    \\      if (next(2)) { text(own); continue; }
    \\      const child = make(next(150) === 0 ? pick(strange) : depth < 6 && next(2) ? pick(blocks) : pick(inlines));
    \\      own.append(child);
    \\      switch (child.localName) {
    \\        case "br": case "hr": break;
    \\        case "ul": case "ol": for (let at = next(4); at > 0; at--) { const item = make("li"); child.append(item); fill(item, depth + 1); } break;
    \\        case "table": table(child, depth); break;
    \\        case "a": if (next(20)) child.href = "#" + next(9); fillInline(child); break;
    \\        case "button": if (next(8) === 0) child.disabled = true; if (next(5) === 0) child.setAttribute("aria-expanded", pick(["true", "false"])); if (next(5) === 0) child.setAttribute("aria-label", pick(["x", "one two", " y "])); fillInline(child); break;
    \\        case "input": child.type = pick(["text", "text", "search", "email", "checkbox", "radio", "password", "button", "hidden", "number"]); if (next(2)) child.value = pick(["7", " a  b", "x@y"]); if (next(3) === 0) child.checked = true; if (next(3) === 0) child.placeholder = "ph"; if (next(3) === 0) child.setAttribute("aria-label", "al"); if (next(6) === 0) child.required = true; break;
    \\        case "textarea": child.value = pick(words); break;
    \\        case "select": child.innerHTML = "<option>S <option>  M  x"; child.selectedIndex = next(2); if (seed % 7 === 0) child.options[seed % 2].hidden = true; break;
    \\        case "img": child.src = "data:image/gif;base64,R0lGODlhAQABAAAAACw="; if (next(10)) child.alt = pick(["pic", " two words "]); break;
    \\        case "label": { const field = make(pick(["input", "textarea", "select"])); if (field.localName === "select") field.innerHTML = "<option>S"; if (next(3)) { text(child); fillInline(child); child.append(field); if (next(3) === 0) text(child); } else { field.id = "f" + next(99999); child.htmlFor = field.id; text(child); child.after(field); } break; }
    \\        case "p": case "h1": case "h3": next(3) ? fillInline(child) : fill(child, depth + 1); break;
    \\        default: next(4) ? fillInline(child) : fill(child, depth + 1);
    \\      }
    \\    }
    \\  };
    \\  const fillInline = (own) => {
    \\    for (let times = next(4); times >= 0; times--) {
    \\      if (next(3)) text(own); else { const child = make(pick(["span", "b", "strong", "em", "code", "br", "div", "small"])); own.append(child); if (child.localName !== "br") text(child); if (next(3) === 0 && child.localName !== "br") { const deep = make("i"); child.append(deep); text(deep); } }
    \\    }
    \\  };
    \\  document.body.replaceChildren();
    \\  for (let times = 1 + next(4); times > 0; times--) fill(document.body, 0);
    \\  if (next(3) === 0) pick([...document.querySelectorAll("a, button, input, textarea"), document.body]).focus();
    \\};
;

test "pages made at random are the same both ways" {
    var stand: Stand = undefined;
    try stand.init();
    defer stand.deinit();
    try stand.show("");
    try stand.run(grower);
    const count = 300;
    var plain_count: usize = 0;
    for (0..count) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        _ = stand.arena_state.reset(.retain_capacity);
        try stand.run(try std.fmt.allocPrint(stand.arena(), "grow({d})", .{seed}));
        plain_count += @intFromBool(stand.compare() catch |err| {
            const html = try stand.page.evalJson("document.body.innerHTML");
            defer testing.allocator.free(html);
            std.debug.print("{s}\n", .{html});
            return err;
        });
    }
    // Otherwise this shows nothing.
    try testing.expect(plain_count > count / 5);
}
